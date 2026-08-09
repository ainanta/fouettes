//// Manifest v2 YAML and deterministic-CBOR golden coverage.
//// Manifest v2 YAML 与确定性 CBOR golden 覆盖。

import cbor_vectors
import gleam/list
import gleam/string
import manifest/cbor as manifest_cbor
import manifest/parser
import simplifile

const manifest_dir = "test/manifests"

type NegativeCase {
  NegativeCase(
    file: String,
    path: String,
    line: Int,
    column: Int,
    message: String,
  )
}

pub fn valid_manifest_goldens_when_parsed_match_deterministic_cbor_test() {
  let names = manifest_names("valid_", ".yaml")
  assert list.length(names) >= 5
  list.each(names, fn(name) {
    let source = read_manifest(name)
    let assert Ok(manifest) = parser.parse(source)
    let expected =
      read_manifest(string.replace(name, ".yaml", ".hex"))
      |> string.trim
    let encoded = manifest_cbor.encode(manifest)
    assert cbor_vectors.hex_encode(encoded) == expected
    assert manifest_cbor.encode(manifest) == encoded
  })
}

pub fn invalid_manifest_goldens_when_parsed_report_precise_locations_test() {
  let cases = negative_cases()
  assert list.length(cases) >= 10
  list.each(cases, fn(negative_case) {
    assert parser.parse(read_manifest(negative_case.file))
      == Error(parser.ParseError(
        path: negative_case.path,
        line: negative_case.line,
        column: negative_case.column,
        message: negative_case.message,
      ))
  })
}

fn manifest_names(prefix: String, suffix: String) -> List(String) {
  let assert Ok(names) = simplifile.read_directory(manifest_dir)
  names
  |> list.filter(fn(name) {
    string.starts_with(name, prefix) && string.ends_with(name, suffix)
  })
  |> list.sort(string.compare)
}

fn read_manifest(name: String) -> String {
  let assert Ok(source) = simplifile.read(manifest_dir <> "/" <> name)
  source
}

fn negative_cases() -> List(NegativeCase) {
  [
    NegativeCase(
      "invalid_01_syntax.yaml",
      "",
      1,
      14,
      "Unfinished flow collection",
    ),
    NegativeCase(
      "invalid_02_multiple_documents.yaml",
      "",
      3,
      1,
      "expected exactly one YAML document",
    ),
    NegativeCase(
      "invalid_03_unknown_field.yaml",
      "surprise",
      3,
      1,
      "unknown field",
    ),
    NegativeCase(
      "invalid_04_unknown_nested.yaml",
      "budget.internal",
      5,
      3,
      "unknown field",
    ),
    NegativeCase(
      "invalid_05_duplicate_field.yaml",
      "goal",
      2,
      1,
      "duplicate field",
    ),
    NegativeCase(
      "invalid_06_missing_target.yaml",
      "target",
      1,
      1,
      "missing required field",
    ),
    NegativeCase(
      "invalid_07_invalid_goal.yaml",
      "goal",
      1,
      7,
      "expected one of deploy, heal, organize",
    ),
    NegativeCase(
      "invalid_08_target_type.yaml",
      "target.svc",
      2,
      16,
      "expected a string",
    ),
    NegativeCase(
      "invalid_09_bad_duration.yaml",
      "budget.deadline",
      4,
      13,
      "expected a positive duration with s, m, or h unit",
    ),
    NegativeCase(
      "invalid_10_budget_range.yaml",
      "budget.max-actions",
      4,
      16,
      "expected an integer greater than zero",
    ),
    NegativeCase(
      "invalid_11_canary_variants.yaml",
      "strategy.canary[0]",
      4,
      13,
      "a canary stage must have exactly one variant",
    ),
    NegativeCase(
      "invalid_12_canary_rest_order.yaml",
      "strategy.canary[0]",
      4,
      13,
      "rest must be the final canary stage",
    ),
    NegativeCase(
      "invalid_13_percentage.yaml",
      "abort.probe-fail-rate",
      3,
      27,
      "percentage must be in 0%..100%",
    ),
    NegativeCase(
      "invalid_14_queue_duration.yaml",
      "delivery.queue.ttl",
      3,
      27,
      "expected a positive duration with s, m, or h unit",
    ),
    NegativeCase(
      "invalid_15_selector_type.yaml",
      "target.nodes.selector.env",
      2,
      47,
      "expected a string, integer, or boolean selector value",
    ),
    NegativeCase(
      "invalid_16_duplicate_nested.yaml",
      "budget.deadline",
      5,
      3,
      "duplicate field",
    ),
    NegativeCase(
      "invalid_17_large_budget.yaml",
      "budget.max-actions",
      4,
      16,
      "integer exceeds u64 range",
    ),
    NegativeCase(
      "invalid_18_large_duration.yaml",
      "budget.deadline",
      4,
      13,
      "duration exceeds u64 milliseconds",
    ),
    NegativeCase(
      "invalid_19_selector_integer.yaml",
      "target.nodes.selector.shard",
      2,
      49,
      "selector integer is outside the CBOR integer range",
    ),
  ]
}
