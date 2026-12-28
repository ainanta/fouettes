//// Server-local M0 action plans and their strict deterministic-CBOR loading boundary.
//// 服务端本地 M0 动作计划及其严格确定性 CBOR 加载边界。

import cbor_gleam as cbor
import gleam/bit_array
import gleam/dynamic/decode
import gleam/json
import gleam/list
import gleam/result

/// Summary: one trusted action copied to durable Goal bookkeeping before dispatch.
/// 一个在派发前复制到持久 Goal 台账的受信动作。
pub type Action {
  Action(verb: String, args: BitArray, inverse_args: BitArray)
}

/// Summary: immutable server-side plan configuration for one Hub process lifetime.
/// Hub 进程生命周期内不可变的服务端计划配置。
pub opaque type Plans {
  Plans(entries: List(Plan))
}

type Plan {
  Plan(goal: String, service: String, actions: List(Action))
}

type RawPlans {
  RawPlans(plans: List(RawPlan))
}

type RawPlan {
  RawPlan(goal: String, service: String, actions: List(RawAction))
}

type RawAction {
  RawAction(verb: String, args_hex: String, inverse_args_hex: String)
}

/// Summary: returns the compatibility configuration with no ordinary actions.
/// 返回不含普通动作的兼容配置。
pub fn empty() -> Plans {
  Plans([])
}

/// Summary: reports whether this Hub has an explicit automatic action source.
/// 报告此 Hub 是否具有显式自动动作来源。
pub fn is_configured(plans: Plans) -> Bool {
  plans.entries != []
}

/// Summary: constructs one in-memory plan for an embedded or deterministic test caller.
/// 为嵌入式或确定性测试调用方构造一个内存计划。
pub fn from_actions(
  goal: String,
  service: String,
  actions: List(Action),
) -> Plans {
  Plans([Plan(goal:, service:, actions:)])
}

/// Summary: loads optional plans from FOUETTES_HUB_PLAYBOOK_PATH without client input.
/// 从 FOUETTES_HUB_PLAYBOOK_PATH 加载可选计划，不接受客户端输入。
/// Errors: unreadable, malformed, duplicate or non-deterministic definitions reject startup.
/// 不可读、畸形、重复或非确定性定义拒绝启动。
pub fn load_from_env() -> Result(Plans, String) {
  case playbook_path() {
    Error(Nil) -> Ok(empty())
    Ok(path) -> {
      use contents <- result.try(read_file(path))
      use source <- result.try(
        bit_array.to_string(contents)
        |> result.replace_error("playbook must be UTF-8 JSON"),
      )
      use plans <- result.try(parse(source))
      Ok(plans)
    }
  }
}

/// Summary: parses one complete trusted JSON playbook with deterministic CBOR arguments.
/// 解析一份完整受信 JSON playbook，其参数必须为确定性 CBOR。
pub fn parse(source: String) -> Result(Plans, String) {
  use raw <- result.try(
    json.parse(source, raw_plans_decoder())
    |> result.replace_error("playbook JSON is invalid"),
  )
  use plans <- result.try(parse_plans(raw.plans, []))
  Ok(Plans(plans))
}

/// Summary: selects the durable action source for one Goal kind and service.
/// 为一个 Goal 类型与服务选择持久动作来源。
/// Invariants: a configured playbook rejects missing keys; the empty compatibility
/// playbook yields no actions. 已配置 playbook 拒绝缺失键；空兼容 playbook 不产生动作。
pub fn actions(
  plans: Plans,
  goal: String,
  service: String,
) -> Result(List(Action), Nil) {
  case
    list.find(plans.entries, fn(plan) {
      plan.goal == goal && plan.service == service
    })
  {
    Ok(plan) -> Ok(plan.actions)
    Error(Nil) if plans.entries == [] -> Ok([])
    Error(Nil) -> Error(Nil)
  }
}

fn raw_plans_decoder() -> decode.Decoder(RawPlans) {
  use plans <- decode.field("plans", decode.list(raw_plan_decoder()))
  decode.success(RawPlans(plans:))
}

fn raw_plan_decoder() -> decode.Decoder(RawPlan) {
  use goal <- decode.field("goal", decode.string)
  use service <- decode.field("service", decode.string)
  use actions <- decode.field("actions", decode.list(raw_action_decoder()))
  decode.success(RawPlan(goal:, service:, actions:))
}

fn raw_action_decoder() -> decode.Decoder(RawAction) {
  use verb <- decode.field("verb", decode.string)
  use args_hex <- decode.field("args_hex", decode.string)
  use inverse_args_hex <- decode.field("inverse_args_hex", decode.string)
  decode.success(RawAction(verb:, args_hex:, inverse_args_hex:))
}

fn parse_plans(
  raw: List(RawPlan),
  acc: List(Plan),
) -> Result(List(Plan), String) {
  case raw {
    [] -> Ok(list.reverse(acc))
    [plan, ..rest] -> {
      use _ <- result.try(
        case
          plan.goal == "deploy"
          || plan.goal == "heal"
          || plan.goal == "organize"
        {
          True -> Ok(Nil)
          False -> Error("playbook Goal kind is invalid")
        },
      )
      use _ <- result.try(case plan.service != "" {
        True -> Ok(Nil)
        False -> Error("playbook service is empty")
      })
      use _ <- result.try(
        case
          list.any(acc, fn(existing) {
            existing.goal == plan.goal && existing.service == plan.service
          })
          || list.any(rest, fn(existing) {
            existing.goal == plan.goal && existing.service == plan.service
          })
        {
          True -> Error("playbook contains a duplicate Goal and service key")
          False -> Ok(Nil)
        },
      )
      use actions <- result.try(parse_actions(plan.actions, []))
      parse_plans(rest, [Plan(plan.goal, plan.service, actions), ..acc])
    }
  }
}

fn parse_actions(
  raw: List(RawAction),
  acc: List(Action),
) -> Result(List(Action), String) {
  case raw {
    [] -> Ok(list.reverse(acc))
    [action, ..rest] -> {
      use _ <- result.try(case action.verb != "" {
        True -> Ok(Nil)
        False -> Error("playbook verb is empty")
      })
      use args <- result.try(decode_deterministic(action.args_hex))
      use inverse_args <- result.try(decode_deterministic(
        action.inverse_args_hex,
      ))
      parse_actions(rest, [Action(action.verb, args, inverse_args), ..acc])
    }
  }
}

fn decode_deterministic(value: String) -> Result(BitArray, String) {
  use bytes <- result.try(
    bit_array.base16_decode(value)
    |> result.replace_error("playbook CBOR hex is invalid"),
  )
  use decoded <- result.try(
    cbor.decode(bytes) |> result.replace_error("playbook CBOR is invalid"),
  )
  case cbor.encode(decoded) == bytes {
    True -> Ok(bytes)
    False -> Error("playbook CBOR must be deterministic")
  }
}

@external(erlang, "planner_ffi", "playbook_path")
fn playbook_path() -> Result(String, Nil)

@external(erlang, "planner_ffi", "read_file")
fn read_file(path: String) -> Result(BitArray, String)
