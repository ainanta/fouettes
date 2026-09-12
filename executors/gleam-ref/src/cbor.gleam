//// Deterministic CBOR codec per docs/cbor-determinism.md (R1-R6).
//// 确定性 CBOR 编解码，遵循 docs/cbor-determinism.md（R1-R6）。
////
//// Pure Gleam: no NIF, no port, no FFI.
//// 纯 Gleam 实现：无 NIF、无 port、无 FFI。

import gleam/bit_array
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result

/// NOTE: bounds recursion so hostile length-prefixed input cannot overflow the stack.
/// 限制递归深度，防止恶意构造的嵌套输入溢出栈。
const max_depth = 128

const max_u64 = 0xFFFF_FFFF_FFFF_FFFF

const sign64 = 0x8000_0000_0000_0000

/// Summary: one CBOR data item; the canonical model every protocol boundary serializes from.
/// 一个 CBOR 数据项；所有协议边界序列化前共用的规范数据模型。
///
/// Invariants:
/// - `Uint`/`Nint`/`Tag` arguments fit in u64 (`0 <= n <= 0xFFFFFFFFFFFFFFFF`);
///   `Nint` stores the encoded argument `n`, representing `-1 - n`.
///   `Uint`/`Nint`/`Tag` 的参数落在 u64 区间；`Nint` 存编码参数 `n`，表示整数 `-1 - n`。
/// - `Map` entries hold pairwise distinct keys; the encoder sorts but never dedupes.
///   `Map` 各键互不相同；编码器只排序不去重。
/// - `Float` never holds NaN or Infinity (R5: no legal ledger encoding exists).
///   `Float` 不持有 NaN 或 Infinity（R5：账本中不存在合法编码）。
/// - `Simple` admits only `0..=19` and `32..=255`; `20..=31` collide with
///   bool/null/undefined or the reserved range.
///   `Simple` 仅接受 `0..=19` 与 `32..=255`；`20..=31` 与 bool/null/undefined 或保留区间冲突。
pub type Value {
  /// Unsigned integer, major type 0. 无符号整数，major type 0。
  Uint(Int)
  /// Negative integer, major type 1; stores the encoded argument (value is `-1 - n`).
  /// 负整数，major type 1；存编码参数（表示的整数为 `-1 - n`）。
  Nint(Int)
  /// Byte string, major type 2. 字节串，major type 2。
  Bytes(BitArray)
  /// UTF-8 text string, major type 3. UTF-8 文本串，major type 3。
  Text(String)
  /// Array, major type 4. 数组，major type 4。
  Array(List(Value))
  /// Map as an ordered pair list, major type 5; the order here is logical,
  /// encoding always re-sorts keys length-first (R3).
  /// map，保序键值对列表，major type 5；此处顺序为逻辑顺序，编码时一律按 length-first 重排（R3）。
  Map(List(#(Value, Value)))
  /// Tag, major type 6. 标签，major type 6。
  Tag(Int, Value)
  /// Floating point, major type 7; encoded with the shortest width that round-trips exactly (R5).
  /// 浮点数，major type 7；按可精确往返的最短宽度编码（R5）。
  Float(Float)
  /// Boolean, simple values 20/21. 布尔值，simple 20/21。
  Bool(Bool)
  /// Null, simple value 22. null，simple 22。
  Null
  /// Undefined, simple value 23. undefined，simple 23。
  Undefined
  /// Unassigned simple value; see the type-level invariant for admissible ranges.
  /// 未分配的 simple 值；可取值区间见类型级不变量。
  Simple(Int)
}

/// Summary: rejection categories of the deterministic decoder.
/// 确定性解码器的拒绝类别。
///
/// Errors: every variant aborts decoding; nothing is recovered or normalized.
/// 所有变体都终止解码；不做任何恢复或规范化。
pub type CborError {
  /// Input ended before a complete item. 输入在一个完整数据项之前结束。
  UnexpectedEof
  /// Two keys in one map share the same encoded bytes (R4). map 内两个键编码相同（R4）。
  DuplicateKey
  /// An argument, length, or float used more bytes than the shortest form (R4).
  /// 参数、长度或浮点未用最短形式（R4）。
  NonShortestForm
  /// Indefinite-length item or stray break byte (R1/R4). indefinite-length 项或游离 break（R1/R4）。
  IndefiniteLength
  /// Structurally ill-formed input (reserved ai, bad UTF-8, NaN/Infinity, misordered keys).
  /// 结构性非法输入（保留 ai、非法 UTF-8、NaN/Infinity、键序错乱）。
  Malformed(String)
  /// Nesting exceeded the depth limit. 嵌套超过深度上限。
  DepthLimitExceeded
  /// Trailing bytes after a complete item. 完整数据项之后有多余字节。
  TrailingData
}

/// Summary: maps the error onto the shared-vector `reject_rule` vocabulary.
/// 将错误映射到共享向量的 `reject_rule` 词表。
///
/// Returns: one of `duplicate-key` / `non-shortest-form` / `indefinite-length` / `malformed`.
/// 返回 `duplicate-key` / `non-shortest-form` / `indefinite-length` / `malformed` 之一。
pub fn reject_rule(error: CborError) -> String {
  case error {
    DuplicateKey -> "duplicate-key"
    NonShortestForm -> "non-shortest-form"
    IndefiniteLength -> "indefinite-length"
    UnexpectedEof | Malformed(_) | DepthLimitExceeded | TrailingData ->
      "malformed"
  }
}

/// Summary: encodes `value` into deterministic CBOR bytes (project R1-R6).
/// 将 `value` 编码为确定性 CBOR 字节（项目 R1-R6）。
///
/// Params: `value` upholds the `Value` invariants (unique map keys, u64-range
/// arguments, no NaN/Infinity, admissible `Simple` range); violating them panics.
/// 参数 `value` 须满足 `Value` 不变量（map 键唯一、参数在 u64 区间、无 NaN/Infinity、
/// `Simple` 区间合法）；违反则 panic。
/// Returns: canonical bytes; decoding them reproduces the value.
/// 返回规范字节；解码可还原该值。
/// Invariants: shortest arguments only (R2), definite lengths only (R1), map keys
/// sorted length-first by encoded key bytes (R3), floats in the shortest exact
/// round-trip width (R5).
/// 不变量：参数最短（R2）、仅定长（R1）、map 键按编码字节 length-first 排序（R3）、
/// 浮点取可精确往返的最短宽度（R5）。
pub fn encode(value: Value) -> BitArray {
  encode_value(value)
}

fn encode_value(value: Value) -> BitArray {
  case value {
    Uint(n) -> head(0, n)
    Nint(n) -> head(1, n)
    Bytes(bytes) -> {
      let h = head(2, bit_array.byte_size(bytes))
      <<h:bits, bytes:bits>>
    }
    Text(text) -> {
      let bytes = bit_array.from_string(text)
      let h = head(3, bit_array.byte_size(bytes))
      <<h:bits, bytes:bits>>
    }
    Array(items) -> {
      let h = head(4, list.length(items))
      let body =
        list.fold(items, <<>>, fn(acc, item) {
          <<acc:bits, encode_value(item):bits>>
        })
      <<h:bits, body:bits>>
    }
    Map(entries) -> encode_map(entries)
    Tag(tag, inner) -> {
      let h = head(6, tag)
      <<h:bits, encode_value(inner):bits>>
    }
    Float(f) -> encode_float(f)
    Bool(True) -> <<0xF5>>
    Bool(False) -> <<0xF4>>
    Null -> <<0xF6>>
    Undefined -> <<0xF7>>
    Simple(n) -> encode_simple(n)
  }
}

/// Summary: writes an initial byte plus the shortest-form argument (R2).
/// 写入初始字节与最短形式参数（R2）。
fn head(major: Int, arg: Int) -> BitArray {
  let tag = major * 32
  case arg {
    _ if arg < 0 || arg > max_u64 -> panic as "cbor: argument out of u64 range"
    _ if arg < 24 -> {
      let byte = tag + arg
      <<byte>>
    }
    _ if arg <= 0xFF -> {
      let initial = tag + 24
      <<initial, arg:8>>
    }
    _ if arg <= 0xFFFF -> {
      let initial = tag + 25
      <<initial, arg:16>>
    }
    _ if arg <= 0xFFFF_FFFF -> {
      let initial = tag + 26
      <<initial, arg:32>>
    }
    _ -> {
      let initial = tag + 27
      <<initial, arg:64>>
    }
  }
}

/// Summary: encodes a map with keys sorted length-first by their encoded bytes (R3).
/// 按键编码字节 length-first 排序后编码 map（R3）。
fn encode_map(entries: List(#(Value, Value))) -> BitArray {
  let encoded =
    list.map(entries, fn(entry) {
      #(encode_value(entry.0), encode_value(entry.1))
    })
  let sorted = list.sort(encoded, fn(a, b) { compare_encoded(a.0, b.0) })
  assert_unique_keys(sorted)
  let body =
    list.fold(sorted, <<>>, fn(acc, pair) {
      let #(key, value) = pair
      <<acc:bits, key:bits, value:bits>>
    })
  let h = head(5, list.length(sorted))
  <<h:bits, body:bits>>
}

fn assert_unique_keys(sorted: List(#(BitArray, BitArray))) -> Nil {
  case sorted {
    [a, b, ..] if a.0 == b.0 -> panic as "cbor: duplicate map key"
    [_, ..rest] -> assert_unique_keys(rest)
    _ -> Nil
  }
}

/// Summary: length-first ordering on encoded key bytes (R3): shorter first,
/// ties broken bytewise. NOT plain lexicographic order (RFC 8949 Core).
/// 编码键字节的 length-first 序（R3）：短者在前，等长按字节字典序。
/// 不是纯字节字典序（RFC 8949 Core）。
fn compare_encoded(a: BitArray, b: BitArray) -> order.Order {
  case int.compare(bit_array.byte_size(a), bit_array.byte_size(b)) {
    order.Eq -> bit_array.compare(a, b)
    other -> other
  }
}

/// Summary: encodes an unassigned simple value; see the `Value` contract.
/// 编码未分配 simple 值；契约见 `Value`。
fn encode_simple(n: Int) -> BitArray {
  case n {
    _ if n >= 0 && n <= 19 -> {
      let byte = 0xE0 + n
      <<byte>>
    }
    _ if n >= 32 && n <= 255 -> <<0xF8, n>>
    _ ->
      panic as "cbor: Simple value must be in 0..=19 or 32..=255 (reserved range)"
  }
}

// --- Float width narrowing (R5) ------------------------------------------
// 浮点宽度收窄（R5）。
//
// NOTE: narrowing follows the same two-step route the spec fixes: f64 is first
// rounded to f32 (round-to-nearest-even), then to f16; each step is exact
// integer bit manipulation, so no platform float cast semantics leak in.
// 收窄路径按规范固定为两步：f64 先 RNE 舍入到 f32，再到 f16；每步都是精确整数位运算，
// 不依赖平台浮点转换语义。

/// Summary: encodes a float in the shortest width that round-trips exactly (R5).
/// 以可精确往返的最短宽度编码浮点（R5）。
///
/// NOTE: 0.0 encodes as half `f90000`; -0.0 as `f98000`; NaN/Infinity panic
/// at this boundary because they have no ledger encoding (R5).
/// 0.0 编码为半精度 `f90000`，-0.0 为 `f98000`；NaN/Infinity 在此边界 panic，
/// 因为它们不存在账本编码（R5）。
fn encode_float(f: Float) -> BitArray {
  let bits = float_to_bits(f)
  case band(shr(bits, 52), 0x7FF) {
    0x7FF -> panic as "cbor: NaN or Infinity has no ledger encoding"
    _ -> Nil
  }
  let half = f32_bits_to_f16_bits(f64_bits_to_f32_bits(bits))
  case f16_bits_to_f64_bits(half) == bits {
    True -> <<0xF9, half:16>>
    False -> {
      let single = f64_bits_to_f32_bits(bits)
      case f32_bits_to_f64_bits(single) == bits {
        True -> <<0xFA, single:32>>
        False -> <<0xFB, bits:64>>
      }
    }
  }
}

fn float_to_bits(f: Float) -> Int {
  let assert <<bits:64>> = <<f:float>>
  bits
}

fn float_from_bits(bits: Int) -> Float {
  let assert <<f:float>> = <<bits:64>>
  f
}

fn shl(value: Int, shift: Int) -> Int {
  int.bitwise_shift_left(value, shift)
}

fn shr(value: Int, shift: Int) -> Int {
  int.bitwise_shift_right(value, shift)
}

fn band(a: Int, b: Int) -> Int {
  int.bitwise_and(a, b)
}

/// Summary: rounds an f64 bit pattern to the f32 bit pattern, IEEE
/// round-to-nearest-even, including subnormal and overflow handling.
/// 将 f64 位模式 RNE 舍入为 f32 位模式，含次正规与溢出处理。
fn f64_bits_to_f32_bits(bits: Int) -> Int {
  let sign = shr(bits, 63) * 0x8000_0000
  let exp = band(shr(bits, 52), 0x7FF)
  let mant = band(bits, 0xF_FFFF_FFFF_FFFF)
  case exp {
    0x7FF ->
      case mant {
        0 -> sign + 0x7F80_0000
        _ -> {
          let kept = shr(mant, 29)
          // NOTE: a NaN whose payload sits only in the dropped 29 bits must
          // stay NaN, not collapse to Infinity.
          // 载荷只落在被丢弃低 29 位的 NaN 必须保持 NaN，不得退化为 Infinity。
          case kept {
            0 -> sign + 0x7F80_0000 + 1
            _ -> sign + 0x7F80_0000 + kept
          }
        }
      }
    // NOTE: f64 subnormals are far below the f32 subnormal minimum (2^-149),
    // so they flush to signed zero.
    // f64 次正规值远低于 f32 次正规下限（2^-149），直接冲刷为带符号零。
    0 -> sign
    _ -> {
      let e32 = exp - 896
      case e32 {
        _ if e32 >= 255 -> sign + 0x7F80_0000
        _ if e32 < -24 -> sign
        _ if e32 <= 0 ->
          sign + round_nearest_even(0x10_0000_0000_0000 + mant, 30 - e32)
        _ -> {
          let base = e32 * 0x80_0000 + shr(mant, 29)
          let rem = band(mant, 0x1FFF_FFFF)
          sign + base + round_up(base, rem, 0x1000_0000)
        }
      }
    }
  }
}

/// Summary: rounds an f32 bit pattern to the f16 bit pattern, IEEE
/// round-to-nearest-even, including subnormal and overflow handling.
/// 将 f32 位模式 RNE 舍入为 f16 位模式，含次正规与溢出处理。
fn f32_bits_to_f16_bits(bits: Int) -> Int {
  let sign = band(shr(bits, 16), 0x8000)
  let exp = band(shr(bits, 23), 0xFF)
  let mant = band(bits, 0x7F_FFFF)
  case exp {
    0xFF ->
      case mant {
        0 -> sign + 0x7C00
        _ -> sign + 0x7C00 + 0x200
      }
    _ -> {
      let e = exp - 112
      case e {
        _ if e >= 31 -> sign + 0x7C00
        _ if e < -10 -> sign
        _ if e <= 0 -> sign + round_nearest_even(0x80_0000 + mant, 14 - e)
        _ -> {
          let base = e * 0x400 + shr(mant, 13)
          let rem = band(mant, 0x1FFF)
          sign + base + round_up(base, rem, 0x1000)
        }
      }
    }
  }
}

/// Summary: RNE of `full / 2^shift`, returned as an integer.
/// `full / 2^shift` 的 RNE 结果，以整数返回。
fn round_nearest_even(full: Int, shift: Int) -> Int {
  let base = shr(full, shift)
  let rem = band(full, shl(1, shift) - 1)
  let halfway = shl(1, shift - 1)
  base + round_up(base, rem, halfway)
}

fn round_up(base: Int, rem: Int, halfway: Int) -> Int {
  case rem > halfway || { rem == halfway && base % 2 == 1 } {
    True -> 1
    False -> 0
  }
}

/// Summary: widens an f16 bit pattern to the f64 bit pattern, exactly.
/// 将 f16 位模式精确扩展为 f64 位模式。
fn f16_bits_to_f64_bits(half: Int) -> Int {
  let sign = shr(half, 15) * sign64
  let exp = band(shr(half, 10), 0x1F)
  let mant = band(half, 0x3FF)
  case exp {
    0 ->
      case mant {
        0 -> sign
        // NOTE: subnormal half = mant * 2^-24; scaling an exact small integer
        // by a power of two is exact in f64.
        // 次正规半精度 = mant * 2^-24；精确小整数乘以 2 的幂在 f64 中精确。
        _ -> float_to_bits(int.to_float(mant) *. pow2_float(-24)) + sign
      }
    0x1F -> sign + 0x7FF0_0000_0000_0000 + shl(mant, 42)
    _ -> sign + shl(exp + 1008, 52) + shl(mant, 42)
  }
}

/// Summary: widens an f32 bit pattern to the f64 bit pattern, exactly.
/// 将 f32 位模式精确扩展为 f64 位模式。
fn f32_bits_to_f64_bits(single: Int) -> Int {
  let sign = shr(single, 31) * sign64
  let exp = band(shr(single, 23), 0xFF)
  let mant = band(single, 0x7F_FFFF)
  case exp {
    0 ->
      case mant {
        0 -> sign
        _ -> float_to_bits(int.to_float(mant) *. pow2_float(-149)) + sign
      }
    0xFF -> sign + 0x7FF0_0000_0000_0000 + shl(mant, 29)
    _ -> sign + shl(exp + 896, 52) + shl(mant, 29)
  }
}

/// Summary: exact 2^e as a Float, for normal-range e.
/// 以 Float 精确表示 2^e，e 须在正规区间。
fn pow2_float(e: Int) -> Float {
  float_from_bits(shl(e + 1023, 52))
}

/// Summary: decodes exactly one deterministic CBOR item from `input`.
/// 从 `input` 解码恰好一个确定性 CBOR 数据项。
///
/// Params: `input` is the complete byte stream; trailing bytes are an error.
/// 参数 `input` 为完整字节流；尾部多余字节视为错误。
/// Returns: the decoded value; re-encoding it reproduces `input` exactly.
/// 返回解码值；对其再编码可逐字节还原 `input`。
/// Errors: `CborError` for any non-canonical, ill-formed, or non-finite input (R4/R5/R6).
/// 任何非规范、非法或非有限输入返回 `CborError`（R4/R5/R6）。
pub fn decode(input: BitArray) -> Result(Value, CborError) {
  case do_value(input, 0) {
    Error(error) -> Error(error)
    Ok(#(value, rest)) ->
      case rest {
        <<>> -> Ok(value)
        _ -> Error(TrailingData)
      }
  }
}

fn do_value(
  input: BitArray,
  depth: Int,
) -> Result(#(Value, BitArray), CborError) {
  case depth >= max_depth {
    True -> Error(DepthLimitExceeded)
    False ->
      case input {
        <<initial, rest:bits>> -> {
          let major = shr(initial, 5)
          let ai = band(initial, 0x1F)
          case major {
            // NOTE: ai=31 means indefinite-length only for major 2..=5;
            // elsewhere it is reserved (major 0/1/6) or a bare break (major 7,
            // handled in simple_or_float), both malformed.
            // ai=31 仅对 major 2..=5 表示 indefinite-length；对 major 0/1/6 是保留值、
            // 对 major 7 是裸 break（在 simple_or_float 处理），均属 malformed。
            0 | 1 | 6 if ai == 31 ->
              Error(Malformed(
                "additional information 31 not allowed for this major type",
              ))
            0 -> {
              use #(arg, rest) <- result.try(argument(ai, rest))
              Ok(#(Uint(arg), rest))
            }
            1 -> {
              use #(arg, rest) <- result.try(argument(ai, rest))
              Ok(#(Nint(arg), rest))
            }
            2 -> {
              use #(len, rest) <- result.try(argument(ai, rest))
              use Nil <- result.try(guard_count(len, rest))
              use #(bytes, rest) <- result.try(take_bytes(rest, len))
              Ok(#(Bytes(bytes), rest))
            }
            3 -> {
              use #(len, rest) <- result.try(argument(ai, rest))
              use Nil <- result.try(guard_count(len, rest))
              use #(bytes, rest) <- result.try(take_bytes(rest, len))
              case bit_array.to_string(bytes) {
                Ok(text) -> Ok(#(Text(text), rest))
                Error(Nil) -> Error(Malformed("invalid utf-8"))
              }
            }
            4 -> {
              use #(len, rest) <- result.try(argument(ai, rest))
              use Nil <- result.try(guard_count(len, rest))
              decode_array(rest, depth + 1, len, [])
            }
            5 -> {
              use #(len, rest) <- result.try(argument(ai, rest))
              use Nil <- result.try(guard_count(len, rest))
              decode_map(rest, depth + 1, len, [], None)
            }
            6 -> {
              use #(tag, rest) <- result.try(argument(ai, rest))
              use #(inner, rest) <- result.try(do_value(rest, depth + 1))
              Ok(#(Tag(tag, inner), rest))
            }
            // NOTE: major is 3 bits, so 0..=6 are exhaustive above; the
            // fall-through is exactly major 7 (simple/float).
            // major 为 3 位，0..=6 已穷尽；兜底恰好是 major 7（simple/浮点）。
            _ -> simple_or_float(ai, rest)
          }
        }
        _ -> Error(UnexpectedEof)
      }
  }
}

/// Summary: reads an argument in shortest form, rejecting R2 violations.
/// 读取最短形式参数，拒绝违反 R2 的编码。
fn argument(ai: Int, input: BitArray) -> Result(#(Int, BitArray), CborError) {
  case ai {
    24 -> {
      use #(v, rest) <- result.try(take_uint(input, 1))
      case v < 24 {
        True -> Error(NonShortestForm)
        False -> Ok(#(v, rest))
      }
    }
    25 -> wide_argument(input, 2, 0xFF)
    26 -> wide_argument(input, 4, 0xFFFF)
    27 -> wide_argument(input, 8, 0xFFFF_FFFF)
    28 | 29 | 30 -> Error(Malformed("reserved additional information"))
    31 -> Error(IndefiniteLength)
    _ -> Ok(#(ai, input))
  }
}

fn wide_argument(
  input: BitArray,
  width: Int,
  min: Int,
) -> Result(#(Int, BitArray), CborError) {
  use #(v, rest) <- result.try(take_uint(input, width))
  case v <= min {
    True -> Error(NonShortestForm)
    False -> Ok(#(v, rest))
  }
}

/// Summary: guards that `count` items can still fit in the remaining bytes.
/// 校验剩余字节是否还可能容纳 `count` 个数据项。
fn guard_count(count: Int, rest: BitArray) -> Result(Nil, CborError) {
  case count > bit_array.byte_size(rest) {
    True -> Error(UnexpectedEof)
    False -> Ok(Nil)
  }
}

fn take_uint(
  input: BitArray,
  width: Int,
) -> Result(#(Int, BitArray), CborError) {
  let bits = width * 8
  case input {
    <<v:size(bits), rest:bits>> -> Ok(#(v, rest))
    _ -> Error(UnexpectedEof)
  }
}

fn take_bytes(
  input: BitArray,
  len: Int,
) -> Result(#(BitArray, BitArray), CborError) {
  case input {
    <<bytes:size(len)-bytes, rest:bits>> -> Ok(#(bytes, rest))
    _ -> Error(UnexpectedEof)
  }
}

fn decode_array(
  input: BitArray,
  depth: Int,
  count: Int,
  acc: List(Value),
) -> Result(#(Value, BitArray), CborError) {
  case count <= 0 {
    True -> Ok(#(Array(list.reverse(acc)), input))
    False -> {
      use #(item, rest) <- result.try(do_value(input, depth))
      decode_array(rest, depth, count - 1, [item, ..acc])
    }
  }
}

fn decode_map(
  input: BitArray,
  depth: Int,
  count: Int,
  acc: List(#(Value, Value)),
  prev_key: Option(BitArray),
) -> Result(#(Value, BitArray), CborError) {
  case count <= 0 {
    True -> Ok(#(Map(list.reverse(acc)), input))
    False -> {
      use #(key, rest) <- result.try(do_value(input, depth))
      // NOTE: strict decoding implies the re-encoded key equals the consumed
      // key bytes, so key order can be checked on the re-encoding.
      // 严格解码保证键的再编码等于其原始字节，故可直接在再编码上校验键序。
      let key_bytes = encode_value(key)
      use Nil <- result.try(check_key_order(prev_key, key_bytes))
      use #(value, rest) <- result.try(do_value(rest, depth))
      decode_map(
        rest,
        depth,
        count - 1,
        [#(key, value), ..acc],
        Some(key_bytes),
      )
    }
  }
}

fn check_key_order(
  prev_key: Option(BitArray),
  key_bytes: BitArray,
) -> Result(Nil, CborError) {
  case prev_key {
    None -> Ok(Nil)
    Some(prev) ->
      case compare_encoded(prev, key_bytes) {
        order.Lt -> Ok(Nil)
        order.Eq -> Error(DuplicateKey)
        order.Gt -> Error(Malformed("map keys not in length-first order"))
      }
  }
}

fn simple_or_float(
  ai: Int,
  input: BitArray,
) -> Result(#(Value, BitArray), CborError) {
  case ai {
    20 -> Ok(#(Bool(False), input))
    21 -> Ok(#(Bool(True), input))
    22 -> Ok(#(Null, input))
    23 -> Ok(#(Undefined, input))
    24 -> {
      use #(n, rest) <- result.try(take_uint(input, 1))
      case n < 32 {
        True -> Error(Malformed("reserved simple value"))
        False -> Ok(#(Simple(n), rest))
      }
    }
    25 -> {
      use #(raw, rest) <- result.try(take_uint(input, 2))
      admit_finite(f16_bits_to_f64_bits(raw), rest)
    }
    26 -> {
      use #(raw, rest) <- result.try(take_uint(input, 4))
      let widened = f32_bits_to_f64_bits(raw)
      let finite = band(shr(raw, 23), 0xFF) != 0xFF
      case
        finite && f16_bits_to_f64_bits(f32_bits_to_f16_bits(raw)) == widened
      {
        True -> Error(NonShortestForm)
        False -> admit_finite(widened, rest)
      }
    }
    27 -> {
      use #(bits, rest) <- result.try(take_uint(input, 8))
      let single = f64_bits_to_f32_bits(bits)
      let finite = band(shr(bits, 52), 0x7FF) != 0x7FF
      let fits_half = f16_bits_to_f64_bits(f32_bits_to_f16_bits(single)) == bits
      let fits_single = f32_bits_to_f64_bits(single) == bits
      case finite && { fits_half || fits_single } {
        True -> Error(NonShortestForm)
        False -> admit_finite(bits, rest)
      }
    }
    28 | 29 | 30 -> Error(Malformed("reserved additional information"))
    31 -> Error(Malformed("bare break byte"))
    _ -> Ok(#(Simple(ai), input))
  }
}

/// Summary: admits a finite float bit pattern, rejects NaN/Infinity per R5
/// (no ledger encoding).
/// 接受有限浮点位模式；按 R5 拒绝 NaN/Infinity（账本中无合法编码）。
fn admit_finite(
  bits: Int,
  rest: BitArray,
) -> Result(#(Value, BitArray), CborError) {
  case band(shr(bits, 52), 0x7FF) == 0x7FF {
    True -> Error(Malformed("NaN or Infinity has no ledger encoding"))
    False -> Ok(#(Float(float_from_bits(bits)), rest))
  }
}
