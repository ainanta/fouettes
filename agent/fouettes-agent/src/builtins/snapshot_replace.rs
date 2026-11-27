//! Ordered snapshot rollback: reconcile, authorize, stop, atomically replace, then start.
//! 有序快照回滚：对账、授权、停止、原子替换，随后启动。

use std::collections::BTreeMap;
use std::path::Path;

use fouettes_agent_core::approval::{decide_rollback, HumanApproval, RollbackDecision};
use fouettes_agent_core::reconciliation::DataState;
use fouettes_proto::{Intent, ResultOutcome, Value};

use super::quarantine_restore::{open_snapshot, restore, validated_request};
use super::service_stop::{validate_unit, ServiceRunner};
use super::{decode_args_with_optional, failure, required_text, success};
use crate::reconciliation::{ReconciliationError, RollbackWriteGuard, SqliteReconciler};
use crate::state_machine::Clock;

/// Summary: reconciles and authorizes a validated snapshot before any service or file mutation.
/// 在任何服务或文件修改前，对已校验快照完成对账与授权。
/// Invariants: missing snapshots and reconciliation failures stop nothing; suspected writes require matching approval;
/// the validated snapshot descriptor stays open across stop and replacement; after a successful stop,
/// start is attempted even if replacement fails.
/// 不变量：快照缺失与对账失败不停止服务；疑似写入需要匹配批准；已校验快照描述符在停服与替换期间保持打开；
/// 停止成功后，即使替换失败也会尝试启动。
pub(crate) async fn execute<R: ServiceRunner + ?Sized>(
    quarantine_root: &Path,
    runner: &R,
    reconciler: &SqliteReconciler<'_>,
    clock: &dyn Clock,
    intent: &Intent,
) -> ResultOutcome {
    match replace(quarantine_root, runner, reconciler, clock, intent).await {
        Ok(downtime_ms) => success(Value::Map(vec![(
            Value::Text("downtime_ms".to_owned()),
            Value::Uint(downtime_ms),
        )])),
        Err(error) => ResultOutcome::Failure { error },
    }
}

async fn replace<R: ServiceRunner + ?Sized>(
    quarantine_root: &Path,
    runner: &R,
    reconciler: &SqliteReconciler<'_>,
    clock: &dyn Clock,
    intent: &Intent,
) -> Result<u64, fouettes_proto::ExecutionError> {
    let mut fields = decode_args_with_optional(
        &intent.args,
        &["unit", "service", "snapshot_id"],
        &["approval"],
    )?;
    let approval = parse_approval(fields.remove("approval"))?;
    let unit = required_text(&fields, "unit")?;
    validate_unit(unit)?;
    let service = required_text(&fields, "service")?;
    let snapshot_id = required_text(&fields, "snapshot_id")?;
    let target = reconciler
        .target_for(service, &intent.target)
        .map_err(|_| {
            failure(
                "invalid_target",
                "rollback target does not match the service",
            )
        })?;
    let request = validated_request(quarantine_root, &target, service, snapshot_id)?;
    let mut snapshot = open_snapshot(&request)?;
    let _guard = lock_allowed(
        reconciler,
        intent,
        service,
        snapshot_id,
        request.target,
        approval.as_ref(),
    )?;
    let stopped_at = clock
        .now_ms()
        .map_err(|_| failure("clock_failed", "rollback clock failed"))?;
    runner.run("stop", unit).await?;
    let replacement = restore(&request, &mut snapshot, "snapshot_replace_failed");
    let restart = runner.run("start", unit).await;
    let started_at = clock
        .now_ms()
        .map_err(|_| failure("clock_failed", "rollback clock failed"))?;
    match (replacement, restart) {
        (Ok(()), Ok(())) => Ok(started_at.saturating_sub(stopped_at)),
        (Err(error), Ok(())) | (Ok(()), Err(error)) => Err(error),
        (Err(_), Err(_)) => Err(failure(
            "snapshot_replace_failed",
            "snapshot replacement failed and the service could not be restarted",
        )),
    }
}

pub(crate) fn require_allowed(
    reconciler: &SqliteReconciler<'_>,
    intent: &Intent,
    service: &str,
    snapshot_id: &str,
    target: &Path,
    approval: Option<&HumanApproval>,
) -> Result<DataState, fouettes_proto::ExecutionError> {
    let reconciliation = reconciler
        .reconcile(service, snapshot_id, target)
        .map_err(|_| {
            failure(
                "reconciliation_failed",
                "rollback reconciliation could not establish a safe state",
            )
        })?;
    match decide_rollback(reconciliation.status, approval, &intent.goal_id) {
        Ok(RollbackDecision::Replace) => Ok(reconciliation.evidence.actual),
        Ok(RollbackDecision::RequireHumanApproval) => Err(failure(
            "human_approval_required",
            "suspected human write requires rollback approval",
        )),
        Err(_) => Err(failure(
            "invalid_approval",
            "snapshot rollback approval is not bound to this goal",
        )),
    }
}

pub(crate) fn lock_allowed(
    reconciler: &SqliteReconciler<'_>,
    intent: &Intent,
    service: &str,
    snapshot_id: &str,
    target: &Path,
    approval: Option<&HumanApproval>,
) -> Result<RollbackWriteGuard, fouettes_proto::ExecutionError> {
    let expected = require_allowed(reconciler, intent, service, snapshot_id, target, approval)?;
    reconciler
        .lock_for_replace(service, target, expected)
        .map_err(|error| match error {
            ReconciliationError::ConcurrentWrite => failure(
                "human_approval_required",
                "a new database write raced the rollback and requires fresh approval",
            ),
            _ => failure(
                "rollback_lock_failed",
                "rollback source could not be locked without changing the target",
            ),
        })
}

pub(crate) fn parse_approval(
    value: Option<Value>,
) -> Result<Option<HumanApproval>, fouettes_proto::ExecutionError> {
    let Some(Value::Map(entries)) = value else {
        return match value {
            None => Ok(None),
            _ => Err(invalid_approval()),
        };
    };
    let mut fields = BTreeMap::new();
    for (key, value) in entries {
        let Value::Text(name) = key else {
            return Err(invalid_approval());
        };
        if !matches!(name.as_str(), "goal_id" | "qid_path") || fields.insert(name, value).is_some()
        {
            return Err(invalid_approval());
        }
    }
    let Some(Value::Text(goal_id)) = fields.remove("goal_id") else {
        return Err(invalid_approval());
    };
    let Some(Value::Uint(qid_path)) = fields.remove("qid_path") else {
        return Err(invalid_approval());
    };
    if !fields.is_empty() {
        return Err(invalid_approval());
    }
    HumanApproval::new(goal_id, qid_path)
        .map(Some)
        .map_err(|_| invalid_approval())
}

fn invalid_approval() -> fouettes_proto::ExecutionError {
    failure(
        "invalid_approval",
        "approval must contain only the goal_id and approval QID path",
    )
}
