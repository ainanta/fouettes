use std::io::{BufRead, Write};

use fouettes::ninep::{ConnectConfig, NinePClient, NinePError};
use fouettes_config::{bridge_hub_host, BridgeConfig};
use fouettes_pki::ClientTlsPaths;
use serde_json::{json, Map, Number, Value};

use crate::cbor_json::decode_stream;
use crate::json::parse_strict;
use crate::task::{map_goal_lifecycle, map_intent_lifecycle, Lifecycle, TaskId};

const PROTOCOL_VERSION: &str = "2026-07-28";
const TASKS_EXTENSION: &str = "io.modelcontextprotocol/tasks";
const CLIENT_CAPABILITIES: &str = "io.modelcontextprotocol/clientCapabilities";
const APPROVAL_REQUEST_KEY: &str = "rollback-approval";
const JSONRPC_INTERNAL_ERROR: i64 = -32_000;
const JSONRPC_INVALID_PARAMS: i64 = -32_602;
const JSONRPC_METHOD_NOT_FOUND: i64 = -32_601;
const JSONRPC_INVALID_REQUEST: i64 = -32_600;

/// Summary: stateless MCP request translator configured with client credentials.
/// 使用客户端凭据配置的无状态 MCP 请求翻译器。
/// Invariants: no task table, initialize state or Session-Id is retained between requests.
/// 不变量：请求之间不保留任务表、initialize 状态或 Session-Id。
pub struct Bridge {
    config: BridgeConfig,
}

impl Bridge {
    pub fn new(config: BridgeConfig) -> Self {
        Self { config }
    }

    /// Summary: handles one JSON-RPC request and always returns a response object.
    /// 处理一个 JSON-RPC 请求并始终返回响应 object。
    /// Side effects: tools and Tasks methods open fresh 9P connections as needed.
    /// 副作用：工具与 Tasks 方法按需建立新的 9P 连接。
    pub fn handle(&self, request: Value) -> Value {
        let id = request.get("id").cloned().unwrap_or(Value::Null);
        if request.get("jsonrpc").and_then(Value::as_str) != Some("2.0") {
            return rpc_error(id, JSONRPC_INVALID_REQUEST, "jsonrpc must be 2.0");
        }
        let Some(method) = request.get("method").and_then(Value::as_str) else {
            return rpc_error(id, JSONRPC_INVALID_REQUEST, "method must be text");
        };
        let params = request.get("params").cloned().unwrap_or_else(|| json!({}));
        let outcome = match method {
            "server/discover" => Ok(discover_result()),
            "tools/list" => Ok(tools_list_result()),
            "tools/call" => self.call_tool(&params),
            "tasks/get" => self.get_task(&params),
            "tasks/update" => self.update_task(&params),
            "tasks/cancel" => self.cancel_task(&params),
            _ => Err((JSONRPC_METHOD_NOT_FOUND, "method not found".to_owned())),
        };
        match outcome {
            Ok(result) => json!({"jsonrpc": "2.0", "id": id, "result": result}),
            Err((code, message)) => rpc_error(id, code, &message),
        }
    }

    fn call_tool(&self, params: &Value) -> Result<Value, (i64, String)> {
        let name = required_text(params, "name")?;
        let arguments = params
            .get("arguments")
            .and_then(Value::as_object)
            .ok_or_else(|| invalid_params("arguments must be an object"))?;
        match name {
            "walk" => self.walk(arguments),
            "read" => self.read(arguments),
            "write" => self.write_task(params, arguments),
            "stat" => self.stat(arguments),
            _ => Err(invalid_params("unknown tool")),
        }
    }

    fn walk(&self, arguments: &Map<String, Value>) -> Result<Value, (i64, String)> {
        require_fields(arguments, &["path"])?;
        let path = required_text_from_map(arguments, "path")?;
        let mut client = self.connect()?;
        let entries = client.list(path).map_err(internal_error)?;
        let entries = entries
            .into_iter()
            .map(|entry| {
                json!({
                    "name": entry.name,
                    "offset": entry.offset,
                    "entryType": entry.entry_type,
                    "qid": qid_json(entry.qid),
                })
            })
            .collect::<Vec<_>>();
        Ok(call_tool_result(
            json!({"entries": entries, "path": path}),
            self.cache_ttl(path),
        ))
    }

