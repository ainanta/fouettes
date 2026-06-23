//! Ordered snapshot rollback: stop, atomically replace, then always attempt start.
//! 有序快照回滚：停止、原子替换，随后始终尝试启动。

use std::path::Path;

use fouettes_proto::{Intent, ResultOutcome, Value};

use super::quarantine_restore::{restore, validate_snapshot, validated_request};
use super::service_stop::{validate_unit, ServiceRunner};
use super::{decode_args, failure, required_text, success, target_path};
use crate::state_machine::Clock;

/// Summary: replaces a validated snapshot between service stop and start transitions.
/// 在服务停止与启动迁移之间替换已校验快照。
/// Invariants: a missing snapshot stops nothing; after a successful stop, start is attempted even if replacement fails.
/// 不变量：快照缺失则不停止服务；停止成功后，即使替换失败也会尝试启动。
pub(crate) async fn execute<R: ServiceRunner + ?Sized>(
    quarantine_root: &Path,
    runner: &R,
    clock: &dyn Clock,
    intent: &Intent,
) -> ResultOutcome {
    match replace(quarantine_root, runner, clock, intent).await {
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
    clock: &dyn Clock,
    intent: &Intent,
) -> Result<u64, fouettes_proto::ExecutionError> {
    let fields = decode_args(&intent.args, &["unit", "service", "snapshot_id"])?;
    let unit = required_text(&fields, "unit")?;
    validate_unit(unit)?;
    let request = validated_request(
        quarantine_root,
        target_path(intent)?,
        required_text(&fields, "service")?,
        required_text(&fields, "snapshot_id")?,
    )?;
    validate_snapshot(&request)?;
    let stopped_at = clock
        .now_ms()
        .map_err(|_| failure("clock_failed", "rollback clock failed"))?;
    runner.run("stop", unit).await?;
    let replacement = restore(&request, "snapshot_replace_failed");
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
