//! Atomic configuration restoration from a prior Agent journal before-image.
//! 从先前 Agent journal before-image 原子恢复配置。

use fouettes_proto::{decode, Intent, ResultOutcome, Value};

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
    match decode_config_image(&image)? {
        Some(contents) => atomic_write(target, &contents, "config_restore_failed"),
        None => remove_config(target),
    }
}

fn remove_config(target: &std::path::Path) -> Result<(), fouettes_proto::ExecutionError> {
    let failure = || super::failure("config_restore_failed", "configuration removal failed");
    match std::fs::symlink_metadata(target) {
        Ok(metadata) if metadata.file_type().is_file() => {
            std::fs::remove_file(target).map_err(|_| failure())?;
            let parent = target.parent().ok_or_else(failure)?;
            std::fs::File::open(parent)
                .and_then(|directory| directory.sync_all())
                .map_err(|_| failure())
        }
        Ok(_) => Err(super::failure(
            "invalid_target",
            "configuration removal target must be a regular file",
        )),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(_) => Err(failure()),
    }
}

fn decode_config_image(image: &[u8]) -> Result<Option<Vec<u8>>, fouettes_proto::ExecutionError> {
    let invalid = || {
        failure(
            "before_image_invalid",
            "source before-image is not a typed configuration image",
        )
    };
    let Ok(Value::Map(entries)) = decode(image) else {
        return Err(invalid());
    };
    match entries.as_slice() {
        [(Value::Text(name), Value::Bytes(contents))] if name == "config" => {
            Ok(Some(contents.clone()))
        }
        [(Value::Text(name), Value::Null)] if name == "config" => Ok(None),
        _ => Err(invalid()),
    }
}
