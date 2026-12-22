//! Thin human-facing operations over the live Hub namespace.
//! 基于实时 Hub 命名空间的轻量人员操作。

use std::collections::BTreeMap;
use std::fs::File;
use std::io::Read;
use std::path::Path;

use fouettes_config::{cli_hub_host, CliConfig};
use fouettes_pki::{require_key_class, ClientTlsPaths, KeyClass};
use fouettes_proto::{Qid, Ulid, Value as CborValue};
use serde_json::{json, Value as JsonValue};

use crate::cbor_json;
use crate::ninep::{ConnectConfig, NinePClient, NinePError};

const MAX_MANIFEST_BYTES: usize = 65_536;
const MAX_VERB_LIST_ENTRIES: usize = 4_096;
const SUBMISSION_PATH: &str = "/goal/new";
const REJECTION_PATH: &str = "/sys/last-rejection";

/// Summary: one successful command in both human and machine-readable forms.
/// 同时具有人类与机读表示的一次成功命令。
#[derive(Debug)]
pub struct RemoteOutput {
    /// Stable human-readable output with its trailing newline. 稳定的人类可读输出，含末尾换行。
    pub human: String,
    /// Structured value serialized by the top-level JSON renderer. 由顶层 JSON 渲染器序列化的结构化值。
    pub json: JsonValue,
}

/// Summary: stable remote-command failure without protocol or key-material contents.
/// 不含协议载荷或密钥材料内容的稳定远程命令失败。
#[derive(Debug)]
pub struct RemoteError {
    code: &'static str,
    message: String,
    exit_code: i32,
}

impl RemoteError {
    fn failure(code: &'static str, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
            exit_code: 1,
        }
    }

    fn input(code: &'static str, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
            exit_code: 2,
        }
    }

    /// Summary: returns the stable machine-readable failure code.
    /// 返回稳定的机读错误码。
    pub fn code(&self) -> &'static str {
        self.code
    }

    /// Summary: returns the safe diagnostic message.
    /// 返回安全诊断消息。
    pub fn message(&self) -> &str {
        &self.message
    }

    /// Summary: returns the command process exit status.
    /// 返回命令进程退出状态。
    pub fn exit_code(&self) -> i32 {
        self.exit_code
    }
}

impl From<NinePError> for RemoteError {
    fn from(error: NinePError) -> Self {
        let code = match &error {
            NinePError::Configuration(_) => "configuration_error",
            NinePError::Transport(_) => "transport_error",
            NinePError::Server(_) => "hub_rejected",
            NinePError::PathNotFound => "path_not_found",
            NinePError::Protocol(_)
            | NinePError::ReadLimit { .. }
            | NinePError::DirectoryLimit { .. } => "invalid_hub_response",
        };
        Self::failure(code, error.to_string())
    }
}

/// Summary: lists every control currently visible through the client's authenticated service view.
/// 列出当前客户端鉴权服务视图中可见的全部控制项。
/// Side effects: opens one mTLS connection and performs fresh walk/read operations without caching.
/// 副作用：建立一个 mTLS 连接并执行全新 walk/read 操作，不缓存结果。
pub fn list_verbs(config: &CliConfig) -> Result<RemoteOutput, RemoteError> {
    let mut client = connect(config)?;
    let services = client.list("/svc")?;
    let mut rows = Vec::new();
    for service in services {
        let directory = format!("/svc/{}/ctl", service.name);
        for entry in client.list(&directory)? {
            if rows.len() == MAX_VERB_LIST_ENTRIES {
                return Err(RemoteError::failure(
                    "verb_list_too_large",
                    "visible verb list exceeds the 4096-entry limit",
                ));
            }
            let path = format!("{directory}/{}", entry.name);
            rows.push(VerbRow {
                service: service.name.clone(),
                name: entry.name,
                path,
                qid: entry.qid,
            });
        }
    }
    rows.sort_by(|left, right| (&left.service, &left.name).cmp(&(&right.service, &right.name)));
    let human = if rows.is_empty() {
        "No visible verbs.\n".to_owned()
    } else {
        rows.iter()
            .map(|row| format!("{}\t{}\t{}\n", row.service, row.name, row.path))
            .collect()
    };
    let verbs = rows.iter().map(verb_row_json).collect::<Vec<_>>();
    Ok(RemoteOutput {
        human,
        json: json!({ "verbs": verbs }),
    })
}

