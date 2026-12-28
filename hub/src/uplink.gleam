//// Direction-checked control envelopes for the hub-agent uplink.
//// Hub 与 agent 之间带方向校验的控制 envelope。
////
//// Pure serialization only; transport framing lives at the socket boundary.
//// 仅包含纯序列化；传输帧边界位于 socket 边界。

import cbor_gleam as cbor
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import intent

/// Summary: closed executor lifecycle categories visible to the Hub.
/// Hub 可见的封闭 executor 生命周期类别。
pub type ExecutorEventKind {
  RegistrationRejected
  RestartExhausted
  OomKilled
}

/// Summary: non-secret executor lifecycle diagnostic.
/// 非机密 executor 生命周期诊断。
pub type ExecutorEvent {
  ExecutorEvent(executor: String, event: ExecutorEventKind, reason: String)
}

/// Summary: one message accepted from an authenticated agent connection.
/// 从已认证 agent 连接接收的一种消息。
pub type AgentUplink {
  /// Requests registration or renewal for the certificate-derived node identity.
  /// 为证书派生的节点身份请求注册或续租。
  LeaseRequest(ttl_ms: Int)
  /// Carries one complete P05 response. 承载一个完整 P05 响应。
  AgentResponse(intent.IntentResponse)
  /// Reports a critical executor lifecycle event. 上报关键 executor 生命周期事件。
  AgentExecutorEvent(ExecutorEvent)
}

/// Summary: one message sent from the hub to an authenticated agent connection.
/// Hub 发往已认证 agent 连接的一种消息。
pub type HubDownlink {
  /// Confirms a durable lease, its fencing epoch and absolute Unix-ms expiry.
  /// 确认持久租约及其 fencing epoch 与 Unix 毫秒绝对过期时间。
  LeaseGrant(fencing_token: Int, expires_at: Int)
  /// Carries one complete P05 Intent. 承载一个完整 P05 Intent。
  HubIntent(intent.Intent)
}

/// Summary: uplink envelope construction and strict-decoding failures.
/// Uplink envelope 构造与严格解码失败类别。
pub type UplinkError {
  /// Deterministic CBOR decoding failed. 确定性 CBOR 解码失败。
  CborError(cbor.CborError)
  /// Nested Intent or response coding failed. 嵌套 Intent 或响应编解码失败。
  IntentError(intent.IntentError)
  /// Top-level value is not a map. 顶层值不是 map。
  ExpectedMap
  /// Required field is absent. 必需字段缺失。
  MissingField(String)
  /// Field name, type, direction, or closed shape is invalid.
  /// 字段名、类型、方向或封闭结构非法。
  InvalidField(String)
}

/// Summary: encodes one agent-to-hub envelope as deterministic CBOR.
/// 将一个 agent→Hub envelope 编码为确定性 CBOR。
/// Errors: rejects invalid nested responses and integers outside u64.
/// 拒绝非法嵌套响应及超出 u64 的整数。
pub fn encode_agent(message: AgentUplink) -> Result(BitArray, UplinkError) {
  case message {
    LeaseRequest(ttl_ms:) -> encode_wire(WireLeaseRequest(ttl_ms))
    AgentResponse(response) -> encode_wire(WireResponse(response))
    AgentExecutorEvent(event) -> encode_wire(WireExecutorEvent(event))
  }
}

/// Summary: decodes exactly one agent-to-hub envelope.
/// 解码恰好一个 agent→Hub envelope。
/// Errors: rejects malformed messages, hub-only messages, and mixed fields.
/// 拒绝畸形消息、仅 Hub 可发送的消息及混合字段。
pub fn decode_agent(bytes: BitArray) -> Result(AgentUplink, UplinkError) {
  use message <- result.try(decode_wire(bytes))
  case message {
    WireLeaseRequest(ttl_ms) -> Ok(LeaseRequest(ttl_ms:))
    WireResponse(response) -> Ok(AgentResponse(response))
    WireExecutorEvent(event) -> Ok(AgentExecutorEvent(event))
    _ -> Error(InvalidField("agent message direction"))
  }
}

