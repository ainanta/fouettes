//! Quarantine snapshot lookup and atomic file restoration primitives.
//! quarantine 快照定位与原子文件恢复原语。

use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};

use fouettes_proto::{Intent, ResultOutcome, Ulid};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::os::unix::io::AsRawFd;

use super::snapshot_replace::{lock_allowed, parse_approval};
use super::{boolean_field, decode_args_with_optional, failure, required_text, success};
use crate::reconciliation::SqliteReconciler;

/// Summary: validated destination and immutable snapshot source for one restore.
/// 一次恢复所需的已校验目标与不可变快照来源。
pub(crate) struct SnapshotRequest<'a> {
    /// Destination replaced only by rename. 仅通过 rename 替换的目标。
    pub(crate) target: &'a Path,
    /// Snapshot below the configured quarantine root. 配置的 quarantine 根目录下的快照。
    pub(crate) snapshot: PathBuf,
}

/// Summary: restores a quarantine snapshot only after reconciliation and any required approval.
/// 仅在对账并取得必要批准后恢复 quarantine 快照。
/// Invariants: a missing snapshot or unapproved human write leaves the destination untouched.
/// 不变量：快照缺失或人工写入未获批准时，目标保持不变。
pub(crate) fn execute(
    quarantine_root: &Path,
    reconciler: &SqliteReconciler<'_>,
    intent: &Intent,
) -> ResultOutcome {
    let result = (|| {
        let mut fields =
            decode_args_with_optional(&intent.args, &["service", "snapshot_id"], &["approval"])?;
        let approval = parse_approval(fields.remove("approval"))?;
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
        restore(&request, &mut snapshot, "quarantine_restore_failed")
    })();
    match result {
        Ok(()) => success(fouettes_proto::Value::Map(vec![boolean_field(
            "restored", true,
        )])),
        Err(error) => ResultOutcome::Failure { error },
    }
}

pub(crate) fn validated_request<'a>(
    quarantine_root: &Path,
    target: &'a Path,
    service: &str,
    snapshot_id: &str,
) -> Result<SnapshotRequest<'a>, fouettes_proto::ExecutionError> {
    validate_service(service)?;
    let ulid = Ulid::parse(snapshot_id)
        .map_err(|_| failure("invalid_snapshot", "snapshot_id must be a canonical ULID"))?;
    if ulid.to_string() != snapshot_id {
        return Err(failure(
            "invalid_snapshot",
            "snapshot_id must be a canonical ULID",
        ));
    }
    Ok(SnapshotRequest {
        target,
        snapshot: quarantine_root
            .join("snapshots")
            .join(service)
            .join(format!("{snapshot_id}.db")),
    })
}

/// Summary: copies an already validated open snapshot and atomically replaces the destination.
/// 复制已校验且已打开的快照，并原子替换目标。
/// Invariants: the caller holds `source` across every intervening service mutation; no path is reopened.
/// 调用方在所有中间服务变更期间持有 `source`；不按路径重新打开。
pub(crate) fn restore(
    request: &SnapshotRequest<'_>,
    source: &mut File,
    failure_code: &str,
) -> Result<(), fouettes_proto::ExecutionError> {
    atomic_replace(request.target, failure_code, |temporary| {
        io::copy(source, temporary).map(|_| ())
    })
}

/// Summary: opens a regular, non-symlink snapshot before any service mutation.
/// 在任何服务变更前打开普通非符号链接快照。
pub(crate) fn open_snapshot(
    request: &SnapshotRequest<'_>,
) -> Result<File, fouettes_proto::ExecutionError> {
    let source = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(&request.snapshot)
        .map_err(|error| match error.kind() {
            io::ErrorKind::NotFound => failure(
                "snapshot_not_found",
                "requested quarantine snapshot does not exist",
            ),
            _ => failure(
                "snapshot_unavailable",
                "quarantine snapshot could not be opened",
            ),
        })?;
    if !source
        .metadata()
        .map_err(|_| failure("snapshot_unavailable", "snapshot metadata is unavailable"))?
        .is_file()
    {
        return Err(failure(
            "invalid_snapshot",
            "snapshot must be a regular file",
        ));
    }
    Ok(source)
}

pub(crate) fn atomic_write(
    target: &Path,
    bytes: &[u8],
    failure_code: &str,
) -> Result<(), fouettes_proto::ExecutionError> {
    atomic_replace(target, failure_code, |temporary| temporary.write_all(bytes))
}

fn atomic_replace(
    target: &Path,
    failure_code: &str,
    write: impl FnOnce(&mut File) -> io::Result<()>,
) -> Result<(), fouettes_proto::ExecutionError> {
    let io_failure = || failure(failure_code, "atomic file replacement failed");
    let parent = target.parent().ok_or_else(&io_failure)?;
    let mut temporary = tempfile::NamedTempFile::new_in(parent).map_err(|_| io_failure())?;
    match fs::symlink_metadata(target) {
        Ok(metadata) if metadata.file_type().is_file() => {
            // NOTE: fchown precedes chmod because ownership changes may clear permission bits.
            // fchown 先于 chmod，因为属主变更可能清除权限位。
            if unsafe {
                libc::fchown(
                    temporary.as_file().as_raw_fd(),
                    metadata.uid(),
                    metadata.gid(),
                )
            } != 0
            {
                return Err(io_failure());
            }
            temporary
                .as_file()
                .set_permissions(metadata.permissions())
                .map_err(|_| io_failure())?;
        }
        Ok(_) => {
            return Err(failure(
                "invalid_target",
                "replacement target must be a regular file",
            ))
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(_) => return Err(io_failure()),
    }
    write(temporary.as_file_mut()).map_err(|_| io_failure())?;
    temporary.as_file().sync_all().map_err(|_| io_failure())?;
    temporary.persist(target).map_err(|_| io_failure())?;
    File::open(parent)
        .and_then(|directory| directory.sync_all())
        .map_err(|_| io_failure())?;
    Ok(())
}

fn validate_service(service: &str) -> Result<(), fouettes_proto::ExecutionError> {
    let valid = !service.is_empty()
        && service.len() <= 64
        && service != "."
        && service != ".."
        && service
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"-_.".contains(&byte));
    if valid {
        Ok(())
    } else {
        Err(failure(
            "invalid_snapshot",
            "snapshot service name is invalid",
        ))
    }
}
