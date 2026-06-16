//! Direction-checked control envelopes for the hub-agent uplink.
//! Hub 与 agent 之间带方向校验的控制 envelope。
//!
//! Pure serialization only; length-delimited transport reuses `executor::Frame`.
//! 仅包含纯序列化；长度分隔传输复用 `executor::Frame`。

use std::fmt;

use crate::{decode, encode, CborError, Intent, IntentError, IntentResponse, Value};

/// Summary: closed set of executor lifecycle events reported to the Hub.
/// 上报给 Hub 的封闭 executor 生命周期事件集合。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ExecutorEventKind {
    /// Registration handshake was rejected and the child was terminated.
    /// 注册握手被拒绝，子进程已终止。
    RegistrationRejected,
    /// Restart budget was exhausted and the executor remains stopped.
    /// 重启预算已耗尽，executor 保持停止。
    RestartExhausted,
    /// The cgroup OOM killer terminated the executor after memory exhaustion.
    /// executor 内存超限后被 cgroup OOM killer 终止。
    OomKilled,
}

impl ExecutorEventKind {
    fn as_str(self) -> &'static str {
        match self {
            Self::RegistrationRejected => "registration_rejected",
            Self::RestartExhausted => "restart_exhausted",
            Self::OomKilled => "oom_killed",
        }
    }

    fn parse(value: &str) -> Result<Self, UplinkError> {
        match value {
            "registration_rejected" => Ok(Self::RegistrationRejected),
            "restart_exhausted" => Ok(Self::RestartExhausted),
            "oom_killed" => Ok(Self::OomKilled),
            _ => Err(UplinkError::InvalidField("event")),
        }
    }
}

/// Summary: non-secret executor lifecycle diagnostic sent over the existing uplink.
/// 通过现有 uplink 发送的非机密 executor 生命周期诊断。
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ExecutorEvent {
    /// Stable configured executor kind name. 配置的稳定 executor 种类名称。
    pub executor: String,
    /// Closed lifecycle event category. 封闭的生命周期事件类别。
    pub event: ExecutorEventKind,
    /// Non-secret diagnostic without command arguments or payload data.
    /// 不含命令参数或载荷数据的非机密诊断。
    pub reason: String,
}

/// Summary: one message accepted from an authenticated agent connection.
/// 从已认证 agent 连接接收的一种消息。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum AgentUplink {
    /// Requests initial registration or renewal for the certificate-derived node identity.
    /// 为证书派生的节点身份请求首次注册或续租。
    LeaseRequest {
        /// Requested lease lifetime in milliseconds. 请求的租约寿命，单位为毫秒。
        ttl_ms: u64,
    },
    /// Carries one complete P05 response as opaque nested CBOR.
    /// 以不透明嵌套 CBOR 承载一个完整 P05 响应。
    IntentResponse(IntentResponse),
    /// Reports a critical executor lifecycle event after lease establishment.
    /// 在租约建立后上报关键 executor 生命周期事件。
    ExecutorEvent(ExecutorEvent),
}

/// Summary: one message sent from the hub to an authenticated agent connection.
/// Hub 发往已认证 agent 连接的一种消息。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum HubDownlink {
    /// Confirms a durable lease and returns its fencing epoch and absolute expiry.
    /// 确认租约已持久化，并返回 fencing epoch 与绝对过期时间。
    LeaseGrant {
        /// Current durable fencing epoch. 当前持久 fencing epoch。
        fencing_token: u64,
        /// Unix-millisecond lease expiry assigned by the hub. Hub 分配的 Unix 毫秒租约过期时间。
        expires_at: u64,
    },
    /// Carries one complete P05 Intent as opaque nested CBOR.
    /// 以不透明嵌套 CBOR 承载一个完整 P05 Intent。
    Intent(Intent),
}

