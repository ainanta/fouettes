//// Strongly typed Manifest v2 domain model.
//// 强类型 Manifest v2 领域模型。

import gleam/option.{type Option}

/// Summary: one accepted goal kind.
/// 一种可接受的 goal 类型。
pub type Goal {
  Deploy
  Heal
  Organize
}

/// Summary: complete Manifest v2 value; absent optional sections remain absent.
/// 完整的 Manifest v2 值；缺省的可选段保持缺省。
pub type Manifest {
  Manifest(
    goal: Goal,
    target: Target,
    constraints: List(Constraint),
    budget: Budget,
    strategy: Option(Strategy),
    success: List(SuccessCriterion),
    abort: Option(Abort),
    delivery: Option(Delivery),
    rollback: Option(Rollback),
  )
}

/// Summary: service and node selection requested by a goal.
/// goal 请求的服务与节点选择。
pub type Target {
  Target(svc: String, nodes: Nodes)
}

/// Summary: node selection labels; the label namespace is intentionally open.
/// 节点选择标签；标签命名空间有意保持开放。
pub type Nodes {
  Nodes(selector: List(#(String, SelectorValue)))
}

/// Summary: scalar value accepted in a node selector.
/// 节点选择器接受的标量值。
pub type SelectorValue {
  SelectorText(String)
  SelectorInt(Int)
  SelectorBool(Bool)
}

/// Summary: additive restriction imposed by a playbook or goal.
/// playbook 或 goal 附加的限制。
pub type Constraint {
  NoTouch(path: String)
}

/// Summary: optional goal-side overrides for the five budget dimensions.
/// goal 侧对五个预算维度的可选覆盖。
pub type Budget {
  Budget(
    max_actions: Option(Int),
    max_replans: Option(Int),
    deadline: Option(Duration),
    replan_cooldown: Option(Int),
    plan_commit_window: Option(Int),
  )
}

/// Summary: concrete playbook defaults or narrowed budget limits.
/// 具体的 playbook 默认预算或收窄后的预算上限。
pub type BudgetLimits {
  BudgetLimits(
    max_actions: Int,
    max_replans: Int,
    deadline: Duration,
    replan_cooldown: Int,
    plan_commit_window: Int,
  )
}

/// Summary: positive duration normalized to integer milliseconds.
/// 规范化为整数毫秒的正时长。
pub type Duration {
  Duration(milliseconds: Int)
}

/// Summary: deployment strategy, including the fully parsed reserved canary plan.
/// 部署策略，包含完整解析的预留 canary 计划。
pub type Strategy {
  Strategy(canary: List(CanaryStage))
}

/// Summary: one externally tagged canary stage.
/// 一个外标记 canary 阶段。
pub type CanaryStage {
  CanaryCount(Int)
  CanaryPercent(Int)
  CanaryRest
}

/// Summary: probe and stability duration required for success.
/// 成功判定所需的探针与稳定时长。
pub type SuccessCriterion {
  SuccessCriterion(probe: String, duration: Duration)
}

/// Summary: abort threshold stored as a finite ratio in the range 0..1.
/// 以 0..1 范围内有限比率存储的中止阈值。
pub type Abort {
  Abort(probe_fail_rate: Float)
}

/// Summary: immediate or queued delivery; queue TTL is preserved at schema level.
/// 立即或排队投递；队列 TTL 在 schema 层完整保留。
pub type Delivery {
  Immediate
  Queue(ttl: Duration)
}

/// Summary: rollback behavior requested by the manifest.
/// manifest 请求的回滚行为。
pub type Rollback {
  Rollback(scope: RollbackScope, approval: RollbackApproval)
}

/// Summary: rollback scope currently defined by Manifest v2.
/// Manifest v2 当前定义的回滚范围。
pub type RollbackScope {
  FailedStage
}

/// Summary: human approval condition for rollback.
/// 回滚的人工批准条件。
pub type RollbackApproval {
  HumanIfDataWritten
}

/// Summary: playbook restrictions and concrete budget defaults used for narrowing.
/// 用于收窄合并的 playbook 限制与具体默认预算。
pub type PlaybookDefaults {
  PlaybookDefaults(constraints: List(Constraint), budget: BudgetLimits)
}

/// Summary: merged restrictions and budget that are never looser than the playbook.
/// 合并后的限制与预算，绝不比 playbook 更宽松。
pub type Narrowed {
  Narrowed(constraints: List(Constraint), budget: BudgetLimits)
}
