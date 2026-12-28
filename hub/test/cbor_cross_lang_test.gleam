//// Cross-language consistency: the documented fixed-seed generator must
//// produce the same hex as the Rust side, committed in the fixture file.
//// 跨语言一致性：文档化的固定种子生成器产出必须与 Rust 端一致，
//// 以提交的 fixture 文件为准。

import cbor_crossgen
import cbor_gleam as cbor
import cbor_vectors
import gleam/int
import gleam/list
import gleam/string
import simplifile

pub fn cross_lang_random_values_match_rust_fixture_test() {
  let assert Ok(text) = simplifile.read(cbor_vectors.cross_lang_hex_file)
  let lines =
    text
    |> string.split("\n")
    |> list.filter(fn(line) { line != "" })
  assert list.length(lines) == cbor_crossgen.case_count
  list.index_fold(
    lines,
    cbor_crossgen.Rng(cbor_crossgen.seed),
    fn(rng, line, i) {
      let #(value, rng) = cbor_crossgen.gen_value(rng, 0)
      let encoded = cbor.encode(value)
      let got = cbor_vectors.hex_encode(encoded)
      case cbor.decode(encoded) {
        Ok(_) -> Nil
        Error(error) ->
          panic as {
            "generated fixture is not decodable at case "
            <> int.to_string(i)
            <> ": "
            <> cbor.reject_rule(error)
          }
      }
      case got == line {
        True -> rng
        False ->
          panic as {
            "cross-lang mismatch at case "
            <> int.to_string(i)
            <> ": got "
            <> got
            <> " want "
            <> line
          }
      }
    },
  )
}
