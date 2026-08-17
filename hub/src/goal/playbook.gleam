//// Built-in M0 playbook defaults used before external playbook sources are introduced.
//// 引入外部 playbook 来源前使用的内置 M0 默认值。

import manifest/types.{
  type BudgetLimits, type PlaybookDefaults, BudgetLimits, Duration,
  PlaybookDefaults,
}

/// Summary: declares the M0 baseline; accepted goals may only narrow these values.
/// 声明 M0 基线；已接受 Goal 只能收窄这些值。
/// Invariants: defaults are 8 actions, 2 replans, 10 minutes, a 3-step cooldown and
/// a 5-step commit-window; this internal source is not a client-supplied parameter.
/// 不变量：默认值为 8 个动作、2 次重规划、10 分钟、3 步 cooldown 与 5 步 commit-window；
/// 此内部来源不是客户端可选参数。
pub fn defaults() -> PlaybookDefaults {
  PlaybookDefaults(constraints: [], budget: default_limits())
}

/// Summary: returns the concrete M0 budget for durable goal fixtures and acceptance.
/// 返回用于持久 Goal 夹具与接受流程的具体 M0 预算。
pub fn default_limits() -> BudgetLimits {
  BudgetLimits(
    max_actions: 8,
    max_replans: 2,
    deadline: Duration(milliseconds: 600_000),
    replan_cooldown: 3,
    plan_commit_window: 5,
  )
}
