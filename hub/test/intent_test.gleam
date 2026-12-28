//// Shared Intent and response vectors with strict dual-side message checks.
//// 共享 Intent 与响应向量，以及严格的双端消息检查。

import cbor_gleam as cbor
import cbor_vectors
import gleam/bit_array
import gleam/dynamic/decode.{type Decoder}
import gleam/json
import gleam/list
import gleam/string
import intent
import simplifile

type IntentVector {
  IntentVector(decoded: intent.Intent, hex: String)
}

type RawIntent {
  RawIntent(
    intent_id: String,
    goal_id: String,
    fencing_token: Int,
    idempotency_key: String,
    idempotent: Bool,
    touches_data: Bool,
    verb: String,
    target: String,
    args: String,
    deadline: Int,
    saga: intent.Saga,
  )
}

type AckVector {
  AckVector(intent_id: String, status: String, hex: String)
}

type ResultVector {
  ResultVector(
    intent_id: String,
    status: String,
    result_hex: String,
    hex: String,
  )
}

type ReasonVector {
  ReasonVector(intent_id: String, status: String, reason: String, hex: String)
}

type FailureVector {
  FailureVector(
    intent_id: String,
    status: String,
    code: String,
    message: String,
    hex: String,
  )
}

const crockford_alphabet = [
  "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "A", "B", "C", "D", "E", "F",
  "G", "H", "J", "K", "M", "N", "P", "Q", "R", "S", "T", "V", "W", "X", "Y", "Z",
]

