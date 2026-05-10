//// Byte-level tests for strict 9P2000.L request and response codecs.
//// 严格 9P2000.L 请求与响应编解码的字节级测试。

import gleam/bit_array
import ninep/wire
import qid

pub fn version_request_when_valid_decodes_all_fields_test() {
  let frame =
    request_frame(100, 0x1234, <<
      65_540:little-size(32),
      8:little-size(16),
      "9P2000.L":utf8,
    >>)
  assert wire.decode_request(frame)
    == Ok(wire.Version(tag: 0x1234, msize: 65_540, version: "9P2000.L"))
}

pub fn attach_request_when_valid_decodes_l_extension_fields_test() {
  let body =
    <<7:little-size(32), 0xFFFF_FFFF:little-size(32)>>
    |> append(string_bytes("root"))
    |> append(string_bytes("/"))
    |> append(<<0:little-size(32)>>)
  assert wire.decode_request(request_frame(104, 3, body))
    == Ok(wire.Attach(
      tag: 3,
      fid: 7,
      auth_fid: 0xFFFF_FFFF,
      user: "root",
      root: "/",
      numeric_user: 0,
    ))
}

pub fn walk_request_when_names_are_present_preserves_order_test() {
  let body =
    <<1:little-size(32), 2:little-size(32), 2:little-size(16)>>
    |> append(string_bytes("svc"))
    |> append(string_bytes("web"))
  assert wire.decode_request(request_frame(110, 4, body))
    == Ok(wire.Walk(tag: 4, fid: 1, new_fid: 2, names: ["svc", "web"]))
}

pub fn read_request_when_valid_decodes_u64_offset_test() {
  let body = <<
    9:little-size(32),
    0xFFFF_FFFF_FFFF_FFFF:little-size(64),
    4096:little-size(32),
  >>
  assert wire.decode_request(request_frame(116, 5, body))
    == Ok(wire.Read(tag: 5, fid: 9, offset: 0xFFFF_FFFF_FFFF_FFFF, count: 4096))
}

pub fn write_request_when_valid_decodes_counted_bytes_test() {
  let body = <<
    9:little-size(32),
    0:little-size(64),
    3:little-size(32),
    1,
    2,
    3,
  >>
  assert wire.decode_request(request_frame(118, 6, body))
    == Ok(wire.Write(tag: 6, fid: 9, offset: 0, data: <<1, 2, 3>>))
}

pub fn getattr_request_when_valid_decodes_request_mask_test() {
  let body = <<9:little-size(32), 0x7FF:little-size(64)>>
  assert wire.decode_request(request_frame(24, 7, body))
    == Ok(wire.Getattr(tag: 7, fid: 9, request_mask: 0x7FF))
}

pub fn clunk_request_when_valid_decodes_fid_test() {
  assert wire.decode_request(request_frame(120, 8, <<9:little-size(32)>>))
    == Ok(wire.Clunk(tag: 8, fid: 9))
}

pub fn unknown_request_when_body_is_opaque_retains_opcode_test() {
  assert wire.decode_request(request_frame(255, 9, <<1, 2, 3>>))
    == Ok(wire.Unsupported(tag: 9, opcode: 255))
}

pub fn decode_request_when_lengths_or_fields_are_invalid_rejects_test() {
  let valid = request_frame(120, 8, <<9:little-size(32)>>)
  let trailing = request_frame(120, 8, <<9:little-size(32), 0>>)
  let truncated = request_frame(120, 8, <<9:little-size(16)>>)
  let mismatched = <<11:little-size(32), 120, 8:little-size(16)>>
  let invalid_utf8 =
    request_frame(100, 1, <<65_540:little-size(32), 1:little-size(16), 0xFF>>)

  assert wire.decode_request(<<1, 2, 3>>)
    == Error(wire.Truncated(field: "frame header"))
  assert wire.decode_request(trailing) == Error(wire.TrailingData)
  assert wire.decode_request(truncated) == Error(wire.Truncated(field: "fid"))
  assert wire.decode_request(mismatched)
    == Error(wire.LengthMismatch(declared: 11, actual: 7))
  assert wire.decode_request(invalid_utf8)
    == Error(wire.InvalidUtf8(field: "version"))
  assert bit_array.byte_size(valid) == 11
}

