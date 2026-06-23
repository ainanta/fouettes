//! Atomic configuration restoration from a prior Agent journal before-image.
//! 从先前 Agent journal before-image 原子恢复配置。

use fouettes_proto::{Intent, ResultOutcome};

use super::quarantine_restore::atomic_write;
use super::{boolean_field, decode_args, failure, required_text, success, target_path};
use crate::journal::Journal;

/// Summary: restores only a same-target durable before-image selected by idempotency key.
/// 仅恢复由幂等键选择且 target 相同的持久 before-image。
/// Errors: missing source rows, absent images, target mismatches and atomic IO failures are definitive failures.
/// 来源行缺失、镜像缺失、target 不匹配及原子 IO 失败均形成确定失败。
pub(crate) fn execute(journal: &Journal, intent: &Intent) -> ResultOutcome {
    match restore(journal, intent) {
        Ok(()) => success(fouettes_proto::Value::Map(vec![boolean_field(
            "restored", true,
        )])),
        Err(error) => ResultOutcome::Failure { error },
    }
}

fn restore(journal: &Journal, intent: &Intent) -> Result<(), fouettes_proto::ExecutionError> {
    let fields = decode_args(&intent.args, &["source_key"])?;
    let source_key = required_text(&fields, "source_key")?;
    if source_key == intent.idempotency_key {
        return Err(failure(
            "invalid_arguments",
            "config restore cannot use its own in-flight journal row",
        ));
    }
    let target = target_path(intent)?;
    let source = journal
        .load(source_key)
        .map_err(|_| {
            failure(
                "journal_read_failed",
                "source journal row could not be read",
            )
        })?
        .ok_or_else(|| {
            failure(
                "before_image_not_found",
                "source journal row does not exist",
            )
        })?;
    if source.intent.target != intent.target {
        return Err(failure(
            "before_image_target_mismatch",
            "source before-image belongs to a different target",
        ));
    }
    let image = source.before_image.ok_or_else(|| {
        failure(
            "before_image_not_found",
            "source journal row has no durable before-image",
        )
    })?;
    atomic_write(target, &image, "config_restore_failed")
}
