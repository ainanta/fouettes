//// Pure budget admission decisions and accounting invariants.
//// 纯预算准入决策与账务不变量。

import manifest/types.{type BudgetLimits}

/// Summary: budget dimensions whose exhaustion requires goal intervention.
/// 耗尽后需要 Goal 干预的预算维度。
pub type Dimension {
  MaxActions
  MaxReplans
  Deadline
  ReplanCooldown
  PlanCommitWindow
}

/// Summary: durable action and replan consumption for one goal.
/// 一个 Goal 的持久动作与重规划消耗。
/// Invariants: actions_reserved is the in-flight count; cumulative reservations equal
/// actions_reserved + actions_settled, and settled actions are the planner step clock.
/// 不变量：actions_reserved 是在途数量；累计预扣等于 actions_reserved + actions_settled，
/// 已结算动作数是 planner 的步时钟。
pub type Ledger {
  Ledger(
    goal_id: String,
    limits: BudgetLimits,
    deadline_at: Int,
    actions_reserved: Int,
    actions_settled: Int,
    compensation_reserved: Int,
    compensation_settled: Int,
    replans_used: Int,
    last_replan_step: Int,
    plan_started_step: Int,
  )
}

/// Summary: durable accounting class for one reserved Intent.
/// 一条预扣 Intent 的持久账务类别。
pub type ReservationKind {
  Action
  Compensation
}

/// Summary: terminal accounting outcome for one reserved Intent.
/// 一个已预扣 Intent 的终态记账结果。
pub type Settlement {
  Result
  Failure
  Uncertain
  Rejected
  DispatchFailed
  Intervened
}

/// Summary: deterministic replan rejection with no implicit retry.
/// 确定性的重规划拒绝，不隐式重试。
pub type ReplanRejection {
  BudgetExceeded(dimension: Dimension)
  CooldownViolated(remaining_steps: Int)
  CommitWindowViolated(remaining_steps: Int)
}

/// Summary: admits one action only while settled plus in-flight work is below the limit.
/// 仅在已结算加在途工作低于上限时准入一个动作。
pub fn admit_action(ledger: Ledger) -> Result(Nil, Dimension) {
  case
    ledger.actions_reserved + ledger.actions_settled < ledger.limits.max_actions
  {
    True -> Ok(Nil)
    False -> Error(MaxActions)
  }
}

/// Summary: admits one compensation from its independent bounded allowance.
/// 从独立有界补偿额度中准入一个逆操作。
pub fn admit_compensation(ledger: Ledger) -> Result(Nil, Dimension) {
  case
    ledger.compensation_reserved + ledger.compensation_settled
    < ledger.limits.max_actions
  {
    True -> Ok(Nil)
    False -> Error(MaxActions)
  }
}

/// Summary: applies max-replans, cooldown and commit-window in that order.
/// 按 max-replans、cooldown、commit-window 的顺序准入重规划。
/// Params: the current planner step is actions_settled; the initial plan starts at step zero.
/// 当前 planner 步数取 actions_settled；初始计划从第零步开始。
pub fn admit_replan(ledger: Ledger) -> Result(Int, ReplanRejection) {
  let step = ledger.actions_settled
  case ledger.replans_used < ledger.limits.max_replans {
    False -> Error(BudgetExceeded(MaxReplans))
    True -> {
      let cooldown_remaining =
        ledger.limits.replan_cooldown - { step - ledger.last_replan_step }
      case cooldown_remaining <= 0 {
        False -> Error(CooldownViolated(remaining_steps: cooldown_remaining))
        True -> {
          let window_remaining =
            ledger.limits.plan_commit_window
            - { step - ledger.plan_started_step }
          case window_remaining <= 0 {
            False ->
              Error(CommitWindowViolated(remaining_steps: window_remaining))
            True -> Ok(step)
          }
        }
      }
    }
  }
}

/// Summary: reports deadline expiry inclusively at deadline_at.
/// 在恰好到达 deadline_at 时即报告到期。
pub fn is_expired(ledger: Ledger, now: Int) -> Bool {
  now >= ledger.deadline_at
}

/// Summary: checks both per-goal reserve/settle/in-flight balances and bounds.
/// 检查每个 Goal 的正向与补偿预扣、结算、在途平衡及各自上限。
pub fn has_balanced_actions(ledger: Ledger) -> Bool {
  ledger.actions_reserved >= 0
  && ledger.actions_settled >= 0
  && ledger.actions_reserved + ledger.actions_settled
  <= ledger.limits.max_actions
  && ledger.compensation_reserved >= 0
  && ledger.compensation_settled >= 0
  && ledger.compensation_reserved + ledger.compensation_settled
  <= ledger.limits.max_actions
}

/// Summary: maps every replan rejection to its intervention audit dimension.
/// 把每类 replan 拒绝映射到对应的干预审计维度。
pub fn rejection_dimension(rejection: ReplanRejection) -> Dimension {
  case rejection {
    BudgetExceeded(dimension) -> dimension
    CooldownViolated(_) -> ReplanCooldown
    CommitWindowViolated(_) -> PlanCommitWindow
  }
}

/// Summary: returns the stable audit and persistence name for a budget dimension.
/// 返回预算维度用于审计与持久化的稳定名称。
pub fn dimension_name(dimension: Dimension) -> String {
  case dimension {
    MaxActions -> "max-actions"
    MaxReplans -> "max-replans"
    Deadline -> "deadline"
    ReplanCooldown -> "replan-cooldown"
    PlanCommitWindow -> "plan-commit-window"
  }
}

/// Summary: returns the stable persistence name for a settlement outcome.
/// 返回结算结果用于持久化的稳定名称。
pub fn settlement_name(settlement: Settlement) -> String {
  case settlement {
    Result -> "result"
    Failure -> "failure"
    Uncertain -> "uncertain"
    Rejected -> "rejected"
    DispatchFailed -> "dispatch_failed"
    Intervened -> "intervened"
  }
}
