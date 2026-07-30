//! Strict deterministic-CBOR codecs for the five executor message types.
//! 五种 executor 消息的严格确定性 CBOR 编解码。

use std::collections::HashSet;
use std::fmt;

use crate::{decode, encode, CborError, Ulid, Value};

/// Summary: the only executor protocol version accepted by this implementation.
/// 本实现唯一接受的 executor 协议版本。
pub const PROTOCOL_VERSION: u64 = 1;
const INTENT_ID_LEN: usize = 16;

/// Summary: executor registration metadata sent as the first child-to-agent message.
/// executor 作为首条子进程到 agent 消息发送的注册元数据。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RegisterMessage {
    /// Wire protocol version, currently exactly one. 线上协议版本，当前必须为一。
    pub protocol_version: u64,
    /// Non-empty stable executor kind name. 非空稳定 executor 种类名称。
    pub executor: String,
    /// Non-empty implementation version. 非空实现版本。
    pub executor_version: String,
    /// Non-empty ordered list of unique, non-empty verb names. 非空有序且逐项唯一、非空的动词名列表。
    pub verbs: Vec<String>,
}

impl RegisterMessage {
    /// Summary: validates whether an agent can accept this registration.
    /// 校验 agent 是否可接受该注册。
    ///
    /// Errors: rejects version mismatch, empty metadata, empty verb lists, empty verbs, and duplicates.
    /// 拒绝版本不符、空元数据、空动词列表、空动词名及重复动词。
    /// Side effects: none; acceptance performs no process or transport operation.
    /// 无副作用；接受校验不执行任何进程或传输操作。
    pub fn validate(&self) -> Result<(), ExecutorError> {
        validate_protocol_version(self.protocol_version)?;
        validate_non_empty(&self.executor, "executor")?;
        validate_non_empty(&self.executor_version, "executor_version")?;
        if self.verbs.is_empty() {
            return Err(ExecutorError::InvalidField("verbs"));
        }
        let mut unique = HashSet::with_capacity(self.verbs.len());
        for verb in &self.verbs {
            validate_non_empty(verb, "verbs")?;
            if !unique.insert(verb.as_str()) {
                return Err(ExecutorError::InvalidField("verbs"));
            }
        }
        Ok(())
    }

    fn decode_entries(
        entries: &[(Value, Value)],
        protocol_version: u64,
    ) -> Result<Self, ExecutorError> {
        let mut executor = None;
        let mut executor_version = None;
        let mut verbs = None;
        for (key, value) in entries {
            match field_name(key)? {
                "protocol_version" | "type" => {}
                "executor" => executor = Some(parse_text(value, "executor")?),
                "executor_version" => {
                    executor_version = Some(parse_text(value, "executor_version")?)
                }
                "verbs" => verbs = Some(parse_verbs(value)?),
                _ => return Err(ExecutorError::InvalidField("unknown field")),
            }
        }
        Ok(Self {
            protocol_version,
            executor: required(executor, "executor")?,
            executor_version: required(executor_version, "executor_version")?,
            verbs: required(verbs, "verbs")?,
        })
    }
}

/// Summary: one agent-to-executor invocation correlated by the hub intent identifier.
/// 一次由 hub intent 标识关联的 agent 到 executor 调用。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct InvokeMessage {
    /// Wire protocol version, currently exactly one. 线上协议版本，当前必须为一。
    pub protocol_version: u64,
    /// Binary ULID shared with the originating intent. 与源 intent 共用的二进制 ULID。
    pub intent_id: Ulid,
    /// Non-empty registered verb name. 非空注册动词名。
    pub verb: String,
    /// Non-empty canonical target text. 非空规范目标文本。
    pub target: String,
    /// Opaque argument CBOR bytes, copied without re-encoding. 不透明参数 CBOR 字节，复制时不重新编码。
    pub args: Vec<u8>,
    /// Absolute Unix-epoch-millisecond deadline supplied by the caller. 调用方提供的 Unix epoch 毫秒绝对截止时间。
    pub deadline: u64,
}

