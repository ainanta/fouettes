//// Strict codecs for the closed five-message executor protocol.
//// 五种封闭 executor 消息的严格编解码。

import cbor.{type Value}
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set

/// Summary: the only wire protocol version accepted by this implementation.
/// 本实现唯一接受的线上协议版本。
pub const protocol_version = 1

/// Summary: maximum frame body size, excluding the four-byte prefix.
/// 最大帧 body 长度，不含四字节前缀。
pub const max_frame_body_len = 1_048_576

/// Summary: non-secret structured execution failure returned to the agent.
/// 返回 agent 的非机密结构化执行失败。
pub type ExecutionError {
  ExecutionError(code: String, message: String)
}

/// Summary: SQLite write evidence carried by a successful data invocation.
/// 数据调用成功时携带的 SQLite 写入证明。
pub type DataWriteProof {
  DataWriteProof(
    before_size: Int,
    before_wal_frames: Int,
    before_data_version: Int,
    after_size: Int,
    after_wal_frames: Int,
    after_data_version: Int,
  )
}

/// Summary: terminal invocation outcome with mutually exclusive payloads.
/// 终态调用结果，成功与失败载荷互斥。
pub type ResultOutcome {
  Success(output: BitArray, data_write_proof: Option(DataWriteProof))
  Failure(error: ExecutionError)
}

/// Summary: registration metadata sent as the first executor message.
/// executor 首帧发送的注册元数据。
pub type RegisterMessage {
  RegisterMessage(
    executor: String,
    executor_version: String,
    verbs: List(String),
  )
}

/// Summary: one agent invocation with an opaque argument payload.
/// 一次 agent 调用，参数载荷保持不透明。
pub type InvokeMessage {
  InvokeMessage(
    intent_id: BitArray,
    verb: String,
    target: String,
    args: BitArray,
    deadline: Int,
  )
}

/// Summary: non-terminal progress associated with one invocation.
/// 与一次调用关联的非终态进度。
pub type ProgressMessage {
  ProgressMessage(intent_id: BitArray, percent: Int, message: String)
}

/// Summary: one terminal result associated with one invocation.
/// 与一次调用关联的终态结果。
pub type ResultMessage {
  ResultMessage(intent_id: BitArray, outcome: ResultOutcome)
}

/// Summary: closed health states accepted by the protocol.
/// 协议接受的封闭健康状态。
pub type HealthStatus {
  Healthy
  Unhealthy
}

/// Summary: periodic liveness and diagnostic report.
/// 周期存活与诊断上报。
pub type HealthMessage {
  HealthMessage(status: HealthStatus, message: String)
}

/// Summary: the complete closed set of executor protocol messages.
/// executor 协议的完整封闭消息集合。
pub type ExecutorMessage {
  Register(RegisterMessage)
  Invoke(InvokeMessage)
  Progress(ProgressMessage)
  Result(ResultMessage)
  Health(HealthMessage)
}

/// Summary: stable protocol rejection categories without payload disclosure.
/// 稳定的协议拒绝类别，不披露载荷。
pub type ProtocolError {
  InvalidCbor
  InvalidField(String)
  MissingField(String)
  UnknownField(String)
  UnknownMessageType
  UnsupportedProtocolVersion
}

/// Summary: frame delimitation and size rejection categories.
/// 帧分界与长度拒绝类别。
pub type FrameError {
  FrameTooLarge
  MissingPrefix
  LengthMismatch
}

/// Summary: decodes exactly one canonical CBOR executor message.
/// 解码恰好一个规范 CBOR executor 消息。
/// Errors: rejects unknown fields, absent fields, wrong types, non-canonical CBOR,
/// unsupported versions and invalid variant payloads.
/// 拒绝未知字段、缺字段、错误类型、非规范 CBOR、不支持版本及非法变体载荷。
pub fn decode(input: BitArray) -> Result(ExecutorMessage, ProtocolError) {
  use value <- result.try(
    cbor.decode(input) |> result.replace_error(InvalidCbor),
  )
  case value {
    cbor.Map(entries) -> decode_map(entries)
    _ -> Error(InvalidField("message"))
  }
}

/// Summary: encodes one validated executor message as deterministic CBOR.
/// 将一个通过校验的 executor 消息编码为确定性 CBOR。
/// Errors: rejects invalid identifiers, ranges, empty required text and inconsistent payloads.
/// 拒绝非法标识、范围、必需空文本及不一致载荷。
pub fn encode(message: ExecutorMessage) -> Result(BitArray, ProtocolError) {
  use Nil <- result.try(validate(message))
  Ok(cbor.encode(message_value(message)))
}

