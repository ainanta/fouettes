//! Intent and response contracts from `proto/intent.cddl`, plus binary ULID support.
//! 来自 `proto/intent.cddl` 的 Intent 与响应契约，以及二进制 ULID 支持。
//!
//! Pure serialization only: no clock, entropy source, transport, or journal IO.
//! 仅包含纯序列化：不涉及时钟、随机源、传输或 journal IO。

use std::fmt;
use std::fmt::Write as _;
use std::str::FromStr;

use crate::executor::ExecutionError;
use crate::{decode, encode, CborError, Value};

const ULID_LENGTH: usize = 16;
const ULID_TEXT_LENGTH: usize = 26;
const MAX_TIMESTAMP_MS: u64 = 0x0000_ffff_ffff_ffff;
const CROCKFORD: &[u8; 32] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";

/// Summary: a validated 128-bit ULID carried as 16 bytes on the wire.
/// 经校验的 128 位 ULID，线上以 16 字节承载。
#[derive(Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Ulid([u8; ULID_LENGTH]);

impl Ulid {
    /// Summary: constructs an identifier from its 16-byte binary representation.
    /// 由 16 字节二进制表示构造标识。
    pub const fn from_bytes(bytes: [u8; ULID_LENGTH]) -> Self {
        Self(bytes)
    }

    /// Summary: returns the binary representation without re-encoding.
    /// 返回二进制表示，不做重新编码。
    pub const fn as_bytes(&self) -> &[u8; ULID_LENGTH] {
        &self.0
    }

    /// Summary: generates a ULID from caller-supplied Unix milliseconds and 80 random bits.
    /// 使用调用方提供的 Unix 毫秒时间与 80 位随机数生成 ULID。
    ///
    /// Params: `timestamp_ms` must fit the ULID 48-bit timestamp; `random` is copied verbatim.
    /// 参数 `timestamp_ms` 必须适配 48 位时间戳；`random` 原样复制。
    /// Errors: returns `TimestampOutOfRange` instead of truncating the timestamp.
    /// 时间戳越界时返回 `TimestampOutOfRange`，绝不截断。
    /// Side effects: none; callers own clock and entropy injection.
    /// 无副作用；时钟与随机源由调用方注入。
    pub fn generate(timestamp_ms: u64, random: [u8; 10]) -> Result<Self, UlidError> {
        if timestamp_ms > MAX_TIMESTAMP_MS {
            return Err(UlidError::TimestampOutOfRange);
        }
        let timestamp = timestamp_ms.to_be_bytes();
        let mut bytes = [0; ULID_LENGTH];
        bytes[..6].copy_from_slice(&timestamp[2..]);
        bytes[6..].copy_from_slice(&random);
        Ok(Self(bytes))
    }

    /// Summary: parses a 26-character Crockford Base32 ULID.
    /// 解析 26 字符 Crockford Base32 ULID。
    ///
    /// Params: ASCII uppercase and lowercase are accepted; display always emits uppercase.
    /// 参数接受 ASCII 大小写；显示时始终输出大写。
    /// Errors: rejects wrong lengths, excluded characters, and values exceeding 128 bits.
    /// 拒绝长度错误、排除字符及超过 128 位的值。
    pub fn parse(text: &str) -> Result<Self, UlidError> {
        if text.len() != ULID_TEXT_LENGTH {
            return Err(UlidError::InvalidLength);
        }
        let mut value = 0_u128;
        for (index, byte) in text.bytes().enumerate() {
            let digit = decode_crockford(byte).ok_or(UlidError::InvalidCharacter(index))?;
            if index == 0 && digit > 7 {
                return Err(UlidError::Overflow);
            }
            value = (value << 5) | u128::from(digit);
        }
        Ok(Self(value.to_be_bytes()))
    }

    /// Summary: extracts the unsigned 48-bit Unix-millisecond timestamp.
    /// 提取无符号 48 位 Unix 毫秒时间戳。
    pub fn timestamp_ms(&self) -> u64 {
        let mut timestamp = [0_u8; 8];
        timestamp[2..].copy_from_slice(&self.0[..6]);
        u64::from_be_bytes(timestamp)
    }
}

impl fmt::Display for Ulid {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        let value = u128::from_be_bytes(self.0);
        for position in 0..ULID_TEXT_LENGTH {
            let shift = 125 - position * 5;
            let index = ((value >> shift) & 0x1f) as usize;
            formatter.write_char(char::from(CROCKFORD[index]))?;
        }
        Ok(())
    }
}

