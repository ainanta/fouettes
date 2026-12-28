//// QID addressing: canonical paths, independent FNV-1a 64 and deterministic
//// triple serialization. QID 寻址：规范路径、独立 FNV-1a 64 与确定性三元组序列化。

import cbor_gleam as cbor
import gleam/bit_array
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import ninep/qid as protocol_qid

const fnv_offset: Int = 0xcbf2_9ce4_8422_2325

const fnv_prime: Int = 0x0000_0100_0000_01b3

const mask64: Int = 0xFFFF_FFFF_FFFF_FFFF

const sign64: Int = 0x8000_0000_0000_0000

const two64: Int = 0x1_0000_0000_0000_0000

/// Summary: the 9P QID type values used by the namespace.
/// 命名空间使用的 9P QID 类型值。
pub type QidType {
  /// Regular file, numeric value 0. 普通文件，数值 0。
  File
  /// Directory, numeric value 0x80. 目录，数值 0x80。
  Directory
}

/// Summary: validated QID triple shared with the 9P protocol package.
/// 与 9P 协议包共用的已校验 QID 三元组。
/// Invariants: path is u64 and version is u32. path 为 u64，version 为 u32。
pub type Qid =
  protocol_qid.Qid

/// Summary: canonical path rejection categories. 规范路径的拒绝类别。
pub type PathError {
  /// Empty input. 输入为空。
  Empty
  /// Missing the leading slash. 缺少前导斜杠。
  MissingLeadingSlash
  /// Empty segment or repeated slash. 存在空段或重复斜杠。
  RepeatedSlash
  /// A segment is exactly `.` or `..`. 某个段恰好为 `.` 或 `..`。
  DotSegment
  /// A non-root path ends with `/`. 非根路径以 `/` 结尾。
  TrailingSlash
}

/// Summary: QID construction or serialization rejection categories.
/// QID 构造或序列化的拒绝类别。
pub type QidError {
  /// Input path is not canonical. 输入路径不符合规范形式。
  InvalidPath(reason: PathError)
  /// Field name, type, range or key set is invalid. 字段名、类型、范围或键集合非法。
  InvalidField(name: String)
  /// Deterministic CBOR decoding failed. 确定性 CBOR 解码失败。
  CborError(error: cbor.CborError)
  /// Top-level value is not a map. 顶层值不是 map。
  ExpectedMap
  /// Required field is absent. 必需字段缺失。
  MissingField(name: String)
  /// Type code is outside the supported 9P values. 类型码超出支持的 9P 值。
  UnknownType(code: Int)
}

/// Summary: validates numeric ranges and constructs a QID from a path hash.
/// 校验数值范围并由路径哈希构造 QID。
/// Errors: InvalidField when path is not u64 or version is not u32.
/// path 非 u64 或 version 非 u32 时返回 InvalidField。
pub fn new(
  path path: Int,
  qid_type qid_type: QidType,
  version version: Int,
) -> Result(Qid, QidError) {
  protocol_qid.new(path:, qid_type: to_protocol_qid_type(qid_type), version:)
  |> result.map_error(fn(error) {
    let protocol_qid.InvalidField(name:) = error
    InvalidField(name:)
  })
}

/// Summary: validates a canonical path and computes its QID triple.
/// 校验规范路径并计算其 QID 三元组。
/// Errors: InvalidPath or InvalidField; the input path is never rewritten.
/// 返回 InvalidPath 或 InvalidField，不改写输入路径。
pub fn from_path(
  path path: String,
  qid_type qid_type: QidType,
  version version: Int,
) -> Result(Qid, QidError) {
  use hash <- result.try(hash_path(path) |> result.map_error(InvalidPath))
  new(path: hash, qid_type:, version:)
}

/// Summary: returns the unsigned path hash. 返回无符号路径哈希。
pub fn path(qid: Qid) -> Int {
  protocol_qid.path(qid)
}

/// Summary: returns the namespace type. 返回命名空间类型。
pub fn qid_type(qid: Qid) -> QidType {
  case protocol_qid.qid_type(qid) {
    protocol_qid.File -> File
    protocol_qid.Directory -> Directory
  }
}

/// Summary: returns the monotonically increasing version. 返回单调递增版本。
pub fn version(qid: Qid) -> Int {
  protocol_qid.version(qid)
}

/// Summary: validates and returns the canonical path unchanged.
/// 校验并原样返回规范路径。
/// Invariants: root is `/`; all other paths have one leading slash, no empty,
/// `.` or `..` segment, and no trailing slash. UTF-8 bytes are not normalized.
/// 根路径为 `/`；其余路径仅有一个前导斜杠，无空段、`.`、`..` 段及末尾斜杠；
/// UTF-8 字节不做归一化。
pub fn validate_canonical_path(path: String) -> Result(String, PathError) {
  case path {
    "" -> Error(Empty)
    "/" -> Ok(path)
    _ ->
      case string.starts_with(path, "/") {
        False -> Error(MissingLeadingSlash)
        True ->
          case string.ends_with(path, "/") {
            True -> Error(TrailingSlash)
            False ->
              case string.split(path, "/") {
                [_leading, ..segments] -> validate_segments(segments, path)
                _ -> Error(MissingLeadingSlash)
              }
          }
      }
  }
}