/// Summary: reads one public control definition and its live synthetic attributes.
/// 读取一个公开控制定义及其实时合成属性。
/// Errors: unknown paths, unauthorized views and malformed or unknown response fields are rejected.
/// 未知路径、未授权视图以及畸形或未知响应字段均被拒绝。
pub fn show_verb(
    config: &CliConfig,
    service: &str,
    verb: &str,
) -> Result<RemoteOutput, RemoteError> {
    let path = format!("/svc/{service}/ctl/{verb}");
    fouettes_proto::validate_canonical_path(&path)
        .map_err(|error| RemoteError::input("invalid_path", error.to_string()))?;
    let mut client = connect(config)?;
    let stat = client.stat(&path)?;
    let definition = decode_control_definition(&client.read(&path)?)?;
    let schema = serde_json::to_string(&definition.request_schema).map_err(|error| {
        RemoteError::failure(
            "output_serialization_failed",
            format!("could not render request schema: {error}"),
        )
    })?;
    let human = format!(
        "{service}\t{verb}\npath={path}\nqid.path=0x{:016x} type={} version={}\nmode=0o{:o} size={}\ninverse={}\npreconditions={}\nrequest_schema={schema}\n",
        stat.qid.path,
        stat.qid.qid_type as u8,
        stat.qid.version,
        stat.mode,
        stat.size,
        definition.inverse,
        definition.preconditions,
    );
    Ok(RemoteOutput {
        human,
        json: json!({
            "service": service,
            "name": verb,
            "path": path,
            "qid": qid_json(stat.qid),
            "mode": stat.mode,
            "size": stat.size,
            "definition": {
                "inverse": definition.inverse,
                "preconditions": definition.preconditions,
                "request_schema": definition.request_schema,
            },
        }),
    })
}

/// Summary: submits one complete UTF-8 YAML manifest and returns its connection-local acceptance receipt.
/// 提交一份完整 UTF-8 YAML manifest，并返回连接本地受理回执。
/// Invariants: the CLI performs no Hub-side manifest validation and never waits for execution.
/// 不变量：CLI 不执行 Hub 侧 manifest 校验，且绝不等待执行完成。
/// Side effects: reads the manifest and writes `/goal/new` once over mTLS.
/// 副作用：读取 manifest，并通过 mTLS 向 `/goal/new` 写入一次。
pub fn submit_goal(config: &CliConfig, manifest: &Path) -> Result<RemoteOutput, RemoteError> {
    let body = read_manifest(manifest)?;
    let mut client = connect(config)?;
    let accepted = match client.write(SUBMISSION_PATH, &body) {
        Ok(accepted) => accepted,
        Err(NinePError::Server(errno)) => {
            return Err(read_submission_rejection(&mut client, errno));
        }
        Err(error) => return Err(error.into()),
    };
    let receipt = read_receipt(&mut client).map_err(|error| {
        RemoteError::failure(
            "acceptance_receipt_unavailable",
            format!(
                "Hub accepted the manifest but its receipt could not be read; inspect Goal state before retrying: {}",
                error.message
            ),
        )
    })?;
    let goal_id = receipt.goal_id.as_deref().ok_or_else(|| {
        RemoteError::failure(
            "invalid_hub_response",
            "submission receipt has no Goal identifier",
        )
    })?;
    Ulid::parse(goal_id).map_err(|_| {
        RemoteError::failure(
            "invalid_hub_response",
            "submission receipt contains an invalid Goal identifier",
        )
    })?;
    if receipt.intent_id.is_some() || receipt.path.as_deref() != Some(SUBMISSION_PATH) {
        return Err(RemoteError::failure(
            "invalid_hub_response",
            "submission receipt does not match the submitted control path",
        ));
    }
    Ok(RemoteOutput {
        human: format!("accepted goal={goal_id} path={SUBMISSION_PATH} bytes={accepted}\n"),
        json: receipt_json(&receipt, accepted),
    })
}