/// Summary: non-terminal execution progress correlated to an invocation.
/// 与一次调用关联的非终态执行进度。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ProgressMessage {
    /// Wire protocol version, currently exactly one. 线上协议版本，当前必须为一。
    pub protocol_version: u64,
    /// Invocation being reported. 被报告的调用。
    pub intent_id: Ulid,
    /// Integer percentage from zero through one hundred. 零到一百的整数百分比。
    pub percent: u8,
    /// Non-secret progress detail; empty text is allowed. 非机密进度说明；允许空文本。
    pub message: String,
}

/// Summary: structured non-secret execution failure details.
/// 结构化非机密执行失败详情。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ExecutionError {
    /// Non-empty stable failure code. 非空稳定失败代码。
    pub code: String,
    /// Non-secret diagnostic message; empty text is allowed. 非机密诊断消息；允许空文本。
    pub message: String,
}

/// Summary: transaction-level evidence for one successful SQLite data invocation.
/// 一次成功 SQLite 数据调用的事务级证据。
/// Invariants: both states are measured after complete TRUNCATE checkpoints on the adapter connection;
/// equal data versions prove that no other connection committed between those measurements.
/// 两个状态均在 adapter 连接完整 TRUNCATE checkpoint 后测量；
/// data version 相等证明两次测量之间没有其他连接提交。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct DataWriteProof {
    /// Source main-file size before the adapter transaction. adapter 事务前的源主库大小。
    pub before_size: u64,
    /// Remaining WAL frames before the transaction, always zero. 事务前剩余 WAL 帧数，必须为零。
    pub before_wal_frames: u64,
    /// Adapter connection data version before its transaction. adapter 事务前的连接 data version。
    pub before_data_version: u64,
    /// Source main-file size after the adapter transaction. adapter 事务后的源主库大小。
    pub after_size: u64,
    /// Remaining WAL frames after the transaction, always zero. 事务后剩余 WAL 帧数，必须为零。
    pub after_wal_frames: u64,
    /// Adapter connection data version after its transaction. adapter 事务后的连接 data version。
    pub after_data_version: u64,
}

impl DataWriteProof {
    fn validate(&self) -> Result<(), ExecutorError> {
        if self.before_wal_frames != 0 || self.after_wal_frames != 0 {
            return Err(ExecutorError::InvalidField("data_write_proof.wal_frames"));
        }
        if self.before_data_version == 0 || self.after_data_version == 0 {
            return Err(ExecutorError::InvalidField("data_write_proof.data_version"));
        }
        Ok(())
    }
}

/// Summary: status-specific terminal payload; success and failure fields are mutually exclusive.
/// 按状态区分的终态载荷；成功与失败字段互斥。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ResultOutcome {
    /// Successful execution with opaque result CBOR bytes. 成功执行并携带不透明结果 CBOR 字节。
    Success {
        /// Original result bytes, possibly empty. 原始结果字节，可为空。
        output: Vec<u8>,
        /// Required proof for touches_data success; absent for other work. 数据类成功必需证明；其他工作为空。
        data_write_proof: Option<DataWriteProof>,
    },
    /// Failed execution with structured non-secret diagnostics. 失败执行并携带结构化非机密诊断。
    Failure {
        /// Stable code and diagnostic detail. 稳定代码与诊断详情。
        error: ExecutionError,
    },
}

/// Summary: one terminal executor result for an invocation.
/// 一次调用的 executor 终态结果。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ResultMessage {
    /// Wire protocol version, currently exactly one. 线上协议版本，当前必须为一。
    pub protocol_version: u64,
    /// Completed invocation identifier. 已完成调用的标识。
    pub intent_id: Ulid,
    /// Success or failure with exactly one matching payload. 成功或失败，且仅携带对应载荷。
    pub outcome: ResultOutcome,
}

/// Summary: closed executor health values reported to the agent.
/// executor 向 agent 报告的封闭健康状态值。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum HealthStatus {
    /// Instance can accept or continue work. 实例可接受或继续工作。
    Ok,
    /// Instance reports that it cannot continue normal work. 实例报告无法继续正常工作。
    Unhealthy,
}

