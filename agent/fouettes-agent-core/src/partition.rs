//! Pure connection-partition policy for accepted Agent work.
//! Agent 已接收工作的纯连接分区策略。

/// Summary: controls which local actions are permitted by uplink connectivity.
/// 根据 uplink 连接状态控制允许的本地动作。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum LinkMode {
    /// The current lease-bearing connection may accept new work.
    /// 当前持有租约的连接可接收新工作。
    Connected,
    /// Received work may finish, but unauditable autonomous actions are prohibited.
    /// 已接收工作可完成，但禁止无法审计的自主动作。
    Draining,
}

impl LinkMode {
    /// Summary: reports whether a previously unseen Intent may be admitted.
    /// 判断是否可准入此前未见的 Intent。
    pub const fn can_start_intent(self) -> bool {
        matches!(self, Self::Connected)
    }

    /// Summary: reports whether an already journaled Intent may finish.
    /// 判断是否可完成已写入 journal 的 Intent。
    /// Invariants: draining never cancels accepted work solely because the link is absent.
    /// draining 绝不会仅因连接缺失而取消已接收工作。
    pub const fn can_finish_received(self) -> bool {
        true
    }

    /// Summary: reports whether autonomous saga retries are permitted.
    /// 判断是否允许自主 saga 重试。
    /// Invariants: draining forbids every saga retry, including compensation.
    /// draining 禁止一切 saga 重试，包括补偿。
    pub const fn can_retry_saga(self) -> bool {
        matches!(self, Self::Connected)
    }

    /// Summary: enters draining after every connection loss.
    /// 每次连接丢失后进入 draining。
    pub const fn on_connection_lost(self) -> Self {
        Self::Draining
    }

    /// Summary: leaves draining only after fencing calibration succeeds for a lease grant.
    /// 仅在租约授予的 fencing 校准成功后离开 draining。
    pub const fn on_lease_granted(self) -> Self {
        Self::Connected
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn link_mode_when_draining_enforces_all_three_partition_constraints() {
        let mode = LinkMode::Connected.on_connection_lost();
        assert_eq!(mode, LinkMode::Draining);
        assert!(!mode.can_start_intent());
        assert!(mode.can_finish_received());
        assert!(!mode.can_retry_saga());
    }

    #[test]
    fn link_mode_when_lease_is_granted_restores_only_connected_actions() {
        let mode = LinkMode::Draining.on_lease_granted();
        assert_eq!(mode, LinkMode::Connected);
        assert!(mode.can_start_intent());
        assert!(mode.can_finish_received());
        assert!(mode.can_retry_saga());
    }
}
