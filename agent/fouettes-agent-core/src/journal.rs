//! Pure journal transitions and crash-recovery decisions.
//! 纯 journal 状态迁移与崩溃恢复决策。

/// Summary: durable execution states and their two terminal outcomes.
/// 持久执行状态及其两个终态。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum JournalState {
    /// The complete Intent is durable, but no before-image has been captured.
    /// 完整 Intent 已持久化，但尚未捕获 before-image。
    Received,
    /// The before-image is durable, but execution has not started.
    /// before-image 已持久化，但执行尚未开始。
    BeforeImage,
    /// Execution may have started, but no result has been persisted.
    /// 执行可能已开始，但结果尚未持久化。
    Executed,
    /// The original result bytes are durable.
    /// 原始结果字节已持久化。
    Result,
    /// The execution outcome is unknown and only human action may resolve it.
    /// 执行结果未知，只能由人工动作解除。
    Uncertain,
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
            Self::Uncertain => "uncertain",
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
            "uncertain" => Some(Self::Uncertain),
            _ => None,
        }
    }

    /// Summary: reports whether a transition is one permitted forward edge.
    /// 判断迁移是否属于允许的前向边。
    /// Invariants: same-state, backward, skipping and terminal-state transitions are rejected.
    /// 原地、回退、跳级及终态迁出一律拒绝。
    pub const fn can_transition_to(self, next: Self) -> bool {
        matches!(
            (self, next),
            (Self::Received, Self::BeforeImage)
                | (Self::BeforeImage, Self::Executed)
                | (Self::Executed, Self::Result)
                | (Self::Executed, Self::Uncertain)
        )
    }

    /// Summary: reports whether before-image failure may terminate work without execution.
    /// 判断 before-image 失败是否允许在未执行的情况下终止工作。
    /// Invariants: this edge stores failure only and never represents a successful result.
    /// 此边仅用于保存失败，绝不表示成功结果。
    pub const fn can_fail_before_execution(self) -> bool {
        matches!(self, Self::Received)
    }

    /// Summary: selects recovery behavior from durable state and registered idempotency.
    /// 根据持久状态与注册幂等性选择恢复行为。
    /// Invariants: non-idempotent executed work becomes uncertain; terminal rows never resume.
    /// 非幂等 executed 工作必须转为 uncertain；终态行绝不恢复执行。
    pub const fn recovery_action(self, is_idempotent: bool) -> RecoveryAction {
        match self {
            Self::Received | Self::BeforeImage => RecoveryAction::Resume,
            Self::Executed if is_idempotent => RecoveryAction::ReplayExecuted,
            Self::Executed => RecoveryAction::MarkUncertain,
            Self::Result => RecoveryAction::ReportCachedResult,
            Self::Uncertain => RecoveryAction::ReportUncertain,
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
    /// Replay an idempotent executed attempt, then persist its original result bytes.
    /// 重放幂等 executed 尝试，随后持久化原始结果字节。
    ReplayExecuted,
    /// Persist the non-idempotent unknown outcome as terminal uncertainty.
    /// 将非幂等未知结果持久化为 uncertain 终态。
    MarkUncertain,
    /// Report the persisted result bytes without invoking the executor.
    /// 上报持久化结果字节，不调用 executor。
    ReportCachedResult,
    /// Report persisted uncertainty without invoking the executor or clearing the state.
    /// 上报持久化 uncertain，不调用 executor，也不清除状态。
    ReportUncertain,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn journal_state_when_advancing_follows_only_forward_edges() {
        assert!(JournalState::Received.can_transition_to(JournalState::BeforeImage));
        assert!(JournalState::BeforeImage.can_transition_to(JournalState::Executed));
        assert!(JournalState::Executed.can_transition_to(JournalState::Result));
        assert!(JournalState::Executed.can_transition_to(JournalState::Uncertain));
        for state in [
            JournalState::Received,
            JournalState::BeforeImage,
            JournalState::Executed,
            JournalState::Result,
            JournalState::Uncertain,
        ] {
            assert!(!state.can_transition_to(state));
            assert!(!JournalState::Result.can_transition_to(state));
            assert!(!JournalState::Uncertain.can_transition_to(state));
        }
        assert!(!JournalState::Received.can_transition_to(JournalState::Result));
        assert!(JournalState::Received.can_fail_before_execution());
        assert!(!JournalState::BeforeImage.can_fail_before_execution());
        assert!(!JournalState::BeforeImage.can_transition_to(JournalState::Uncertain));
    }

    #[test]
    fn journal_state_when_parsed_round_trips_and_rejects_unknown_text() {
        for state in [
            JournalState::Received,
            JournalState::BeforeImage,
            JournalState::Executed,
            JournalState::Result,
            JournalState::Uncertain,
        ] {
            assert_eq!(JournalState::parse(state.as_str()), Some(state));
        }
        for invalid in ["", "Received", "before_image", "unknown"] {
            assert_eq!(JournalState::parse(invalid), None);
        }
    }

    #[test]
    fn recovery_action_when_interrupted_matches_state_and_idempotency() {
        assert_eq!(
            JournalState::Received.recovery_action(false),
            RecoveryAction::Resume
        );
        assert_eq!(
            JournalState::BeforeImage.recovery_action(true),
            RecoveryAction::Resume
        );
        assert_eq!(
            JournalState::Executed.recovery_action(true),
            RecoveryAction::ReplayExecuted
        );
        assert_eq!(
            JournalState::Executed.recovery_action(false),
            RecoveryAction::MarkUncertain
        );
        assert_eq!(
            JournalState::Result.recovery_action(false),
            RecoveryAction::ReportCachedResult
        );
        assert_eq!(
            JournalState::Uncertain.recovery_action(true),
            RecoveryAction::ReportUncertain
        );
    }
}
