//// 9P2000.L wire types and exact little-endian frame codecs.
//// 9P2000.L 线上类型与严格的小端帧编解码。

import gleam/bit_array
import gleam/list
import gleam/result
import qid

/// Summary: required protocol version string. 强制协商的协议版本字符串。
pub const protocol_version = "9P2000.L"

/// Summary: version returned when the requested protocol is unsupported.
/// 请求协议不受支持时返回的版本。
pub const unknown_version = "unknown"

/// Summary: minimum negotiable message size: 64 KiB plus the size prefix.
/// 可协商的最小消息大小：64 KiB 加长度前缀。
pub const min_msize = 65_540

/// Summary: server message-size ceiling, leaving room for a 64 KiB write body.
/// 服务端消息大小上限，为 64 KiB 写请求体及协议字段预留空间。
pub const max_msize = 131_072

/// Summary: tag reserved for notifications. 通知保留的 tag。
pub const no_tag = 0xFFFF

const r_error = 7

const r_version = 101

const r_attach = 105

const r_walk = 111

const r_read = 117

const r_write = 119

const r_clunk = 121

const r_getattr = 25

/// Summary: decoded request; unknown operations retain only their header.
/// 已解码请求；未知操作仅保留头部。
pub type Request {
  Version(tag: Int, msize: Int, version: String)
  Attach(
    tag: Int,
    fid: Int,
    auth_fid: Int,
    user: String,
    root: String,
    numeric_user: Int,
  )
  Walk(tag: Int, fid: Int, new_fid: Int, names: List(String))
  Read(tag: Int, fid: Int, offset: Int, count: Int)
  Write(tag: Int, fid: Int, offset: Int, data: BitArray)
  Getattr(tag: Int, fid: Int, request_mask: Int)
  Clunk(tag: Int, fid: Int)
  Unsupported(tag: Int, opcode: Int)
}

/// Summary: responses needed by the server skeleton and its error paths.
/// 服务端骨架及错误路径所需的响应。
pub type Response {
  VersionReply(tag: Int, msize: Int, version: String)
  AttachReply(tag: Int, qid: qid.Qid)
  WalkReply(tag: Int, qids: List(qid.Qid))
  ReadReply(tag: Int, data: BitArray)
  WriteReply(tag: Int, count: Int)
  GetattrReply(tag: Int, valid: Int, qid: qid.Qid, mode: Int, size: Int)
  ClunkReply(tag: Int)
  ErrorReply(tag: Int, errno: Int)
}

/// Summary: strict frame or request-body decoding failures.
/// 严格帧或请求体解码失败类别。
pub type DecodeError {
  Truncated(field: String)
  LengthMismatch(declared: Int, actual: Int)
  TrailingData
  InvalidUtf8(field: String)
}

/// Summary: decodes exactly one complete size-prefixed request frame.
/// 解码恰好一个带长度前缀的完整请求帧。
/// Errors: rejects short, truncated, trailing, invalid UTF-8 and malformed count fields.
/// 拒绝过短、截断、尾随、非法 UTF-8 及畸形计数字段。
pub fn decode_request(frame: BitArray) -> Result(Request, DecodeError) {
  case frame {
    <<declared:little-size(32), opcode:8, tag:little-size(16), body:bits>> -> {
      let actual = bit_array.byte_size(frame)
      case declared == actual {
        False -> Error(LengthMismatch(declared:, actual:))
        True -> decode_body(opcode, tag, body)
      }
    }
    <<declared:little-size(32), _rest:bits>> ->
      Error(LengthMismatch(declared:, actual: bit_array.byte_size(frame)))
    _ -> Error(Truncated(field: "frame header"))
  }
}

fn decode_body(
  opcode: Int,
  tag: Int,
  body: BitArray,
) -> Result(Request, DecodeError) {
  case opcode {
    100 -> decode_version(tag, body)
    104 -> decode_attach(tag, body)
    110 -> decode_walk(tag, body)
    116 -> decode_read(tag, body)
    118 -> decode_write(tag, body)
    24 -> decode_getattr(tag, body)
    120 -> decode_clunk(tag, body)
    _ -> Ok(Unsupported(tag:, opcode:))
  }
}