fn ulid_bytes(text: String) -> BitArray {
  let characters = string.to_graphemes(text)
  assert list.length(characters) == 26
  let value =
    list.fold(characters, 0, fn(acc, character) {
      let assert Ok(#(_, digit)) =
        crockford_alphabet
        |> list.index_map(fn(candidate, index) { #(candidate, index) })
        |> list.find(fn(pair) { pair.0 == character })
      acc * 32 + digit
    })
  <<value:128>>
}

fn saga_decoder() -> Decoder(intent.Saga) {
  use step <- decode.field("step", decode.int)
  use compensation <- decode.field("compensation", decode.list(decode.string))
  decode.success(intent.Saga(step:, compensation:))
}

fn raw_intent_decoder() -> Decoder(RawIntent) {
  use intent_id <- decode.field("intent_id", decode.string)
  use goal_id <- decode.field("goal_id", decode.string)
  use fencing_token <- decode.field("fencing_token", decode.int)
  use idempotency_key <- decode.field("idempotency_key", decode.string)
  use idempotent <- decode.field("idempotent", decode.bool)
  use touches_data <- decode.field("touches_data", decode.bool)
  use verb <- decode.field("verb", decode.string)
  use target <- decode.field("target", decode.string)
  use args_hex <- decode.field(
    "args",
    decode.field("$bytes", decode.string, decode.success),
  )
  use deadline <- decode.field("deadline", decode.int)
  use saga <- decode.field("saga", saga_decoder())
  decode.success(RawIntent(
    intent_id:,
    goal_id:,
    fencing_token:,
    idempotency_key:,
    idempotent:,
    touches_data:,
    verb:,
    target:,
    args: args_hex,
    deadline:,
    saga:,
  ))
}

fn intent_vector_decoder() -> Decoder(IntentVector) {
  use raw <- decode.field("decoded", raw_intent_decoder())
  use hex <- decode.field("hex", decode.string)
  let intent_id = ulid_bytes(raw.intent_id)
  let assert Ok(args) = cbor_vectors.hex_decode(raw.args)
  decode.success(IntentVector(
    decoded: intent.Intent(
      intent_id:,
      goal_id: raw.goal_id,
      fencing_token: raw.fencing_token,
      idempotency_key: raw.idempotency_key,
      idempotent: raw.idempotent,
      touches_data: raw.touches_data,
      verb: raw.verb,
      target: raw.target,
      args:,
      deadline: raw.deadline,
      saga: raw.saga,
    ),
    hex:,
  ))
}

fn load_intent_vectors() -> List(IntentVector) {
  let assert Ok(names) =
    simplifile.read_directory(cbor_vectors.intent_vector_dir)
  names
  |> list.filter(fn(name) {
    string.ends_with(name, ".json") && !string.starts_with(name, "response-")
  })
  |> list.sort(string.compare)
  |> list.map(fn(name) {
    let path = cbor_vectors.intent_vector_dir <> "/" <> name
    let assert Ok(text) = simplifile.read(path)
    let assert Ok(vector) = json.parse(text, intent_vector_decoder())
    vector
  })
}

pub fn intent_shared_vectors_when_encoded_match_hex_and_round_trip_test() {
  let vectors = load_intent_vectors()
  assert list.length(vectors) >= 10
  list.each(vectors, fn(vector) {
    let assert Ok(expected) = cbor_vectors.hex_decode(vector.hex)
    let assert Ok(encoded) = intent.encode(vector.decoded)
    assert cbor_vectors.hex_encode(encoded) == vector.hex
    assert encoded == expected
    assert intent.decode(expected) == Ok(vector.decoded)
  })
}

fn ack_vector_decoder() -> Decoder(AckVector) {
  use decoded <- decode.field("decoded", {
    use intent_id <- decode.field("intent_id", decode.string)
    use status <- decode.field("status", decode.string)
    decode.success(#(intent_id, status))
  })
  use hex <- decode.field("hex", decode.string)
  decode.success(AckVector(intent_id: decoded.0, status: decoded.1, hex:))
}

fn result_vector_decoder() -> Decoder(ResultVector) {
  use decoded <- decode.field("decoded", {
    use intent_id <- decode.field("intent_id", decode.string)
    use status <- decode.field("status", decode.string)
    use result_hex <- decode.field(
      "result",
      decode.field("$bytes", decode.string, decode.success),
    )
    decode.success(#(intent_id, status, result_hex))
  })
  use hex <- decode.field("hex", decode.string)
  decode.success(ResultVector(
    intent_id: decoded.0,
    status: decoded.1,
    result_hex: decoded.2,
    hex:,
  ))
}

fn reason_vector_decoder() -> Decoder(ReasonVector) {
  use decoded <- decode.field("decoded", {
    use intent_id <- decode.field("intent_id", decode.string)
    use status <- decode.field("status", decode.string)
    use reason <- decode.field("reason", decode.string)
    decode.success(#(intent_id, status, reason))
  })
  use hex <- decode.field("hex", decode.string)
  decode.success(ReasonVector(
    intent_id: decoded.0,
    status: decoded.1,
    reason: decoded.2,
    hex:,
  ))
}

fn failure_vector_decoder() -> Decoder(FailureVector) {
  use decoded <- decode.field("decoded", {
    use intent_id <- decode.field("intent_id", decode.string)
    use status <- decode.field("status", decode.string)
    use code <- decode.field(
      "error",
      decode.field("code", decode.string, decode.success),
    )
    use message <- decode.field(
      "error",
      decode.field("message", decode.string, decode.success),
    )
    decode.success(#(intent_id, status, code, message))
  })
  use hex <- decode.field("hex", decode.string)
  decode.success(FailureVector(
    intent_id: decoded.0,
    status: decoded.1,
    code: decoded.2,
    message: decoded.3,
    hex:,
  ))
}

fn load_vector(path: String, decoder: Decoder(a)) -> a {
  let assert Ok(text) =
    simplifile.read(cbor_vectors.intent_vector_dir <> "/" <> path)
  let assert Ok(vector) = json.parse(text, decoder)
  vector
}

pub fn response_shared_vectors_when_encoded_match_hex_and_round_trip_test() {
  let ack = load_vector("response-ack.json", ack_vector_decoder())
  assert ack.status == "ack"
  let ack_id = ulid_bytes(ack.intent_id)
  let assert Ok(ack_expected) = cbor_vectors.hex_decode(ack.hex)
  let ack_response = intent.ResponseAck(intent_id: ack_id)
  let assert Ok(ack_encoded) = intent.encode_response(ack_response)
  assert ack_encoded == ack_expected
  assert intent.decode_response(ack_expected) == Ok(ack_response)

  let result = load_vector("response-result.json", result_vector_decoder())
  assert result.status == "result"
  let result_id = ulid_bytes(result.intent_id)
  let assert Ok(result_bytes) = cbor_vectors.hex_decode(result.result_hex)
  let assert Ok(result_expected) = cbor_vectors.hex_decode(result.hex)
  let result_response =
    intent.ResponseResult(intent_id: result_id, result: result_bytes)
  let assert Ok(result_encoded) = intent.encode_response(result_response)
  assert result_encoded == result_expected
  assert intent.decode_response(result_expected) == Ok(result_response)

  let failure = load_vector("response-failure.json", failure_vector_decoder())
  assert failure.status == "failure"
  let failure_id = ulid_bytes(failure.intent_id)
  let assert Ok(failure_expected) = cbor_vectors.hex_decode(failure.hex)
  let failure_response =
    intent.ResponseFailure(
      intent_id: failure_id,
      error: intent.ExecutionError(code: failure.code, message: failure.message),
    )
  let assert Ok(failure_encoded) = intent.encode_response(failure_response)
  assert failure_encoded == failure_expected
  assert intent.decode_response(failure_expected) == Ok(failure_response)

  let uncertain =
    load_vector("response-uncertain.json", reason_vector_decoder())
  assert uncertain.status == "uncertain"
  let uncertain_id = ulid_bytes(uncertain.intent_id)
  let assert Ok(uncertain_expected) = cbor_vectors.hex_decode(uncertain.hex)
  let uncertain_response =
    intent.ResponseUncertain(intent_id: uncertain_id, reason: uncertain.reason)
  let assert Ok(uncertain_encoded) = intent.encode_response(uncertain_response)
  assert uncertain_encoded == uncertain_expected
  assert intent.decode_response(uncertain_expected) == Ok(uncertain_response)

  let rejected = load_vector("response-rejected.json", reason_vector_decoder())
  assert rejected.status == "rejected"
  let rejected_id = ulid_bytes(rejected.intent_id)
  let assert Ok(rejected_expected) = cbor_vectors.hex_decode(rejected.hex)
  let rejected_response =
    intent.ResponseRejected(intent_id: rejected_id, reason: rejected.reason)
  let assert Ok(rejected_encoded) = intent.encode_response(rejected_response)
  assert rejected_encoded == rejected_expected
  assert intent.decode_response(rejected_expected) == Ok(rejected_response)
}

pub fn data_response_when_snapshot_is_canonical_round_trips_and_rejects_lowercase_test() {
  let intent_id = ulid_bytes("01ARZ3NDEKTSV4RRFFQ69G5FAV")
  let response =
    intent.ResponseDataResult(
      intent_id:,
      result: <<0xa0>>,
      snapshot_id: "01ARZ3NDEKTSV4RRFFQ69G5FAV",
    )
  let assert Ok(encoded) = intent.encode_response(response)
  assert intent.decode_response(encoded) == Ok(response)
  let invalid =
    intent.ResponseDataResult(
      intent_id:,
      result: <<0xa0>>,
      snapshot_id: "01arz3ndektsv4rrffq69g5fav",
    )
  assert intent.encode_response(invalid)
    == Error(intent.InvalidField(name: "snapshot_id"))
}

fn minimal_intent() -> intent.Intent {
  intent.Intent(
    intent_id: <<1, 0:120>>,
    goal_id: "goal",
    fencing_token: 1,
    idempotency_key: "key",
    idempotent: True,
    touches_data: False,
    verb: "deploy",
    target: "/svc/web",
    args: <<>>,
    deadline: 10,
    saga: intent.Saga(step: 0, compensation: ["rollback"]),
  )
}

pub fn intent_encode_when_compensation_is_empty_rejects_test() {
  let invalid =
    intent.Intent(
      ..minimal_intent(),
      saga: intent.Saga(step: 0, compensation: []),
    )
  assert intent.encode(invalid) == Error(intent.EmptyCompensation)
}

pub fn intent_encode_when_uint_is_out_of_range_rejects_test() {
  let invalid = intent.Intent(..minimal_intent(), deadline: -1)
  assert intent.encode(invalid) == Error(intent.InvalidField(name: "deadline"))
}

pub fn intent_decode_when_legacy_idempotent_is_absent_defaults_to_false_test() {
  let assert Ok(encoded) = intent.encode(minimal_intent())
  let assert Ok(cbor.Map(entries)) = cbor.decode(encoded)
  let entries =
    list.filter(entries, fn(entry) { entry.0 != cbor.Text("idempotent") })
  let assert Ok(decoded) = intent.decode(cbor.encode(cbor.Map(entries)))
  assert decoded.idempotent == False
}

pub fn intent_decode_when_legacy_touches_data_is_absent_defaults_to_false_test() {
  let assert Ok(encoded) = intent.encode(minimal_intent())
  let assert Ok(cbor.Map(entries)) = cbor.decode(encoded)
  let entries =
    list.filter(entries, fn(entry) { entry.0 != cbor.Text("touches_data") })
  let assert Ok(decoded) = intent.decode(cbor.encode(cbor.Map(entries)))
  assert decoded.touches_data == False
}

pub fn intent_decode_when_field_is_unknown_rejects_test() {
  let assert Ok(encoded) = intent.encode(minimal_intent())
  let assert Ok(cbor.Map(entries)) = cbor.decode(encoded)
  let modified =
    cbor.encode(cbor.Map([#(cbor.Text("internal"), cbor.Null), ..entries]))
  assert intent.decode(modified)
    == Error(intent.InvalidField(name: "unknown field"))
}

pub fn intent_decode_when_identifier_has_wrong_length_rejects_test() {
  let assert Ok(encoded) = intent.encode(minimal_intent())
  let assert Ok(cbor.Map(entries)) = cbor.decode(encoded)
  let entries =
    list.map(entries, fn(entry) {
      case entry.0 {
        cbor.Text("intent_id") -> #(entry.0, cbor.Bytes(<<0:120>>))
        _ -> entry
      }
    })
  let modified = cbor.encode(cbor.Map(entries))
  assert intent.decode(modified)
    == Error(intent.InvalidField(name: "intent_id"))
}

pub fn response_decode_when_variant_payload_does_not_match_rejects_test() {
  let identifier = cbor.Bytes(<<0:128>>)
  let ack_with_result =
    cbor.encode(
      cbor.Map([
        #(cbor.Text("intent_id"), identifier),
        #(cbor.Text("status"), cbor.Text("ack")),
        #(cbor.Text("result"), cbor.Bytes(<<>>)),
      ]),
    )
  assert intent.decode_response(ack_with_result)
    == Error(intent.InvalidField(name: "ack payload"))

  let result_without_payload =
    cbor.encode(
      cbor.Map([
        #(cbor.Text("intent_id"), identifier),
        #(cbor.Text("status"), cbor.Text("result")),
      ]),
    )
  assert intent.decode_response(result_without_payload)
    == Error(intent.MissingField(name: "result"))
}

pub fn intent_decode_when_top_level_is_not_map_rejects_test() {
  assert intent.decode(cbor.encode(cbor.Array([]))) == Error(intent.ExpectedMap)
  assert intent.decode_response(cbor.encode(cbor.Array([])))
    == Error(intent.ExpectedMap)
}

pub fn intent_identifier_when_constructed_has_expected_byte_size_test() {
  assert bit_array.byte_size(minimal_intent().intent_id) == 16
}