    fn read(&self, arguments: &Map<String, Value>) -> Result<Value, (i64, String)> {
        require_fields(arguments, &["path"])?;
        let path = required_text_from_map(arguments, "path")?;
        let mut client = self.connect()?;
        let value = read_value(&mut client, path).map_err(internal_error)?;
        Ok(call_tool_result(
            json!({"path": path, "value": value}),
            self.cache_ttl(path),
        ))
    }

    fn stat(&self, arguments: &Map<String, Value>) -> Result<Value, (i64, String)> {
        require_fields(arguments, &["path"])?;
        let path = required_text_from_map(arguments, "path")?;
        let mut client = self.connect()?;
        let stat = client.stat(path).map_err(internal_error)?;
        Ok(call_tool_result(
            json!({
                "mode": stat.mode,
                "path": path,
                "qid": qid_json(stat.qid),
                "size": stat.size,
            }),
            0,
        ))
    }

    fn write_task(
        &self,
        params: &Value,
        arguments: &Map<String, Value>,
    ) -> Result<Value, (i64, String)> {
        require_fields(arguments, &["path", "body"])?;
        if !declares_tasks(params) {
            return Err(invalid_params(
                "write requires the io.modelcontextprotocol/tasks client capability",
            ));
        }
        let path = required_text_from_map(arguments, "path")?;
        let body = match (path, arguments.get("body")) {
            ("/goal/new", Some(Value::String(manifest))) => manifest.as_bytes().to_vec(),
            _ => serde_json::to_vec(&arguments["body"]).map_err(|error| {
                internal_error(NinePError::Protocol(format!(
                    "could not encode JSON body: {error}"
                )))
            })?,
        };
        let mut client = self.connect()?;
        client.write(path, &body).map_err(internal_error)?;
        let receipt = read_object(&mut client, "/sys/last-accepted").map_err(internal_error)?;
        let task_id = receipt_task_id(&receipt)?;
        self.create_task(task_id)
    }

    fn create_task(&self, task_id: TaskId) -> Result<Value, (i64, String)> {
        let created_at = task_id.created_at().map_err(|message| {
            (
                JSONRPC_INTERNAL_ERROR,
                format!("invalid accepted task identifier: {message}"),
            )
        })?;
        let mut task = self.task_base(&task_id, "working", &created_at, "task")?;
        task.insert(
            "statusMessage".to_owned(),
            Value::String("accepted; poll tasks/get for live status".to_owned()),
        );
        Ok(Value::Object(task))
    }

