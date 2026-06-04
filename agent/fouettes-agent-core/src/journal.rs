//! Pure journal transitions and crash-recovery decisions.
//! 纯 journal 状态迁移与崩溃恢复决策。

/// Summary: durable execution states in their only permitted order.
/// 持久执行状态，排列顺序即唯一允许的执行顺序。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum JournalState {
    /// The complete Intent is durable, but no before-image has been captured.
    /// 完整 Intent 已持久化，但尚未捕获 before-image。
    Received,
    /// The before-image is durable, but execution has not completed.
    /// before-image 已持久化，但执行尚未完成。
    BeforeImage,
    /// Execution completed, but no result has been persisted.
    /// 执行已完成，但结果尚未持久化。
    Executed,
    /// The original result bytes are durable.
    /// 原始结果字节已持久化。
    Result,
}

impl JournalState {
    /// Summary: returns the stable database and log representation.
    /// 返回稳定的数据库与日志表示。
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Received => "received",
            Self::BeforeImage => "before-image",
            Self::Executed => "executed",
            Self::Result => "result",
        }
    }

    /// Summary: parses one persisted state without accepting aliases.
    /// 解析一个持久状态，不接受别名。
    /// Returns: `None` for unknown or malformed state text.
    /// 未知或畸形状态文本返回 `None`。
    pub fn parse(value: &str) -> Option<Self> {
        match value {
            "received" => Some(Self::Received),
            "before-image" => Some(Self::BeforeImage),
            "executed" => Some(Self::Executed),
            "result" => Some(Self::Result),
            _ => None,
        }
    }

    /// Summary: returns exactly the next state, or `None` at the terminal state.
    /// 返回唯一的下一状态；终态返回 `None`。
    /// Invariants: same-state, backward and skipping transitions are never returned.
    /// 绝不返回原地、回退或跳级迁移。
    pub const fn next(self) -> Option<Self> {
        match self {
            Self::Received => Some(Self::BeforeImage),
            Self::BeforeImage => Some(Self::Executed),
            Self::Executed => Some(Self::Result),
            Self::Result => None,
        }
    }

    /// Summary: selects the recovery behavior for one durable interruption point.
    /// 为一个持久中断点选择恢复行为。
    /// Invariants: executed work is delegated rather than replayed implicitly.
    /// 已执行工作必须委托判定，绝不隐式重放。
    pub const fn recovery_action(self) -> RecoveryAction {
        match self {
            Self::Received | Self::BeforeImage => RecoveryAction::Resume,
            Self::Executed => RecoveryAction::ResolveExecuted,
            Self::Result => RecoveryAction::ReportCachedResult,
        }
    }
}

/// Summary: recovery operation selected from a durable journal state.
/// 根据持久 journal 状态选择的恢复操作。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RecoveryAction {
    /// Resume from the first incomplete durable stage.
    /// 从首个未完成的持久阶段继续。
    Resume,
    /// Delegate the unknown execution outcome to the idempotency policy.
    /// 将未知执行结果交由幂等策略判定。
    ResolveExecuted,
    /// Report the persisted result bytes without invoking the executor.
    /// 上报持久化结果字节，不调用 executor。
    ReportCachedResult,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn journal_state_when_advancing_follows_only_the_four_state_chain() {
        let states = [
            JournalState::Received,
            JournalState::BeforeImage,
            JournalState::Executed,
            JournalState::Result,
        ];
        assert_eq!(states[0].next(), Some(states[1]));
        assert_eq!(states[1].next(), Some(states[2]));
        assert_eq!(states[2].next(), Some(states[3]));
        assert_eq!(states[3].next(), None);
    }

    #[test]
    fn journal_state_when_parsed_round_trips_and_rejects_unknown_text() {
        for state in [
            JournalState::Received,
            JournalState::BeforeImage,
            JournalState::Executed,
            JournalState::Result,
        ] {
            assert_eq!(JournalState::parse(state.as_str()), Some(state));
        }
        for invalid in ["", "Received", "before_image", "uncertain", "unknown"] {
            assert_eq!(JournalState::parse(invalid), None);
        }
    }

    #[test]
    fn recovery_action_when_interrupted_matches_each_durable_state() {
        assert_eq!(
            JournalState::Received.recovery_action(),
            RecoveryAction::Resume
        );
        assert_eq!(
            JournalState::BeforeImage.recovery_action(),
            RecoveryAction::Resume
        );
        assert_eq!(
            JournalState::Executed.recovery_action(),
            RecoveryAction::ResolveExecuted
        );
        assert_eq!(
            JournalState::Result.recovery_action(),
            RecoveryAction::ReportCachedResult
        );
    }
}