impl fmt::Debug for Ulid {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(formatter, "Ulid({self})")
    }
}

impl FromStr for Ulid {
    type Err = UlidError;

    fn from_str(text: &str) -> Result<Self, Self::Err> {
        Self::parse(text)
    }
}

fn decode_crockford(byte: u8) -> Option<u8> {
    match byte.to_ascii_uppercase() {
        b'0'..=b'9' => Some(byte - b'0'),
        b'A' => Some(10),
        b'B' => Some(11),
        b'C' => Some(12),
        b'D' => Some(13),
        b'E' => Some(14),
        b'F' => Some(15),
        b'G' => Some(16),
        b'H' => Some(17),
        b'J' => Some(18),
        b'K' => Some(19),
        b'M' => Some(20),
        b'N' => Some(21),
        b'P' => Some(22),
        b'Q' => Some(23),
        b'R' => Some(24),
        b'S' => Some(25),
        b'T' => Some(26),
        b'V' => Some(27),
        b'W' => Some(28),
        b'X' => Some(29),
        b'Y' => Some(30),
        b'Z' => Some(31),
        _ => None,
    }
}

/// Summary: ULID generation and parsing rejection categories.
/// ULID 生成与解析的拒绝类别。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum UlidError {
    /// Text is not exactly 26 ASCII bytes. 文本长度不是恰好 26 个 ASCII 字节。
    InvalidLength,
    /// Text contains a character outside the Crockford ULID alphabet at this byte index.
    /// 文本在此字节位置包含 Crockford ULID 字母表之外的字符。
    InvalidCharacter(usize),
    /// The 26-character value needs more than 128 bits. 26 字符值超出 128 位。
    Overflow,
    /// Timestamp exceeds the ULID 48-bit range. 时间戳超出 ULID 48 位范围。
    TimestampOutOfRange,
}

impl fmt::Display for UlidError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidLength => formatter.write_str("ULID must contain exactly 26 characters"),
            Self::InvalidCharacter(index) => {
                write!(
                    formatter,
                    "ULID contains an invalid character at byte {index}"
                )
            }
            Self::Overflow => formatter.write_str("ULID exceeds the 128-bit range"),
            Self::TimestampOutOfRange => {
                formatter.write_str("ULID timestamp exceeds the 48-bit range")
            }
        }
    }
}

impl std::error::Error for UlidError {}

/// Summary: saga structure carried in M0 without multi-node execution semantics.
/// M0 承载的 saga 结构，不包含多节点执行语义。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Saga {
    /// Hub-assigned step number. Hub 分配的步序号。
    pub step: u64,
    /// Non-empty ordered compensation verb list. 非空有序补偿动词列表。
    pub compensation: Vec<String>,
}

/// Summary: one hub-to-agent work order matching the `intent` CDDL rule.
/// 与 CDDL `intent` 规则一致的 hub→agent 工作指令。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Intent {
    /// Binary ULID identifying this intent. 标识本 intent 的二进制 ULID。
    pub intent_id: Ulid,
    /// Hub-assigned goal correlation identifier. Hub 分配的 goal 关联标识。
    pub goal_id: String,
    /// Monotonically increasing hub identity sequence. Hub 身份层单调递增序号。
    pub fencing_token: u64,
    /// Globally unique execution key. 全局唯一执行键。
    pub idempotency_key: String,
    /// Whether replay after an executed interruption is safe; absent legacy values decode as false.
    /// 执行中断后是否可安全重放；旧数据缺少该字段时按 false 解码。
    pub idempotent: bool,
    /// Whether the registered verb mutates service data and requires a pre-execution snapshot.
    /// 注册动词是否修改服务数据并要求执行前快照；旧数据缺少该字段时按 false 解码。
    pub touches_data: bool,
    /// Registered verb name. 已注册动词名称。
    pub verb: String,
    /// Canonical target text. 规范目标文本。
    pub target: String,
    /// Opaque argument CBOR bytes. 不透明的参数 CBOR 字节。
    pub args: Vec<u8>,
    /// Unsigned hub-assigned deadline value. Hub 分配的无符号 deadline 值。
    pub deadline: u64,
    /// M0 saga payload with a non-empty compensation list. 补偿列表非空的 M0 saga 载荷。
    pub saga: Saga,
}