/// Summary: approves the currently pending rollback using an operations certificate and stale-guard identifier.
/// 使用运维证书与防过期标识批准当前待审批回滚。
/// Invariants: certificate class is checked before connecting; Hub authorization remains mandatory.
/// The external request is closed JSON that Hub types into deterministic CBOR.
/// 不变量：连接前校验证书类别；Hub 鉴权仍为强制边界。
/// 外部请求为封闭 JSON，由 Hub 定型为确定性 CBOR。
/// Side effects: reads live Goal status, then writes the guarded approval control once.
/// 副作用：读取实时 Goal 状态，随后向带保护的审批控制项写入一次。
pub fn approve_rollback(config: &CliConfig, goal_id: &str) -> Result<RemoteOutput, RemoteError> {
    require_key_class(&config.certificate, KeyClass::Operations).map_err(|error| {
        RemoteError::failure("operations_certificate_required", error.to_string())
    })?;
    let mut client = connect(config)?;
    let status_path = format!("/goal/{goal_id}/status");
    let expected = decode_approval_intent(&client.read(&status_path)?)?;
    let body = serde_json::to_vec(&json!({
        "expected_intent_id": { "$bytes": cbor_json::hex_bytes(&expected) }
    }))
    .map_err(|error| {
        RemoteError::failure(
            "output_serialization_failed",
            format!("could not encode approval request: {error}"),
        )
    })?;
    let path = format!("/goal/{goal_id}/ctl/approve-rollback");
    let accepted = client.write(&path, &body)?;
    let receipt = read_receipt(&mut client).map_err(|error| {
        RemoteError::failure(
            "acceptance_receipt_unavailable",
            format!(
                "Hub accepted the approval but its receipt could not be read; inspect Goal state before retrying: {}",
                error.message
            ),
        )
    })?;
    if receipt.goal_id.as_deref() != Some(goal_id)
        || receipt.intent_id.is_none()
        || receipt.path.as_deref() != Some(path.as_str())
    {
        return Err(RemoteError::failure(
            "invalid_hub_response",
            "approval receipt does not match the approved Goal and control path",
        ));
    }
    Ok(RemoteOutput {
        human: format!(
            "accepted approval goal={goal_id} continuation={} bytes={accepted}\n",
            cbor_json::hex_bytes(receipt.intent_id.as_deref().ok_or_else(|| {
                RemoteError::failure(
                    "invalid_hub_response",
                    "approval receipt has no continuation identifier",
                )
            })?)
        ),
        json: receipt_json(&receipt, accepted),
    })
}

#[derive(Debug)]
struct VerbRow {
    service: String,
    name: String,
    path: String,
    qid: Qid,
}

fn verb_row_json(row: &VerbRow) -> JsonValue {
    json!({
        "service": row.service,
        "name": row.name,
        "path": row.path,
        "qid": qid_json(row.qid),
    })
}

fn qid_json(qid: Qid) -> JsonValue {
    json!({
        "path": qid.path,
        "type": qid.qid_type as u8,
        "version": qid.version,
    })
}

fn connect(config: &CliConfig) -> Result<NinePClient, RemoteError> {
    let server_name = cli_hub_host(config)
        .map_err(|error| RemoteError::failure("configuration_error", error.to_string()))?
        .to_owned();
    NinePClient::connect(&ConnectConfig {
        address: config.hub_addr.clone(),
        server_name,
        tls_paths: ClientTlsPaths {
            ca_certificate: config.ca_certificate.clone(),
            certificate: config.certificate.clone(),
            private_key: config.private_key.clone(),
        },
        timeout: config.io_timeout,
    })
    .map_err(RemoteError::from)
}

fn read_manifest(path: &Path) -> Result<Vec<u8>, RemoteError> {
    let file = File::open(path).map_err(|error| {
        RemoteError::failure(
            "manifest_read_failed",
            format!("could not open manifest file: {error}"),
        )
    })?;
    let mut body = Vec::new();
    file.take((MAX_MANIFEST_BYTES + 1) as u64)
        .read_to_end(&mut body)
        .map_err(|error| {
            RemoteError::failure(
                "manifest_read_failed",
                format!("could not read manifest file: {error}"),
            )
        })?;
    if body.len() > MAX_MANIFEST_BYTES {
        return Err(RemoteError::input(
            "manifest_too_large",
            "manifest body exceeds the 64 KiB limit",
        ));
    }
    std::str::from_utf8(&body)
        .map_err(|_| RemoteError::input("manifest_not_utf8", "manifest body must be UTF-8 YAML"))?;
    Ok(body)
}

#[derive(Debug)]
struct Receipt {
    goal_id: Option<String>,
    intent_id: Option<Vec<u8>>,
    path: Option<String>,
}