    fn get_task(&self, params: &Value) -> Result<Value, (i64, String)> {
        let task_id = parse_task_id(params)?;
        let mut client = self.connect()?;
        let status = read_object(&mut client, &task_id.status_path()).map_err(internal_error)?;
        let events = read_value(&mut client, &task_id.events_path()).map_err(internal_error)?;
        let created_at = task_id.created_at().map_err(|message| {
            (
                JSONRPC_INTERNAL_ERROR,
                format!("invalid task timestamp: {message}"),
            )
        })?;
        let updated_at = latest_event_timestamp(&events).unwrap_or_else(|| created_at.clone());
        let status_message =
            latest_event_action(&events).unwrap_or_else(|| "live Hub status".to_owned());
        let goal_id = match &task_id {
            TaskId::Goal(identifier) => Some(identifier.clone()),
            TaskId::Intent(_) => optional_text(&status, "goal_id")
                .filter(|identifier| !identifier.is_empty())
                .map(str::to_owned),
        };
        let approval_status = if let Some(identifier) = goal_id.as_deref() {
            let goal_status = if matches!(task_id, TaskId::Goal(_)) {
                status.clone()
            } else {
                read_object(&mut client, &format!("/goal/{identifier}/status"))
                    .map_err(internal_error)?
            };
            Some(goal_status)
        } else {
            None
        };
        let awaiting_approval = match approval_status.as_ref() {
            Some(goal_status) => approval_matches_task(goal_status, &task_id)?,
            None => false,
        };
        let state = required_text_from_map(&status, "state")?.to_owned();
        let lifecycle = match task_id {
            TaskId::Goal(_) => map_goal_lifecycle(&state, awaiting_approval),
            TaskId::Intent(_) => map_intent_lifecycle(&state, awaiting_approval),
        };
        let status_name = match lifecycle {
            Lifecycle::Working => "working",
            Lifecycle::InputRequired => "input_required",
            Lifecycle::Completed => "completed",
            Lifecycle::Failed => "failed",
        };
        let mut task = self.task_base(&task_id, status_name, &updated_at, "complete")?;
        task.insert("statusMessage".to_owned(), Value::String(status_message));
        match lifecycle {
            Lifecycle::Working => {}
            Lifecycle::InputRequired => {
                let identifier = goal_id.ok_or_else(|| {
                    (
                        JSONRPC_INTERNAL_ERROR,
                        "approval task has no Goal identifier".to_owned(),
                    )
                })?;
                let gate_status = approval_status.as_ref().ok_or_else(|| {
                    (
                        JSONRPC_INTERNAL_ERROR,
                        "approval task has no Goal status".to_owned(),
                    )
                })?;
                task.insert(
                    "inputRequests".to_owned(),
                    approval_input_requests(&identifier, gate_status),
                );
            }
            Lifecycle::Completed => {
                let result = self.completed_result(&task_id, &status, &mut client)?;
                task.insert("result".to_owned(), result);
            }
            Lifecycle::Failed => {
                let mut error = json!({
                    "code": JSONRPC_INTERNAL_ERROR,
                    "message": format!("Hub work ended in state {state}"),
                    "data": {"state": state},
                });
                if let Some(reason) = optional_text(&status, "reason") {
                    error["data"]["reason"] = Value::String(reason.to_owned());
                }
                task.insert("error".to_owned(), error);
            }
        }
        Ok(Value::Object(task))
    }

    fn completed_result(
        &self,
        task_id: &TaskId,
        status: &Map<String, Value>,
        client: &mut NinePClient,
    ) -> Result<Value, (i64, String)> {
        let value = if let Some(path) = task_id.result_path() {
            read_value(client, &path).map_err(internal_error)?
        } else {
            match status.get("result") {
                Some(Value::Object(encoded)) => {
                    let bytes = encoded_bytes(encoded)?;
                    decode_value(&bytes).map_err(internal_error)?
                }
                Some(Value::Null) | None => Value::Null,
                _ => {
                    return Err((
                        JSONRPC_INTERNAL_ERROR,
                        "completed Intent result is not a byte string".to_owned(),
                    ));
                }
            }
        };
        Ok(call_tool_result(json!({"value": value}), 0))
    }

    fn update_task(&self, params: &Value) -> Result<Value, (i64, String)> {
        let task_id = parse_task_id(params)?;
        let responses = params
            .get("inputResponses")
            .and_then(Value::as_object)
            .ok_or_else(|| invalid_params("inputResponses must be an object"))?;
        if responses.len() != 1 || !responses.contains_key(APPROVAL_REQUEST_KEY) {
            return Err(invalid_params(
                "inputResponses must contain only rollback-approval",
            ));
        }
        let action = responses[APPROVAL_REQUEST_KEY]
            .get("action")
            .and_then(Value::as_str)
            .ok_or_else(|| invalid_params("rollback-approval action must be text"))?;
        if action != "accept" {
            return Err(invalid_params(
                "only accept submits the existing rollback approval control",
            ));
        }
        let goal_id = match &task_id {
            TaskId::Goal(identifier) => identifier.clone(),
            TaskId::Intent(_) => {
                let mut client = self.connect()?;
                let status =
                    read_object(&mut client, &task_id.status_path()).map_err(internal_error)?;
                optional_text(&status, "goal_id")
                    .filter(|identifier| !identifier.is_empty())
                    .map(str::to_owned)
                    .ok_or_else(|| invalid_params("task has no approval Goal"))?
            }
        };
        let mut client = self.connect()?;
        let status =
            read_object(&mut client, &format!("/goal/{goal_id}/status")).map_err(internal_error)?;
        if !approval_matches_task(&status, &task_id)? {
            return Err(invalid_params(
                "task is not the Intent awaiting rollback approval",
            ));
        }
        let expected_original = expected_approval_intent(&status)?;
        let body = serde_json::to_vec(&json!({
            "expected_intent_id": {"$bytes": crate::task::hex(&expected_original)},
        }))
        .map_err(|error| internal_message(format!("could not encode approval: {error}")))?;
        client
            .write(&task_id.approval_path(&goal_id), &body)
            .map_err(internal_error)?;
        Ok(json!({"resultType": "complete"}))
    }