impl Intent {
    /// Summary: encodes this work order as deterministic CBOR.
    /// 将工作指令编码为确定性 CBOR。
    /// Returns: the exact wire bytes; `args` remains opaque and unchanged.
    /// 返回线上字节；`args` 保持不透明且不变。
    /// Errors: rejects an empty compensation list before invoking the CBOR encoder.
    /// 调用 CBOR 编码器前拒绝空补偿列表。
    pub fn encode(&self) -> Result<Vec<u8>, IntentError> {
        if self.saga.compensation.is_empty() {
            return Err(IntentError::EmptyCompensation);
        }
        Ok(encode(&Value::Map(vec![
            text_entry("intent_id", Value::Bytes(self.intent_id.0.to_vec())),
            text_entry("goal_id", Value::Text(self.goal_id.clone())),
            text_entry("fencing_token", Value::Uint(self.fencing_token)),
            text_entry("idempotency_key", Value::Text(self.idempotency_key.clone())),
            text_entry("idempotent", Value::Bool(self.idempotent)),
            text_entry("touches_data", Value::Bool(self.touches_data)),
            text_entry("verb", Value::Text(self.verb.clone())),
            text_entry("target", Value::Text(self.target.clone())),
            text_entry("args", Value::Bytes(self.args.clone())),
            text_entry("deadline", Value::Uint(self.deadline)),
            text_entry("saga", encode_saga(&self.saga)),
        ])))
    }

    /// Summary: decodes exactly one deterministic-CBOR Intent map.
    /// 解码恰好一个确定性 CBOR Intent map。
    /// Errors: rejects malformed CBOR, absent or unknown fields, wrong types, invalid ULID
    /// lengths, out-of-range saga values, and empty compensation lists.
    /// 拒绝非法 CBOR、缺失或未知字段、错误类型、非法 ULID 长度、越界 saga 值及空补偿列表。
    pub fn decode(bytes: &[u8]) -> Result<Self, IntentError> {
        let value = decode(bytes).map_err(IntentError::Cbor)?;
        let Value::Map(entries) = value else {
            return Err(IntentError::ExpectedMap);
        };
        let mut intent_id = None;
        let mut goal_id = None;
        let mut fencing_token = None;
        let mut idempotency_key = None;
        let mut idempotent = None;
        let mut touches_data = None;
        let mut verb = None;
        let mut target = None;
        let mut args = None;
        let mut deadline = None;
        let mut saga = None;
        for (key, value) in entries {
            let Value::Text(name) = key else {
                return Err(IntentError::InvalidField("field name must be text"));
            };
            match name.as_str() {
                "intent_id" => intent_id = Some(parse_identifier(value)?),
                "goal_id" => goal_id = Some(parse_text(value, "goal_id")?),
                "fencing_token" => fencing_token = Some(parse_uint(value, "fencing_token")?),
                "idempotency_key" => idempotency_key = Some(parse_text(value, "idempotency_key")?),
                "idempotent" => idempotent = Some(parse_bool(value, "idempotent")?),
                "touches_data" => touches_data = Some(parse_bool(value, "touches_data")?),
                "verb" => verb = Some(parse_text(value, "verb")?),
                "target" => target = Some(parse_text(value, "target")?),
                "args" => args = Some(parse_bytes(value, "args")?),
                "deadline" => deadline = Some(parse_uint(value, "deadline")?),
                "saga" => saga = Some(decode_saga(value)?),
                _ => return Err(IntentError::InvalidField("unknown field")),
            }
        }
        Ok(Self {
            intent_id: required(intent_id, "intent_id")?,
            goal_id: required(goal_id, "goal_id")?,
            fencing_token: required(fencing_token, "fencing_token")?,
            idempotency_key: required(idempotency_key, "idempotency_key")?,
            idempotent: idempotent.unwrap_or(false),
            touches_data: touches_data.unwrap_or(false),
            verb: required(verb, "verb")?,
            target: required(target, "target")?,
            args: required(args, "args")?,
            deadline: required(deadline, "deadline")?,
            saga: required(saga, "saga")?,
        })
    }
}

