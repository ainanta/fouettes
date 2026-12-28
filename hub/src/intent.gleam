//// Intent and response contracts from proto/intent.cddl.
//// 来自 proto/intent.cddl 的 Intent 与响应契约。
////
//// Pure serialization only: no clock, entropy source, transport, or journal IO.
//// 仅包含纯序列化：不涉及时钟、随机源、传输或 journal IO。

import cbor_gleam as cbor
import gleam/bit_array
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

/// Summary: saga structure carried in M0 without multi-node execution semantics.
/// M0 承载的 saga 结构，不包含多节点执行语义。
pub type Saga {
  Saga(
    /// Hub-assigned step number in the u64 range. u64 范围内由 Hub 分配的步序号。
    step: Int,
    /// Non-empty ordered compensation verb list. 非空有序补偿动词列表。
    compensation: List(String),
  )
}

/// Summary: one hub-to-agent work order matching the intent CDDL rule.
/// 与 CDDL intent 规则一致的 hub→agent 工作指令。
pub type Intent {
  Intent(
    /// Sixteen-byte binary ULID. 16 字节二进制 ULID。
    intent_id: BitArray,
    /// Hub-assigned goal correlation identifier. Hub 分配的 goal 关联标识。
    goal_id: String,
    /// Monotonically increasing hub identity sequence in the u64 range.
    /// u64 范围内 Hub 身份层单调递增序号。
    fencing_token: Int,
    /// Globally unique execution key. 全局唯一执行键。
    idempotency_key: String,
    /// Whether replay after an executed interruption is safe; legacy absence means false.
    /// 执行中断后是否可安全重放；旧数据缺少该字段时按 false 处理。
    idempotent: Bool,
    /// Whether execution mutates service data and requires a snapshot; legacy absence means false.
    /// 执行是否修改服务数据并要求快照；旧数据缺少该字段时按 false 处理。
    touches_data: Bool,
    /// Registered verb name. 已注册动词名称。
    verb: String,
    /// Canonical target text. 规范目标文本。
    target: String,
    /// Opaque argument CBOR bytes. 不透明的参数 CBOR 字节。
    args: BitArray,
    /// Unsigned hub-assigned deadline value in the u64 range.
    /// u64 范围内由 Hub 分配的 deadline 值。
    deadline: Int,
    /// M0 saga payload with a non-empty compensation list. 补偿列表非空的 M0 saga 载荷。
    saga: Saga,
  )
}

/// Summary: structured non-secret execution failure diagnostics.
/// 结构化的非机密执行失败诊断。
pub type ExecutionError {
  ExecutionError(code: String, message: String)
}

/// Summary: agent-to-hub terminal or acknowledgement response.
/// Agent 返回 hub 的终态或确认响应。
pub type IntentResponse {
  /// Received state is durable; no execution result is attached.
  /// received 状态已持久化；不附带执行结果。
  ResponseAck(intent_id: BitArray)
  /// Successful result carrying original CBOR bytes. 成功结果，承载原始 CBOR 字节。
  ResponseResult(intent_id: BitArray, result: BitArray)
  /// Successful data result with the Agent's canonical snapshot reference.
  /// 成功数据结果，携带 Agent 的规范快照引用。
  ResponseDataResult(intent_id: BitArray, result: BitArray, snapshot_id: String)
  /// Definitive execution failure with structured diagnostics.
  /// 确定的执行失败，携带结构化诊断。
  ResponseFailure(intent_id: BitArray, error: ExecutionError)
  /// Terminal uncertainty requiring human review. 需要人工审查的不确定终态。
  ResponseUncertain(intent_id: BitArray, reason: String)
  /// Admission rejection before journal insertion or execution.
  /// 在 journal 插入或执行之前发生的准入拒收。
  ResponseRejected(intent_id: BitArray, reason: String)
}