    fn cancel_task(&self, params: &Value) -> Result<Value, (i64, String)> {
        let _task_id = parse_task_id(params)?;
        // NOTE: cancellation is cooperative and intentionally not forwarded to Goal state. 取消是协作式的，有意不转发为 Goal 状态修改。
        Ok(json!({"resultType": "complete"}))
    }

    fn task_base(
        &self,
        task_id: &TaskId,
        status: &str,
        updated_at: &str,
        result_type: &str,
    ) -> Result<Map<String, Value>, (i64, String)> {
        let created_at = task_id.created_at().map_err(|message| {
            (
                JSONRPC_INTERNAL_ERROR,
                format!("invalid task timestamp: {message}"),
            )
        })?;
        let poll_interval =
            u64::try_from(self.config.task_poll_interval.as_millis()).map_err(|_| {
                (
                    JSONRPC_INTERNAL_ERROR,
                    "task polling interval exceeds u64".to_owned(),
                )
            })?;
        Ok(Map::from_iter([
            ("createdAt".to_owned(), Value::String(created_at)),
            (
                "lastUpdatedAt".to_owned(),
                Value::String(updated_at.to_owned()),
            ),
            (
                "pollIntervalMs".to_owned(),
                Value::Number(Number::from(poll_interval)),
            ),
            (
                "resultType".to_owned(),
                Value::String(result_type.to_owned()),
            ),
            ("status".to_owned(), Value::String(status.to_owned())),
            ("taskId".to_owned(), Value::String(task_id.to_string())),
            ("ttlMs".to_owned(), task_id.ttl_ms()),
        ]))
    }

    fn cache_ttl(&self, path: &str) -> u64 {
        if path.starts_with("/svc/") && path.ends_with("/ctl") {
            u64::try_from(self.config.verb_cache_ttl.as_millis()).unwrap_or(u64::MAX)
        } else {
            0
        }
    }

    fn connect(&self) -> Result<NinePClient, (i64, String)> {
        let server_name = bridge_hub_host(&self.config)
            .map_err(|error| internal_message(error.to_string()))?
            .to_owned();
        let config = ConnectConfig {
            address: self.config.hub_addr.clone(),
            server_name,
            tls_paths: ClientTlsPaths {
                ca_certificate: self.config.ca_certificate.clone(),
                certificate: self.config.certificate.clone(),
                private_key: self.config.private_key.clone(),
            },
            timeout: self.config.io_timeout,
        };
        NinePClient::connect(&config).map_err(internal_error)
    }
}

/// Summary: serves newline-delimited JSON-RPC over standard input and output.
/// 通过标准输入输出提供换行分隔的 JSON-RPC。
/// Errors: malformed requests receive JSON-RPC errors; transport failures stop the loop.
/// 畸形请求返回 JSON-RPC 错误；传输失败终止循环。
pub fn serve_stdio(config: BridgeConfig) -> Result<(), String> {
    let bridge = Bridge::new(config);
    let stdin = std::io::stdin();
    let stdout = std::io::stdout();
    let mut output = stdout.lock();
    for line in stdin.lock().lines() {
        let line = line.map_err(|error| error.to_string())?;
        if line.trim().is_empty() {
            continue;
        }
        let response = match parse_strict(&line) {
            Ok(request) => bridge.handle(request),
            Err(message) => rpc_error(Value::Null, -32_700, &message),
        };
        serde_json::to_writer(&mut output, &response).map_err(|error| error.to_string())?;
        output.write_all(b"\n").map_err(|error| error.to_string())?;
        output.flush().map_err(|error| error.to_string())?;
    }
    Ok(())
}