impl HealthStatus {
    fn as_str(self) -> &'static str {
        match self {
            Self::Ok => "ok",
            Self::Unhealthy => "unhealthy",
        }
    }
}

/// Summary: periodic child-to-agent liveness and health report.
/// 子进程向 agent 周期发送的存活与健康报告。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct HealthMessage {
    /// Wire protocol version, currently exactly one. 线上协议版本，当前必须为一。
    pub protocol_version: u64,
    /// Closed health status. 封闭健康状态。
    pub status: HealthStatus,
    /// Non-secret health detail; empty text is allowed. 非机密健康说明；允许空文本。
    pub message: String,
}

/// Summary: the closed set of five messages defined by executor protocol version one.
/// executor 协议 v1 定义的五种封闭消息集合。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ExecutorMessage {
    /// Initial executor registration. 初始 executor 注册。
    Register(RegisterMessage),
    /// Agent work invocation. Agent 工作调用。
    Invoke(InvokeMessage),
    /// Non-terminal invocation progress. 非终态调用进度。
    Progress(ProgressMessage),
    /// Terminal invocation outcome. 终态调用结果。
    Result(ResultMessage),
    /// Periodic executor health report. 周期 executor 健康报告。
    Health(HealthMessage),
}

/// Summary: accepts only a valid register variant as the executor handshake message.
/// 仅接受合法 register 变体作为 executor 握手消息。
///
/// Returns: the validated registration borrowed from `message`.
/// 返回从 `message` 借用的已校验注册信息。
/// Errors: rejects every non-register variant and all registration validation failures.
/// 拒绝所有非 register 变体及全部注册校验失败。
/// Side effects: none; callers own stream closure and process termination after rejection.
/// 无副作用；拒绝后的流关闭与进程终止由调用方负责。
pub fn validate_registration(message: &ExecutorMessage) -> Result<&RegisterMessage, ExecutorError> {
    match message {
        ExecutorMessage::Register(register) => {
            register.validate()?;
            Ok(register)
        }
        _ => Err(ExecutorError::ExpectedRegister),
    }
}

impl ExecutorMessage {
    /// Summary: validates protocol version and all variant-specific field invariants.
    /// 校验协议版本及各消息变体的字段不变量。
    ///
    /// Errors: returns a stable field/category error without echoing payload contents.
    /// 返回稳定字段或类别错误，不回显载荷内容。
    pub fn validate(&self) -> Result<(), ExecutorError> {
        match self {
            Self::Register(message) => message.validate(),
            Self::Invoke(message) => {
                validate_protocol_version(message.protocol_version)?;
                validate_non_empty(&message.verb, "verb")?;
                validate_non_empty(&message.target, "target")
            }
            Self::Progress(message) => {
                validate_protocol_version(message.protocol_version)?;
                if message.percent > 100 {
                    return Err(ExecutorError::InvalidField("percent"));
                }
                Ok(())
            }
            Self::Result(message) => {
                validate_protocol_version(message.protocol_version)?;
                match &message.outcome {
                    ResultOutcome::Success {
                        data_write_proof, ..
                    } => {
                        if let Some(proof) = data_write_proof {
                            proof.validate()?;
                        }
                    }
                    ResultOutcome::Failure { error } => {
                        validate_non_empty(&error.code, "error.code")?;
                    }
                }
                Ok(())
            }
            Self::Health(message) => validate_protocol_version(message.protocol_version),
        }
    }

