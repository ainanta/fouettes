//// Independent rejection tests: duplicate keys, non-shortest form, indefinite
//// length, plus structural malformed cases. Each rule gets its own test.
//// 独立拒绝测试：重复键、非最短形式、indefinite-length 各自成测，另附结构性 malformed 用例。

import cbor
import cbor_vectors

@external(erlang, "cbor_test_ffi", "encode_is_rejected")
fn encode_is_rejected(value: cbor.Value) -> Bool

fn must_reject_decode(hex: String) -> cbor.CborError {
  let assert Ok(bytes) = cbor_vectors.hex_decode(hex)
  case cbor.decode(bytes) {
    Ok(_) -> panic as { "expected rejection: " <> hex }
    Error(error) -> error
  }
}

pub fn decode_rejects_duplicate_map_keys_test() {
  // {"a": 1, "a": 2}: both keys encode to 6161.
  // {"a": 1, "a": 2}：两个键都编码为 6161。
  assert must_reject_decode("a2616101616102") == cbor.DuplicateKey
}

pub fn decode_rejects_non_shortest_int_test() {
  // 23 with a one-byte argument; 24 with a two-byte argument.
  // 23 用了 1 字节参数；24 用了 2 字节参数。
  assert must_reject_decode("1817") == cbor.NonShortestForm
  assert must_reject_decode("190018") == cbor.NonShortestForm
}

pub fn decode_rejects_non_shortest_length_test() {
  // Array of 3 items with a one-byte length argument.
  // 3 元素数组用了 1 字节长度参数。
  assert must_reject_decode("9803010203") == cbor.NonShortestForm
}

pub fn decode_rejects_non_shortest_float_test() {
  // 1.5 as a double; the half form f93e00 is shorter and round-trips.
  // 1.5 的双精度形式；半精度 f93e00 更短且可往返。
  assert must_reject_decode("fb3ff8000000000000") == cbor.NonShortestForm
  // 1.5 as a single; the half form is shorter still.
  // 1.5 的单精度形式；半精度更短。
  assert must_reject_decode("fa3fc00000") == cbor.NonShortestForm
}

pub fn decode_rejects_indefinite_length_test() {
  assert must_reject_decode("9f0102ff") == cbor.IndefiniteLength
  assert must_reject_decode("5f41014102ff") == cbor.IndefiniteLength
  assert must_reject_decode("7f6161ff") == cbor.IndefiniteLength
  assert must_reject_decode("bf616101ff") == cbor.IndefiniteLength
}

pub fn decode_rejects_bare_break_test() {
  assert must_reject_decode("ff") == cbor.Malformed("bare break byte")
}

pub fn decode_rejects_misordered_map_keys_test() {
  // {"aa": 1, "z": 2} puts a 3-byte key before a 2-byte key.
  // {"aa": 1, "z": 2} 把 3 字节键排在 2 字节键之前。
  assert must_reject_decode("a262616101617a02")
    == cbor.Malformed("map keys not in length-first order")
}

pub fn decode_rejects_nan_and_infinity_test() {
  // Half-precision Infinity and double-precision NaN have no ledger encoding (R5).
  // 半精度 Infinity 与双精度 NaN 无账本编码（R5）。
  let expected = cbor.Malformed("NaN or Infinity has no ledger encoding")
  assert must_reject_decode("f97c00") == expected
  assert must_reject_decode("fb7ff0000000000000") == expected
}

pub fn decode_rejects_trailing_bytes_test() {
  assert must_reject_decode("0000") == cbor.TrailingData
}

pub fn decode_rejects_deep_nesting_test() {
  // 129 nested one-element arrays exceed the depth limit of 128.
  // 129 层单元素数组嵌套超过 128 层深度上限。
  let assert Ok(deep) =
    cbor_vectors.hex_decode(string_repeat("81", 129) <> "00")
  assert cbor.decode(deep) == Error(cbor.DepthLimitExceeded)
}

fn string_repeat(unit: String, times: Int) -> String {
  case times <= 0 {
    True -> ""
    False -> unit <> string_repeat(unit, times - 1)
  }
}

pub fn decode_rejects_invalid_utf8_test() {
  // Text string of length 1 holding 0xff is not valid UTF-8 (R6).
  // 长度为 1、内容为 0xff 的文本串不是合法 UTF-8（R6）。
  assert must_reject_decode("61ff") == cbor.Malformed("invalid utf-8")
}

pub fn roundtrip_spot_checks_test() {
  let assert Ok(bytes) =
    cbor_vectors.hex_decode("a50a002002186401617a0362616104")
  let assert Ok(value) = cbor.decode(bytes)
  assert cbor.encode(value) == bytes
}

pub fn encode_when_map_has_duplicate_keys_rejects_test() {
  let value =
    cbor.Map([
      #(cbor.Text("a"), cbor.Uint(1)),
      #(cbor.Text("a"), cbor.Uint(2)),
    ])
  assert encode_is_rejected(value)
}

pub fn encode_sorts_map_keys_length_first_test() {
  // NOTE: the encoder owns key ordering; callers pass logical order (R3).
  // 键序由编码器负责；调用方只需给逻辑顺序（R3）。
  let value =
    cbor.Map([
      #(cbor.Text("aa"), cbor.Uint(4)),
      #(cbor.Uint(100), cbor.Uint(1)),
      #(cbor.Nint(0), cbor.Uint(2)),
      #(cbor.Uint(10), cbor.Uint(0)),
      #(cbor.Text("z"), cbor.Uint(3)),
    ])
  assert cbor_vectors.hex_encode(cbor.encode(value))
    == "a50a002002186401617a0362616104"
}