/// Summary: encodes one hub-to-agent envelope as deterministic CBOR.
/// 将一个 Hub→agent envelope 编码为确定性 CBOR。
/// Errors: rejects invalid nested Intents and integers outside u64.
/// 拒绝非法嵌套 Intent 及超出 u64 的整数。
pub fn encode_hub(message: HubDownlink) -> Result(BitArray, UplinkError) {
  case message {
    LeaseGrant(fencing_token:, expires_at:) ->
      encode_wire(WireLeaseGrant(fencing_token, expires_at))
    HubIntent(message) -> encode_wire(WireIntent(message))
  }
}

/// Summary: decodes exactly one hub-to-agent envelope.
/// 解码恰好一个 Hub→agent envelope。
/// Errors: rejects malformed messages, agent-only messages, and mixed fields.
/// 拒绝畸形消息、仅 agent 可发送的消息及混合字段。
pub fn decode_hub(bytes: BitArray) -> Result(HubDownlink, UplinkError) {
  use message <- result.try(decode_wire(bytes))
  case message {
    WireLeaseGrant(fencing_token, expires_at) ->
      Ok(LeaseGrant(fencing_token:, expires_at:))
    WireIntent(message) -> Ok(HubIntent(message))
    _ -> Error(InvalidField("hub message direction"))
  }
}

type WireMessage {
  WireLeaseRequest(ttl_ms: Int)
  WireLeaseGrant(fencing_token: Int, expires_at: Int)
  WireIntent(intent.Intent)
  WireResponse(intent.IntentResponse)
  WireExecutorEvent(ExecutorEvent)
}

type WireKind {
  KindLeaseRequest
  KindLeaseGrant
  KindIntent
  KindResponse
  KindExecutorEvent
}

type WireFields {
  WireFields(
    ttl_ms: Option(Int),
    fencing_token: Option(Int),
    expires_at: Option(Int),
    intent: Option(BitArray),
    response: Option(BitArray),
    executor: Option(String),
    event: Option(ExecutorEventKind),
    reason: Option(String),
  )
}

fn encode_wire(message: WireMessage) -> Result(BitArray, UplinkError) {
  case message {
    WireLeaseRequest(ttl_ms) -> {
      use _ <- result.try(validate_uint(ttl_ms, "ttl_ms"))
      Ok(
        cbor.encode(
          cbor.Map([
            #(cbor.Text("type"), cbor.Text("lease_request")),
            #(cbor.Text("ttl_ms"), cbor.Uint(ttl_ms)),
          ]),
        ),
      )
    }
    WireLeaseGrant(fencing_token, expires_at) -> {
      use _ <- result.try(validate_uint(fencing_token, "fencing_token"))
      use _ <- result.try(validate_uint(expires_at, "expires_at"))
      Ok(
        cbor.encode(
          cbor.Map([
            #(cbor.Text("type"), cbor.Text("lease_grant")),
            #(cbor.Text("expires_at"), cbor.Uint(expires_at)),
            #(cbor.Text("fencing_token"), cbor.Uint(fencing_token)),
          ]),
        ),
      )
    }
    WireIntent(message) -> {
      use encoded <- result.try(
        intent.encode(message) |> result.map_error(IntentError),
      )
      Ok(
        cbor.encode(
          cbor.Map([
            #(cbor.Text("type"), cbor.Text("intent")),
            #(cbor.Text("intent"), cbor.Bytes(encoded)),
          ]),
        ),
      )
    }
    WireResponse(response) -> {
      use encoded <- result.try(
        intent.encode_response(response) |> result.map_error(IntentError),
      )
      Ok(
        cbor.encode(
          cbor.Map([
            #(cbor.Text("type"), cbor.Text("intent_response")),
            #(cbor.Text("response"), cbor.Bytes(encoded)),
          ]),
        ),
      )
    }
    WireExecutorEvent(event) -> {
      use Nil <- result.try(case event.executor, event.reason {
        "", _ | _, "" -> Error(InvalidField("executor event"))
        _, _ -> Ok(Nil)
      })
      Ok(
        cbor.encode(
          cbor.Map([
            #(cbor.Text("type"), cbor.Text("executor_event")),
            #(cbor.Text("executor"), cbor.Text(event.executor)),
            #(cbor.Text("event"), cbor.Text(event_kind_name(event.event))),
            #(cbor.Text("reason"), cbor.Text(event.reason)),
          ]),
        ),
      )
    }
  }
}