fn discover_result() -> Value {
    json!({
        "protocolVersion": PROTOCOL_VERSION,
        "capabilities": {
            "extensions": {TASKS_EXTENSION: {}},
            "tools": {},
        },
        "serverInfo": {
            "name": "fouettes-mcp-bridge",
            "version": env!("CARGO_PKG_VERSION"),
        },
    })
}

fn tools_list_result() -> Value {
    let path_schema = || {
        json!({
            "type": "object",
            "properties": {"path": {"type": "string"}},
            "required": ["path"],
            "additionalProperties": false,
        })
    };
    json!({
        "tools": [
            {
                "name": "walk",
                "description": "List one live 9P directory without caching status.",
                "inputSchema": path_schema(),
            },
            {
                "name": "read",
                "description": "Read one live 9P file and expose CBOR as JSON.",
                "inputSchema": path_schema(),
            },
            {
                "name": "write",
                "description": "Submit one JSON control write and return an accepted task handle.",
                "inputSchema": {
                    "type": "object",
                    "properties": {"path": {"type": "string"}, "body": {}},
                    "required": ["path", "body"],
                    "additionalProperties": false,
                },
            },
            {
                "name": "stat",
                "description": "Return live synthetic 9P attributes for one path.",
                "inputSchema": path_schema(),
            },
        ],
    })
}

fn declares_tasks(params: &Value) -> bool {
    params
        .get("_meta")
        .and_then(|meta| meta.get(CLIENT_CAPABILITIES))
        .and_then(|capabilities| capabilities.get("extensions"))
        .and_then(|extensions| extensions.get(TASKS_EXTENSION))
        .and_then(Value::as_object)
        .is_some()
}

fn receipt_task_id(receipt: &Map<String, Value>) -> Result<TaskId, (i64, String)> {
    if let Some(encoded) = receipt.get("intent_id").and_then(Value::as_object) {
        let bytes = encoded_bytes(encoded)?;
        let identifier: [u8; 16] = bytes.try_into().map_err(|_| {
            (
                JSONRPC_INTERNAL_ERROR,
                "accepted Intent identifier must contain 16 bytes".to_owned(),
            )
        })?;
        return Ok(TaskId::intent(identifier));
    }
    if let Some(identifier) = optional_text(receipt, "goal_id").filter(|value| !value.is_empty()) {
        return TaskId::parse(&format!("goal:{identifier}")).map_err(|message| {
            (
                JSONRPC_INTERNAL_ERROR,
                format!("invalid accepted Goal identifier: {message}"),
            )
        });
    }
    Err((
        JSONRPC_INTERNAL_ERROR,
        "accepted write receipt has no work identifier".to_owned(),
    ))
}

fn approval_matches_task(
    status: &Map<String, Value>,
    task_id: &TaskId,
) -> Result<bool, (i64, String)> {
    if status.get("awaiting_approval").and_then(Value::as_bool) != Some(true) {
        return Ok(false);
    }
    match task_id {
        TaskId::Goal(_) => Ok(true),
        TaskId::Intent(identifier) => {
            let original = expected_approval_intent(status)?;
            Ok(original.as_slice() == identifier)
        }
    }
}

fn expected_approval_intent(status: &Map<String, Value>) -> Result<Vec<u8>, (i64, String)> {
    let encoded = status
        .get("approval_intent_id")
        .and_then(Value::as_object)
        .ok_or_else(|| {
            (
                JSONRPC_INTERNAL_ERROR,
                "Goal approval status has no approval_intent_id".to_owned(),
            )
        })?;
    encoded_bytes(encoded)
}

fn approval_input_requests(goal_id: &str, status: &Map<String, Value>) -> Value {
    let deadline = status
        .get("approval_deadline")
        .cloned()
        .unwrap_or(Value::Null);
    json!({
        APPROVAL_REQUEST_KEY: {
            "method": "elicitation/create",
            "params": {
                "mode": "form",
                "message": format!("Goal {goal_id} requires rollback approval; deadline {deadline}."),
                "requestedSchema": {
                    "type": "object",
                    "properties": {},
                    "additionalProperties": false,
                },
            },
        },
    })
}

