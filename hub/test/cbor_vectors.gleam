//// Shared-vector harness support: path constants, JSON loading, hex helpers.
//// 共享向量 harness 支撑：路径常量、JSON 加载、hex 辅助。
////
//// NOTE: every relative path the tests use lives here and nowhere else;
//// paths are relative to the hub project root (gleam test cwd).
//// 测试用到的相对路径全部集中在本文；路径相对 hub 工程根（gleam test 的工作目录）。

import cbor_gleam.{type Value} as cbor
import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import gleam/string
import simplifile

/// Shared deterministic-CBOR vectors, one JSON file per case.
/// 共享确定性 CBOR 向量目录，每文件一个用例。
pub const vector_dir = "../proto/test-vectors/cbor"

/// Cross-language fixture: 1000 hex lines produced by the documented
/// fixed-seed generator (see docs/cbor-determinism.md).
/// 跨语言 fixture：由文档化固定种子生成器产出的 1000 行 hex（见 docs/cbor-determinism.md）。
pub const cross_lang_hex_file = "../proto/test-vectors/cbor/cross-lang-1000.hex"

/// Shared Intent and response golden vectors, one JSON file per case.
/// 共享 Intent 与响应 golden 向量，每文件一个用例。
pub const intent_vector_dir = "../proto/test-vectors/intent"

/// Shared uplink envelope golden vectors, one JSON file per case.
/// 共享 uplink envelope golden 向量，每文件一个用例。
pub const uplink_vector_dir = "../proto/test-vectors/uplink"

/// Summary: one loaded vector file.
/// 一个已加载的向量文件。
pub type Vector {
  Vector(
    name: String,
    decoded: Result(JsonData, Nil),
    bytes: BitArray,
    valid: Bool,
    reject_rule: Result(String, Nil),
  )
}