impl AgentUplink {
    /// Summary: encodes one direction-safe agent message as deterministic CBOR.
    /// 将一个方向安全的 agent 消息编码为确定性 CBOR。
    /// Errors: rejects an invalid nested response and never appends a transport prefix.
    /// 拒绝非法嵌套响应；绝不附加传输长度前缀。
    pub fn encode(&self) -> Result<Vec<u8>, UplinkError> {
        encode_wire(&match self {
            Self::LeaseRequest { ttl_ms } => WireMessage::LeaseRequest { ttl_ms: *ttl_ms },
            Self::IntentResponse(response) => WireMessage::IntentResponse(response.clone()),
            Self::ExecutorEvent(event) => WireMessage::ExecutorEvent(event.clone()),
        })
    }

    /// Summary: decodes exactly one agent-to-hub envelope.
    /// 解码恰好一个 agent→Hub envelope。
    /// Errors: rejects malformed messages, hub-only messages, and unknown or mixed fields.
    /// 拒绝畸形消息、仅 Hub 可发送的消息，以及未知或混合字段。
    pub fn decode(bytes: &[u8]) -> Result<Self, UplinkError> {
        match decode_wire(bytes)? {
            WireMessage::LeaseRequest { ttl_ms } => Ok(Self::LeaseRequest { ttl_ms }),
            WireMessage::IntentResponse(response) => Ok(Self::IntentResponse(response)),
            WireMessage::ExecutorEvent(event) => Ok(Self::ExecutorEvent(event)),
            _ => Err(UplinkError::InvalidField("agent message direction")),
        }
    }
}

impl HubDownlink {
    /// Summary: encodes one direction-safe hub message as deterministic CBOR.
    /// 将一个方向安全的 Hub 消息编码为确定性 CBOR。
    /// Errors: rejects an invalid nested Intent and never appends a transport prefix.
    /// 拒绝非法嵌套 Intent；绝不附加传输长度前缀。
    pub fn encode(&self) -> Result<Vec<u8>, UplinkError> {
        encode_wire(&match self {
            Self::LeaseGrant {
                fencing_token,
                expires_at,
            } => WireMessage::LeaseGrant {
                fencing_token: *fencing_token,
                expires_at: *expires_at,
            },
            Self::Intent(intent) => WireMessage::Intent(intent.clone()),
        })
    }

    /// Summary: decodes exactly one hub-to-agent envelope.
    /// 解码恰好一个 Hub→agent envelope。
    /// Errors: rejects malformed messages, agent-only messages, and unknown or mixed fields.
    /// 拒绝畸形消息、仅 agent 可发送的消息，以及未知或混合字段。
    pub fn decode(bytes: &[u8]) -> Result<Self, UplinkError> {
        match decode_wire(bytes)? {
            WireMessage::LeaseGrant {
                fencing_token,
                expires_at,
            } => Ok(Self::LeaseGrant {
                fencing_token,
                expires_at,
            }),
            WireMessage::Intent(intent) => Ok(Self::Intent(intent)),
            _ => Err(UplinkError::InvalidField("hub message direction")),
        }
    }
}

/// Summary: uplink envelope construction and strict-decoding failures.
/// Uplink envelope 构造与严格解码失败类别。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum UplinkError {
    /// Deterministic CBOR decoding failed. 确定性 CBOR 解码失败。
    Cbor(CborError),
    /// Nested Intent or response coding failed. 嵌套 Intent 或响应编解码失败。
    Intent(IntentError),
    /// Top-level value is not a map. 顶层值不是 map。
    ExpectedMap,
    /// Required field is absent. 必需字段缺失。
    MissingField(&'static str),
    /// Field name, type, direction, or closed shape is invalid.
    /// 字段名、类型、方向或封闭结构非法。
    InvalidField(&'static str),
}

impl fmt::Display for UplinkError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Cbor(error) => write!(formatter, "invalid uplink CBOR: {error}"),
            Self::Intent(error) => write!(formatter, "invalid nested Intent message: {error}"),
            Self::ExpectedMap => formatter.write_str("uplink message must be a map"),
            Self::MissingField(name) => write!(formatter, "missing uplink field: {name}"),
            Self::InvalidField(name) => write!(formatter, "invalid uplink field: {name}"),
        }
    }
}

