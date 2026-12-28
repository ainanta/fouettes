//// Shared-vector tests for QID hashing, paths and deterministic serialization.
//// QID 哈希、路径与确定性序列化的共享向量测试。

import cbor_gleam as cbor
import cbor_vectors
import gleam/bit_array
import gleam/dynamic/decode.{type Decoder}
import gleam/int
import gleam/json
import gleam/list
import qid
import simplifile

type HashVector {
  HashVector(input: String, hash: String)
}

type TripleVector {
  TripleVector(path: String, type_code: Int, version: Int, hex: String)
}

type Vectors {
  Vectors(
    hash_vectors: List(HashVector),
    canonical_paths: List(String),
    invalid_paths: List(String),
    triple: TripleVector,
  )
}

fn hash_vector_decoder() -> Decoder(HashVector) {
  use input <- decode.field("input", decode.string)
  use hash <- decode.field("hash", decode.string)
  decode.success(HashVector(input:, hash:))
}

fn triple_vector_decoder() -> Decoder(TripleVector) {
  use path <- decode.field("path", decode.string)
  use type_code <- decode.field("type", decode.int)
  use version <- decode.field("version", decode.int)
  use hex <- decode.field("hex", decode.string)
  decode.success(TripleVector(path:, type_code:, version:, hex:))
}

fn vectors_decoder() -> Decoder(Vectors) {
  use hash_vectors <- decode.field(
    "hash_vectors",
    decode.list(hash_vector_decoder()),
  )
  use canonical_paths <- decode.field(
    "canonical_paths",
    decode.list(decode.string),
  )
  use invalid_paths <- decode.field("invalid_paths", decode.list(decode.string))
  use triple <- decode.field("qid_vector", triple_vector_decoder())
  decode.success(Vectors(
    hash_vectors:,
    canonical_paths:,
    invalid_paths:,
    triple:,
  ))
}

fn load_vectors() -> Vectors {
  let assert Ok(text) = simplifile.read("../proto/test-vectors/qid/paths.json")
  let assert Ok(vectors) = json.parse(text, vectors_decoder())
  vectors
}

pub fn fnv1a64_shared_vectors_match_reference_values_test() {
  let vectors = load_vectors()
  list.each(vectors.hash_vectors, fn(vector) {
    let assert Ok(expected) = int.base_parse(vector.hash, 16)
    assert qid.fnv1a64(bit_array.from_string(vector.input)) == expected
  })
}

pub fn canonical_path_shared_vectors_have_expected_acceptance_test() {
  let vectors = load_vectors()
  list.each(vectors.canonical_paths, fn(path) {
    assert qid.validate_canonical_path(path) == Ok(path)
    assert qid.hash_path(path) |> result_is_ok
  })
  list.each(vectors.invalid_paths, fn(path) {
    assert qid.validate_canonical_path(path) |> result_is_error
    assert qid.hash_path(path) |> result_is_error
  })
}

fn result_is_ok(result: Result(a, b)) -> Bool {
  case result {
    Ok(_) -> True
    Error(_) -> False
  }
}

fn result_is_error(result: Result(a, b)) -> Bool {
  !result_is_ok(result)
}

pub fn qid_shared_vector_serializes_to_identical_cbor_test() {
  let vector = load_vectors().triple
  let assert Ok(path) = int.base_parse(vector.path, 16)
  let qid_type = case vector.type_code {
    0 -> qid.File
    0x80 -> qid.Directory
    _ -> panic as "unexpected QID vector type"
  }
  let assert Ok(value) = qid.new(path:, qid_type:, version: vector.version)
  let assert Ok(expected) = cbor_vectors.hex_decode(vector.hex)
  assert qid.encode(value) == expected
  assert qid.decode(expected) == Ok(value)
}

pub fn path_hash_to_signed_when_high_bit_is_set_preserves_bits_test() {
  let hash = 0xA430_D846_80AA_BD0B
  assert qid.path_hash_to_signed(hash) == -6_615_550_055_289_275_125
}

pub fn decode_when_fields_are_invalid_rejects_test() {
  let unknown_type =
    cbor.encode(
      cbor.Map([
        #(cbor.Text("path"), cbor.Uint(1)),
        #(cbor.Text("type"), cbor.Uint(1)),
        #(cbor.Text("version"), cbor.Uint(0)),
      ]),
    )
  assert qid.decode(unknown_type) == Error(qid.UnknownType(code: 1))

  let overflow =
    cbor.encode(
      cbor.Map([
        #(cbor.Text("path"), cbor.Uint(1)),
        #(cbor.Text("type"), cbor.Uint(0)),
        #(cbor.Text("version"), cbor.Uint(0x1_0000_0000)),
      ]),
    )
  assert qid.decode(overflow) == Error(qid.InvalidField(name: "version"))

  let missing = cbor.encode(cbor.Map([#(cbor.Text("path"), cbor.Uint(1))]))
  assert qid.decode(missing) == Error(qid.MissingField(name: "type"))
}