fn read_receipt(client: &mut NinePClient) -> Result<Receipt, RemoteError> {
    let mut fields = decode_named_map(&client.read("/sys/last-accepted")?, "write receipt")?;
    require_exact_fields(&fields, &["goal_id", "intent_id", "path"], "write receipt")?;
    let goal_id = match fields.remove("goal_id") {
        Some(CborValue::Text(value)) => Some(value),
        Some(CborValue::Null) => None,
        _ => return Err(invalid_field("write receipt.goal_id")),
    };
    let intent_id = match fields.remove("intent_id") {
        Some(CborValue::Bytes(value)) if value.len() == 16 => Some(value),
        Some(CborValue::Null) => None,
        _ => return Err(invalid_field("write receipt.intent_id")),
    };
    let path = match fields.remove("path") {
        Some(CborValue::Text(value)) => Some(value),
        Some(CborValue::Null) => None,
        _ => return Err(invalid_field("write receipt.path")),
    };
    Ok(Receipt {
        goal_id,
        intent_id,
        path,
    })
}

#[derive(Debug)]
struct RejectionReceipt {
    code: String,
    reason: String,
}

fn read_submission_rejection(client: &mut NinePClient, errno: u32) -> RemoteError {
    // NOTE: rejection details are connection-local; any receipt failure preserves
    // the original Rlerror rather than borrowing another request's diagnostics.
    // 拒绝详情限定在当前连接；回执读取失败保留原 Rlerror，不借用其他请求的诊断。
    match client.read(REJECTION_PATH) {
        Ok(bytes) => match decode_rejection_receipt(&bytes) {
            Ok(Some(rejection)) => {
                RemoteError::failure(rejection_error_code(&rejection.code), rejection.reason)
            }
            Ok(None) | Err(_) => NinePError::Server(errno).into(),
        },
        Err(_) => NinePError::Server(errno).into(),
    }
}

fn decode_rejection_receipt(bytes: &[u8]) -> Result<Option<RejectionReceipt>, RemoteError> {
    if bytes == [0xf6] {
        return Ok(None);
    }
    let mut fields = decode_named_map(bytes, "submission rejection")?;
    require_exact_fields(
        &fields,
        &["code", "field", "reason", "reserved_until"],
        "submission rejection",
    )?;
    let code = match fields.remove("code") {
        Some(CborValue::Text(value)) => value,
        _ => return Err(invalid_field("submission rejection.code")),
    };
    match fields.remove("field") {
        Some(CborValue::Text(_)) => {}
        _ => return Err(invalid_field("submission rejection.field")),
    }
    let reason = match fields.remove("reason") {
        Some(CborValue::Text(value)) => value,
        _ => return Err(invalid_field("submission rejection.reason")),
    };
    match fields.remove("reserved_until") {
        Some(CborValue::Text(_) | CborValue::Null) => {}
        _ => return Err(invalid_field("submission rejection.reserved_until")),
    }
    Ok(Some(RejectionReceipt { code, reason }))
}

fn rejection_error_code(code: &str) -> &'static str {
    match code {
        "reserved_strategy_canary" => "reserved_strategy_canary",
        "reserved_delivery_queue" => "reserved_delivery_queue",
        "reserved_abort_probe_fail_rate" => "reserved_abort_probe_fail_rate",
        _ => "hub_rejected",
    }
}

fn receipt_json(receipt: &Receipt, accepted_bytes: usize) -> JsonValue {
    json!({
        "goal_id": receipt.goal_id,
        "intent_id": receipt.intent_id.as_deref().map(cbor_json::hex_bytes),
        "path": receipt.path,
        "accepted_bytes": accepted_bytes,
    })
}

#[derive(Debug)]
struct ControlDefinition {
    inverse: String,
    preconditions: String,
    request_schema: JsonValue,
}

fn decode_control_definition(bytes: &[u8]) -> Result<ControlDefinition, RemoteError> {
    let mut fields = decode_named_map(bytes, "control definition")?;
    require_exact_fields(
        &fields,
        &["inverse", "preconditions", "request_schema"],
        "control definition",
    )?;
    let inverse = match fields.remove("inverse") {
        Some(CborValue::Text(value)) => value,
        _ => return Err(invalid_field("control definition.inverse")),
    };
    let preconditions = match fields.remove("preconditions") {
        Some(CborValue::Text(value)) => value,
        _ => return Err(invalid_field("control definition.preconditions")),
    };
    let schema = match fields.remove("request_schema") {
        Some(CborValue::Bytes(value)) => value,
        _ => return Err(invalid_field("control definition.request_schema")),
    };
    let schema = fouettes_proto::decode(&schema).map_err(|error| {
        RemoteError::failure(
            "invalid_hub_response",
            format!("control definition request schema is invalid: {error}"),
        )
    })?;
    let request_schema = cbor_json::to_json(schema, "control definition.request_schema")
        .map_err(|message| RemoteError::failure("invalid_hub_response", message))?;
    Ok(ControlDefinition {
        inverse,
        preconditions,
        request_schema,
    })
}