/// Summary: Intent and response construction or serialization rejection categories.
/// Intent 与响应构造或序列化的拒绝类别。
pub type IntentError {
  /// Deterministic CBOR decoding failed. 确定性 CBOR 解码失败。
  CborError(error: cbor.CborError)
  /// Top-level value is not a map. 顶层值不是 map。
  ExpectedMap
  /// Required field is absent. 必需字段缺失。
  MissingField(name: String)
  /// Field name, type, range, key set, or variant payload is invalid.
  /// 字段名、类型、范围、键集合或变体载荷非法。
  InvalidField(name: String)
  /// Saga compensation must contain at least one verb. Saga 补偿至少包含一个动词。
  EmptyCompensation
}

/// Summary: encodes a work order as deterministic CBOR.
/// 将工作指令编码为确定性 CBOR。
/// Returns: exact wire bytes; argument bytes remain opaque and unchanged.
/// 返回线上字节；参数字节保持不透明且不变。
/// Errors: rejects invalid identifier lengths, integers outside u64, and empty compensation.
/// 拒绝非法标识长度、超出 u64 的整数及空补偿列表。
pub fn encode(message: Intent) -> Result(BitArray, IntentError) {
  use Nil <- result.try(validate_intent(message))
  Ok(
    cbor.encode(
      cbor.Map([
        #(cbor.Text("intent_id"), cbor.Bytes(message.intent_id)),
        #(cbor.Text("goal_id"), cbor.Text(message.goal_id)),
        #(cbor.Text("fencing_token"), cbor.Uint(message.fencing_token)),
        #(cbor.Text("idempotency_key"), cbor.Text(message.idempotency_key)),
        #(cbor.Text("idempotent"), cbor.Bool(message.idempotent)),
        #(cbor.Text("touches_data"), cbor.Bool(message.touches_data)),
        #(cbor.Text("verb"), cbor.Text(message.verb)),
        #(cbor.Text("target"), cbor.Text(message.target)),
        #(cbor.Text("args"), cbor.Bytes(message.args)),
        #(cbor.Text("deadline"), cbor.Uint(message.deadline)),
        #(cbor.Text("saga"), encode_saga(message.saga)),
      ]),
    ),
  )
}

/// Summary: encodes one closed ACK/result/failure/uncertain/rejected response as deterministic CBOR.
/// 将一个封闭的 ACK/result/failure/uncertain/rejected 响应编码为确定性 CBOR。
/// Returns: exact response bytes; result payloads are copied without interpretation.
/// 返回响应字节；结果载荷原样复制，不作解释。
/// Errors: rejects identifiers not exactly 16 bytes long.
/// 拒绝长度不是恰好 16 字节的标识。
pub fn encode_response(
  response: IntentResponse,
) -> Result(BitArray, IntentError) {
  let #(intent_id, entries) = case response {
    ResponseAck(intent_id:) -> #(intent_id, [
      #(cbor.Text("intent_id"), cbor.Bytes(intent_id)),
      #(cbor.Text("status"), cbor.Text("ack")),
    ])
    ResponseResult(intent_id:, result:) -> #(intent_id, [
      #(cbor.Text("intent_id"), cbor.Bytes(intent_id)),
      #(cbor.Text("status"), cbor.Text("result")),
      #(cbor.Text("result"), cbor.Bytes(result)),
    ])
    ResponseDataResult(intent_id:, result:, snapshot_id:) -> #(intent_id, [
      #(cbor.Text("intent_id"), cbor.Bytes(intent_id)),
      #(cbor.Text("status"), cbor.Text("result")),
      #(cbor.Text("result"), cbor.Bytes(result)),
      #(cbor.Text("snapshot_id"), cbor.Text(snapshot_id)),
    ])
    ResponseFailure(intent_id:, error:) -> #(intent_id, [
      #(cbor.Text("intent_id"), cbor.Bytes(intent_id)),
      #(cbor.Text("status"), cbor.Text("failure")),
      #(cbor.Text("error"), encode_execution_error(error)),
    ])
    ResponseUncertain(intent_id:, reason:) -> #(intent_id, [
      #(cbor.Text("intent_id"), cbor.Bytes(intent_id)),
      #(cbor.Text("status"), cbor.Text("uncertain")),
      #(cbor.Text("reason"), cbor.Text(reason)),
    ])
    ResponseRejected(intent_id:, reason:) -> #(intent_id, [
      #(cbor.Text("intent_id"), cbor.Bytes(intent_id)),
      #(cbor.Text("status"), cbor.Text("rejected")),
      #(cbor.Text("reason"), cbor.Text(reason)),
    ])
  }
  use Nil <- result.try(validate_identifier(intent_id))
  use Nil <- result.try(case response {
    ResponseFailure(error: ExecutionError(code: "", ..), ..) ->
      Error(InvalidField(name: "error.code"))
    ResponseDataResult(snapshot_id:, ..) ->
      case is_canonical_ulid(snapshot_id) {
        True -> Ok(Nil)
        False -> Error(InvalidField(name: "snapshot_id"))
      }
    _ -> Ok(Nil)
  })
  Ok(cbor.encode(cbor.Map(entries)))
}

