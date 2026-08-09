//// Closed-schema Manifest v2 parsing with field paths and source positions.
//// 带字段路径与源位置的封闭 schema Manifest v2 解析。

import gleam/float
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import manifest/types
import manifest/yaml.{type Node}

const max_u64 = 0xFFFF_FFFF_FFFF_FFFF

const min_cbor_int = -0x1_0000_0000_0000_0000

const top_level_fields = [
  "goal", "target", "constraints", "budget", "strategy", "success", "abort",
  "delivery", "rollback",
]

/// Summary: one schema or YAML diagnostic with a stable dotted field path.
/// 带稳定点分字段路径的一条 schema 或 YAML 诊断。
pub type ParseError {
  ParseError(path: String, line: Int, column: Int, message: String)
}

/// Summary: parses one Manifest v2 YAML document without submission-time policy checks.
/// 解析一个 Manifest v2 YAML 文档，不执行提交时策略检查。
/// Params: source is UTF-8 YAML; reserved canary, queue and percentage fields are accepted.
/// source 为 UTF-8 YAML；预留的 canary、queue 与百分比字段均可接受。
/// Returns: all supported fields are retained in the strongly typed domain model.
/// 所有受支持字段均保留在强类型领域模型中。
/// Errors: unknown or duplicate fields, missing fields, invalid types, units, enums,
/// ranges and YAML syntax are rejected with path, line and column.
/// 未知或重复字段、缺失字段、非法类型、单位、枚举、范围及 YAML 语法均带路径、行、列拒绝。
/// Side effects: only YAML library initialization; schema validation itself is pure.
/// 副作用仅为 YAML 库初始化；schema 校验本身为纯函数。
pub fn parse(source: String) -> Result(types.Manifest, ParseError) {
  use root <- result.try(
    yaml.parse(source)
    |> result.map_error(fn(error) {
      ParseError("", error.line, error.column, error.message)
    }),
  )
  parse_manifest(root)
}

fn parse_manifest(root: Node) -> Result(types.Manifest, ParseError) {
  use fields <- result.try(object(root, "", top_level_fields))
  use goal_node <- result.try(required(fields, root, "", "goal"))
  use goal <- result.try(parse_goal(goal_node, "goal"))
  use target_node <- result.try(required(fields, root, "", "target"))
  use target <- result.try(parse_target(target_node, "target"))
  use constraints <- result.try(
    optional_with_default(fields, "", "constraints", parse_constraints, []),
  )
  use budget <- result.try(optional_with_default(
    fields,
    "",
    "budget",
    parse_budget,
    empty_budget(),
  ))
  use strategy <- result.try(optional(fields, "", "strategy", parse_strategy))
  use success <- result.try(
    optional_with_default(fields, "", "success", parse_success, []),
  )
  use abort <- result.try(optional(fields, "", "abort", parse_abort))
  use delivery <- result.try(optional(fields, "", "delivery", parse_delivery))
  use rollback <- result.try(optional(fields, "", "rollback", parse_rollback))
  Ok(types.Manifest(
    goal:,
    target:,
    constraints:,
    budget:,
    strategy:,
    success:,
    abort:,
    delivery:,
    rollback:,
  ))
}

fn parse_goal(node: Node, path: String) -> Result(types.Goal, ParseError) {
  use value <- result.try(text(node, path))
  case value {
    "deploy" -> Ok(types.Deploy)
    "heal" -> Ok(types.Heal)
    "organize" -> Ok(types.Organize)
    _ -> Error(at(node, path, "expected one of deploy, heal, organize"))
  }
}

fn parse_target(node: Node, path: String) -> Result(types.Target, ParseError) {
  use fields <- result.try(object(node, path, ["svc", "nodes"]))
  use svc_node <- result.try(required(fields, node, path, "svc"))
  use svc <- result.try(nonempty_text(svc_node, child(path, "svc")))
  use nodes_node <- result.try(required(fields, node, path, "nodes"))
  use nodes <- result.try(parse_nodes(nodes_node, child(path, "nodes")))
  Ok(types.Target(svc:, nodes:))
}