    /// Summary: encodes one validated message as deterministic CBOR without a frame prefix.
    /// 将一个通过校验的消息编码为确定性 CBOR，不含帧前缀。
    ///
    /// Returns: exactly one canonical map; opaque argument and result bytes remain unchanged.
    /// 返回恰好一个规范 map；不透明参数与结果字节保持不变。
    /// Errors: rejects invalid versions, fields, ranges, and variant payloads before encoding.
    /// 编码前拒绝非法版本、字段、范围及变体载荷。
    pub fn encode(&self) -> Result<Vec<u8>, ExecutorError> {
        self.validate()?;
        let entries = match self {
            Self::Register(message) => {
                let mut entries = common_entries("register", message.protocol_version);
                entries.extend([
                    text_entry("executor", Value::Text(message.executor.clone())),
                    text_entry(
                        "executor_version",
                        Value::Text(message.executor_version.clone()),
                    ),
                    text_entry(
                        "verbs",
                        Value::Array(
                            message
                                .verbs
                                .iter()
                                .map(|verb| Value::Text(verb.clone()))
                                .collect(),
                        ),
                    ),
                ]);
                entries
            }
            Self::Invoke(message) => {
                let mut entries = common_entries("invoke", message.protocol_version);
                entries.extend(invocation_entries(message));
                entries
            }
            Self::Progress(message) => {
                let mut entries = common_entries("progress", message.protocol_version);
                entries.extend([
                    identifier_entry(message.intent_id),
                    text_entry("percent", Value::Uint(u64::from(message.percent))),
                    text_entry("message", Value::Text(message.message.clone())),
                ]);
                entries
            }
            Self::Result(message) => {
                let mut entries = common_entries("result", message.protocol_version);
                entries.push(identifier_entry(message.intent_id));
                match &message.outcome {
                    ResultOutcome::Success {
                        output,
                        data_write_proof,
                    } => {
                        entries.extend([
                            text_entry("status", Value::Text("success".to_owned())),
                            text_entry("output", Value::Bytes(output.clone())),
                        ]);
                        if let Some(proof) = data_write_proof {
                            entries.push(text_entry(
                                "data_write_proof",
                                encode_data_write_proof(proof),
                            ));
                        }
                    }
                    ResultOutcome::Failure { error } => {
                        entries.extend([
                            text_entry("status", Value::Text("failure".to_owned())),
                            text_entry(
                                "error",
                                Value::Map(vec![
                                    text_entry("code", Value::Text(error.code.clone())),
                                    text_entry("message", Value::Text(error.message.clone())),
                                ]),
                            ),
                        ]);
                    }
                }
                entries
            }
            Self::Health(message) => {
                let mut entries = common_entries("health", message.protocol_version);
                entries.extend([
                    text_entry("status", Value::Text(message.status.as_str().to_owned())),
                    text_entry("message", Value::Text(message.message.clone())),
                ]);
                entries
            }
        };
        Ok(encode(&Value::Map(entries)))
    }

    /// Summary: decodes exactly one canonical CBOR message and rejects every unknown extension.
    /// 解码恰好一个规范 CBOR 消息，并拒绝所有未知扩展。
    ///
    /// Params: `bytes` contains one unframed body; use `Frame` for length-prefixed transport.
    /// 参数 `bytes` 为不含帧的 body；长度前缀传输请使用 `Frame`。
    /// Errors: rejects malformed CBOR, unknown types/fields, absent fields, invalid identifiers,
    /// unsupported versions, out-of-range progress, and mixed result payloads.
    /// 拒绝非法 CBOR、未知类型或字段、缺字段、非法标识、不支持版本、越界进度及混合结果载荷。
    pub fn decode(bytes: &[u8]) -> Result<Self, ExecutorError> {
        let value = decode(bytes).map_err(ExecutorError::Cbor)?;
        let Value::Map(entries) = value else {
            return Err(ExecutorError::ExpectedMap);
        };
        let mut protocol_version = None;
        let mut message_type = None;
        for (key, value) in &entries {
            match field_name(key)? {
                "protocol_version" => {
                    protocol_version = Some(parse_uint(value, "protocol_version")?)
                }
                "type" => message_type = Some(parse_text(value, "type")?),
                _ => {}
            }
        }
        let protocol_version = required(protocol_version, "protocol_version")?;
        validate_protocol_version(protocol_version)?;
        let message_type = required(message_type, "type")?;
        let message = match message_type.as_str() {
            "register" => {
                Self::Register(RegisterMessage::decode_entries(&entries, protocol_version)?)
            }
            "invoke" => Self::Invoke(decode_invoke(&entries, protocol_version)?),
            "progress" => Self::Progress(decode_progress(&entries, protocol_version)?),
            "result" => Self::Result(decode_result(&entries, protocol_version)?),
            "health" => Self::Health(decode_health(&entries, protocol_version)?),
            _ => return Err(ExecutorError::UnknownMessageType),
        };
        message.validate()?;
        Ok(message)
    }
}