/// Summary: untyped JSON tree, the intermediate between vector files and `Value`.
/// 无类型 JSON 树，向量文件与 `Value` 之间的中间表示。
pub type JsonData {
  JNull
  JBool(Bool)
  JInt(Int)
  JFloat(Float)
  JText(String)
  JArray(List(JsonData))
  JObject(List(#(String, JsonData)))
}

/// Summary: loads every `*.json` vector in `vector_dir`, sorted by file name.
/// 加载 `vector_dir` 下全部 `*.json` 向量，按文件名排序。
pub fn load_vectors() -> List(Vector) {
  let assert Ok(names) = simplifile.read_directory(vector_dir)
  names
  |> list.filter(string.ends_with(_, ".json"))
  |> list.sort(string.compare)
  |> list.map(load_vector)
}

fn load_vector(name: String) -> Vector {
  let assert Ok(text) = simplifile.read(vector_dir <> "/" <> name)
  let assert Ok(root) =
    json.parse(text, decode.dict(decode.string, decode.dynamic))
    |> result.replace_error(Nil)
  let get = fn(key) { dict.get(root, key) |> result.replace_error(Nil) }
  Vector(
    name:,
    decoded: {
      use d <- result.try(get("decoded"))
      use dyn <- result.try(
        decode.run(d, decode.dynamic) |> result.replace_error(Nil),
      )
      json_data_from_dynamic(dyn)
    },
    bytes: {
      let assert Ok(hex_dyn) = get("hex")
      let assert Ok(hex) = decode.run(hex_dyn, decode.string)
      let assert Ok(bytes) = hex_decode(hex)
      bytes
    },
    valid: {
      let assert Ok(valid_dyn) = get("valid")
      let assert Ok(valid) = decode.run(valid_dyn, decode.bool)
      valid
    },
    reject_rule: {
      use rule_dyn <- result.try(get("reject_rule"))
      decode.run(rule_dyn, decode.string) |> result.replace_error(Nil)
    },
  )
}

/// Summary: converts parsed JSON dynamic data into the untyped tree.
/// 将解析出的 JSON dynamic 数据转换为无类型树。
///
/// NOTE: JSON parsing only yields the atom `null` outside bool/int/float/
/// string/list/dict, so any other classify outcome is treated as `JNull`.
/// JSON 解析在 bool/int/float/string/list/dict 之外只会产出原子 `null`，
/// 其余 classify 结果一律视为 `JNull`。
pub fn json_data_from_dynamic(data: Dynamic) -> Result(JsonData, Nil) {
  case dynamic.classify(data) {
    "Int" -> as_result(decode.run(data, decode.int), JInt)
    "Float" -> as_result(decode.run(data, decode.float), JFloat)
    "String" -> as_result(decode.run(data, decode.string), JText)
    "Bool" -> as_result(decode.run(data, decode.bool), JBool)
    "List" -> {
      use items <- result.try(
        decode.run(data, decode.list(decode.dynamic))
        |> result.replace_error(Nil),
      )
      use converted <- result.try(list.try_map(items, json_data_from_dynamic))
      Ok(JArray(converted))
    }
    "Dict" -> {
      use entries <- result.try(
        decode.run(data, decode.dict(decode.string, decode.dynamic))
        |> result.replace_error(Nil),
      )
      use converted <- result.try(
        list.try_map(dict.to_list(entries), fn(pair) {
          use value <- result.try(json_data_from_dynamic(pair.1))
          Ok(#(pair.0, value))
        }),
      )
      Ok(JObject(converted))
    }
    _ -> Ok(JNull)
  }
}

fn as_result(
  r: Result(a, List(decode.DecodeError)),
  wrap: fn(a) -> JsonData,
) -> Result(JsonData, Nil) {
  result.map(r, wrap) |> result.replace_error(Nil)
}

/// Summary: converts the vector's JSON representation into the CBOR data model.
/// 将向量中的 JSON 表示转换为 CBOR 数据模型。
///
/// NOTE: `$bytes` holds a hex byte string; `$map` holds key/value pairs in
/// logical order (the encoder re-sorts). Plain objects become text-keyed maps.
/// `$bytes` 为十六进制字节串约定；`$map` 为按逻辑顺序给出的键值对约定
///（编码器负责重排）。普通对象转换为文本键 map。
pub fn value_from_json(data: JsonData) -> Value {
  case data {
    JNull -> cbor.Null
    JBool(b) -> cbor.Bool(b)
    JInt(i) ->
      case i >= 0 {
        True -> cbor.Uint(i)
        False -> cbor.Nint(-1 - i)
      }
    JFloat(f) -> cbor.Float(f)
    JText(s) -> cbor.Text(s)
    JArray(items) -> cbor.Array(list.map(items, value_from_json))
    JObject(pairs) ->
      case pairs {
        [#("$bytes", JText(hex))] -> {
          let assert Ok(bytes) = hex_decode(hex)
          cbor.Bytes(bytes)
        }
        [#("$map", JArray(pair_list))] ->
          cbor.Map(
            list.map(pair_list, fn(pair) {
              let assert JArray([k, v]) = pair
              #(value_from_json(k), value_from_json(v))
            }),
          )
        _ ->
          cbor.Map(
            list.map(pairs, fn(pair) {
              #(cbor.Text(pair.0), value_from_json(pair.1))
            }),
          )
      }
  }
}

/// Summary: decodes an even-length lowercase/uppercase hex string into bytes.
/// 将偶数长度 hex 字符串解码为字节。
pub fn hex_decode(hex: String) -> Result(BitArray, Nil) {
  use bytes <- result.try(
    hex
    |> string.to_graphemes
    |> list.sized_chunk(2)
    |> list.try_map(fn(pair) { int.base_parse(string.concat(pair), 16) }),
  )
  Ok(list.fold(bytes, <<>>, fn(acc, byte) { <<acc:bits, byte>> }))
}

/// Summary: encodes bytes as a lowercase hex string, for diffs and messages.
/// 将字节编码为小写 hex 字符串，用于比对与报错信息。
pub fn hex_encode(bytes: BitArray) -> String {
  hex_encode_loop(bytes, "")
}

fn hex_encode_loop(bytes: BitArray, acc: String) -> String {
  case bytes {
    <<byte, rest:bits>> -> {
      let pair =
        int.to_base16(byte)
        |> string.lowercase
        |> string.pad_start(to: 2, with: "0")
      hex_encode_loop(rest, acc <> pair)
    }
    _ -> acc
  }
}