fn decode_wire(bytes: BitArray) -> Result(WireMessage, UplinkError) {
  use value <- result.try(cbor.decode(bytes) |> result.map_error(CborError))
  case value {
    cbor.Map(entries) -> {
      use kind <- result.try(find_kind(entries))
      use fields <- result.try(
        list.try_fold(
          entries,
          WireFields(None, None, None, None, None, None, None, None),
          fn(fields, entry) { decode_field(fields, entry, kind) },
        ),
      )
      build_message(kind, fields)
    }
    _ -> Error(ExpectedMap)
  }
}

fn find_kind(
  entries: List(#(cbor.Value, cbor.Value)),
) -> Result(WireKind, UplinkError) {
  case entries {
    [] -> Error(MissingField("type"))
    [#(cbor.Text("type"), cbor.Text(kind)), ..] -> parse_kind(kind)
    [#(cbor.Text("type"), _), ..] -> Error(InvalidField("type"))
    [_, ..rest] -> find_kind(rest)
  }
}

fn event_kind_name(kind: ExecutorEventKind) -> String {
  case kind {
    RegistrationRejected -> "registration_rejected"
    RestartExhausted -> "restart_exhausted"
    OomKilled -> "oom_killed"
  }
}

fn parse_event_kind(kind: String) -> Result(ExecutorEventKind, UplinkError) {
  case kind {
    "registration_rejected" -> Ok(RegistrationRejected)
    "restart_exhausted" -> Ok(RestartExhausted)
    "oom_killed" -> Ok(OomKilled)
    _ -> Error(InvalidField("event"))
  }
}

fn parse_kind(kind: String) -> Result(WireKind, UplinkError) {
  case kind {
    "lease_request" -> Ok(KindLeaseRequest)
    "lease_grant" -> Ok(KindLeaseGrant)
    "intent" -> Ok(KindIntent)
    "intent_response" -> Ok(KindResponse)
    "executor_event" -> Ok(KindExecutorEvent)
    _ -> Error(InvalidField("type"))
  }
}

fn allows(kind: WireKind, field: String) -> Bool {
  case kind {
    KindLeaseRequest -> field == "type" || field == "ttl_ms"
    KindLeaseGrant ->
      field == "type" || field == "fencing_token" || field == "expires_at"
    KindIntent -> field == "type" || field == "intent"
    KindResponse -> field == "type" || field == "response"
    KindExecutorEvent ->
      field == "type"
      || field == "executor"
      || field == "event"
      || field == "reason"
  }
}

fn decode_field(
  fields: WireFields,
  entry: #(cbor.Value, cbor.Value),
  kind: WireKind,
) -> Result(WireFields, UplinkError) {
  case entry {
    #(cbor.Text(name), value) ->
      case allows(kind, name) {
        False -> Error(InvalidField("message shape"))
        True ->
          case name {
            "type" -> Ok(fields)
            "ttl_ms" -> {
              use parsed <- result.try(parse_uint(value, "ttl_ms"))
              Ok(WireFields(..fields, ttl_ms: Some(parsed)))
            }
            "fencing_token" -> {
              use parsed <- result.try(parse_uint(value, "fencing_token"))
              Ok(WireFields(..fields, fencing_token: Some(parsed)))
            }
            "expires_at" -> {
              use parsed <- result.try(parse_uint(value, "expires_at"))
              Ok(WireFields(..fields, expires_at: Some(parsed)))
            }
            "intent" -> {
              use parsed <- result.try(parse_bytes(value, "intent"))
              Ok(WireFields(..fields, intent: Some(parsed)))
            }
            "response" -> {
              use parsed <- result.try(parse_bytes(value, "response"))
              Ok(WireFields(..fields, response: Some(parsed)))
            }
            "executor" -> {
              use parsed <- result.try(parse_text(value, "executor"))
              Ok(WireFields(..fields, executor: Some(parsed)))
            }
            "event" -> {
              use parsed <- result.try(parse_text(value, "event"))
              use kind <- result.try(parse_event_kind(parsed))
              Ok(WireFields(..fields, event: Some(kind)))
            }
            "reason" -> {
              use parsed <- result.try(parse_text(value, "reason"))
              Ok(WireFields(..fields, reason: Some(parsed)))
            }
            _ -> Error(InvalidField("unknown field"))
          }
      }
    _ -> Error(InvalidField("field name must be text"))
  }
}

fn build_message(
  kind: WireKind,
  fields: WireFields,
) -> Result(WireMessage, UplinkError) {
  case kind {
    KindLeaseRequest -> {
      use ttl_ms <- result.try(required(fields.ttl_ms, "ttl_ms"))
      Ok(WireLeaseRequest(ttl_ms))
    }
    KindLeaseGrant -> {
      use fencing_token <- result.try(required(
        fields.fencing_token,
        "fencing_token",
      ))
      use expires_at <- result.try(required(fields.expires_at, "expires_at"))
      Ok(WireLeaseGrant(fencing_token, expires_at))
    }
    KindIntent -> {
      use encoded <- result.try(required(fields.intent, "intent"))
      use message <- result.try(
        intent.decode(encoded) |> result.map_error(IntentError),
      )
      Ok(WireIntent(message))
    }
    KindResponse -> {
      use encoded <- result.try(required(fields.response, "response"))
      use response <- result.try(
        intent.decode_response(encoded) |> result.map_error(IntentError),
      )
      Ok(WireResponse(response))
    }
    KindExecutorEvent -> {
      use executor <- result.try(required(fields.executor, "executor"))
      use event <- result.try(required(fields.event, "event"))
      use reason <- result.try(required(fields.reason, "reason"))
      case executor, reason {
        "", _ | _, "" -> Error(InvalidField("executor event"))
        _, _ -> Ok(WireExecutorEvent(ExecutorEvent(executor:, event:, reason:)))
      }
    }
  }
}

fn required(value: Option(a), name: String) -> Result(a, UplinkError) {
  case value {
    Some(value) -> Ok(value)
    None -> Error(MissingField(name))
  }
}

fn parse_uint(value: cbor.Value, name: String) -> Result(Int, UplinkError) {
  case value {
    cbor.Uint(number) -> Ok(number)
    _ -> Error(InvalidField(name))
  }
}

fn parse_text(value: cbor.Value, name: String) -> Result(String, UplinkError) {
  case value {
    cbor.Text(text) -> Ok(text)
    _ -> Error(InvalidField(name))
  }
}

fn parse_bytes(
  value: cbor.Value,
  name: String,
) -> Result(BitArray, UplinkError) {
  case value {
    cbor.Bytes(bytes) -> Ok(bytes)
    _ -> Error(InvalidField(name))
  }
}

fn validate_uint(value: Int, name: String) -> Result(Nil, UplinkError) {
  case value >= 0 && value <= 0xFFFF_FFFF_FFFF_FFFF {
    True -> Ok(Nil)
    False -> Error(InvalidField(name))
  }
}