impl std::error::Error for UplinkError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Cbor(error) => Some(error),
            Self::Intent(error) => Some(error),
            _ => None,
        }
    }
}

#[derive(Clone, Debug)]
enum WireMessage {
    LeaseRequest { ttl_ms: u64 },
    LeaseGrant { fencing_token: u64, expires_at: u64 },
    Intent(Intent),
    IntentResponse(IntentResponse),
    ExecutorEvent(ExecutorEvent),
}

#[derive(Clone, Copy)]
enum WireKind {
    LeaseRequest,
    LeaseGrant,
    Intent,
    IntentResponse,
    ExecutorEvent,
}

impl WireKind {
    fn parse(kind: &str) -> Result<Self, UplinkError> {
        match kind {
            "lease_request" => Ok(Self::LeaseRequest),
            "lease_grant" => Ok(Self::LeaseGrant),
            "intent" => Ok(Self::Intent),
            "intent_response" => Ok(Self::IntentResponse),
            "executor_event" => Ok(Self::ExecutorEvent),
            _ => Err(UplinkError::InvalidField("type")),
        }
    }

    fn name(self) -> &'static str {
        match self {
            Self::LeaseRequest => "lease_request",
            Self::LeaseGrant => "lease_grant",
            Self::Intent => "intent",
            Self::IntentResponse => "intent_response",
            Self::ExecutorEvent => "executor_event",
        }
    }

    fn allows(self, field: &str) -> bool {
        match self {
            Self::LeaseRequest => matches!(field, "type" | "ttl_ms"),
            Self::LeaseGrant => matches!(field, "type" | "fencing_token" | "expires_at"),
            Self::Intent => matches!(field, "type" | "intent"),
            Self::IntentResponse => matches!(field, "type" | "response"),
            Self::ExecutorEvent => matches!(field, "type" | "executor" | "event" | "reason"),
        }
    }
}

#[derive(Default)]
struct WireFields {
    ttl_ms: Option<u64>,
    fencing_token: Option<u64>,
    expires_at: Option<u64>,
    intent: Option<Vec<u8>>,
    response: Option<Vec<u8>>,
    executor: Option<String>,
    event: Option<ExecutorEventKind>,
    reason: Option<String>,
}

fn encode_wire(message: &WireMessage) -> Result<Vec<u8>, UplinkError> {
    let (kind, payload) = match message {
        WireMessage::LeaseRequest { ttl_ms } => (
            WireKind::LeaseRequest,
            vec![entry("ttl_ms", Value::Uint(*ttl_ms))],
        ),
        WireMessage::LeaseGrant {
            fencing_token,
            expires_at,
        } => (
            WireKind::LeaseGrant,
            vec![
                entry("expires_at", Value::Uint(*expires_at)),
                entry("fencing_token", Value::Uint(*fencing_token)),
            ],
        ),
        WireMessage::Intent(intent) => (
            WireKind::Intent,
            vec![entry(
                "intent",
                Value::Bytes(intent.encode().map_err(UplinkError::Intent)?),
            )],
        ),
        WireMessage::IntentResponse(response) => (
            WireKind::IntentResponse,
            vec![entry(
                "response",
                Value::Bytes(response.encode().map_err(UplinkError::Intent)?),
            )],
        ),
        WireMessage::ExecutorEvent(event) => {
            if event.executor.is_empty() || event.reason.is_empty() {
                return Err(UplinkError::InvalidField("executor event"));
            }
            (
                WireKind::ExecutorEvent,
                vec![
                    entry("executor", Value::Text(event.executor.clone())),
                    entry("event", Value::Text(event.event.as_str().to_owned())),
                    entry("reason", Value::Text(event.reason.clone())),
                ],
            )
        }
    };
    let mut entries = payload;
    entries.push(entry("type", Value::Text(kind.name().to_owned())));
    Ok(encode(&Value::Map(entries)))
}

