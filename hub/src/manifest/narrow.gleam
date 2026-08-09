//// Pure narrowing merge for playbook defaults and goal-side restrictions.
//// playbook 默认值与 goal 侧限制的纯收窄合并。

import gleam/int
import gleam/list
import gleam/option.{None, Some}
import manifest/types.{
  type Budget, type BudgetLimits, type Constraint, type Duration, type Manifest,
  type Narrowed, type PlaybookDefaults, BudgetLimits, Duration, Narrowed,
}

/// Summary: merges constraints by union and every budget dimension by the stricter value.
/// 约束按并集合并，每个预算维度均取更严格值。
/// Params: playbook supplies concrete defaults; goal omissions inherit them.
/// playbook 提供具体默认值；goal 缺省项继承这些默认值。
/// Returns: playbook constraint order is retained, then new goal constraints are appended.
/// 保留 playbook 约束顺序，随后追加 goal 新增约束。
/// Side effects: none; all inputs are immutable and no runtime services are consulted.
/// 无副作用；输入不可变，且不访问任何运行时服务。
pub fn merge_defaults(
  defaults: PlaybookDefaults,
  manifest: Manifest,
) -> Narrowed {
  Narrowed(
    constraints: merge_constraints(defaults.constraints, manifest.constraints),
    budget: narrow_budget(defaults.budget, manifest.budget),
  )
}

fn merge_constraints(
  playbook: List(Constraint),
  goal: List(Constraint),
) -> List(Constraint) {
  list.unique(list.append(playbook, goal))
}

// NOTE: upper bounds narrow by minimum; minimum replay gaps narrow by maximum.
// 上限类预算取较小值；重规划最小间隔与最少执行步数取较大值。
fn narrow_budget(defaults: BudgetLimits, goal: Budget) -> BudgetLimits {
  BudgetLimits(
    max_actions: smaller_limit(goal.max_actions, defaults.max_actions),
    max_replans: smaller_limit(goal.max_replans, defaults.max_replans),
    deadline: narrower_duration(goal.deadline, defaults.deadline),
    replan_cooldown: larger_limit(
      goal.replan_cooldown,
      defaults.replan_cooldown,
    ),
    plan_commit_window: larger_limit(
      goal.plan_commit_window,
      defaults.plan_commit_window,
    ),
  )
}

fn smaller_limit(goal: option.Option(Int), default: Int) -> Int {
  case goal {
    Some(value) -> int.min(value, default)
    None -> default
  }
}

fn larger_limit(goal: option.Option(Int), default: Int) -> Int {
  case goal {
    Some(value) -> int.max(value, default)
    None -> default
  }
}

fn narrower_duration(
  goal: option.Option(Duration),
  default: Duration,
) -> Duration {
  case goal {
    Some(Duration(milliseconds: goal_ms)) -> {
      let Duration(milliseconds: default_ms) = default
      Duration(milliseconds: int.min(goal_ms, default_ms))
    }
    None -> default
  }
}