fn decode_invoke(
    entries: &[(Value, Value)],
    protocol_version: u64,
) -> Result<InvokeMessage, ExecutorError> {
    let mut intent_id = None;
    let mut verb = None;
    let mut target = None;
    let mut args = None;
    let mut deadline = None;
    for (key, value) in entries {
        match field_name(key)? {
            "protocol_version" | "type" => {}
            "intent_id" => intent_id = Some(parse_identifier(value)?),
            "verb" => verb = Some(parse_text(value, "verb")?),
            "target" => target = Some(parse_text(value, "target")?),
            "args" => args = Some(parse_bytes(value, "args")?),
            "deadline" => deadline = Some(parse_uint(value, "deadline")?),
            _ => return Err(ExecutorError::InvalidField("unknown field")),
        }
    }
    Ok(InvokeMessage {
        protocol_version,
        intent_id: required(intent_id, "intent_id")?,
        verb: required(verb, "verb")?,
        target: required(target, "target")?,
        args: required(args, "args")?,
        deadline: required(deadline, "deadline")?,
    })
}

fn decode_progress(
    entries: &[(Value, Value)],
    protocol_version: u64,
) -> Result<ProgressMessage, ExecutorError> {
    let mut intent_id = None;
    let mut percent = None;
    let mut message = None;
    for (key, value) in entries {
        match field_name(key)? {
            "protocol_version" | "type" => {}
            "intent_id" => intent_id = Some(parse_identifier(value)?),
            "percent" => {
                let value = parse_uint(value, "percent")?;
                percent =
                    Some(u8::try_from(value).map_err(|_| ExecutorError::InvalidField("percent"))?);
            }
            "message" => message = Some(parse_text(value, "message")?),
            _ => return Err(ExecutorError::InvalidField("unknown field")),
        }
    }
    Ok(ProgressMessage {
        protocol_version,
        intent_id: required(intent_id, "intent_id")?,
        percent: required(percent, "percent")?,
        message: required(message, "message")?,
    })
}

fn decode_result(
    entries: &[(Value, Value)],
    protocol_version: u64,
) -> Result<ResultMessage, ExecutorError> {
    let mut intent_id = None;
    let mut status = None;
    let mut output = None;
    let mut data_write_proof = None;
    let mut error = None;
    for (key, value) in entries {
        match field_name(key)? {
            "protocol_version" | "type" => {}
            "intent_id" => intent_id = Some(parse_identifier(value)?),
            "status" => status = Some(parse_text(value, "status")?),
            "output" => output = Some(parse_bytes(value, "output")?),
            "data_write_proof" => data_write_proof = Some(parse_data_write_proof(value)?),
            "error" => error = Some(parse_execution_error(value)?),
            _ => return Err(ExecutorError::InvalidField("unknown field")),
        }
    }
    let outcome = match required(status, "status")?.as_str() {
        "success" => match (output, error) {
            (Some(output), None) => ResultOutcome::Success {
                output,
                data_write_proof,
            },
            (None, None) => return Err(ExecutorError::MissingField("output")),
            _ => return Err(ExecutorError::InvalidField("success payload")),
        },
        "failure" => match (output, error, data_write_proof) {
            (None, Some(error), None) => ResultOutcome::Failure { error },
            (None, None, None) => return Err(ExecutorError::MissingField("error")),
            _ => return Err(ExecutorError::InvalidField("failure payload")),
        },
        _ => return Err(ExecutorError::InvalidField("status")),
    };
    Ok(ResultMessage {
        protocol_version,
        intent_id: required(intent_id, "intent_id")?,
        outcome,
    })
}

