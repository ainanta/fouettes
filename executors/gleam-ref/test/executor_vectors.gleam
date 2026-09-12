//// Shared executor golden-vector loading for the Gleam protocol tests.
//// Gleam 协议测试使用的共享 executor golden 向量加载。

import gleam/dict
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import gleam/string
import simplifile

const vector_directory = "../../proto/test-vectors/executor"

/// Summary: one shared executor vector with its expected message category.
/// 一个共享 executor 向量及其预期消息类别。
pub type Vector {
  Vector(name: String, message: String, bytes: BitArray)
}

/// Summary: loads every executor vector in deterministic filename order.
/// 按确定文件名顺序加载全部 executor 向量。
pub fn load() -> List(Vector) {
  let assert Ok(names) = simplifile.read_directory(vector_directory)
  names
  |> list.filter(string.ends_with(_, ".json"))
  |> list.sort(string.compare)
  |> list.map(load_vector)
}

fn load_vector(name: String) -> Vector {
  let assert Ok(text) = simplifile.read(vector_directory <> "/" <> name)
  let assert Ok(root) =
    json.parse(text, decode.dict(decode.string, decode.dynamic))
  let assert Ok(message_dynamic) = dict.get(root, "message")
  let assert Ok(message) = decode.run(message_dynamic, decode.string)
  let assert Ok(hex_dynamic) = dict.get(root, "hex")
  let assert Ok(hex) = decode.run(hex_dynamic, decode.string)
  let assert Ok(bytes) = hex_decode(hex)
  Vector(name:, message:, bytes:)
}

fn hex_decode(hex: String) -> Result(BitArray, Nil) {
  use bytes <- result.try(
    hex
    |> string.to_graphemes
    |> list.sized_chunk(2)
    |> list.try_map(fn(pair) { int.base_parse(string.concat(pair), 16) }),
  )
  Ok(list.fold(bytes, <<>>, fn(acc, byte) { <<acc:bits, byte>> }))
}
