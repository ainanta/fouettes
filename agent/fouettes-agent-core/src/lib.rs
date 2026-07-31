//! Pure agent logic; IO, clock, and randomness are injected at the binary edge.
//! 纯 agent 逻辑；IO、时钟与随机数在二进制边界注入。

use std::fmt;

pub mod approval;
pub mod journal;
pub mod partition;
pub mod reconciliation;
pub mod retention;
pub mod sandbox;
pub mod supervisor;

// NOTE: layering: agent-core depends on proto; the reverse direction is forbidden. 分层：agent-core 依赖 proto，禁止反向依赖。
pub use fouettes_proto as proto;

/// Summary: returns the agent banner line printed at startup.
/// 返回 agent 启动时打印的横幅行。
pub fn banner() -> String {
    format!("fouettes-agent {}", env!("CARGO_PKG_VERSION"))
}

/// Summary: deterministic exponential reconnect ceilings with injected jitter.
/// 使用注入抖动值的确定性指数重连上限。
/// Invariants: all returned delays are in `[ceiling / 2, ceiling]`; IO and sleeping are excluded.
/// 返回延迟始终位于 `[ceiling / 2, ceiling]`；不包含 IO 或休眠。
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct ReconnectBackoff {
    initial_ms: u64,
    max_ms: u64,
    attempt: u32,
}

impl ReconnectBackoff {
    /// Summary: constructs a bounded backoff from millisecond limits.
    /// 从毫秒上下限构造有界退避。
    /// Errors: rejects zero values and a maximum below the initial value.
    /// 拒绝零值及小于初始值的上限。
    pub fn new(initial_ms: u64, max_ms: u64) -> Result<Self, BackoffError> {
        if initial_ms == 0 || max_ms < initial_ms {
            return Err(BackoffError::InvalidRange);
        }
        Ok(Self {
            initial_ms,
            max_ms,
            attempt: 0,
        })
    }

    /// Summary: returns the current jittered delay and advances one attempt.
    /// 返回当前抖动延迟并推进一次尝试。
    /// Params: `random_unit` must be finite and in `[0, 1)`; the caller owns entropy.
    /// `random_unit` 必须有限且位于 `[0, 1)`；调用方负责随机源。
    /// Errors: invalid random input does not advance the attempt counter.
    /// 非法随机输入不会推进尝试计数。
    pub fn next_delay_ms(&mut self, random_unit: f64) -> Result<u64, BackoffError> {
        if !random_unit.is_finite() || !(0.0..1.0).contains(&random_unit) {
            return Err(BackoffError::InvalidJitter);
        }
        let exponent = self.attempt.min(63);
        let ceiling = self
            .initial_ms
            .saturating_mul(2_u64.saturating_pow(exponent))
            .min(self.max_ms);
        let base = ceiling / 2;
        let spread = ceiling - base;
        let jitter = (spread as f64 * random_unit) as u64;
        self.attempt = self.attempt.saturating_add(1);
        Ok(base.saturating_add(jitter).min(ceiling))
    }

    /// Summary: resets the attempt counter after a lease-bearing session starts.
    /// 在带租约会话建立后重置尝试计数。
    pub fn reset(&mut self) {
        self.attempt = 0;
    }
}

/// Summary: reconnect-backoff input failures.
/// 重连退避输入失败类别。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum BackoffError {
    /// Zero or reversed duration limits. 零值或颠倒的时长上下限。
    InvalidRange,
    /// Random input is NaN, infinite, negative or at least one.
    /// 随机输入为 NaN、无穷、负数或至少为 1。
    InvalidJitter,
}

impl fmt::Display for BackoffError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidRange => formatter.write_str("reconnect duration range is invalid"),
            Self::InvalidJitter => formatter.write_str("reconnect jitter must be in [0, 1)"),
        }
    }
}

impl std::error::Error for BackoffError {}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn banner_contains_binary_name_and_version() {
        let line = banner();
        assert!(line.starts_with("fouettes-agent "));
        assert!(line.contains(env!("CARGO_PKG_VERSION")));
    }

    #[test]
    fn reconnect_backoff_when_attempts_grow_stays_bounded_and_resets() {
        let mut backoff = ReconnectBackoff::new(100, 450).expect("valid range");
        assert_eq!(backoff.next_delay_ms(0.0), Ok(50));
        assert_eq!(backoff.next_delay_ms(0.999_999), Ok(199));
        assert_eq!(backoff.next_delay_ms(0.0), Ok(200));
        assert_eq!(backoff.next_delay_ms(0.0), Ok(225));
        assert_eq!(backoff.next_delay_ms(0.999_999), Ok(449));
        backoff.reset();
        assert_eq!(backoff.next_delay_ms(0.0), Ok(50));
    }

    #[test]
    fn reconnect_backoff_when_jitter_is_invalid_does_not_advance() {
        let mut backoff = ReconnectBackoff::new(100, 1000).expect("valid range");
        for invalid in [f64::NAN, f64::INFINITY, -0.1, 1.0] {
            assert_eq!(
                backoff.next_delay_ms(invalid),
                Err(BackoffError::InvalidJitter)
            );
        }
        assert_eq!(backoff.next_delay_ms(0.0), Ok(50));
    }
}