fn parse_nodes(node: Node, path: String) -> Result(types.Nodes, ParseError) {
  use fields <- result.try(object(node, path, ["selector"]))
  use selector_node <- result.try(required(fields, node, path, "selector"))
  use selector <- result.try(parse_selector(
    selector_node,
    child(path, "selector"),
  ))
  Ok(types.Nodes(selector:))
}

fn parse_selector(
  node: Node,
  path: String,
) -> Result(List(#(String, types.SelectorValue)), ParseError) {
  case node.kind {
    yaml.Map(pairs) -> selector_pairs(pairs, path, [])
    _ -> Error(expected(node, path, "a selector mapping"))
  }
}

fn selector_pairs(
  pairs: List(#(Node, Node)),
  path: String,
  acc: List(#(String, types.SelectorValue)),
) -> Result(List(#(String, types.SelectorValue)), ParseError) {
  case pairs {
    [] -> Ok(list.reverse(acc))
    [#(key, value), ..rest] ->
      case key.kind {
        yaml.Text("") -> Error(at(key, path, "selector keys must be non-empty"))
        yaml.Text(name) -> {
          let item_path = child(path, name)
          use Nil <- result.try(case list.key_find(acc, name) {
            Ok(_) -> Error(at(key, item_path, "duplicate selector key"))
            Error(Nil) -> Ok(Nil)
          })
          use parsed <- result.try(parse_selector_value(value, item_path))
          selector_pairs(rest, path, [#(name, parsed), ..acc])
        }
        _ -> Error(at(key, path, "selector keys must be strings"))
      }
  }
}

fn parse_selector_value(
  node: Node,
  path: String,
) -> Result(types.SelectorValue, ParseError) {
  case node.kind {
    yaml.Text(value) -> Ok(types.SelectorText(value))
    yaml.Integer(value) -> selector_integer(node, path, value)
    yaml.Boolean(value) -> Ok(types.SelectorBool(value))
    _ ->
      Error(expected(node, path, "a string, integer, or boolean selector value"))
  }
}

fn selector_integer(
  node: Node,
  path: String,
  value: Int,
) -> Result(types.SelectorValue, ParseError) {
  case value >= min_cbor_int && value <= max_u64 {
    True -> Ok(types.SelectorInt(value))
    False ->
      Error(at(node, path, "selector integer is outside the CBOR integer range"))
  }
}

fn parse_constraints(
  node: Node,
  path: String,
) -> Result(List(types.Constraint), ParseError) {
  sequence(node, path, parse_constraint)
}

fn parse_constraint(
  node: Node,
  path: String,
) -> Result(types.Constraint, ParseError) {
  use fields <- result.try(object(node, path, ["no-touch"]))
  use value_node <- result.try(required(fields, node, path, "no-touch"))
  use value <- result.try(nonempty_text(value_node, child(path, "no-touch")))
  case fields {
    [_] -> Ok(types.NoTouch(path: value))
    _ -> Error(at(node, path, "a constraint must contain exactly no-touch"))
  }
}

fn empty_budget() -> types.Budget {
  types.Budget(
    max_actions: None,
    max_replans: None,
    deadline: None,
    replan_cooldown: None,
    plan_commit_window: None,
  )
}

fn parse_budget(node: Node, path: String) -> Result(types.Budget, ParseError) {
  use fields <- result.try(
    object(node, path, [
      "max-actions", "max-replans", "deadline", "replan-cooldown",
      "plan-commit-window",
    ]),
  )
  use max_actions <- result.try(optional(
    fields,
    path,
    "max-actions",
    positive_integer,
  ))
  use max_replans <- result.try(optional(
    fields,
    path,
    "max-replans",
    nonnegative_integer,
  ))
  use deadline <- result.try(optional(fields, path, "deadline", duration))
  use replan_cooldown <- result.try(optional(
    fields,
    path,
    "replan-cooldown",
    nonnegative_integer,
  ))
  use plan_commit_window <- result.try(optional(
    fields,
    path,
    "plan-commit-window",
    nonnegative_integer,
  ))
  Ok(types.Budget(
    max_actions:,
    max_replans:,
    deadline:,
    replan_cooldown:,
    plan_commit_window:,
  ))
}

fn parse_strategy(
  node: Node,
  path: String,
) -> Result(types.Strategy, ParseError) {
  use fields <- result.try(object(node, path, ["canary"]))
  use canary_node <- result.try(required(fields, node, path, "canary"))
  use canary <- result.try(parse_canary(canary_node, child(path, "canary")))
  Ok(types.Strategy(canary:))
}

fn parse_canary(
  node: Node,
  path: String,
) -> Result(List(types.CanaryStage), ParseError) {
  case node.kind {
    yaml.Sequence([]) -> Error(at(node, path, "canary must not be empty"))
    yaml.Sequence(items) -> canary_stages(items, path, 0, [])
    _ -> Error(expected(node, path, "a canary sequence"))
  }
}

fn canary_stages(
  items: List(Node),
  path: String,
  index: Int,
  acc: List(types.CanaryStage),
) -> Result(List(types.CanaryStage), ParseError) {
  case items {
    [] -> Ok(list.reverse(acc))
    [item, ..rest] -> {
      let item_path = indexed(path, index)
      use stage <- result.try(parse_canary_stage(item, item_path))
      case stage, rest {
        types.CanaryRest, [_, ..] ->
          Error(at(item, item_path, "rest must be the final canary stage"))
        _, [] -> Ok(list.reverse([stage, ..acc]))
        _, _ -> canary_stages(rest, path, index + 1, [stage, ..acc])
      }
    }
  }
}

fn parse_canary_stage(
  node: Node,
  path: String,
) -> Result(types.CanaryStage, ParseError) {
  use fields <- result.try(object(node, path, ["count", "percent", "rest"]))
  case fields {
    [#("count", value)] -> {
      use count <- result.try(positive_integer(value, child(path, "count")))
      Ok(types.CanaryCount(count))
    }
    [#("percent", value)] -> {
      use percent <- result.try(positive_integer(value, child(path, "percent")))
      case percent <= 100 {
        True -> Ok(types.CanaryPercent(percent))
        False ->
          Error(at(value, child(path, "percent"), "percent must be in 1..100"))
      }
    }
    [#("rest", value)] ->
      case value.kind {
        yaml.Null -> Ok(types.CanaryRest)
        _ -> Error(expected(value, child(path, "rest"), "null"))
      }
    [] -> Error(at(node, path, "missing canary stage variant"))
    _ -> Error(at(node, path, "a canary stage must have exactly one variant"))
  }
}

fn parse_success(
  node: Node,
  path: String,
) -> Result(List(types.SuccessCriterion), ParseError) {
  sequence(node, path, parse_success_criterion)
}

fn parse_success_criterion(
  node: Node,
  path: String,
) -> Result(types.SuccessCriterion, ParseError) {
  use fields <- result.try(object(node, path, ["probe", "duration"]))
  use probe_node <- result.try(required(fields, node, path, "probe"))
  use probe <- result.try(nonempty_text(probe_node, child(path, "probe")))
  use duration_node <- result.try(required(fields, node, path, "duration"))
  use duration <- result.try(duration(duration_node, child(path, "duration")))
  Ok(types.SuccessCriterion(probe:, duration:))
}

fn parse_abort(node: Node, path: String) -> Result(types.Abort, ParseError) {
  use fields <- result.try(object(node, path, ["probe-fail-rate"]))
  use rate_node <- result.try(required(fields, node, path, "probe-fail-rate"))
  use rate <- result.try(percentage(rate_node, child(path, "probe-fail-rate")))
  Ok(types.Abort(probe_fail_rate: rate))
}

fn parse_delivery(
  node: Node,
  path: String,
) -> Result(types.Delivery, ParseError) {
  case node.kind {
    yaml.Text("immediate") -> Ok(types.Immediate)
    yaml.Text(_) ->
      Error(at(node, path, "expected immediate or a queue mapping"))
    yaml.Map(_) -> {
      use fields <- result.try(object(node, path, ["queue"]))
      use queue_node <- result.try(required(fields, node, path, "queue"))
      use queue_fields <- result.try(
        object(queue_node, child(path, "queue"), ["ttl"]),
      )
      use ttl_node <- result.try(required(
        queue_fields,
        queue_node,
        child(path, "queue"),
        "ttl",
      ))
      use ttl <- result.try(duration(ttl_node, child(path, "queue.ttl")))
      case fields {
        [_] -> Ok(types.Queue(ttl:))
        _ -> Error(at(node, path, "delivery must contain exactly queue"))
      }
    }
    _ -> Error(at(node, path, "expected immediate or a queue mapping"))
  }
}

fn parse_rollback(
  node: Node,
  path: String,
) -> Result(types.Rollback, ParseError) {
  use fields <- result.try(object(node, path, ["scope", "approval"]))
  use scope_node <- result.try(required(fields, node, path, "scope"))
  use scope <- result.try(rollback_scope(scope_node, child(path, "scope")))
  use approval <- result.try(case list.key_find(fields, "approval") {
    Ok(approval_node) ->
      rollback_approval(approval_node, child(path, "approval"))
    Error(Nil) -> Ok(types.HumanIfDataWritten)
  })
  Ok(types.Rollback(scope:, approval:))
}

fn rollback_scope(
  node: Node,
  path: String,
) -> Result(types.RollbackScope, ParseError) {
  use value <- result.try(text(node, path))
  case value {
    "failed-stage" -> Ok(types.FailedStage)
    _ -> Error(at(node, path, "expected failed-stage"))
  }
}

fn rollback_approval(
  node: Node,
  path: String,
) -> Result(types.RollbackApproval, ParseError) {
  use value <- result.try(text(node, path))
  case value {
    "human-if-data-written" -> Ok(types.HumanIfDataWritten)
    _ -> Error(at(node, path, "expected human-if-data-written"))
  }
}

fn duration(node: Node, path: String) -> Result(types.Duration, ParseError) {
  use value <- result.try(text(node, path))
  let #(digits, multiplier) = case string.ends_with(value, "s") {
    True -> #(string.drop_end(value, 1), 1000)
    False ->
      case string.ends_with(value, "m") {
        True -> #(string.drop_end(value, 1), 60_000)
        False ->
          case string.ends_with(value, "h") {
            True -> #(string.drop_end(value, 1), 3_600_000)
            False -> #("", 0)
          }
      }
  }
  case multiplier > 0 && decimal_digits(digits) {
    False ->
      Error(at(node, path, "expected a positive duration with s, m, or h unit"))
    True ->
      case int.parse(digits) {
        Error(Nil) -> Error(at(node, path, "invalid decimal duration"))
        Ok(amount) if amount <= 0 ->
          Error(at(node, path, "duration must be greater than zero"))
        Ok(amount) -> {
          let milliseconds = amount * multiplier
          case milliseconds <= max_u64 {
            True -> Ok(types.Duration(milliseconds:))
            False -> Error(at(node, path, "duration exceeds u64 milliseconds"))
          }
        }
      }
  }
}

fn percentage(node: Node, path: String) -> Result(Float, ParseError) {
  use value <- result.try(text(node, path))
  case string.ends_with(value, "%") {
    False -> Error(at(node, path, "expected a percentage such as 2%"))
    True -> {
      let number = string.drop_end(value, 1)
      case decimal_number(number) {
        False ->
          Error(at(node, path, "expected a decimal percentage such as 2%"))
        True ->
          case parse_decimal(number) {
            Ok(percent) if percent >=. 0.0 && percent <=. 100.0 ->
              Ok(percent /. 100.0)
            _ -> Error(at(node, path, "percentage must be in 0%..100%"))
          }
      }
    }
  }
}

fn parse_decimal(value: String) -> Result(Float, Nil) {
  case string.contains(value, ".") {
    True -> float.parse(value)
    False -> int.parse(value) |> result.map(int.to_float)
  }
}

fn decimal_number(value: String) -> Bool {
  case string.split(value, ".") {
    [whole] -> decimal_digits(whole)
    [whole, fraction] -> decimal_digits(whole) && decimal_digits(fraction)
    _ -> False
  }
}

fn decimal_digits(value: String) -> Bool {
  case value {
    "" -> False
    _ ->
      value
      |> string.to_graphemes
      |> list.all(fn(character) {
        list.contains(
          ["0", "1", "2", "3", "4", "5", "6", "7", "8", "9"],
          character,
        )
      })
  }
}

fn positive_integer(node: Node, path: String) -> Result(Int, ParseError) {
  use value <- result.try(integer(node, path))
  case value > 0 {
    False -> Error(at(node, path, "expected an integer greater than zero"))
    True ->
      case value <= max_u64 {
        True -> Ok(value)
        False -> Error(at(node, path, "integer exceeds u64 range"))
      }
  }
}

fn nonnegative_integer(node: Node, path: String) -> Result(Int, ParseError) {
  use value <- result.try(integer(node, path))
  case value >= 0 {
    False -> Error(at(node, path, "expected a non-negative integer"))
    True ->
      case value <= max_u64 {
        True -> Ok(value)
        False -> Error(at(node, path, "integer exceeds u64 range"))
      }
  }
}

fn integer(node: Node, path: String) -> Result(Int, ParseError) {
  case node.kind {
    yaml.Integer(value) -> Ok(value)
    _ -> Error(expected(node, path, "an integer"))
  }
}

fn nonempty_text(node: Node, path: String) -> Result(String, ParseError) {
  use value <- result.try(text(node, path))
  case string.trim(value) {
    "" -> Error(at(node, path, "expected a non-empty string"))
    _ -> Ok(value)
  }
}

fn text(node: Node, path: String) -> Result(String, ParseError) {
  case node.kind {
    yaml.Text(value) -> Ok(value)
    _ -> Error(expected(node, path, "a string"))
  }
}

fn sequence(
  node: Node,
  path: String,
  parse_item: fn(Node, String) -> Result(a, ParseError),
) -> Result(List(a), ParseError) {
  case node.kind {
    yaml.Sequence(items) ->
      items
      |> list.index_map(fn(item, index) { #(item, index) })
      |> list.try_map(fn(item) { parse_item(item.0, indexed(path, item.1)) })
    _ -> Error(expected(node, path, "a sequence"))
  }
}

fn object(
  node: Node,
  path: String,
  allowed: List(String),
) -> Result(List(#(String, Node)), ParseError) {
  case node.kind {
    yaml.Map(pairs) -> object_fields(pairs, path, allowed, [])
    _ -> Error(expected(node, path, "a mapping"))
  }
}

fn object_fields(
  pairs: List(#(Node, Node)),
  path: String,
  allowed: List(String),
  acc: List(#(String, Node)),
) -> Result(List(#(String, Node)), ParseError) {
  case pairs {
    [] -> Ok(list.reverse(acc))
    [#(key, value), ..rest] ->
      case key.kind {
        yaml.Text(name) -> {
          let item_path = child(path, name)
          use Nil <- result.try(case list.key_find(acc, name) {
            Ok(_) -> Error(at(key, item_path, "duplicate field"))
            Error(Nil) -> Ok(Nil)
          })
          case list.contains(allowed, name) {
            False -> Error(at(key, item_path, "unknown field"))
            True -> object_fields(rest, path, allowed, [#(name, value), ..acc])
          }
        }
        _ -> Error(at(key, path, "mapping keys must be strings"))
      }
  }
}

fn required(
  fields: List(#(String, Node)),
  parent: Node,
  path: String,
  name: String,
) -> Result(Node, ParseError) {
  case list.key_find(fields, name) {
    Ok(node) -> Ok(node)
    Error(Nil) -> Error(at(parent, child(path, name), "missing required field"))
  }
}

fn optional(
  fields: List(#(String, Node)),
  path: String,
  name: String,
  parser: fn(Node, String) -> Result(a, ParseError),
) -> Result(Option(a), ParseError) {
  case list.key_find(fields, name) {
    Ok(node) -> parser(node, child(path, name)) |> result.map(Some)
    Error(Nil) -> Ok(None)
  }
}

fn optional_with_default(
  fields: List(#(String, Node)),
  path: String,
  name: String,
  parser: fn(Node, String) -> Result(a, ParseError),
  default: a,
) -> Result(a, ParseError) {
  optional(fields, path, name, parser)
  |> result.map(option.unwrap(_, default))
}

fn child(path: String, name: String) -> String {
  case path {
    "" -> name
    _ -> path <> "." <> name
  }
}

fn indexed(path: String, index: Int) -> String {
  path <> "[" <> int.to_string(index) <> "]"
}

fn expected(node: Node, path: String, expectation: String) -> ParseError {
  at(node, path, "expected " <> expectation)
}

fn at(node: Node, path: String, message: String) -> ParseError {
  ParseError(path:, line: node.line, column: node.column, message:)
}