/// Summary: wraps one encoded body in a four-byte big-endian length prefix.
/// 将一个编码 body 包装为四字节大端长度前缀帧。
/// Errors: rejects bodies larger than 1 MiB without truncating them.
/// 拒绝超过 1 MiB 的 body，不截断。
pub fn encode_frame(body: BitArray) -> Result(BitArray, FrameError) {
  let length = bit_array.byte_size(body)
  case length <= max_frame_body_len {
    True -> Ok(<<length:32-big, body:bits>>)
    False -> Error(FrameTooLarge)
  }
}

/// Summary: decodes exactly one complete frame and rejects trailing bytes.
/// 解码恰好一个完整帧，并拒绝尾随字节。
pub fn decode_frame(input: BitArray) -> Result(BitArray, FrameError) {
  case input {
    <<length:32-big, rest:bits>> -> {
      use Nil <- result.try(case length <= max_frame_body_len {
        True -> Ok(Nil)
        False -> Error(FrameTooLarge)
      })
      case bit_array.byte_size(rest) == length {
        True -> Ok(rest)
        False -> Error(LengthMismatch)
      }
    }
    _ -> Error(MissingPrefix)
  }
}

fn decode_map(
  entries: List(#(Value, Value)),
) -> Result(ExecutorMessage, ProtocolError) {
  use fields <- result.try(common_fields(entries))
  use version <- result.try(uint_field(fields, "protocol_version"))
  use Nil <- result.try(case version == protocol_version {
    True -> Ok(Nil)
    False -> Error(UnsupportedProtocolVersion)
  })
  use message_type <- result.try(text_field(fields, "type"))
  case message_type {
    "register" -> result.map(decode_register(entries), Register)
    "invoke" -> result.map(decode_invoke(entries), Invoke)
    "progress" -> result.map(decode_progress(entries), Progress)
    "result" -> result.map(decode_result(entries), Result)
    "health" -> result.map(decode_health(entries), Health)
    _ -> Error(UnknownMessageType)
  }
}

fn decode_register(
  entries: List(#(Value, Value)),
) -> Result(RegisterMessage, ProtocolError) {
  use fields <- result.try(
    fields(
      entries,
      ["protocol_version", "type", "executor", "executor_version", "verbs"],
      ["executor", "executor_version", "verbs"],
    ),
  )
  use executor <- result.try(text_field(fields, "executor"))
  use executor_version <- result.try(text_field(fields, "executor_version"))
  use verbs_value <- result.try(required(fields, "verbs"))
  use verbs <- result.try(case verbs_value {
    cbor.Array(items) -> list.try_map(items, text_value)
    _ -> Error(InvalidField("verbs"))
  })
  let message = RegisterMessage(executor:, executor_version:, verbs:)
  use Nil <- result.try(validate_register(message))
  Ok(message)
}

fn decode_invoke(
  entries: List(#(Value, Value)),
) -> Result(InvokeMessage, ProtocolError) {
  use fields <- result.try(
    fields(
      entries,
      [
        "protocol_version",
        "type",
        "intent_id",
        "verb",
        "target",
        "args",
        "deadline",
      ],
      ["intent_id", "verb", "target", "args", "deadline"],
    ),
  )
  use intent_id <- result.try(identifier_field(fields, "intent_id"))
  use verb <- result.try(text_field(fields, "verb"))
  use target <- result.try(text_field(fields, "target"))
  use args <- result.try(bytes_field(fields, "args"))
  use deadline <- result.try(uint_field(fields, "deadline"))
  let message = InvokeMessage(intent_id:, verb:, target:, args:, deadline:)
  use Nil <- result.try(validate_invoke(message))
  Ok(message)
}

fn decode_progress(
  entries: List(#(Value, Value)),
) -> Result(ProgressMessage, ProtocolError) {
  use fields <- result.try(
    fields(
      entries,
      ["protocol_version", "type", "intent_id", "percent", "message"],
      ["intent_id", "percent", "message"],
    ),
  )
  use intent_id <- result.try(identifier_field(fields, "intent_id"))
  use percent <- result.try(uint_field(fields, "percent"))
  use message <- result.try(text_field(fields, "message"))
  let progress = ProgressMessage(intent_id:, percent:, message:)
  use Nil <- result.try(validate_progress(progress))
  Ok(progress)
}

fn decode_result(
  entries: List(#(Value, Value)),
) -> Result(ResultMessage, ProtocolError) {
  use fields <- result.try(
    fields(
      entries,
      [
        "protocol_version", "type", "intent_id", "status", "output",
        "data_write_proof", "error",
      ],
      ["intent_id", "status"],
    ),
  )
  use intent_id <- result.try(identifier_field(fields, "intent_id"))
  use status <- result.try(text_field(fields, "status"))
  use outcome <- result.try(case status {
    "success" -> {
      use Nil <- result.try(require_absent(fields, "error"))
      use output <- result.try(bytes_field(fields, "output"))
      use proof <- result.try(optional_proof(fields))
      Ok(Success(output:, data_write_proof: proof))
    }
    "failure" -> {
      use Nil <- result.try(require_absent(fields, "output"))
      use Nil <- result.try(require_absent(fields, "data_write_proof"))
      use error_value <- result.try(required(fields, "error"))
      use error <- result.try(decode_error(error_value))
      Ok(Failure(error:))
    }
    _ -> Error(InvalidField("status"))
  })
  Ok(ResultMessage(intent_id:, outcome:))
}

fn decode_health(
  entries: List(#(Value, Value)),
) -> Result(HealthMessage, ProtocolError) {
  use fields <- result.try(
    fields(entries, ["protocol_version", "type", "status", "message"], [
      "status",
      "message",
    ]),
  )
  use status_text <- result.try(text_field(fields, "status"))
  use status <- result.try(case status_text {
    "ok" -> Ok(Healthy)
    "unhealthy" -> Ok(Unhealthy)
    _ -> Error(InvalidField("status"))
  })
  use message <- result.try(text_field(fields, "message"))
  Ok(HealthMessage(status:, message:))
}

fn decode_error(value: Value) -> Result(ExecutionError, ProtocolError) {
  case value {
    cbor.Map(entries) -> {
      use fields <- result.try(
        fields(entries, ["code", "message"], ["code", "message"]),
      )
      use code <- result.try(text_field(fields, "code"))
      use message <- result.try(text_field(fields, "message"))
      case code == "" {
        True -> Error(InvalidField("error.code"))
        False -> Ok(ExecutionError(code:, message:))
      }
    }
    _ -> Error(InvalidField("error"))
  }
}

fn optional_proof(
  fields: Dict(String, Value),
) -> Result(Option(DataWriteProof), ProtocolError) {
  case dict.get(fields, "data_write_proof") {
    Error(Nil) -> Ok(None)
    Ok(value) -> result.map(decode_proof(value), Some)
  }
}

fn decode_proof(value: Value) -> Result(DataWriteProof, ProtocolError) {
  case value {
    cbor.Map(entries) -> {
      let names = [
        "before_size", "before_wal_frames", "before_data_version", "after_size",
        "after_wal_frames", "after_data_version",
      ]
      use fields <- result.try(fields(entries, names, names))
      use before_size <- result.try(uint_field(fields, "before_size"))
      use before_wal_frames <- result.try(uint_field(
        fields,
        "before_wal_frames",
      ))
      use before_data_version <- result.try(uint_field(
        fields,
        "before_data_version",
      ))
      use after_size <- result.try(uint_field(fields, "after_size"))
      use after_wal_frames <- result.try(uint_field(fields, "after_wal_frames"))
      use after_data_version <- result.try(uint_field(
        fields,
        "after_data_version",
      ))
      let proof =
        DataWriteProof(
          before_size:,
          before_wal_frames:,
          before_data_version:,
          after_size:,
          after_wal_frames:,
          after_data_version:,
        )
      use Nil <- result.try(validate_proof(proof))
      Ok(proof)
    }
    _ -> Error(InvalidField("data_write_proof"))
  }
}

fn common_fields(
  entries: List(#(Value, Value)),
) -> Result(Dict(String, Value), ProtocolError) {
  list.try_fold(entries, dict.new(), fn(acc, entry) {
    case entry {
      #(cbor.Text("protocol_version"), value) ->
        Ok(dict.insert(acc, "protocol_version", value))
      #(cbor.Text("type"), value) -> Ok(dict.insert(acc, "type", value))
      #(cbor.Text(_), _) -> Ok(acc)
      _ -> Error(InvalidField("field name"))
    }
  })
}

fn fields(
  entries: List(#(Value, Value)),
  allowed: List(String),
  required_names: List(String),
) -> Result(Dict(String, Value), ProtocolError) {
  use fields <- result.try(
    list.try_fold(entries, dict.new(), fn(acc, entry) {
      case entry {
        #(cbor.Text(name), value) ->
          case list.contains(allowed, name) {
            True -> Ok(dict.insert(acc, name, value))
            False -> Error(UnknownField(name))
          }
        _ -> Error(InvalidField("field name"))
      }
    }),
  )
  use Nil <- result.try(
    list.try_each(required_names, fn(name) {
      case dict.has_key(fields, name) {
        True -> Ok(Nil)
        False -> Error(MissingField(name))
      }
    }),
  )
  Ok(fields)
}

fn required(
  fields: Dict(String, Value),
  name: String,
) -> Result(Value, ProtocolError) {
  dict.get(fields, name) |> result.replace_error(MissingField(name))
}

fn text_field(
  fields: Dict(String, Value),
  name: String,
) -> Result(String, ProtocolError) {
  use value <- result.try(required(fields, name))
  text_value(value) |> result.map_error(fn(_) { InvalidField(name) })
}

fn text_value(value: Value) -> Result(String, ProtocolError) {
  case value {
    cbor.Text(text) -> Ok(text)
    _ -> Error(InvalidField("text"))
  }
}

fn bytes_field(
  fields: Dict(String, Value),
  name: String,
) -> Result(BitArray, ProtocolError) {
  use value <- result.try(required(fields, name))
  case value {
    cbor.Bytes(bytes) -> Ok(bytes)
    _ -> Error(InvalidField(name))
  }
}

fn identifier_field(
  fields: Dict(String, Value),
  name: String,
) -> Result(BitArray, ProtocolError) {
  use bytes <- result.try(bytes_field(fields, name))
  case bit_array.byte_size(bytes) == 16 {
    True -> Ok(bytes)
    False -> Error(InvalidField(name))
  }
}

fn uint_field(
  fields: Dict(String, Value),
  name: String,
) -> Result(Int, ProtocolError) {
  use value <- result.try(required(fields, name))
  case value {
    cbor.Uint(number) -> Ok(number)
    _ -> Error(InvalidField(name))
  }
}

fn require_absent(
  fields: Dict(String, Value),
  name: String,
) -> Result(Nil, ProtocolError) {
  case dict.has_key(fields, name) {
    True -> Error(InvalidField(name))
    False -> Ok(Nil)
  }
}

fn validate(message: ExecutorMessage) -> Result(Nil, ProtocolError) {
  case message {
    Register(register) -> validate_register(register)
    Invoke(invoke) -> validate_invoke(invoke)
    Progress(progress) -> validate_progress(progress)
    Result(result) -> validate_result(result)
    Health(_) -> Ok(Nil)
  }
}

fn validate_register(message: RegisterMessage) -> Result(Nil, ProtocolError) {
  use Nil <- result.try(require_non_empty(message.executor, "executor"))
  use Nil <- result.try(require_non_empty(
    message.executor_version,
    "executor_version",
  ))
  use Nil <- result.try(case message.verbs {
    [] -> Error(InvalidField("verbs"))
    _ -> Ok(Nil)
  })
  use Nil <- result.try(
    list.try_each(message.verbs, require_non_empty(_, "verbs")),
  )
  case set.size(set.from_list(message.verbs)) == list.length(message.verbs) {
    True -> Ok(Nil)
    False -> Error(InvalidField("verbs"))
  }
}

fn validate_invoke(message: InvokeMessage) -> Result(Nil, ProtocolError) {
  use Nil <- result.try(validate_identifier(message.intent_id))
  use Nil <- result.try(require_non_empty(message.verb, "verb"))
  use Nil <- result.try(require_non_empty(message.target, "target"))
  case message.deadline >= 0 {
    True -> Ok(Nil)
    False -> Error(InvalidField("deadline"))
  }
}

fn validate_progress(message: ProgressMessage) -> Result(Nil, ProtocolError) {
  use Nil <- result.try(validate_identifier(message.intent_id))
  case message.percent >= 0 && message.percent <= 100 {
    True -> Ok(Nil)
    False -> Error(InvalidField("percent"))
  }
}

fn validate_result(message: ResultMessage) -> Result(Nil, ProtocolError) {
  use Nil <- result.try(validate_identifier(message.intent_id))
  case message.outcome {
    Success(_, Some(proof)) -> validate_proof(proof)
    Success(_, None) -> Ok(Nil)
    Failure(error) -> require_non_empty(error.code, "error.code")
  }
}

fn validate_proof(proof: DataWriteProof) -> Result(Nil, ProtocolError) {
  let numbers = [
    proof.before_size, proof.before_data_version, proof.after_size,
    proof.after_data_version,
  ]
  use Nil <- result.try(case list.all(numbers, fn(number) { number >= 0 }) {
    True -> Ok(Nil)
    False -> Error(InvalidField("data_write_proof"))
  })
  case
    proof.before_wal_frames == 0
    && proof.after_wal_frames == 0
    && proof.before_data_version > 0
    && proof.after_data_version > 0
  {
    True -> Ok(Nil)
    False -> Error(InvalidField("data_write_proof"))
  }
}

fn validate_identifier(identifier: BitArray) -> Result(Nil, ProtocolError) {
  case bit_array.byte_size(identifier) == 16 {
    True -> Ok(Nil)
    False -> Error(InvalidField("intent_id"))
  }
}

fn require_non_empty(
  value: String,
  name: String,
) -> Result(Nil, ProtocolError) {
  case value == "" {
    True -> Error(InvalidField(name))
    False -> Ok(Nil)
  }
}

fn message_value(message: ExecutorMessage) -> Value {
  case message {
    Register(register) ->
      map("register", [
        text_entry("executor", register.executor),
        text_entry("executor_version", register.executor_version),
        #("verbs", cbor.Array(list.map(register.verbs, cbor.Text))),
      ])
    Invoke(invoke) ->
      map("invoke", [
        #("intent_id", cbor.Bytes(invoke.intent_id)),
        text_entry("verb", invoke.verb),
        text_entry("target", invoke.target),
        #("args", cbor.Bytes(invoke.args)),
        #("deadline", cbor.Uint(invoke.deadline)),
      ])
    Progress(progress) ->
      map("progress", [
        #("intent_id", cbor.Bytes(progress.intent_id)),
        #("percent", cbor.Uint(progress.percent)),
        text_entry("message", progress.message),
      ])
    Result(result) -> {
      let base = [
        #("intent_id", cbor.Bytes(result.intent_id)),
      ]
      case result.outcome {
        Success(output, proof) ->
          map(
            "result",
            list.append(base, [
              text_entry("status", "success"),
              #("output", cbor.Bytes(output)),
              ..case proof {
                Some(value) -> [#("data_write_proof", proof_value(value))]
                None -> []
              }
            ]),
          )
        Failure(error) ->
          map(
            "result",
            list.append(base, [
              text_entry("status", "failure"),
              #(
                "error",
                named_map([
                  text_entry("code", error.code),
                  text_entry("message", error.message),
                ]),
              ),
            ]),
          )
      }
    }
    Health(health) ->
      map("health", [
        text_entry("status", case health.status {
          Healthy -> "ok"
          Unhealthy -> "unhealthy"
        }),
        text_entry("message", health.message),
      ])
  }
}

fn map(message_type: String, entries: List(#(String, Value))) -> Value {
  named_map([
    #("protocol_version", cbor.Uint(protocol_version)),
    text_entry("type", message_type),
    ..entries
  ])
}

fn named_map(entries: List(#(String, Value))) -> Value {
  cbor.Map(list.map(entries, fn(entry) { #(cbor.Text(entry.0), entry.1) }))
}

fn proof_value(proof: DataWriteProof) -> Value {
  named_map([
    #("before_size", cbor.Uint(proof.before_size)),
    #("before_wal_frames", cbor.Uint(proof.before_wal_frames)),
    #("before_data_version", cbor.Uint(proof.before_data_version)),
    #("after_size", cbor.Uint(proof.after_size)),
    #("after_wal_frames", cbor.Uint(proof.after_wal_frames)),
    #("after_data_version", cbor.Uint(proof.after_data_version)),
  ])
}

fn text_entry(name: String, value: String) -> #(String, Value) {
  #(name, cbor.Text(value))
}

/// Summary: renders a stable non-secret protocol error for diagnostics.
/// 为诊断渲染稳定的非机密协议错误。
pub fn describe_error(error: ProtocolError) -> String {
  case error {
    InvalidCbor -> "invalid deterministic CBOR"
    InvalidField(name) -> "invalid field: " <> name
    MissingField(name) -> "missing field: " <> name
    UnknownField(name) -> "unknown field: " <> name
    UnknownMessageType -> "unknown message type"
    UnsupportedProtocolVersion -> "unsupported protocol version"
  }
}

/// Summary: renders a stable non-secret frame error for diagnostics.
/// 为诊断渲染稳定的非机密帧错误。
pub fn describe_frame_error(error: FrameError) -> String {
  case error {
    FrameTooLarge -> "frame body exceeds " <> int.to_string(max_frame_body_len)
    MissingPrefix -> "incomplete frame prefix"
    LengthMismatch -> "frame body length mismatch"
  }
}