/// Summary: agent-to-hub terminal or acknowledgement response.
/// Agent 返回 hub 的终态或确认响应。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum IntentResponse {
    /// Received state is durable; no execution result is attached.
    /// received 状态已持久化；不附带执行结果。
    Ack {
        /// Acknowledged intent identifier. 被确认 intent 的标识。
        intent_id: Ulid,
    },
    /// Successful result carrying original CBOR bytes.
    /// 成功结果，承载原始 CBOR 字节。
    Result {
        /// Completed intent identifier. 已完成 intent 的标识。
        intent_id: Ulid,
        /// Original or cached result bytes, never re-encoded here.
        /// 原始或缓存结果字节，此处绝不重新编码。
        result: Vec<u8>,
    },
    /// Successful data result carrying the durable snapshot needed by its inverse.
    /// 成功数据结果，携带逆操作所需的持久快照引用。
    DataResult {
        /// Completed intent identifier. 已完成 intent 的标识。
        intent_id: Ulid,
        /// Original or cached result bytes, never re-encoded here.
        /// 原始或缓存结果字节，此处绝不重新编码。
        result: Vec<u8>,
        /// Canonical snapshot ULID from the Agent's committed before-image.
        /// Agent 已提交 before-image 中的规范快照 ULID。
        snapshot_id: String,
    },
    /// Definitive execution failure with structured non-secret diagnostics.
    /// 确定的执行失败，携带结构化的非机密诊断。
    Failure {
        /// Failed intent identifier. 失败 intent 的标识。
        intent_id: Ulid,
        /// Stable failure code and diagnostic detail. 稳定失败代码及诊断详情。
        error: ExecutionError,
    },
    /// Terminal uncertainty requiring human review.
    /// 需要人工审查的不确定终态。
    Uncertain {
        /// Intent whose outcome is unknown. 执行结果未知的 intent 标识。
        intent_id: Ulid,
        /// Non-secret diagnostic text for human review. 供人工审查的非机密诊断文本。
        reason: String,
    },
    /// Admission rejection before any journal write or execution.
    /// 在任何 journal 写入或执行之前发生的准入拒收。
    Rejected {
        /// Intent rejected before execution. 执行前被拒收的 intent 标识。
        intent_id: Ulid,
        /// Non-secret admission rejection reason. 不含机密的准入拒收原因。
        reason: String,
    },
}

impl IntentResponse {
    /// Summary: encodes the closed ACK/result/failure/uncertain/rejected shape as deterministic CBOR.
    /// 将封闭的 ACK/result/failure/uncertain/rejected 结构编码为确定性 CBOR。
    /// Returns: exact response bytes; result payloads are copied without interpretation.
    /// 返回响应字节；结果载荷原样复制，不作解释。
    pub fn encode(&self) -> Result<Vec<u8>, IntentError> {
        if let Self::Failure { error, .. } = self {
            if error.code.is_empty() {
                return Err(IntentError::InvalidField("error.code"));
            }
        }
        if let Self::DataResult { snapshot_id, .. } = self {
            validate_snapshot_id(snapshot_id)?;
        }
        let entries = match self {
            Self::Ack { intent_id } => vec![
                text_entry("intent_id", Value::Bytes(intent_id.0.to_vec())),
                text_entry("status", Value::Text("ack".to_owned())),
            ],
            Self::Result { intent_id, result } => vec![
                text_entry("intent_id", Value::Bytes(intent_id.0.to_vec())),
                text_entry("status", Value::Text("result".to_owned())),
                text_entry("result", Value::Bytes(result.clone())),
            ],
            Self::DataResult {
                intent_id,
                result,
                snapshot_id,
            } => vec![
                text_entry("intent_id", Value::Bytes(intent_id.0.to_vec())),
                text_entry("status", Value::Text("result".to_owned())),
                text_entry("result", Value::Bytes(result.clone())),
                text_entry("snapshot_id", Value::Text(snapshot_id.clone())),
            ],
            Self::Failure { intent_id, error } => vec![
                text_entry("intent_id", Value::Bytes(intent_id.0.to_vec())),
                text_entry("status", Value::Text("failure".to_owned())),
                text_entry("error", encode_execution_error(error)),
            ],
            Self::Uncertain { intent_id, reason } => vec![
                text_entry("intent_id", Value::Bytes(intent_id.0.to_vec())),
                text_entry("status", Value::Text("uncertain".to_owned())),
                text_entry("reason", Value::Text(reason.clone())),
            ],
            Self::Rejected { intent_id, reason } => vec![
                text_entry("intent_id", Value::Bytes(intent_id.0.to_vec())),
                text_entry("status", Value::Text("rejected".to_owned())),
                text_entry("reason", Value::Text(reason.clone())),
            ],
        };
        Ok(encode(&Value::Map(entries)))
    }