fn read_object(client: &mut NinePClient, path: &str) -> Result<Map<String, Value>, NinePError> {
    let value = read_value(client, path)?;
    value
        .as_object()
        .cloned()
        .ok_or_else(|| NinePError::Protocol(format!("{path} did not contain one CBOR map")))
}

fn read_value(client: &mut NinePClient, path: &str) -> Result<Value, NinePError> {
    let bytes = client.read(path)?;
    decode_value(&bytes)
}

fn decode_value(bytes: &[u8]) -> Result<Value, NinePError> {
    if bytes.is_empty() {
        return Ok(Value::Null);
    }
    match decode_stream(bytes) {
        Ok(mut values) if values.len() == 1 => Ok(values.remove(0)),
        Ok(values) => Ok(Value::Array(values)),
        Err(_) => match std::str::from_utf8(bytes) {
            Ok(text) => Ok(Value::String(text.to_owned())),
            Err(_) => Ok(json!({"$bytes": crate::task::hex(bytes)})),
        },
    }
}

fn encoded_bytes(encoded: &Map<String, Value>) -> Result<Vec<u8>, (i64, String)> {
    let text = encoded
        .get("$bytes")
        .and_then(Value::as_str)
        .filter(|_| encoded.len() == 1)
        .ok_or_else(|| {
            (
                JSONRPC_INTERNAL_ERROR,
                "expected a closed $bytes object".to_owned(),
            )
        })?;
    decode_hex(text).map_err(|message| (JSONRPC_INTERNAL_ERROR, message))
}

fn decode_hex(text: &str) -> Result<Vec<u8>, String> {
    if !text.len().is_multiple_of(2) || !text.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return Err("byte string must contain an even number of hex digits".to_owned());
    }
    (0..text.len())
        .step_by(2)
        .map(|offset| {
            u8::from_str_radix(&text[offset..offset + 2], 16)
                .map_err(|_| "invalid byte string".to_owned())
        })
        .collect()
}

fn latest_event_timestamp(events: &Value) -> Option<String> {
    latest_event(events)?
        .get("occurred_at")
        .and_then(Value::as_str)
        .map(str::to_owned)
}

fn latest_event_action(events: &Value) -> Option<String> {
    latest_event(events)?
        .get("action")
        .and_then(Value::as_str)
        .map(str::to_owned)
}

fn latest_event(events: &Value) -> Option<&Map<String, Value>> {
    match events {
        Value::Array(values) => values.last().and_then(Value::as_object),
        Value::Object(_) => events.as_object(),
        _ => None,
    }
}

fn qid_json(qid: fouettes_proto::Qid) -> Value {
    json!({
        "path": qid.path,
        "type": qid.qid_type as u8,
        "version": qid.version,
    })
}

fn call_tool_result(structured: Value, ttl_ms: u64) -> Value {
    let text = structured.to_string();
    json!({
        "content": [{"type": "text", "text": text}],
        "structuredContent": structured,
        "resultType": "complete",
        "_meta": {"ttlMs": ttl_ms},
    })
}

fn parse_task_id(params: &Value) -> Result<TaskId, (i64, String)> {
    let identifier = required_text(params, "taskId")?;
    TaskId::parse(identifier).map_err(invalid_params)
}

fn required_text<'a>(params: &'a Value, field: &str) -> Result<&'a str, (i64, String)> {
    params
        .get(field)
        .and_then(Value::as_str)
        .ok_or_else(|| invalid_params(format!("{field} must be text")))
}

fn required_text_from_map<'a>(
    params: &'a Map<String, Value>,
    field: &str,
) -> Result<&'a str, (i64, String)> {
    params
        .get(field)
        .and_then(Value::as_str)
        .ok_or_else(|| invalid_params(format!("{field} must be text")))
}

fn optional_text<'a>(params: &'a Map<String, Value>, field: &str) -> Option<&'a str> {
    params.get(field).and_then(Value::as_str)
}

fn require_fields(arguments: &Map<String, Value>, required: &[&str]) -> Result<(), (i64, String)> {
    if arguments.len() != required.len()
        || required.iter().any(|field| !arguments.contains_key(*field))
    {
        return Err(invalid_params("arguments do not match the tool schema"));
    }
    Ok(())
}