fn decode_approval_intent(bytes: &[u8]) -> Result<Vec<u8>, RemoteError> {
    let mut fields = decode_named_map(bytes, "Goal status")?;
    require_exact_fields(
        &fields,
        &[
            "approval_deadline",
            "approval_intent_id",
            "awaiting_approval",
            "details",
            "failed_unresolved",
            "state",
            "uncertain",
        ],
        "Goal status",
    )?;
    match fields.remove("approval_deadline") {
        Some(CborValue::Uint(_) | CborValue::Null) => {}
        _ => return Err(invalid_field("Goal status.approval_deadline")),
    }
    let expected = match fields.remove("approval_intent_id") {
        Some(CborValue::Bytes(value)) if value.len() == 16 => Some(value),
        Some(CborValue::Null) => None,
        _ => return Err(invalid_field("Goal status.approval_intent_id")),
    };
    let awaiting = take_bool(&mut fields, "awaiting_approval", "Goal status")?;
    let failed = take_bool(&mut fields, "failed_unresolved", "Goal status")?;
    let uncertain = take_bool(&mut fields, "uncertain", "Goal status")?;
    let state = match fields.remove("state") {
        Some(CborValue::Text(value)) => value,
        _ => return Err(invalid_field("Goal status.state")),
    };
    let details = match fields.remove("details") {
        Some(CborValue::Array(values)) => values,
        _ => return Err(invalid_field("Goal status.details")),
    };
    for detail in &details {
        validate_uncertain_detail(detail)?;
    }
    if uncertain != !details.is_empty() {
        return Err(RemoteError::failure(
            "invalid_hub_response",
            "Goal status uncertainty flag does not match its details",
        ));
    }
    if !awaiting || failed || state != "awaiting-approval" {
        return Err(RemoteError::failure(
            "approval_not_pending",
            "Goal is not awaiting rollback approval",
        ));
    }
    expected.ok_or_else(|| {
        RemoteError::failure(
            "invalid_hub_response",
            "pending Goal status has no approval Intent identifier",
        )
    })
}

fn validate_uncertain_detail(value: &CborValue) -> Result<(), RemoteError> {
    let CborValue::Map(entries) = value else {
        return Err(invalid_field("Goal status.details"));
    };
    let mut fields = BTreeMap::new();
    for (key, value) in entries {
        let CborValue::Text(key) = key else {
            return Err(invalid_field("Goal status.details"));
        };
        fields.insert(key.clone(), value);
    }
    if fields.len() != 2 || !fields.contains_key("intent_id") || !fields.contains_key("reason") {
        return Err(invalid_field("Goal status.details"));
    }
    if !matches!(fields.get("intent_id"), Some(CborValue::Bytes(bytes)) if bytes.len() == 16)
        || !matches!(fields.get("reason"), Some(CborValue::Text(_)))
    {
        return Err(invalid_field("Goal status.details"));
    }
    Ok(())
}

fn take_bool(
    fields: &mut BTreeMap<String, CborValue>,
    name: &str,
    object: &str,
) -> Result<bool, RemoteError> {
    match fields.remove(name) {
        Some(CborValue::Bool(value)) => Ok(value),
        _ => Err(invalid_field(&format!("{object}.{name}"))),
    }
}

fn decode_named_map(
    bytes: &[u8],
    object: &str,
) -> Result<BTreeMap<String, CborValue>, RemoteError> {
    let value = fouettes_proto::decode(bytes).map_err(|error| {
        RemoteError::failure(
            "invalid_hub_response",
            format!("{object} is not valid deterministic CBOR: {error}"),
        )
    })?;
    let CborValue::Map(entries) = value else {
        return Err(RemoteError::failure(
            "invalid_hub_response",
            format!("{object} must be a CBOR map"),
        ));
    };
    let mut fields = BTreeMap::new();
    for (key, value) in entries {
        let CborValue::Text(key) = key else {
            return Err(RemoteError::failure(
                "invalid_hub_response",
                format!("{object} contains a non-text field name"),
            ));
        };
        if fields.insert(key, value).is_some() {
            return Err(RemoteError::failure(
                "invalid_hub_response",
                format!("{object} contains a duplicate field"),
            ));
        }
    }
    Ok(fields)
}