    /// Summary: decodes one response and binds payload rules to its status discriminator.
    /// 解码一个响应，并按 status 判别值绑定载荷规则。
    /// Errors: rejects unknown statuses, missing or unknown fields, wrong types, invalid ULID
    /// lengths, ACK payloads, and mixed result/failure/uncertain/rejected payloads.
    /// 拒绝未知状态、缺失或未知字段、错误类型、非法 ULID 长度、ACK 载荷及混合响应载荷。
    pub fn decode(bytes: &[u8]) -> Result<Self, IntentError> {
        let value = decode(bytes).map_err(IntentError::Cbor)?;
        let Value::Map(entries) = value else {
            return Err(IntentError::ExpectedMap);
        };
        let mut intent_id = None;
        let mut status = None;
        let mut result = None;
        let mut snapshot_id = None;
        let mut reason = None;
        let mut error = None;
        for (key, value) in entries {
            let Value::Text(name) = key else {
                return Err(IntentError::InvalidField("field name must be text"));
            };
            match name.as_str() {
                "intent_id" => intent_id = Some(parse_identifier(value)?),
                "status" => status = Some(parse_text(value, "status")?),
                "result" => result = Some(parse_bytes(value, "result")?),
                "snapshot_id" => {
                    let identifier = parse_text(value, "snapshot_id")?;
                    validate_snapshot_id(&identifier)?;
                    snapshot_id = Some(identifier);
                }
                "reason" => reason = Some(parse_text(value, "reason")?),
                "error" => error = Some(decode_execution_error(&value)?),
                _ => return Err(IntentError::InvalidField("unknown field")),
            }
        }
        let intent_id = required(intent_id, "intent_id")?;
        let status = required(status, "status")?;
        match status.as_str() {
            "ack" => match (result, snapshot_id, reason, error) {
                (None, None, None, None) => Ok(Self::Ack { intent_id }),
                _ => Err(IntentError::InvalidField("ack payload")),
            },
            "result" => match (result, snapshot_id, reason, error) {
                (Some(result), None, None, None) => Ok(Self::Result { intent_id, result }),
                (Some(result), Some(snapshot_id), None, None) => Ok(Self::DataResult {
                    intent_id,
                    result,
                    snapshot_id,
                }),
                (None, None, None, None) => Err(IntentError::MissingField("result")),
                _ => Err(IntentError::InvalidField("result payload")),
            },
            "failure" => match (result, snapshot_id, reason, error) {
                (None, None, None, Some(error)) => Ok(Self::Failure { intent_id, error }),
                (None, None, None, None) => Err(IntentError::MissingField("error")),
                _ => Err(IntentError::InvalidField("failure payload")),
            },
            "uncertain" => match (result, snapshot_id, reason, error) {
                (None, None, Some(reason), None) => Ok(Self::Uncertain { intent_id, reason }),
                (None, None, None, None) => Err(IntentError::MissingField("reason")),
                _ => Err(IntentError::InvalidField("uncertain payload")),
            },
            "rejected" => match (result, snapshot_id, reason, error) {
                (None, None, Some(reason), None) => Ok(Self::Rejected { intent_id, reason }),
                (None, None, None, None) => Err(IntentError::MissingField("reason")),
                _ => Err(IntentError::InvalidField("rejected payload")),
            },
            _ => Err(IntentError::InvalidField("status")),
        }
    }
}

/// Summary: Intent and response construction or serialization rejection categories.
/// Intent 与响应构造或序列化的拒绝类别。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum IntentError {
    /// Deterministic CBOR decoding failed. 确定性 CBOR 解码失败。
    Cbor(CborError),
    /// Top-level value is not a map. 顶层值不是 map。
    ExpectedMap,
    /// Required field is absent. 必需字段缺失。
    MissingField(&'static str),
    /// Field name, type, range, key set, or variant payload is invalid.
    /// 字段名、类型、范围、键集合或变体载荷非法。
    InvalidField(&'static str),
    /// Saga compensation must contain at least one verb. Saga 补偿至少包含一个动词。
    EmptyCompensation,
}

impl fmt::Display for IntentError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Cbor(error) => write!(formatter, "invalid deterministic CBOR: {error}"),
            Self::ExpectedMap => formatter.write_str("Intent message must be a map"),
            Self::MissingField(name) => write!(formatter, "missing Intent field: {name}"),
            Self::InvalidField(name) => write!(formatter, "invalid Intent field: {name}"),
            Self::EmptyCompensation => {
                formatter.write_str("saga compensation must contain at least one verb")
            }
        }
    }
}