type IntentFields {
  IntentFields(
    intent_id: Option(BitArray),
    goal_id: Option(String),
    fencing_token: Option(Int),
    idempotency_key: Option(String),
    idempotent: Option(Bool),
    touches_data: Option(Bool),
    verb: Option(String),
    target: Option(String),
    args: Option(BitArray),
    deadline: Option(Int),
    saga: Option(Saga),
  )
}

/// Summary: decodes exactly one deterministic-CBOR Intent map.
/// 解码恰好一个确定性 CBOR Intent map。
/// Errors: rejects malformed CBOR, absent or unknown fields, wrong types, invalid ULID
/// lengths, out-of-range saga values, and empty compensation lists.
/// 拒绝非法 CBOR、缺失或未知字段、错误类型、非法 ULID 长度、越界 saga 值及空补偿列表。
pub fn decode(bytes: BitArray) -> Result(Intent, IntentError) {
  use value <- result.try(cbor.decode(bytes) |> result.map_error(CborError))
  case value {
    cbor.Map(entries) -> {
      use fields <- result.try(list.try_fold(
        entries,
        IntentFields(
          None,
          None,
          None,
          None,
          None,
          None,
          None,
          None,
          None,
          None,
          None,
        ),
        intent_field,
      ))
      use intent_id <- result.try(required(fields.intent_id, "intent_id"))
      use goal_id <- result.try(required(fields.goal_id, "goal_id"))
      use fencing_token <- result.try(required(
        fields.fencing_token,
        "fencing_token",
      ))
      use idempotency_key <- result.try(required(
        fields.idempotency_key,
        "idempotency_key",
      ))
      use verb <- result.try(required(fields.verb, "verb"))
      use target <- result.try(required(fields.target, "target"))
      use args <- result.try(required(fields.args, "args"))
      use deadline <- result.try(required(fields.deadline, "deadline"))
      use saga <- result.try(required(fields.saga, "saga"))
      Ok(Intent(
        intent_id:,
        goal_id:,
        fencing_token:,
        idempotency_key:,
        idempotent: option.unwrap(fields.idempotent, False),
        touches_data: option.unwrap(fields.touches_data, False),
        verb:,
        target:,
        args:,
        deadline:,
        saga:,
      ))
    }
    _ -> Error(ExpectedMap)
  }
}

type ResponseFields {
  ResponseFields(
    intent_id: Option(BitArray),
    status: Option(String),
    result: Option(BitArray),
    snapshot_id: Option(String),
    reason: Option(String),
    error: Option(ExecutionError),
  )
}