fn invalid_params(message: impl Into<String>) -> (i64, String) {
    (JSONRPC_INVALID_PARAMS, message.into())
}

fn internal_error(error: NinePError) -> (i64, String) {
    internal_message(error.to_string())
}

fn internal_message(message: String) -> (i64, String) {
    (JSONRPC_INTERNAL_ERROR, message)
}

fn rpc_error(id: Value, code: i64, message: &str) -> Value {
    json!({
        "jsonrpc": "2.0",
        "id": id,
        "error": {"code": code, "message": message},
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    fn bridge() -> Bridge {
        Bridge::new(BridgeConfig {
            hub_addr: "localhost:5640".to_owned(),
            ca_certificate: "/unused/ca.pem".into(),
            certificate: "/unused/client.pem".into(),
            private_key: "/unused/client-key.pem".into(),
            task_poll_interval: Duration::from_millis(250),
            verb_cache_ttl: Duration::from_millis(30_000),
            io_timeout: Duration::from_millis(10),
        })
    }

    #[test]
    fn tools_list_when_discovered_contains_exactly_four_tools() {
        let response = bridge().handle(json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/list",
            "params": {},
        }));
        let tools = response["result"]["tools"].as_array().expect("tool array");
        let names = tools
            .iter()
            .map(|tool| tool["name"].as_str().expect("tool name"))
            .collect::<Vec<_>>();
        assert_eq!(names, ["walk", "read", "write", "stat"]);
        for tool in tools {
            assert_eq!(
                tool["inputSchema"]["additionalProperties"],
                Value::Bool(false)
            );
        }
    }

    #[test]
    fn discover_when_tasks_are_supported_advertises_stateless_extension() {
        let response = bridge().handle(json!({
            "jsonrpc": "2.0",
            "id": "discover",
            "method": "server/discover",
            "params": {},
        }));
        assert_eq!(response["result"]["protocolVersion"], PROTOCOL_VERSION);
        assert_eq!(
            response["result"]["capabilities"]["extensions"][TASKS_EXTENSION],
            json!({})
        );
    }

    #[test]
    fn write_when_tasks_capability_is_missing_rejects_before_connecting() {
        let response = bridge().handle(json!({
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": {
                "name": "write",
                "arguments": {"path": "/goal/new", "body": {}},
            },
        }));
        assert_eq!(response["error"]["code"], JSONRPC_INVALID_PARAMS);
        assert!(response["error"]["message"]
            .as_str()
            .expect("error message")
            .contains("tasks client capability"));
    }

    #[test]
    fn approval_input_when_gate_is_waiting_uses_form_elicitation() {
        let input = approval_input_requests("01ARZ3NDEKTSV4RRFFQ69G5FAV", &Map::new());
        assert_eq!(input[APPROVAL_REQUEST_KEY]["method"], "elicitation/create");
        assert_eq!(
            input[APPROVAL_REQUEST_KEY]["params"]["requestedSchema"]["additionalProperties"],
            false
        );
    }

    #[test]
    fn approval_match_when_intent_is_a_sibling_rejects_task() {
        let status = json!({
            "awaiting_approval": true,
            "approval_intent_id": {"$bytes": "000102030405060708090a0b0c0d0e0f"},
        });
        let status = status.as_object().expect("status object");
        let original =
            TaskId::parse("intent:000102030405060708090a0b0c0d0e0f").expect("original task");
        let sibling =
            TaskId::parse("intent:100102030405060708090a0b0c0d0e0f").expect("sibling task");
        assert_eq!(approval_matches_task(status, &original), Ok(true));
        assert_eq!(approval_matches_task(status, &sibling), Ok(false));
    }

    #[test]
    fn tool_arguments_when_an_unknown_field_is_present_rejects() {
        let response = bridge().handle(json!({
            "jsonrpc": "2.0",
            "id": 3,
            "method": "tools/call",
            "params": {
                "name": "read",
                "arguments": {"path": "/sys/status", "unexpected": true},
            },
        }));
        assert_eq!(response["error"]["code"], JSONRPC_INVALID_PARAMS);
    }
}
