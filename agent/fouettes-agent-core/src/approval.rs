//! Pure human-approval evidence and snapshot rollback gate decisions.
//! 纯人工批准证据与快照回滚闸门决策。

use fouettes_proto::hash_path;

use crate::reconciliation::ReconciliationStatus;

/// Summary: non-secret proof that one goal's approval control was written.
/// 某个 goal 的批准控制文件已被写入的非机密证明。
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct HumanApproval {
    /// Goal for which the approval is valid. 批准适用的 goal。
    pub goal_id: String,
    /// FNV-1a path component of the approval control QID. 批准控制 QID 的 FNV-1a 路径分量。
    pub qid_path: u64,
}

impl HumanApproval {
    /// Summary: validates that the evidence names the canonical approval control for the goal.
    /// 校验证据指向该 goal 的规范批准控制文件。
    /// Errors: rejects empty goal identifiers and QIDs computed for any other path.
    /// 拒绝空 goal 标识以及由其他路径计算的 QID。
    pub fn new(goal_id: String, qid_path: u64) -> Result<Self, ApprovalError> {
        if goal_id.is_empty() {
            return Err(ApprovalError::InvalidGoal);
        }
        let expected =
            hash_path(&approval_path(&goal_id)).map_err(|_| ApprovalError::InvalidGoal)?;
        if qid_path != expected {
            return Err(ApprovalError::InvalidQid);
        }
        Ok(Self { goal_id, qid_path })
    }
}

/// Summary: returns the canonical 9P approval control path for one goal.
/// 返回一个 goal 的规范 9P 批准控制路径。
pub fn approval_path(goal_id: &str) -> String {
    format!("/goal/{goal_id}/ctl/approve-rollback")
}

/// Summary: fail-closed rollback action derived from reconciliation and approval evidence.
/// 根据对账与批准证据推导的失败关闭回滚动作。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RollbackDecision {
    /// Snapshot replacement may proceed. 可以执行快照替换。
    Replace,
    /// No service or file mutation may occur until approval arrives. 批准到达前不得修改服务或文件。
    RequireHumanApproval,
}

/// Summary: approval evidence does not satisfy the control-path contract.
/// 批准证据不满足控制路径契约。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ApprovalError {
    /// Goal is empty or cannot form a canonical path. goal 为空或无法构成规范路径。
    InvalidGoal,
    /// QID path does not belong to the goal's approval control. QID 路径不属于该 goal 的批准控制文件。
    InvalidQid,
    /// Approval was issued for another goal. 批准签发给另一个 goal。
    GoalMismatch,
}

/// Summary: permits replacement only for clean state or matching explicit human approval.
/// 仅对干净状态或匹配的显式人工批准放行替换。
/// Invariants: suspected state without matching approval never returns Replace; approval never skips reconciliation.
/// 疑似状态没有匹配批准时绝不返回 Replace；批准绝不跳过对账。
pub fn decide_rollback(
    status: ReconciliationStatus,
    approval: Option<&HumanApproval>,
    goal_id: &str,
) -> Result<RollbackDecision, ApprovalError> {
    let is_approved = match approval {
        Some(approval) if approval.goal_id == goal_id => true,
        Some(_) => return Err(ApprovalError::GoalMismatch),
        None => false,
    };
    match status {
        ReconciliationStatus::Clean => Ok(RollbackDecision::Replace),
        ReconciliationStatus::SuspectedHumanWrite if is_approved => Ok(RollbackDecision::Replace),
        ReconciliationStatus::SuspectedHumanWrite => Ok(RollbackDecision::RequireHumanApproval),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn approval_when_path_and_goal_match_binds_evidence() {
        let path = approval_path("goal-1");
        let qid_path = hash_path(&path).expect("canonical approval path");
        let approval = HumanApproval::new("goal-1".to_owned(), qid_path).expect("valid approval");
        assert_eq!(approval.goal_id, "goal-1");
        assert_eq!(
            decide_rollback(
                ReconciliationStatus::SuspectedHumanWrite,
                Some(&approval),
                "goal-1"
            ),
            Ok(RollbackDecision::Replace)
        );
    }

    #[test]
    fn rollback_when_suspected_and_unapproved_requires_approval() {
        assert_eq!(
            decide_rollback(ReconciliationStatus::SuspectedHumanWrite, None, "goal-1"),
            Ok(RollbackDecision::RequireHumanApproval)
        );
    }

    #[test]
    fn rollback_when_clean_does_not_require_approval() {
        assert_eq!(
            decide_rollback(ReconciliationStatus::Clean, None, ""),
            Ok(RollbackDecision::Replace)
        );
    }

    #[test]
    fn approval_when_goal_or_qid_does_not_match_rejects_bypass() {
        let qid_path = hash_path(&approval_path("goal-1")).expect("canonical path");
        let approval = HumanApproval::new("goal-1".to_owned(), qid_path).expect("valid approval");
        assert_eq!(
            decide_rollback(
                ReconciliationStatus::SuspectedHumanWrite,
                Some(&approval),
                "goal-2"
            ),
            Err(ApprovalError::GoalMismatch)
        );
        assert_eq!(
            HumanApproval::new(String::new(), qid_path),
            Err(ApprovalError::InvalidGoal)
        );
        assert_eq!(
            HumanApproval::new("goal-1".to_owned(), qid_path ^ 1),
            Err(ApprovalError::InvalidQid)
        );
    }
}