fn validate_segments(
  segments: List(String),
  path: String,
) -> Result(String, PathError) {
  case list.any(segments, fn(segment) { segment == "" }) {
    True -> Error(RepeatedSlash)
    False ->
      case
        list.any(segments, fn(segment) { segment == "." || segment == ".." })
      {
        True -> Error(DotSegment)
        False -> Ok(path)
      }
  }
}

/// Summary: computes FNV-1a 64 over arbitrary bytes with wrapping multiplication.
/// 对任意字节计算 FNV-1a 64，乘法按 64 位回绕。
pub fn fnv1a64(bytes: BitArray) -> Int {
  fnv1a64_loop(bytes, fnv_offset)
}

fn fnv1a64_loop(bytes: BitArray, acc: Int) -> Int {
  case bytes {
    <<byte:8, rest:bytes>> -> {
      let mixed = int.bitwise_exclusive_or(acc, byte)
      int.bitwise_and(mixed * fnv_prime, mask64)
      |> fnv1a64_loop(rest, _)
    }
    _ -> acc
  }
}

/// Summary: hashes a canonical path's UTF-8 bytes. 对规范路径的 UTF-8 字节计算哈希。
pub fn hash_path(path: String) -> Result(Int, PathError) {
  use canonical <- result.try(validate_canonical_path(path))
  Ok(fnv1a64(bit_array.from_string(canonical)))
}

/// Summary: reinterprets an unsigned path hash as a SQLite signed INTEGER bit pattern.
/// 将无符号路径哈希按位重解释为 SQLite 有符号 INTEGER。
/// Params: hash must be in the u64 range. hash 必须在 u64 范围内。
pub fn path_hash_to_signed(hash: Int) -> Int {
  case hash >= sign64 {
    True -> hash - two64
    False -> hash
  }
}

/// Summary: encodes a QID as deterministic CBOR {"path": uint, "type": uint,
/// "version": uint}. 将 QID 编码为上述固定字段的确定性 CBOR map。
pub fn encode(qid: Qid) -> BitArray {
  cbor.encode(
    cbor.Map([
      #(cbor.Text("path"), cbor.Uint(path(qid))),
      #(cbor.Text("type"), cbor.Uint(type_code(qid_type(qid)))),
      #(cbor.Text("version"), cbor.Uint(version(qid))),
    ]),
  )
}

/// Summary: returns the numeric 9P type code for persistence or wire encoding.
/// 返回用于持久化或线上编码的 9P 类型数值。
pub fn type_code(qid_type: QidType) -> Int {
  case qid_type {
    File -> 0
    Directory -> 0x80
  }
}

fn to_protocol_qid_type(qid_type: QidType) -> protocol_qid.QidType {
  case qid_type {
    File -> protocol_qid.File
    Directory -> protocol_qid.Directory
  }
}

type Fields {
  Fields(path: Option(Int), qid_type: Option(Int), version: Option(Int))
}

/// Summary: decodes exactly one deterministic CBOR QID map.
/// 解码恰好一个确定性 CBOR QID map。
/// Errors: rejects missing, unknown, wrongly typed, out-of-range fields and
/// unknown QID type codes. 拒绝缺失、未知、类型错误、越界字段及未知 QID 类型码。
pub fn decode(bytes: BitArray) -> Result(Qid, QidError) {
  use value <- result.try(cbor.decode(bytes) |> result.map_error(CborError))
  case value {
    cbor.Map(entries) -> {
      use fields <- result.try(list.try_fold(
        entries,
        Fields(None, None, None),
        field,
      ))
      use path <- result.try(option_to_result(fields.path, "path"))
      use type_code <- result.try(option_to_result(fields.qid_type, "type"))
      use version <- result.try(option_to_result(fields.version, "version"))
      use qid_type <- result.try(case type_code {
        0 -> Ok(File)
        0x80 -> Ok(Directory)
        code -> Error(UnknownType(code:))
      })
      new(path:, qid_type:, version:)
    }
    _ -> Error(ExpectedMap)
  }
}

fn field(
  fields: Fields,
  entry: #(cbor.Value, cbor.Value),
) -> Result(Fields, QidError) {
  case entry {
    #(cbor.Text(name), cbor.Uint(value)) ->
      case name {
        "path" -> Ok(Fields(..fields, path: Some(value)))
        "type" -> Ok(Fields(..fields, qid_type: Some(value)))
        "version" -> Ok(Fields(..fields, version: Some(value)))
        _ -> Error(InvalidField(name: "unknown field"))
      }
    #(cbor.Text(_), _) -> Error(InvalidField(name: "field value must be uint"))
    _ -> Error(InvalidField(name: "field name must be text"))
  }
}

fn option_to_result(value: Option(Int), name: String) -> Result(Int, QidError) {
  case value {
    Some(value) -> Ok(value)
    None -> Error(MissingField(name:))
  }
}