fn decode_wire(bytes: &[u8]) -> Result<WireMessage, UplinkError> {
    let value = decode(bytes).map_err(UplinkError::Cbor)?;
    let Value::Map(entries) = value else {
        return Err(UplinkError::ExpectedMap);
    };
    let kind = entries
        .iter()
        .find_map(|(key, value)| match key {
            Value::Text(name) if name == "type" => Some(value),
            _ => None,
        })
        .ok_or(UplinkError::MissingField("type"))?;
    let Value::Text(kind) = kind else {
        return Err(UplinkError::InvalidField("type"));
    };
    let kind = WireKind::parse(kind)?;
    let mut fields = WireFields::default();
    for (key, value) in entries {
        let Value::Text(name) = key else {
            return Err(UplinkError::InvalidField("field name must be text"));
        };
        if !kind.allows(&name) {
            return Err(UplinkError::InvalidField("message shape"));
        }
        match name.as_str() {
            "type" => {}
            "ttl_ms" => fields.ttl_ms = Some(parse_uint(value, "ttl_ms")?),
            "fencing_token" => {
                fields.fencing_token = Some(parse_uint(value, "fencing_token")?);
            }
            "expires_at" => fields.expires_at = Some(parse_uint(value, "expires_at")?),
            "intent" => fields.intent = Some(parse_bytes(value, "intent")?),
            "response" => fields.response = Some(parse_bytes(value, "response")?),
            "executor" => fields.executor = Some(parse_text(value, "executor")?),
            "event" => fields.event = Some(ExecutorEventKind::parse(&parse_text(value, "event")?)?),
            "reason" => fields.reason = Some(parse_text(value, "reason")?),
            _ => return Err(UplinkError::InvalidField("unknown field")),
        }
    }
    match kind {
        WireKind::LeaseRequest => Ok(WireMessage::LeaseRequest {
            ttl_ms: fields.ttl_ms.ok_or(UplinkError::MissingField("ttl_ms"))?,
        }),
        WireKind::LeaseGrant => Ok(WireMessage::LeaseGrant {
            fencing_token: fields
                .fencing_token
                .ok_or(UplinkError::MissingField("fencing_token"))?,
            expires_at: fields
                .expires_at
                .ok_or(UplinkError::MissingField("expires_at"))?,
        }),
        WireKind::Intent => Ok(WireMessage::Intent(Intent::decode(
            &fields.intent.ok_or(UplinkError::MissingField("intent"))?,
        )?)),
        WireKind::IntentResponse => Ok(WireMessage::IntentResponse(IntentResponse::decode(
            &fields
                .response
                .ok_or(UplinkError::MissingField("response"))?,
        )?)),
        WireKind::ExecutorEvent => {
            let executor = fields
                .executor
                .ok_or(UplinkError::MissingField("executor"))?;
            let reason = fields.reason.ok_or(UplinkError::MissingField("reason"))?;
            if executor.is_empty() || reason.is_empty() {
                return Err(UplinkError::InvalidField("executor event"));
            }
            Ok(WireMessage::ExecutorEvent(ExecutorEvent {
                executor,
                event: fields.event.ok_or(UplinkError::MissingField("event"))?,
                reason,
            }))
        }
    }
}

fn entry(name: &str, value: Value) -> (Value, Value) {
    (Value::Text(name.to_owned()), value)
}

fn parse_uint(value: Value, name: &'static str) -> Result<u64, UplinkError> {
    let Value::Uint(number) = value else {
        return Err(UplinkError::InvalidField(name));
    };
    Ok(number)
}

fn parse_text(value: Value, name: &'static str) -> Result<String, UplinkError> {
    let Value::Text(text) = value else {
        return Err(UplinkError::InvalidField(name));
    };
    Ok(text)
}

fn parse_bytes(value: Value, name: &'static str) -> Result<Vec<u8>, UplinkError> {
    let Value::Bytes(bytes) = value else {
        return Err(UplinkError::InvalidField(name));
    };
    Ok(bytes)
}

impl From<IntentError> for UplinkError {
    fn from(error: IntentError) -> Self {
        Self::Intent(error)
    }
}