pub fn error_response_when_encoded_uses_l_numeric_errno_test() {
  assert wire.encode_response(wire.ErrorReply(tag: 0x1234, errno: 95))
    == <<11:little-size(32), 7, 0x34, 0x12, 95:little-size(32)>>
}

pub fn attach_response_when_encoded_uses_thirteen_byte_qid_test() {
  let assert Ok(root_qid) = qid.from_path("/", qid.Directory, 0)
  let expected =
    <<20:little-size(32), 105, 2:little-size(16), 0x80, 0:little-size(32)>>
    |> append(<<qid.path(root_qid):little-size(64)>>)
  assert wire.encode_response(wire.AttachReply(tag: 2, qid: root_qid))
    == expected
}

pub fn version_and_clunk_responses_when_encoded_match_wire_layout_test() {
  assert wire.encode_response(wire.VersionReply(
      tag: 1,
      msize: 65_540,
      version: "9P2000.L",
    ))
    == request_frame(101, 1, <<
      65_540:little-size(32),
      8:little-size(16),
      "9P2000.L":utf8,
    >>)
  assert wire.encode_response(wire.ClunkReply(tag: 2))
    == <<7:little-size(32), 121, 2:little-size(16)>>
}

pub fn walk_response_when_encoded_counts_each_thirteen_byte_qid_test() {
  let assert Ok(sys_qid) = qid.from_path("/sys", qid.Directory, 0)
  let assert Ok(status_qid) = qid.from_path("/sys/status", qid.File, 1)
  let expected =
    <<35:little-size(32), 111, 3:little-size(16), 2:little-size(16)>>
    |> append(qid_bytes(sys_qid))
    |> append(qid_bytes(status_qid))
  assert wire.encode_response(
      wire.WalkReply(tag: 3, qids: [sys_qid, status_qid]),
    )
    == expected
}

pub fn write_response_when_encoded_uses_accepted_body_count_test() {
  assert wire.encode_response(wire.WriteReply(tag: 6, count: 65_536))
    == <<11:little-size(32), 119, 6:little-size(16), 65_536:little-size(32)>>
}

pub fn read_response_when_encoded_uses_actual_data_count_test() {
  assert wire.encode_response(wire.ReadReply(tag: 4, data: <<1, 2, 3>>))
    == <<
      14:little-size(32),
      117,
      4:little-size(16),
      3:little-size(32),
      1,
      2,
      3,
    >>
}

pub fn getattr_response_when_encoded_has_exact_l_layout_test() {
  let assert Ok(status_qid) = qid.from_path("/sys/status", qid.File, 1)
  let expected = <<
    160:little-size(32),
    25,
    5:little-size(16),
    0x7FF:little-size(64),
    qid_bytes(status_qid):bits,
    256:little-size(32),
    0:little-size(32),
    0:little-size(32),
    1:little-size(64),
    0:little-size(64),
    3:little-size(64),
    4096:little-size(64),
    1:little-size(64),
    0:little-size(640),
  >>
  assert wire.encode_response(wire.GetattrReply(
      tag: 5,
      valid: 0x7FF,
      qid: status_qid,
      mode: 256,
      size: 3,
    ))
    == expected
}

pub fn directory_entry_when_encoded_contains_offset_type_and_name_test() {
  let assert Ok(status_qid) = qid.from_path("/sys/status", qid.File, 0)
  let expected =
    <<qid_bytes(status_qid):bits, 7:little-size(64), 8>>
    |> append(string_bytes("status"))
  assert wire.encode_directory_entry(
      name: "status",
      qid: status_qid,
      offset: 7,
      is_directory: False,
    )
    == expected
}

fn qid_bytes(value: qid.Qid) -> BitArray {
  let type_code = case qid.qid_type(value) {
    qid.File -> 0
    qid.Directory -> 0x80
  }
  <<
    type_code:8,
    qid.version(value):little-size(32),
    qid.path(value):little-size(64),
  >>
}

fn request_frame(opcode: Int, tag: Int, body: BitArray) -> BitArray {
  let size = bit_array.byte_size(body) + 7
  <<size:little-size(32), opcode:8, tag:little-size(16), body:bits>>
}

fn string_bytes(value: String) -> BitArray {
  let encoded = bit_array.from_string(value)
  <<bit_array.byte_size(encoded):little-size(16), encoded:bits>>
}

fn append(left: BitArray, right: BitArray) -> BitArray {
  <<left:bits, right:bits>>
}
