import cbor
import executor_vectors
import gleam/list
import protocol.{
  type ExecutorMessage, FrameTooLarge, Health, Invoke, LengthMismatch,
  MissingPrefix, Progress, Register, Result, UnknownField,
  UnsupportedProtocolVersion,
}

pub fn protocol_when_golden_vectors_round_trip_preserves_bytes_test() {
  list.each(executor_vectors.load(), fn(vector) {
    let assert Ok(message) = protocol.decode(vector.bytes)
    let assert Ok(encoded) = protocol.encode(message)
    assert encoded == vector.bytes
  })
}

pub fn protocol_when_golden_vectors_decode_covers_all_message_types_test() {
  let vectors = executor_vectors.load()
  assert list.length(vectors) == 7
  list.each(vectors, fn(vector) {
    let assert Ok(message) = protocol.decode(vector.bytes)
    case vector.message {
      "register" -> {
        assert is_register(message)
      }
      "invoke" -> {
        assert is_invoke(message)
      }
      "progress" -> {
        assert is_progress(message)
      }
      "result" -> {
        assert is_result(message)
      }
      "health" -> {
        assert is_health(message)
      }
      _ -> panic as "unknown shared vector category"
    }
  })
}

pub fn protocol_when_field_is_unknown_rejects_message_test() {
  let assert [vector, ..] = executor_vectors.load()
  let assert Ok(cbor.Map(entries)) = cbor.decode(vector.bytes)
  let extended = cbor.Map([#(cbor.Text("extra"), cbor.Uint(1)), ..entries])
  assert protocol.decode(cbor.encode(extended)) == Error(UnknownField("extra"))
}

pub fn protocol_when_version_is_unsupported_rejects_message_test() {
  let value =
    cbor.Map([
      #(cbor.Text("protocol_version"), cbor.Uint(2)),
      #(cbor.Text("type"), cbor.Text("health")),
      #(cbor.Text("status"), cbor.Text("ok")),
      #(cbor.Text("message"), cbor.Text("")),
    ])
  assert protocol.decode(cbor.encode(value))
    == Error(UnsupportedProtocolVersion)
}

pub fn frame_when_boundaries_vary_enforces_prefix_and_exact_length_test() {
  let body = <<1, 2, 3>>
  let assert Ok(frame) = protocol.encode_frame(body)
  assert frame == <<0, 0, 0, 3, 1, 2, 3>>
  assert protocol.decode_frame(frame) == Ok(body)
  assert protocol.decode_frame(<<0, 0>>) == Error(MissingPrefix)
  assert protocol.decode_frame(<<0, 16, 0, 1>>) == Error(FrameTooLarge)
  assert protocol.decode_frame(<<0, 0, 0, 2, 1>>) == Error(LengthMismatch)
  assert protocol.decode_frame(<<0, 0, 0, 1, 1, 2>>) == Error(LengthMismatch)
}

pub fn frame_when_body_exceeds_limit_rejects_before_encoding_test() {
  let body = <<0:size(1_048_577)-unit(8)>>
  assert protocol.encode_frame(body) == Error(FrameTooLarge)
}

fn is_register(message: ExecutorMessage) -> Bool {
  case message {
    Register(_) -> True
    _ -> False
  }
}

fn is_invoke(message: ExecutorMessage) -> Bool {
  case message {
    Invoke(_) -> True
    _ -> False
  }
}

fn is_progress(message: ExecutorMessage) -> Bool {
  case message {
    Progress(_) -> True
    _ -> False
  }
}

fn is_result(message: ExecutorMessage) -> Bool {
  case message {
    Result(_) -> True
    _ -> False
  }
}

fn is_health(message: ExecutorMessage) -> Bool {
  case message {
    Health(_) -> True
    _ -> False
  }
}