impl std::error::Error for IntentError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Cbor(error) => Some(error),
            _ => None,
        }
    }
}

fn text_entry(name: &str, value: Value) -> (Value, Value) {
    (Value::Text(name.to_owned()), value)
}

fn encode_execution_error(error: &ExecutionError) -> Value {
    Value::Map(vec![
        text_entry("code", Value::Text(error.code.clone())),
        text_entry("message", Value::Text(error.message.clone())),
    ])
}

fn decode_execution_error(value: &Value) -> Result<ExecutionError, IntentError> {
    let Value::Map(entries) = value else {
        return Err(IntentError::InvalidField("error"));
    };
    let mut code = None;
    let mut message = None;
    for (key, value) in entries {
        let Value::Text(name) = key else {
            return Err(IntentError::InvalidField("field name must be text"));
        };
        match name.as_str() {
            "code" => code = Some(parse_text(value.clone(), "error.code")?),
            "message" => message = Some(parse_text(value.clone(), "error.message")?),
            _ => return Err(IntentError::InvalidField("unknown error field")),
        }
    }
    let error = ExecutionError {
        code: required(code, "error.code")?,
        message: required(message, "error.message")?,
    };
    if error.code.is_empty() {
        return Err(IntentError::InvalidField("error.code"));
    }
    Ok(error)
}

fn required<T>(value: Option<T>, name: &'static str) -> Result<T, IntentError> {
    value.ok_or(IntentError::MissingField(name))
}

fn validate_snapshot_id(value: &str) -> Result<(), IntentError> {
    let identifier = Ulid::parse(value).map_err(|_| IntentError::InvalidField("snapshot_id"))?;
    if identifier.to_string() == value {
        Ok(())
    } else {
        Err(IntentError::InvalidField("snapshot_id"))
    }
}

fn parse_identifier(value: Value) -> Result<Ulid, IntentError> {
    let bytes = parse_bytes(value, "intent_id")?;
    let bytes: [u8; ULID_LENGTH] = bytes
        .try_into()
        .map_err(|_| IntentError::InvalidField("intent_id"))?;
    Ok(Ulid::from_bytes(bytes))
}

fn parse_text(value: Value, name: &'static str) -> Result<String, IntentError> {
    let Value::Text(text) = value else {
        return Err(IntentError::InvalidField(name));
    };
    Ok(text)
}

fn parse_uint(value: Value, name: &'static str) -> Result<u64, IntentError> {
    let Value::Uint(number) = value else {
        return Err(IntentError::InvalidField(name));
    };
    Ok(number)
}

fn parse_bool(value: Value, name: &'static str) -> Result<bool, IntentError> {
    let Value::Bool(boolean) = value else {
        return Err(IntentError::InvalidField(name));
    };
    Ok(boolean)
}

fn parse_bytes(value: Value, name: &'static str) -> Result<Vec<u8>, IntentError> {
    let Value::Bytes(bytes) = value else {
        return Err(IntentError::InvalidField(name));
    };
    Ok(bytes)
}

fn encode_saga(saga: &Saga) -> Value {
    Value::Map(vec![
        text_entry("step", Value::Uint(saga.step)),
        text_entry(
            "compensation",
            Value::Array(
                saga.compensation
                    .iter()
                    .map(|verb| Value::Text(verb.clone()))
                    .collect(),
            ),
        ),
    ])
}

fn decode_saga(value: Value) -> Result<Saga, IntentError> {
    let Value::Map(entries) = value else {
        return Err(IntentError::InvalidField("saga"));
    };
    let mut step = None;
    let mut compensation = None;
    for (key, value) in entries {
        let Value::Text(name) = key else {
            return Err(IntentError::InvalidField("field name must be text"));
        };
        match name.as_str() {
            "step" => step = Some(parse_uint(value, "step")?),
            "compensation" => {
                let Value::Array(items) = value else {
                    return Err(IntentError::InvalidField("compensation"));
                };
                if items.is_empty() {
                    return Err(IntentError::EmptyCompensation);
                }
                let mut verbs = Vec::with_capacity(items.len());
                for item in items {
                    verbs.push(parse_text(item, "compensation")?);
                }
                compensation = Some(verbs);
            }
            _ => return Err(IntentError::InvalidField("unknown field")),
        }
    }
    Ok(Saga {
        step: required(step, "step")?,
        compensation: required(compensation, "compensation")?,
    })
}