/// Summary: decodes one response and binds payload rules to its status discriminator.
/// 解码一个响应，并按 status 判别值绑定载荷规则。
/// Errors: rejects unknown statuses, missing or unknown fields, wrong types, invalid ULID
/// lengths, ACK payloads, and mixed result/failure/uncertain/rejected payloads.
/// 拒绝未知状态、缺失或未知字段、错误类型、非法 ULID 长度、ACK 载荷及混合响应载荷。
pub fn decode_response(bytes: BitArray) -> Result(IntentResponse, IntentError) {
  use value <- result.try(cbor.decode(bytes) |> result.map_error(CborError))
  case value {
    cbor.Map(entries) -> {
      use fields <- result.try(list.try_fold(
        entries,
        ResponseFields(None, None, None, None, None, None),
        response_field,
      ))
      use intent_id <- result.try(required(fields.intent_id, "intent_id"))
      use status <- result.try(required(fields.status, "status"))
      case status {
        "ack" ->
          case fields.result, fields.snapshot_id, fields.reason, fields.error {
            None, None, None, None -> Ok(ResponseAck(intent_id:))
            _, _, _, _ -> Error(InvalidField(name: "ack payload"))
          }
        "result" ->
          case fields.result, fields.snapshot_id, fields.reason, fields.error {
            Some(result), None, None, None ->
              Ok(ResponseResult(intent_id:, result:))
            Some(result), Some(snapshot_id), None, None ->
              case is_canonical_ulid(snapshot_id) {
                True ->
                  Ok(ResponseDataResult(intent_id:, result:, snapshot_id:))
                False -> Error(InvalidField(name: "snapshot_id"))
              }
            None, None, None, None -> Error(MissingField(name: "result"))
            _, _, _, _ -> Error(InvalidField(name: "result payload"))
          }
        "failure" ->
          case fields.result, fields.snapshot_id, fields.reason, fields.error {
            None, None, None, Some(error) ->
              Ok(ResponseFailure(intent_id:, error:))
            None, None, None, None -> Error(MissingField(name: "error"))
            _, _, _, _ -> Error(InvalidField(name: "failure payload"))
          }
        "uncertain" ->
          case fields.result, fields.snapshot_id, fields.reason, fields.error {
            None, None, Some(reason), None ->
              Ok(ResponseUncertain(intent_id:, reason:))
            None, None, None, None -> Error(MissingField(name: "reason"))
            _, _, _, _ -> Error(InvalidField(name: "uncertain payload"))
          }
        "rejected" ->
          case fields.result, fields.snapshot_id, fields.reason, fields.error {
            None, None, Some(reason), None ->
              Ok(ResponseRejected(intent_id:, reason:))
            None, None, None, None -> Error(MissingField(name: "reason"))
            _, _, _, _ -> Error(InvalidField(name: "rejected payload"))
          }
        _ -> Error(InvalidField(name: "status"))
      }
    }
    _ -> Error(ExpectedMap)
  }
}

fn intent_field(
  fields: IntentFields,
  entry: #(cbor.Value, cbor.Value),
) -> Result(IntentFields, IntentError) {
  case entry {
    #(cbor.Text("intent_id"), value) -> {
      use parsed <- result.try(parse_identifier(value))
      Ok(IntentFields(..fields, intent_id: Some(parsed)))
    }
    #(cbor.Text("goal_id"), value) -> {
      use parsed <- result.try(parse_text(value, "goal_id"))
      Ok(IntentFields(..fields, goal_id: Some(parsed)))
    }
    #(cbor.Text("fencing_token"), value) -> {
      use parsed <- result.try(parse_uint(value, "fencing_token"))
      Ok(IntentFields(..fields, fencing_token: Some(parsed)))
    }
    #(cbor.Text("idempotency_key"), value) -> {
      use parsed <- result.try(parse_text(value, "idempotency_key"))
      Ok(IntentFields(..fields, idempotency_key: Some(parsed)))
    }
    #(cbor.Text("idempotent"), value) -> {
      use parsed <- result.try(parse_bool(value, "idempotent"))
      Ok(IntentFields(..fields, idempotent: Some(parsed)))
    }
    #(cbor.Text("touches_data"), value) -> {
      use parsed <- result.try(parse_bool(value, "touches_data"))
      Ok(IntentFields(..fields, touches_data: Some(parsed)))
    }
    #(cbor.Text("verb"), value) -> {
      use parsed <- result.try(parse_text(value, "verb"))
      Ok(IntentFields(..fields, verb: Some(parsed)))
    }
    #(cbor.Text("target"), value) -> {
      use parsed <- result.try(parse_text(value, "target"))
      Ok(IntentFields(..fields, target: Some(parsed)))
    }
    #(cbor.Text("args"), value) -> {
      use parsed <- result.try(parse_bytes(value, "args"))
      Ok(IntentFields(..fields, args: Some(parsed)))
    }
    #(cbor.Text("deadline"), value) -> {
      use parsed <- result.try(parse_uint(value, "deadline"))
      Ok(IntentFields(..fields, deadline: Some(parsed)))
    }
    #(cbor.Text("saga"), value) -> {
      use parsed <- result.try(decode_saga(value))
      Ok(IntentFields(..fields, saga: Some(parsed)))
    }
    #(cbor.Text(_), _) -> Error(InvalidField(name: "unknown field"))
    _ -> Error(InvalidField(name: "field name must be text"))
  }
}