fn decode_version(tag: Int, body: BitArray) -> Result(Request, DecodeError) {
  use #(msize, rest) <- try_u32(body, "msize")
  use #(version, rest) <- try_string(rest, "version")
  use Nil <- try_end(rest)
  Ok(Version(tag:, msize:, version:))
}

fn decode_attach(tag: Int, body: BitArray) -> Result(Request, DecodeError) {
  use #(fid, rest) <- try_u32(body, "fid")
  use #(auth_fid, rest) <- try_u32(rest, "auth_fid")
  use #(user, rest) <- try_string(rest, "user")
  use #(root, rest) <- try_string(rest, "root")
  use #(numeric_user, rest) <- try_u32(rest, "numeric_user")
  use Nil <- try_end(rest)
  Ok(Attach(tag:, fid:, auth_fid:, user:, root:, numeric_user:))
}

fn decode_walk(tag: Int, body: BitArray) -> Result(Request, DecodeError) {
  use #(fid, rest) <- try_u32(body, "fid")
  use #(new_fid, rest) <- try_u32(rest, "new_fid")
  use #(count, rest) <- try_u16(rest, "name count")
  use #(names, rest) <- result.try(try_names(rest, count, []))
  use Nil <- try_end(rest)
  Ok(Walk(tag:, fid:, new_fid:, names:))
}

