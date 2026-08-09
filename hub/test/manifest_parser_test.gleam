//// Structural parser assertions for defaults and reserved Manifest fields.
//// 默认值与预留 Manifest 字段的结构化解析断言。

import gleam/option.{None, Some}
import manifest/parser
import manifest/types
import simplifile

pub fn parse_when_reserved_fields_present_retains_complete_values_test() {
  let assert Ok(manifest) = read_valid("valid_02_queue.yaml")
  assert manifest.goal == types.Heal
  assert manifest.strategy
    == Some(
      types.Strategy(canary: [
        types.CanaryCount(2),
        types.CanaryPercent(25),
        types.CanaryRest,
      ]),
    )
  assert manifest.delivery
    == Some(types.Queue(ttl: types.Duration(milliseconds: 86_400_000)))
  assert manifest.abort == Some(types.Abort(probe_fail_rate: 0.005))
}

pub fn parse_when_block_canary_has_bare_rest_accepts_spec_form_test() {
  let assert Ok(manifest) = read_valid("valid_01_full.yaml")
  assert manifest.strategy
    == Some(
      types.Strategy(canary: [
        types.CanaryCount(1),
        types.CanaryPercent(10),
        types.CanaryRest,
      ]),
    )
  assert manifest.budget.deadline == Some(types.Duration(milliseconds: 600_000))
}

pub fn parse_when_rollback_approval_is_absent_uses_human_gate_test() {
  let assert Ok(manifest) = read_valid("valid_02_queue.yaml")
  assert manifest.rollback
    == Some(types.Rollback(
      scope: types.FailedStage,
      approval: types.HumanIfDataWritten,
    ))
}

pub fn parse_when_optional_sections_are_absent_keeps_empty_overrides_test() {
  let assert Ok(manifest) = read_valid("valid_03_minimal.yaml")
  assert manifest.constraints == []
  assert manifest.success == []
  assert manifest.strategy == None
  assert manifest.abort == None
  assert manifest.delivery == None
  assert manifest.rollback == None
  assert manifest.budget
    == types.Budget(
      max_actions: None,
      max_replans: None,
      deadline: None,
      replan_cooldown: None,
      plan_commit_window: None,
    )
}

pub fn parse_when_document_is_empty_reports_position_test() {
  assert parser.parse("")
    == Error(parser.ParseError(
      path: "",
      line: 1,
      column: 1,
      message: "expected one YAML document, found none",
    ))
}

fn read_valid(name: String) -> Result(types.Manifest, parser.ParseError) {
  let assert Ok(source) = simplifile.read("test/manifests/" <> name)
  parser.parse(source)
}