fn require_exact_fields(
    fields: &BTreeMap<String, CborValue>,
    expected: &[&str],
    object: &str,
) -> Result<(), RemoteError> {
    if fields.len() == expected.len() && expected.iter().all(|name| fields.contains_key(*name)) {
        Ok(())
    } else {
        Err(RemoteError::failure(
            "invalid_hub_response",
            format!("{object} fields do not match the public protocol schema"),
        ))
    }
}

fn invalid_field(field: &str) -> RemoteError {
    RemoteError::failure(
        "invalid_hub_response",
        format!("{field} has an invalid value"),
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    fn text_entry(name: &str, value: CborValue) -> (CborValue, CborValue) {
        (CborValue::Text(name.to_owned()), value)
    }

    #[test]
    fn rejection_receipt_when_reserved_field_is_present_returns_safe_reason() {
        let encoded = fouettes_proto::encode(&CborValue::Map(vec![
            text_entry(
                "code",
                CborValue::Text("reserved_strategy_canary".to_owned()),
            ),
            text_entry("field", CborValue::Text("strategy.canary".to_owned())),
            text_entry(
                "reason",
                CborValue::Text("strategy.canary is reserved until M1".to_owned()),
            ),
            text_entry("reserved_until", CborValue::Text("M1".to_owned())),
        ]));
        let receipt = decode_rejection_receipt(&encoded)
            .expect("valid rejection")
            .expect("present rejection");
        assert_eq!(receipt.code, "reserved_strategy_canary");
        assert_eq!(receipt.reason, "strategy.canary is reserved until M1");
        assert_eq!(
            rejection_error_code(&receipt.code),
            "reserved_strategy_canary"
        );
    }

    #[test]
    fn rejection_receipt_when_empty_or_unknown_field_is_present_rejects_safely() {
        assert!(matches!(decode_rejection_receipt(&[0xf6]), Ok(None)));
        let encoded = fouettes_proto::encode(&CborValue::Map(vec![
            text_entry("code", CborValue::Text("reserved".to_owned())),
            text_entry("field", CborValue::Text("strategy.canary".to_owned())),
            text_entry("reason", CborValue::Text("reserved until M1".to_owned())),
            text_entry("reserved_until", CborValue::Text("M1".to_owned())),
            text_entry("internal", CborValue::Text("hidden".to_owned())),
        ]));
        assert!(decode_rejection_receipt(&encoded).is_err());
    }

    #[test]
    fn control_definition_when_field_is_unknown_rejects_response() {
        let encoded = fouettes_proto::encode(&CborValue::Map(vec![
            text_entry("inverse", CborValue::Text("svc.stop".to_owned())),
            text_entry("preconditions", CborValue::Text("true".to_owned())),
            text_entry("request_schema", CborValue::Bytes(vec![0xa0])),
            text_entry("reviewers", CborValue::Text("hidden".to_owned())),
        ]));
        assert!(decode_control_definition(&encoded).is_err());
    }

    #[test]
    fn approval_status_when_pending_returns_expected_original() {
        let encoded = fouettes_proto::encode(&CborValue::Map(vec![
            text_entry("approval_deadline", CborValue::Uint(60_000)),
            text_entry("approval_intent_id", CborValue::Bytes(vec![7; 16])),
            text_entry("awaiting_approval", CborValue::Bool(true)),
            text_entry("details", CborValue::Array(Vec::new())),
            text_entry("failed_unresolved", CborValue::Bool(false)),
            text_entry("state", CborValue::Text("awaiting-approval".to_owned())),
            text_entry("uncertain", CborValue::Bool(false)),
        ]));
        assert_eq!(
            decode_approval_intent(&encoded).expect("pending gate"),
            vec![7; 16]
        );
    }

    #[test]
    fn approval_status_when_not_pending_rejects_before_write() {
        let encoded = fouettes_proto::encode(&CborValue::Map(vec![
            text_entry("approval_deadline", CborValue::Null),
            text_entry("approval_intent_id", CborValue::Null),
            text_entry("awaiting_approval", CborValue::Bool(false)),
            text_entry("details", CborValue::Array(Vec::new())),
            text_entry("failed_unresolved", CborValue::Bool(false)),
            text_entry("state", CborValue::Text("accepted".to_owned())),
            text_entry("uncertain", CborValue::Bool(false)),
        ]));
        let error = decode_approval_intent(&encoded).expect_err("no pending gate");
        assert_eq!(error.code(), "approval_not_pending");
    }
}