fn decode_health(
    entries: &[(Value, Value)],
    protocol_version: u64,
) -> Result<HealthMessage, ExecutorError> {
    let mut status = None;
    let mut message = None;
    for (key, value) in entries {
        match field_name(key)? {
            "protocol_version" | "type" => {}
            "status" => {
                status = Some(match parse_text(value, "status")?.as_str() {
                    "ok" => HealthStatus::Ok,
                    "unhealthy" => HealthStatus::Unhealthy,
                    _ => return Err(ExecutorError::InvalidField("status")),
                });
            }
            "message" => message = Some(parse_text(value, "message")?),
            _ => return Err(ExecutorError::InvalidField("unknown field")),
        }
    }
    Ok(HealthMessage {
        protocol_version,
        status: required(status, "status")?,
        message: required(message, "message")?,
    })
}

fn encode_data_write_proof(proof: &DataWriteProof) -> Value {
    Value::Map(vec![
        text_entry("before_size", Value::Uint(proof.before_size)),
        text_entry("before_wal_frames", Value::Uint(proof.before_wal_frames)),
        text_entry(
            "before_data_version",
            Value::Uint(proof.before_data_version),
        ),
        text_entry("after_size", Value::Uint(proof.after_size)),
        text_entry("after_wal_frames", Value::Uint(proof.after_wal_frames)),
        text_entry("after_data_version", Value::Uint(proof.after_data_version)),
    ])
}

fn parse_data_write_proof(value: &Value) -> Result<DataWriteProof, ExecutorError> {
    let Value::Map(entries) = value else {
        return Err(ExecutorError::InvalidField("data_write_proof"));
    };
    let mut proof = DataWriteProof {
        before_size: 0,
        before_wal_frames: 0,
        before_data_version: 0,
        after_size: 0,
        after_wal_frames: 0,
        after_data_version: 0,
    };
    let mut seen = HashSet::with_capacity(entries.len());
    for (key, value) in entries {
        let name = field_name(key)?;
        if !seen.insert(name) {
            return Err(ExecutorError::InvalidField(
                "duplicate data_write_proof field",
            ));
        }
        let number = parse_uint(value, "data_write_proof")?;
        match name {
            "before_size" => proof.before_size = number,
            "before_wal_frames" => proof.before_wal_frames = number,
            "before_data_version" => proof.before_data_version = number,
            "after_size" => proof.after_size = number,
            "after_wal_frames" => proof.after_wal_frames = number,
            "after_data_version" => proof.after_data_version = number,
            _ => {
                return Err(ExecutorError::InvalidField(
                    "unknown data_write_proof field",
                ))
            }
        }
    }
    if entries.len() != 6 {
        return Err(ExecutorError::InvalidField("incomplete data_write_proof"));
    }
    proof.validate()?;
    Ok(proof)
}

fn parse_execution_error(value: &Value) -> Result<ExecutionError, ExecutorError> {
    let Value::Map(entries) = value else {
        return Err(ExecutorError::InvalidField("error"));
    };
    let mut code = None;
    let mut message = None;
    for (key, value) in entries {
        match field_name(key)? {
            "code" => code = Some(parse_text(value, "code")?),
            "message" => message = Some(parse_text(value, "message")?),
            _ => return Err(ExecutorError::InvalidField("unknown error field")),
        }
    }
    Ok(ExecutionError {
        code: required(code, "error.code")?,
        message: required(message, "error.message")?,
    })
}

fn common_entries(message_type: &str, protocol_version: u64) -> Vec<(Value, Value)> {
    vec![
        text_entry("protocol_version", Value::Uint(protocol_version)),
        text_entry("type", Value::Text(message_type.to_owned())),
    ]
}

fn invocation_entries(message: &InvokeMessage) -> Vec<(Value, Value)> {
    vec![
        identifier_entry(message.intent_id),
        text_entry("verb", Value::Text(message.verb.clone())),
        text_entry("target", Value::Text(message.target.clone())),
        text_entry("args", Value::Bytes(message.args.clone())),
        text_entry("deadline", Value::Uint(message.deadline)),
    ]
}

fn identifier_entry(intent_id: Ulid) -> (Value, Value) {
    text_entry("intent_id", Value::Bytes(intent_id.as_bytes().to_vec()))
}