fn try_names(
  body: BitArray,
  remaining: Int,
  names: List(String),
) -> Result(#(List(String), BitArray), DecodeError) {
  case remaining {
    0 -> Ok(#(list.reverse(names), body))
    _ -> {
      use #(name, rest) <- try_string(body, "walk name")
      try_names(rest, remaining - 1, [name, ..names])
    }
  }
}

fn decode_read(tag: Int, body: BitArray) -> Result(Request, DecodeError) {
  use #(fid, rest) <- try_u32(body, "fid")
  use #(offset, rest) <- try_u64(rest, "offset")
  use #(count, rest) <- try_u32(rest, "count")
  use Nil <- try_end(rest)
  Ok(Read(tag:, fid:, offset:, count:))
}

fn decode_write(tag: Int, body: BitArray) -> Result(Request, DecodeError) {
  use #(fid, rest) <- try_u32(body, "fid")
  use #(offset, rest) <- try_u64(rest, "offset")
  use #(count, rest) <- try_u32(rest, "write count")
  case rest {
    <<data:bytes-size(count), tail:bits>> ->
      case bit_array.byte_size(tail) {
        0 -> Ok(Write(tag:, fid:, offset:, data:))
        _ -> Error(TrailingData)
      }
    _ -> Error(Truncated(field: "write data"))
  }
}

fn decode_getattr(tag: Int, body: BitArray) -> Result(Request, DecodeError) {
  use #(fid, rest) <- try_u32(body, "fid")
  use #(request_mask, rest) <- try_u64(rest, "request mask")
  use Nil <- try_end(rest)
  Ok(Getattr(tag:, fid:, request_mask:))
}

fn decode_clunk(tag: Int, body: BitArray) -> Result(Request, DecodeError) {
  use #(fid, rest) <- try_u32(body, "fid")
  use Nil <- try_end(rest)
  Ok(Clunk(tag:, fid:))
}

fn try_u16(
  body: BitArray,
  field: String,
  next: fn(#(Int, BitArray)) -> Result(a, DecodeError),
) -> Result(a, DecodeError) {
  case body {
    <<value:little-size(16), rest:bits>> -> next(#(value, rest))
    _ -> Error(Truncated(field:))
  }
}

fn try_u32(
  body: BitArray,
  field: String,
  next: fn(#(Int, BitArray)) -> Result(a, DecodeError),
) -> Result(a, DecodeError) {
  case body {
    <<value:little-size(32), rest:bits>> -> next(#(value, rest))
    _ -> Error(Truncated(field:))
  }
}

fn try_u64(
  body: BitArray,
  field: String,
  next: fn(#(Int, BitArray)) -> Result(a, DecodeError),
) -> Result(a, DecodeError) {
  case body {
    <<value:little-size(64), rest:bits>> -> next(#(value, rest))
    _ -> Error(Truncated(field:))
  }
}

fn try_string(
  body: BitArray,
  field: String,
  next: fn(#(String, BitArray)) -> Result(a, DecodeError),
) -> Result(a, DecodeError) {
  case body {
    <<length:little-size(16), encoded:bytes-size(length), rest:bits>> ->
      case bit_array.to_string(encoded) {
        Ok(value) -> next(#(value, rest))
        Error(Nil) -> Error(InvalidUtf8(field:))
      }
    _ -> Error(Truncated(field:))
  }
}

fn try_end(
  body: BitArray,
  next: fn(Nil) -> Result(a, DecodeError),
) -> Result(a, DecodeError) {
  case bit_array.byte_size(body) {
    0 -> next(Nil)
    _ -> Error(TrailingData)
  }
}

/// Summary: encodes one response with its little-endian size prefix.
/// 编码一个带小端长度前缀的响应。
pub fn encode_response(response: Response) -> BitArray {
  let body = case response {
    VersionReply(tag:, msize:, version:) ->
      <<r_version:8, tag:little-size(16), msize:little-size(32)>>
      |> append(string_bytes(version))
    AttachReply(tag:, qid:) ->
      <<r_attach:8, tag:little-size(16)>>
      |> append(qid_bytes(qid))
    WalkReply(tag:, qids:) -> {
      let encoded =
        list.fold(qids, <<>>, fn(acc, value) { append(acc, qid_bytes(value)) })
      <<r_walk:8, tag:little-size(16), list.length(qids):little-size(16)>>
      |> append(encoded)
    }
    ReadReply(tag:, data:) -> <<
      r_read:8,
      tag:little-size(16),
      bit_array.byte_size(data):little-size(32),
      data:bits,
    >>
    WriteReply(tag:, count:) -> <<
      r_write:8,
      tag:little-size(16),
      count:little-size(32),
    >>
    GetattrReply(tag:, valid:, qid:, mode:, size:) -> {
      let directory = mode >= 2_147_483_648
      let nlink = case directory {
        True -> 2
        False -> 1
      }
      let blocks = case size {
        0 -> 0
        _ -> { size + 511 } / 512
      }
      <<
        r_getattr:8,
        tag:little-size(16),
        valid:little-size(64),
        qid_bytes(qid):bits,
        mode:little-size(32),
        0:little-size(32),
        0:little-size(32),
        nlink:little-size(64),
        0:little-size(64),
        size:little-size(64),
        4096:little-size(64),
        blocks:little-size(64),
        0:little-size(640),
      >>
    }
    ClunkReply(tag:) -> <<r_clunk:8, tag:little-size(16)>>
    ErrorReply(tag:, errno:) -> <<
      r_error:8,
      tag:little-size(16),
      errno:little-size(32),
    >>
  }
  let size = bit_array.byte_size(body) + 4
  <<size:little-size(32), body:bits>>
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

/// Summary: encode one 9P2000.L directory entry with its next-read offset cookie.
/// 编码一个带下次读取 offset cookie 的 9P2000.L 目录项。
/// Params: offset is the synthetic cookie for the following entry, not a byte
/// position. offset 是下一条目的合成 cookie，不是字节位置。
pub fn encode_directory_entry(
  name name: String,
  qid value: qid.Qid,
  offset offset: Int,
  is_directory is_directory: Bool,
) -> BitArray {
  let entry_type = case is_directory {
    True -> 4
    False -> 8
  }
  <<
    qid_bytes(value):bits,
    offset:little-size(64),
    entry_type:8,
  >>
  |> append(string_bytes(name))
}

fn string_bytes(value: String) -> BitArray {
  let encoded = bit_array.from_string(value)
  let length = bit_array.byte_size(encoded)
  <<length:little-size(16), encoded:bits>>
}

fn append(left: BitArray, right: BitArray) -> BitArray {
  <<left:bits, right:bits>>
}

/// Summary: extracts a tag for malformed-frame error responses when possible.
/// 尽可能为畸形帧的错误响应提取 tag。
pub fn request_tag(frame: BitArray) -> Int {
  case frame {
    <<_size:little-size(32), _opcode:8, tag:little-size(16), _rest:bits>> -> tag
    _ -> no_tag
  }
}