fn response_field(
  fields: ResponseFields,
  entry: #(cbor.Value, cbor.Value),
) -> Result(ResponseFields, IntentError) {
  case entry {
    #(cbor.Text("intent_id"), value) -> {
      use parsed <- result.try(parse_identifier(value))
      Ok(ResponseFields(..fields, intent_id: Some(parsed)))
    }
    #(cbor.Text("status"), value) -> {
      use parsed <- result.try(parse_text(value, "status"))
      Ok(ResponseFields(..fields, status: Some(parsed)))
    }
    #(cbor.Text("result"), value) -> {
      use parsed <- result.try(parse_bytes(value, "result"))
      Ok(ResponseFields(..fields, result: Some(parsed)))
    }
    #(cbor.Text("snapshot_id"), value) -> {
      use parsed <- result.try(parse_text(value, "snapshot_id"))
      Ok(ResponseFields(..fields, snapshot_id: Some(parsed)))
    }
    #(cbor.Text("reason"), value) -> {
      use parsed <- result.try(parse_text(value, "reason"))
      Ok(ResponseFields(..fields, reason: Some(parsed)))
    }
    #(cbor.Text("error"), value) -> {
      use parsed <- result.try(decode_execution_error(value))
      Ok(ResponseFields(..fields, error: Some(parsed)))
    }
    #(cbor.Text(_), _) -> Error(InvalidField(name: "unknown field"))
    _ -> Error(InvalidField(name: "field name must be text"))
  }
}

fn is_canonical_ulid(value: String) -> Bool {
  string.length(value) == 26
  && case string.first(value) {
    Ok(first) -> string.contains("01234567", first)
    Error(Nil) -> False
  }
  && value
  |> string.to_graphemes
  |> list.all(fn(character) {
    string.contains("0123456789ABCDEFGHJKMNPQRSTVWXYZ", character)
  })
}

fn required(value: Option(a), name: String) -> Result(a, IntentError) {
  case value {
    Some(value) -> Ok(value)
    None -> Error(MissingField(name:))
  }
}

fn parse_identifier(value: cbor.Value) -> Result(BitArray, IntentError) {
  case value {
    cbor.Bytes(bytes) ->
      case bit_array.byte_size(bytes) {
        16 -> Ok(bytes)
        _ -> Error(InvalidField(name: "intent_id"))
      }
    _ -> Error(InvalidField(name: "intent_id"))
  }
}

fn parse_text(value: cbor.Value, name: String) -> Result(String, IntentError) {
  case value {
    cbor.Text(text) -> Ok(text)
    _ -> Error(InvalidField(name:))
  }
}

fn parse_uint(value: cbor.Value, name: String) -> Result(Int, IntentError) {
  case value {
    cbor.Uint(number) -> Ok(number)
    _ -> Error(InvalidField(name:))
  }
}

