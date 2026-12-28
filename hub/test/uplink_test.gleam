//// Shared uplink vectors and strict direction/shape rejection.
//// 共享 uplink 向量以及严格的方向与结构拒绝。

import cbor_gleam as cbor
import cbor_vectors
import gleam/dynamic/decode.{type Decoder}
import gleam/json
import intent
import simplifile
import uplink

type ScalarVector {
  ScalarVector(value: Int, hex: String)
}

type GrantVector {
  GrantVector(fencing_token: Int, expires_at: Int, hex: String)
}

type NestedVector {
  NestedVector(nested_hex: String, hex: String)
}

type EventVector {
  EventVector(executor: String, event: String, reason: String, hex: String)
}

fn load(path: String, decoder: Decoder(a)) -> a {
  let assert Ok(text) =
    simplifile.read(cbor_vectors.uplink_vector_dir <> "/" <> path)
  let assert Ok(vector) = json.parse(text, decoder)
  vector
}

fn scalar_vector(field: String) -> Decoder(ScalarVector) {
  use value <- decode.field(
    "decoded",
    decode.field(field, decode.int, decode.success),
  )
  use hex <- decode.field("hex", decode.string)
  decode.success(ScalarVector(value:, hex:))
}

fn grant_vector() -> Decoder(GrantVector) {
  use decoded <- decode.field("decoded", {
    use fencing_token <- decode.field("fencing_token", decode.int)
    use expires_at <- decode.field("expires_at", decode.int)
    decode.success(#(fencing_token, expires_at))
  })
  use hex <- decode.field("hex", decode.string)
  decode.success(GrantVector(
    fencing_token: decoded.0,
    expires_at: decoded.1,
    hex:,
  ))
}

fn nested_vector() -> Decoder(NestedVector) {
  use nested_hex <- decode.field("nested_hex", decode.string)
  use hex <- decode.field("hex", decode.string)
  decode.success(NestedVector(nested_hex:, hex:))
}

fn event_vector() -> Decoder(EventVector) {
  use decoded <- decode.field("decoded", {
    use executor <- decode.field("executor", decode.string)
    use event <- decode.field("event", decode.string)
    use reason <- decode.field("reason", decode.string)
    decode.success(#(executor, event, reason))
  })
  use hex <- decode.field("hex", decode.string)
  decode.success(EventVector(
    executor: decoded.0,
    event: decoded.1,
    reason: decoded.2,
    hex:,
  ))
}

pub fn uplink_shared_vectors_when_encoded_match_hex_and_round_trip_test() {
  let request = load("lease-request.json", scalar_vector("ttl_ms"))
  let request_message = uplink.LeaseRequest(ttl_ms: request.value)
  let assert Ok(request_expected) = cbor_vectors.hex_decode(request.hex)
  assert uplink.encode_agent(request_message) == Ok(request_expected)
  assert uplink.decode_agent(request_expected) == Ok(request_message)

  let grant = load("lease-grant.json", grant_vector())
  let grant_message =
    uplink.LeaseGrant(
      fencing_token: grant.fencing_token,
      expires_at: grant.expires_at,
    )
  let assert Ok(grant_expected) = cbor_vectors.hex_decode(grant.hex)
  assert uplink.encode_hub(grant_message) == Ok(grant_expected)
  assert uplink.decode_hub(grant_expected) == Ok(grant_message)

  let work_order = load("intent.json", nested_vector())
  let assert Ok(nested_intent) = cbor_vectors.hex_decode(work_order.nested_hex)
  let assert Ok(decoded_intent) = intent.decode(nested_intent)
  let intent_message = uplink.HubIntent(decoded_intent)
  let assert Ok(intent_expected) = cbor_vectors.hex_decode(work_order.hex)
  assert uplink.encode_hub(intent_message) == Ok(intent_expected)
  assert uplink.decode_hub(intent_expected) == Ok(intent_message)

  let response = load("intent-response.json", nested_vector())
  let assert Ok(nested_response) = cbor_vectors.hex_decode(response.nested_hex)
  let assert Ok(decoded_response) = intent.decode_response(nested_response)
  let response_message = uplink.AgentResponse(decoded_response)
  let assert Ok(response_expected) = cbor_vectors.hex_decode(response.hex)
  assert uplink.encode_agent(response_message) == Ok(response_expected)
  assert uplink.decode_agent(response_expected) == Ok(response_message)

  let event = load("executor-event.json", event_vector())
  assert event.event == "registration_rejected"
  let event_message =
    uplink.AgentExecutorEvent(uplink.ExecutorEvent(
      executor: event.executor,
      event: uplink.RegistrationRejected,
      reason: event.reason,
    ))
  let assert Ok(event_expected) = cbor_vectors.hex_decode(event.hex)
  assert uplink.encode_agent(event_message) == Ok(event_expected)
  assert uplink.decode_agent(event_expected) == Ok(event_message)

  let oom = load("executor-event-oom.json", event_vector())
  assert oom.event == "oom_killed"
  let oom_message =
    uplink.AgentExecutorEvent(uplink.ExecutorEvent(
      executor: oom.executor,
      event: uplink.OomKilled,
      reason: oom.reason,
    ))
  let assert Ok(oom_expected) = cbor_vectors.hex_decode(oom.hex)
  assert uplink.encode_agent(oom_message) == Ok(oom_expected)
  assert uplink.decode_agent(oom_expected) == Ok(oom_message)
}

pub fn uplink_decode_when_direction_is_reversed_rejects_test() {
  let assert Ok(request) =
    uplink.encode_agent(uplink.LeaseRequest(ttl_ms: 5000))
  let assert Ok(response) =
    uplink.encode_agent(uplink.AgentResponse(intent.ResponseAck(<<0:128>>)))
  assert uplink.decode_hub(request)
    == Error(uplink.InvalidField("hub message direction"))
  assert uplink.decode_hub(response)
    == Error(uplink.InvalidField("hub message direction"))
}

pub fn uplink_decode_when_closed_shape_has_extra_fields_rejects_test() {
  let assert Ok(request) =
    uplink.encode_agent(uplink.LeaseRequest(ttl_ms: 5000))
  let assert Ok(cbor.Map(entries)) = cbor.decode(request)
  let modified =
    cbor.encode(cbor.Map([#(cbor.Text("intent"), cbor.Bytes(<<>>)), ..entries]))
  assert uplink.decode_agent(modified)
    == Error(uplink.InvalidField("message shape"))
}

pub fn uplink_decode_when_type_is_unknown_rejects_test() {
  let encoded =
    cbor.encode(cbor.Map([#(cbor.Text("type"), cbor.Text("internal"))]))
  assert uplink.decode_agent(encoded) == Error(uplink.InvalidField("type"))
}
