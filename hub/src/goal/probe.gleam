//// Pure periodic probe scheduling over an explicit stability window.
//// 显式稳定观察窗上的纯周期 probe 调度。

/// Summary: fixed M0 interval between completed probe attempts.
/// M0 已完结 probe 尝试之间的固定间隔。
pub const interval_ms: Int = 60_000

/// Summary: durable response facts for the current criterion.
/// 当前 criterion 的持久响应事实。
pub type Observation {
  Observation(has_in_flight: Bool, has_failure: Bool, has_success: Bool)
}

/// Summary: next scheduler decision; transport and clocks remain outside this module.
/// 下一步调度决策；传输与时钟留在本模块之外。
pub type Decision {
  DispatchProbe
  Wait
  CriterionPassed
  ProbeFailed
}

/// Summary: decides one probe transition using only persisted observations and injected time.
/// 仅使用持久观测与注入时间决定一次 probe 迁移。
/// Invariants: at least one successful attempt is mandatory; the first attempt is immediate
/// even after a delayed scheduler pass; later attempts require next_probe_at before the window end.
/// 不变量：至少一次成功尝试是必需条件；即使调度延迟，首次尝试仍会派发；
/// 后续尝试要求 next_probe_at 位于观察窗结束前。
pub fn decide(
  duration_ms: Int,
  window_started_at: Int,
  next_probe_at: Int,
  observation: Observation,
  now: Int,
) -> Decision {
  let window_end = window_started_at + duration_ms
  case observation {
    Observation(has_failure: True, ..) -> ProbeFailed
    Observation(has_in_flight: True, ..) -> Wait
    Observation(has_success: False, ..) -> DispatchProbe
    _ ->
      case now >= window_end {
        True -> CriterionPassed
        False ->
          case now >= next_probe_at && next_probe_at < window_end {
            True -> DispatchProbe
            False -> Wait
          }
      }
  }
}
