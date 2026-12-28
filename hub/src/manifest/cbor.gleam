//// Deterministic CBOR projection of the complete Manifest v2 domain model.
//// 完整 Manifest v2 领域模型的确定性 CBOR 投影。

import cbor_gleam as deterministic_cbor
import gleam/list
import gleam/option.{type Option, None, Some}
import manifest/types

/// Summary: serializes a validated Manifest v2 value through the shared deterministic codec.
/// 通过共享确定性编解码器序列化已校验的 Manifest v2 值。
/// Params: numeric invariants are established by the Manifest parser; durations are
/// integer milliseconds and abort.probe-fail-rate is a finite ratio in 0..1.
/// 数值不变量由 Manifest 解析器建立；时长为整数毫秒，abort.probe-fail-rate 为 0..1 的有限比率。
/// Returns: canonical bytes retaining every present reserved field.
/// 返回保留所有已出现预留字段的规范字节。
/// Invariants: map ordering is delegated to the shared length-first encoder.
/// map 排序委托给共享的 length-first 编码器。
pub fn encode(manifest: types.Manifest) -> BitArray {
  deterministic_cbor.encode(to_value(manifest))
}

/// Summary: converts the complete domain model to the shared CBOR data model.
/// 将完整领域模型转换为共享 CBOR 数据模型。
/// Returns: absent optional sections are omitted; empty constraints and success lists are retained.
/// 缺省的可选段省略；空 constraints 与 success 列表保留。
pub fn to_value(manifest: types.Manifest) -> deterministic_cbor.Value {
  let entries = [
    #(text("goal"), goal_value(manifest.goal)),
    #(text("target"), target_value(manifest.target)),
    #(text("constraints"), constraints_value(manifest.constraints)),
    #(text("budget"), budget_value(manifest.budget)),
    #(text("success"), success_value(manifest.success)),
  ]
  let optional_entries =
    list.flatten([
      optional_entry("strategy", manifest.strategy, strategy_value),
      optional_entry("abort", manifest.abort, abort_value),
      optional_entry("delivery", manifest.delivery, delivery_value),
      optional_entry("rollback", manifest.rollback, rollback_value),
    ])
  deterministic_cbor.Map(list.append(entries, optional_entries))
}

fn goal_value(goal: types.Goal) -> deterministic_cbor.Value {
  case goal {
    types.Deploy -> text("deploy")
    types.Heal -> text("heal")
    types.Organize -> text("organize")
  }
}

fn target_value(target: types.Target) -> deterministic_cbor.Value {
  map([
    #(text("svc"), text(target.svc)),
    #(text("nodes"), nodes_value(target.nodes)),
  ])
}

fn nodes_value(nodes: types.Nodes) -> deterministic_cbor.Value {
  map([
    #(
      text("selector"),
      map(
        list.map(nodes.selector, fn(entry) {
          #(text(entry.0), selector_value(entry.1))
        }),
      ),
    ),
  ])
}

fn selector_value(value: types.SelectorValue) -> deterministic_cbor.Value {
  case value {
    types.SelectorText(value) -> text(value)
    types.SelectorInt(value) -> integer(value)
    types.SelectorBool(value) -> deterministic_cbor.Bool(value)
  }
}

fn constraints_value(
  constraints: List(types.Constraint),
) -> deterministic_cbor.Value {
  deterministic_cbor.Array(
    list.map(constraints, fn(constraint) {
      case constraint {
        types.NoTouch(path:) -> map([#(text("no-touch"), text(path))])
      }
    }),
  )
}

fn budget_value(budget: types.Budget) -> deterministic_cbor.Value {
  map(
    list.flatten([
      optional_entry("max-actions", budget.max_actions, uint),
      optional_entry("max-replans", budget.max_replans, uint),
      optional_entry("deadline", budget.deadline, duration_value),
      optional_entry("replan-cooldown", budget.replan_cooldown, uint),
      optional_entry("plan-commit-window", budget.plan_commit_window, uint),
    ]),
  )
}

fn strategy_value(strategy: types.Strategy) -> deterministic_cbor.Value {
  map([
    #(
      text("canary"),
      deterministic_cbor.Array(list.map(strategy.canary, canary_value)),
    ),
  ])
}

fn canary_value(stage: types.CanaryStage) -> deterministic_cbor.Value {
  case stage {
    types.CanaryCount(count) -> map([#(text("count"), uint(count))])
    types.CanaryPercent(percent) -> map([#(text("percent"), uint(percent))])
    types.CanaryRest -> map([#(text("rest"), deterministic_cbor.Null)])
  }
}

fn success_value(
  success: List(types.SuccessCriterion),
) -> deterministic_cbor.Value {
  deterministic_cbor.Array(
    list.map(success, fn(criterion) {
      map([
        #(text("probe"), text(criterion.probe)),
        #(text("duration"), duration_value(criterion.duration)),
      ])
    }),
  )
}

fn abort_value(abort: types.Abort) -> deterministic_cbor.Value {
  map([
    #(text("probe-fail-rate"), deterministic_cbor.Float(abort.probe_fail_rate)),
  ])
}

fn delivery_value(delivery: types.Delivery) -> deterministic_cbor.Value {
  case delivery {
    types.Immediate -> text("immediate")
    types.Queue(ttl:) ->
      map([#(text("queue"), map([#(text("ttl"), duration_value(ttl))]))])
  }
}

fn rollback_value(rollback: types.Rollback) -> deterministic_cbor.Value {
  map([
    #(text("scope"), rollback_scope_value(rollback.scope)),
    #(text("approval"), rollback_approval_value(rollback.approval)),
  ])
}

fn rollback_scope_value(
  scope: types.RollbackScope,
) -> deterministic_cbor.Value {
  case scope {
    types.FailedStage -> text("failed-stage")
  }
}

fn rollback_approval_value(
  approval: types.RollbackApproval,
) -> deterministic_cbor.Value {
  case approval {
    types.HumanIfDataWritten -> text("human-if-data-written")
  }
}

fn duration_value(duration: types.Duration) -> deterministic_cbor.Value {
  uint(duration.milliseconds)
}

fn optional_entry(
  name: String,
  value: Option(a),
  encode: fn(a) -> deterministic_cbor.Value,
) -> List(#(deterministic_cbor.Value, deterministic_cbor.Value)) {
  case value {
    Some(value) -> [#(text(name), encode(value))]
    None -> []
  }
}

fn integer(value: Int) -> deterministic_cbor.Value {
  case value >= 0 {
    True -> uint(value)
    False -> deterministic_cbor.Nint(-1 - value)
  }
}

fn uint(value: Int) -> deterministic_cbor.Value {
  deterministic_cbor.Uint(value)
}

fn text(value: String) -> deterministic_cbor.Value {
  deterministic_cbor.Text(value)
}

fn map(
  entries: List(#(deterministic_cbor.Value, deterministic_cbor.Value)),
) -> deterministic_cbor.Value {
  deterministic_cbor.Map(entries)
}
