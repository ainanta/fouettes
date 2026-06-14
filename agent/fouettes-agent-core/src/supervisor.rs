//! Pure restart-budget and backoff decisions for executor supervision.
//! executor 监管的纯重启预算与退避决策。

use crate::{BackoffError, ReconnectBackoff};

/// Summary: one bounded restart decision produced without sleeping or performing IO.
/// 一个不执行休眠或 IO 的有界重启决策。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RestartDecision {
    /// Restart after the injected-jitter delay, with a one-based attempt number.
    /// 在注入抖动后的延迟后重启，携带从一起始的尝试编号。
    Restart { delay_ms: u64, attempt: u32 },
    /// Keep the executor stopped because its restart budget is exhausted.
    /// 重启预算耗尽，保持 executor 停止。
    Stop,
}

/// Summary: tracks total restart attempts and deterministic exponential delays.
/// 跟踪总重启次数及确定性指数退避。
/// Invariants: the budget is never reset by a successful registration or health report.
/// 不变量：成功注册或健康报告不会重置预算。
#[derive(Clone, Debug)]
pub struct RestartPolicy {
    max_restarts: u32,
    attempts: u32,
    backoff: ReconnectBackoff,
}

impl RestartPolicy {
    /// Summary: constructs a policy with bounded delays and a finite restart budget.
    /// 构造延迟有界且重启预算有限的策略。
    /// Errors: rejects zero durations and reversed duration limits.
    /// 拒绝零时长及颠倒的时长上下限。
    pub fn new(initial_ms: u64, max_ms: u64, max_restarts: u32) -> Result<Self, BackoffError> {
        Ok(Self {
            max_restarts,
            attempts: 0,
            backoff: ReconnectBackoff::new(initial_ms, max_ms)?,
        })
    }

    /// Summary: consumes one failure and returns whether another start is permitted.
    /// 消费一次失败并返回是否允许再次启动。
    /// Params: `random_unit` is supplied by the infrastructure entropy source.
    /// `random_unit` 由基础设施随机源提供。
    /// Side effects: advances the attempt count only for a permitted restart.
    /// 副作用：仅在允许重启时推进尝试计数。
    pub fn on_failure(&mut self, random_unit: f64) -> Result<RestartDecision, BackoffError> {
        if self.attempts >= self.max_restarts {
            return Ok(RestartDecision::Stop);
        }
        let delay_ms = self.backoff.next_delay_ms(random_unit)?;
        self.attempts = self.attempts.saturating_add(1);
        Ok(RestartDecision::Restart {
            delay_ms,
            attempt: self.attempts,
        })
    }

    /// Summary: returns the number of restarts already authorized.
    /// 返回已经授权的重启次数。
    pub const fn attempts(&self) -> u32 {
        self.attempts
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn restart_policy_when_budget_is_reached_stops_without_advancing() {
        let mut policy = RestartPolicy::new(100, 200, 2).expect("valid policy");
        assert_eq!(
            policy.on_failure(0.0),
            Ok(RestartDecision::Restart {
                delay_ms: 50,
                attempt: 1,
            })
        );
        assert_eq!(
            policy.on_failure(0.999_999),
            Ok(RestartDecision::Restart {
                delay_ms: 199,
                attempt: 2,
            })
        );
        assert_eq!(policy.on_failure(0.0), Ok(RestartDecision::Stop));
        assert_eq!(policy.attempts(), 2);
    }

    #[test]
    fn restart_policy_when_budget_is_zero_never_restarts() {
        let mut policy = RestartPolicy::new(100, 100, 0).expect("valid policy");
        assert_eq!(policy.on_failure(0.0), Ok(RestartDecision::Stop));
        assert_eq!(policy.attempts(), 0);
    }
}