fn text_entry(name: &str, value: Value) -> (Value, Value) {
    (Value::Text(name.to_owned()), value)
}

fn field_name(key: &Value) -> Result<&str, ExecutorError> {
    let Value::Text(name) = key else {
        return Err(ExecutorError::InvalidField("field name must be text"));
    };
    Ok(name)
}

fn required<T>(value: Option<T>, name: &'static str) -> Result<T, ExecutorError> {
    value.ok_or(ExecutorError::MissingField(name))
}

fn parse_identifier(value: &Value) -> Result<Ulid, ExecutorError> {
    let bytes: [u8; INTENT_ID_LEN] = parse_bytes(value, "intent_id")?
        .try_into()
        .map_err(|_| ExecutorError::InvalidField("intent_id"))?;
    Ok(Ulid::from_bytes(bytes))
}

fn parse_text(value: &Value, name: &'static str) -> Result<String, ExecutorError> {
    let Value::Text(text) = value else {
        return Err(ExecutorError::InvalidField(name));
    };
    Ok(text.clone())
}

fn parse_uint(value: &Value, name: &'static str) -> Result<u64, ExecutorError> {
    let Value::Uint(number) = value else {
        return Err(ExecutorError::InvalidField(name));
    };
    Ok(*number)
}

fn parse_bytes(value: &Value, name: &'static str) -> Result<Vec<u8>, ExecutorError> {
    let Value::Bytes(bytes) = value else {
        return Err(ExecutorError::InvalidField(name));
    };
    Ok(bytes.clone())
}

fn parse_verbs(value: &Value) -> Result<Vec<String>, ExecutorError> {
    let Value::Array(items) = value else {
        return Err(ExecutorError::InvalidField("verbs"));
    };
    items.iter().map(|item| parse_text(item, "verbs")).collect()
}

fn validate_protocol_version(protocol_version: u64) -> Result<(), ExecutorError> {
    if protocol_version != PROTOCOL_VERSION {
        return Err(ExecutorError::UnsupportedProtocolVersion(protocol_version));
    }
    Ok(())
}

fn validate_non_empty(value: &str, name: &'static str) -> Result<(), ExecutorError> {
    if value.is_empty() {
        return Err(ExecutorError::InvalidField(name));
    }
    Ok(())
}

/// Summary: executor message construction and serialization rejection categories.
/// executor 消息构造与序列化拒绝类别。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ExecutorError {
    /// Deterministic CBOR decoding failed. 确定性 CBOR 解码失败。
    Cbor(CborError),
    /// Top-level message is not a map. 顶层消息不是 map。
    ExpectedMap,
    /// Handshake message is not a register variant. 握手消息不是 register 变体。
    ExpectedRegister,
    /// Required field is absent. 必需字段缺失。
    MissingField(&'static str),
    /// Field name, type, range, key set, or variant payload is invalid.
    /// 字段名、类型、范围、键集合或变体载荷非法。
    InvalidField(&'static str),
    /// Message `type` is outside the closed set of five. 消息 `type` 不在五种封闭集合内。
    UnknownMessageType,
    /// Protocol version is not exactly one. 协议版本不恰好为一。
    UnsupportedProtocolVersion(u64),
}

impl fmt::Display for ExecutorError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Cbor(error) => write!(formatter, "invalid deterministic CBOR: {error}"),
            Self::ExpectedMap => formatter.write_str("executor message must be a map"),
            Self::ExpectedRegister => {
                formatter.write_str("executor handshake must begin with register")
            }
            Self::MissingField(name) => write!(formatter, "missing executor field: {name}"),
            Self::InvalidField(name) => write!(formatter, "invalid executor field: {name}"),
            Self::UnknownMessageType => formatter.write_str("unknown executor message type"),
            Self::UnsupportedProtocolVersion(version) => {
                write!(
                    formatter,
                    "unsupported executor protocol version: {version}"
                )
            }
        }
    }
}

impl std::error::Error for ExecutorError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Cbor(error) => Some(error),
            _ => None,
        }
    }
}