fn parse_bool(value: cbor.Value, name: String) -> Result(Bool, IntentError) {
  case value {
    cbor.Bool(boolean) -> Ok(boolean)
    _ -> Error(InvalidField(name:))
  }
}

fn parse_bytes(
  value: cbor.Value,
  name: String,
) -> Result(BitArray, IntentError) {
  case value {
    cbor.Bytes(bytes) -> Ok(bytes)
    _ -> Error(InvalidField(name:))
  }
}

fn encode_execution_error(error: ExecutionError) -> cbor.Value {
  cbor.Map([
    #(cbor.Text("code"), cbor.Text(error.code)),
    #(cbor.Text("message"), cbor.Text(error.message)),
  ])
}

fn decode_execution_error(
  value: cbor.Value,
) -> Result(ExecutionError, IntentError) {
  case value {
    cbor.Map([
      #(cbor.Text("code"), cbor.Text(code)),
      #(cbor.Text("message"), cbor.Text(message)),
    ]) ->
      case code {
        "" -> Error(InvalidField(name: "error.code"))
        _ -> Ok(ExecutionError(code:, message:))
      }
    _ -> Error(InvalidField(name: "error"))
  }
}

fn encode_saga(saga: Saga) -> cbor.Value {
  cbor.Map([
    #(cbor.Text("step"), cbor.Uint(saga.step)),
    #(
      cbor.Text("compensation"),
      cbor.Array(list.map(saga.compensation, cbor.Text)),
    ),
  ])
}

fn decode_saga(value: cbor.Value) -> Result(Saga, IntentError) {
  case value {
    cbor.Map(entries) -> decode_saga_fields(entries, None, None)
    _ -> Error(InvalidField(name: "saga"))
  }
}

fn decode_saga_fields(
  entries: List(#(cbor.Value, cbor.Value)),
  step: Option(Int),
  compensation: Option(List(String)),
) -> Result(Saga, IntentError) {
  case entries {
    [] ->
      case step, compensation {
        Some(step), Some(compensation) -> Ok(Saga(step:, compensation:))
        None, _ -> Error(MissingField(name: "step"))
        _, None -> Error(MissingField(name: "compensation"))
      }
    [entry, ..rest] ->
      case entry {
        #(cbor.Text("step"), value) -> {
          use parsed <- result.try(parse_uint(value, "step"))
          decode_saga_fields(rest, Some(parsed), compensation)
        }
        #(cbor.Text("compensation"), value) -> {
          use parsed <- result.try(parse_compensation(value))
          decode_saga_fields(rest, step, Some(parsed))
        }
        #(cbor.Text(_), _) -> Error(InvalidField(name: "unknown field"))
        _ -> Error(InvalidField(name: "field name must be text"))
      }
  }
}

fn parse_compensation(value: cbor.Value) -> Result(List(String), IntentError) {
  case value {
    cbor.Array([]) -> Error(EmptyCompensation)
    cbor.Array(items) ->
      list.try_map(items, fn(item) { parse_text(item, "compensation") })
    _ -> Error(InvalidField(name: "compensation"))
  }
}

fn validate_intent(message: Intent) -> Result(Nil, IntentError) {
  use Nil <- result.try(validate_identifier(message.intent_id))
  use Nil <- result.try(validate_uint(message.fencing_token, "fencing_token"))
  use Nil <- result.try(validate_uint(message.deadline, "deadline"))
  use Nil <- result.try(validate_uint(message.saga.step, "step"))
  case message.saga.compensation {
    [] -> Error(EmptyCompensation)
    _ -> Ok(Nil)
  }
}

fn validate_identifier(intent_id: BitArray) -> Result(Nil, IntentError) {
  case bit_array.byte_size(intent_id) {
    16 -> Ok(Nil)
    _ -> Error(InvalidField(name: "intent_id"))
  }
}

fn validate_uint(value: Int, name: String) -> Result(Nil, IntentError) {
  case value >= 0 && value <= 0xFFFF_FFFF_FFFF_FFFF {
    True -> Ok(Nil)
    False -> Error(InvalidField(name:))
  }
}
