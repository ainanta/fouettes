//! Bounded snapshot-tree enumeration, safe deletion and periodic retention.
//! 有界快照树枚举、安全删除与周期保留。

use std::collections::BTreeMap;
use std::error::Error;
use std::ffi::CString;
use std::fmt;
use std::fs::{self, File, OpenOptions};
use std::io;
use std::os::unix::fs::OpenOptionsExt;
use std::os::unix::io::{AsRawFd, FromRawFd};
use std::path::{Path, PathBuf};
use std::time::Duration;

use fouettes_agent_core::retention::{
    RetentionPolicy, SnapshotDeletion, SnapshotMetadata, SnapshotReference,
};
use fouettes_proto::Ulid;
use tokio::time::{interval, MissedTickBehavior};
use tracing::{info, warn};

use crate::journal::{Journal, JournalError};
use crate::snapshot::is_valid_service_name;
use crate::state_machine::{Clock, SystemClock};

/// Summary: completed deletion and failed deletion counts for one sweep.
/// 一轮清扫中完成删除与删除失败的数量。
#[derive(Clone, Copy, Debug, Default, Eq, PartialEq)]
pub(crate) struct SweepSummary {
    /// Files removed successfully. 成功移除的文件数。
    pub(crate) deleted: usize,
    /// Planned files that could not be removed. 计划中无法移除的文件数。
    pub(crate) failed: usize,
}

struct SnapshotTree {
    snapshots: Vec<SnapshotMetadata>,
    service_directories: BTreeMap<String, File>,
}

impl SnapshotTree {
    fn empty() -> Self {
        Self {
            snapshots: Vec::new(),
            service_directories: BTreeMap::new(),
        }
    }
}

/// Summary: owns periodic snapshot cleanup without sharing the execution journal connection.
/// 持有周期快照清理，不与执行流程共享 journal 连接。
/// Concurrency: one instance performs one sweep at a time; deletion never follows file symlinks.
/// 并发：每个实例一次只执行一轮；删除绝不跟随文件符号链接。
pub(crate) struct SnapshotSweeper<C = SystemClock> {
    quarantine_root: PathBuf,
    journal: Journal,
    policy: RetentionPolicy,
    sweep_interval: Duration,
    clock: C,
}

impl SnapshotSweeper<SystemClock> {
    /// Summary: constructs the production sweeper from locally controlled configuration.
    /// 使用本地受控配置构造生产清扫器。
    pub(crate) fn new(
        quarantine_root: PathBuf,
        journal: Journal,
        policy: RetentionPolicy,
        sweep_interval: Duration,
    ) -> Self {
        Self {
            quarantine_root,
            journal,
            policy,
            sweep_interval,
            clock: SystemClock,
        }
    }

    /// Summary: sweeps immediately and then at the configured interval until cancelled.
    /// 立即清扫一次，随后按配置周期清扫，直至任务取消。
    /// Side effects: deletes only planned snapshot files and emits non-secret structured logs.
    /// 副作用：仅删除计划内的快照文件，并输出非机密结构化日志。
    pub(crate) async fn run(self) {
        let mut timer = interval(self.sweep_interval);
        timer.set_missed_tick_behavior(MissedTickBehavior::Delay);
        loop {
            timer.tick().await;
            match self.sweep_once() {
                Ok(_) => {}
                Err(error) => {
                    warn!(event = "agent.snapshot.retention.sweep_failed", error = %error);
                }
            }
        }
    }
}

impl<C: Clock> SnapshotSweeper<C> {
    #[cfg(test)]
    fn with_clock(
        quarantine_root: PathBuf,
        journal: Journal,
        policy: RetentionPolicy,
        clock: C,
    ) -> Self {
        Self {
            quarantine_root,
            journal,
            policy,
            sweep_interval: Duration::from_secs(60),
            clock,
        }
    }

    /// Summary: plans a complete sweep before deleting any file.
    /// 在删除任何文件前完成整轮删除规划。
    /// Errors: enumeration, active-reference or clock failures abort the sweep without deletion.
    /// 枚举、活动引用或时钟失败会中止清扫且不删除文件。
    pub(crate) fn sweep_once(&self) -> Result<SweepSummary, RetentionError> {
        let tree = enumerate_snapshots(&self.quarantine_root)?;
        let active = self.journal.active_snapshot_references()?;
        let now_ms = self.clock.now_ms().map_err(RetentionError::Clock)?;
        let deletions = self
            .policy
            .select_deletions(&tree.snapshots, &active, now_ms);
        let mut summary = SweepSummary::default();
        for deletion in deletions {
            match delete_snapshot(&tree, &deletion) {
                Ok(()) => {
                    summary.deleted += 1;
                    info!(
                        event = "agent.snapshot.retention.deleted",
                        service = %deletion.reference.service,
                        snapshot_id = %deletion.reference.snapshot_id,
                        cause = deletion.cause.as_str(),
                    );
                }
                Err(error) => {
                    summary.failed += 1;
                    warn!(
                        event = "agent.snapshot.retention.delete_failed",
                        service = %deletion.reference.service,
                        snapshot_id = %deletion.reference.snapshot_id,
                        cause = deletion.cause.as_str(),
                        error = %error,
                    );
                }
            }
        }
        Ok(summary)
    }
}

fn enumerate_snapshots(root: &Path) -> Result<SnapshotTree, RetentionError> {
    let quarantine = match OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC)
        .open(root)
    {
        Ok(directory) => directory,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(SnapshotTree::empty()),
        Err(_) => {
            return Err(RetentionError::Filesystem(
                "quarantine root must be a real accessible directory",
            ))
        }
    };
    let snapshots_name =
        CString::new("snapshots").map_err(|_| RetentionError::InvalidSnapshotPath)?;
    let snapshots_root = match open_directory_at(&quarantine, &snapshots_name) {
        Ok(directory) => directory,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(SnapshotTree::empty()),
        Err(_) => {
            return Err(RetentionError::Filesystem(
                "snapshot root must be a real accessible directory",
            ))
        }
    };
    let services = read_directory(&snapshots_root, "snapshot root could not be enumerated")?;
    let mut tree = SnapshotTree::empty();
    for service_entry in services {
        let service_entry = service_entry
            .map_err(|_| RetentionError::Filesystem("snapshot service entry could not be read"))?;
        let file_name = service_entry.file_name();
        let Some(service) = file_name.to_str() else {
            continue;
        };
        if !is_valid_service_name(service) {
            continue;
        }
        let service_type = service_entry
            .file_type()
            .map_err(|_| RetentionError::Filesystem("snapshot service metadata is unavailable"))?;
        if !service_type.is_dir() || service_type.is_symlink() {
            continue;
        }
        let service_name =
            CString::new(service).map_err(|_| RetentionError::InvalidSnapshotPath)?;
        let service_directory = match open_directory_at(&snapshots_root, &service_name) {
            Ok(directory) => directory,
            Err(error) if is_directory_race(&error) => continue,
            Err(_) => {
                return Err(RetentionError::Filesystem(
                    "snapshot service directory could not be opened safely",
                ))
            }
        };
        let files = read_directory(
            &service_directory,
            "snapshot service directory could not be enumerated",
        )?;
        for file_entry in files {
            let file_entry = file_entry
                .map_err(|_| RetentionError::Filesystem("snapshot file entry could not be read"))?;
            let file_name = file_entry.file_name();
            let Some(file_name) = file_name.to_str() else {
                continue;
            };
            let Some((snapshot_id, timestamp_ms)) = parse_snapshot_file_name(file_name) else {
                continue;
            };
            let file_type = file_entry
                .file_type()
                .map_err(|_| RetentionError::Filesystem("snapshot file metadata is unavailable"))?;
            if !file_type.is_file() || file_type.is_symlink() {
                continue;
            }
            tree.snapshots.push(SnapshotMetadata {
                reference: SnapshotReference {
                    service: service.to_owned(),
                    snapshot_id,
                },
                timestamp_ms,
            });
        }
        tree.service_directories
            .insert(service.to_owned(), service_directory);
    }
    Ok(tree)
}

fn read_directory(directory: &File, context: &'static str) -> Result<fs::ReadDir, RetentionError> {
    let descriptor_path = Path::new("/proc/self/fd").join(directory.as_raw_fd().to_string());
    fs::read_dir(descriptor_path).map_err(|_| RetentionError::Filesystem(context))
}

fn open_directory_at(parent: &File, name: &CString) -> io::Result<File> {
    // NOTE: openat returns a new owned descriptor only on success; every path component is supplied separately with no-follow. openat 仅在成功时返回新的自有描述符；每个路径分量分别传入且禁止跟随链接。
    let descriptor = unsafe {
        libc::openat(
            parent.as_raw_fd(),
            name.as_ptr(),
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
        )
    };
    if descriptor < 0 {
        Err(io::Error::last_os_error())
    } else {
        // NOTE: the successful call transferred ownership of exactly one descriptor to File. 成功调用将一个描述符的所有权转移给 File。
        Ok(unsafe { File::from_raw_fd(descriptor) })
    }
}

fn is_directory_race(error: &io::Error) -> bool {
    matches!(
        error.raw_os_error(),
        Some(libc::ENOENT) | Some(libc::ENOTDIR) | Some(libc::ELOOP)
    )
}

fn parse_snapshot_file_name(file_name: &str) -> Option<(String, u64)> {
    let snapshot_id = file_name.strip_suffix(".db")?;
    let identifier = Ulid::parse(snapshot_id).ok()?;
    if identifier.to_string() != snapshot_id {
        return None;
    }
    Some((snapshot_id.to_owned(), identifier.timestamp_ms()))
}

fn delete_snapshot(tree: &SnapshotTree, deletion: &SnapshotDeletion) -> Result<(), RetentionError> {
    let reference = &deletion.reference;
    if !is_valid_service_name(&reference.service)
        || Ulid::parse(&reference.snapshot_id)
            .ok()
            .is_none_or(|identifier| identifier.to_string() != reference.snapshot_id)
    {
        return Err(RetentionError::InvalidSnapshotPath);
    }
    let directory = tree
        .service_directories
        .get(&reference.service)
        .ok_or(RetentionError::InvalidSnapshotPath)?;
    let file_name = CString::new(format!("{}.db", reference.snapshot_id).as_bytes())
        .map_err(|_| RetentionError::InvalidSnapshotPath)?;
    // NOTE: unlinkat uses the same pinned directory chain as enumeration and never follows a final symlink. unlinkat 使用与枚举相同的固定目录链，绝不跟随最终符号链接。
    if unsafe { libc::unlinkat(directory.as_raw_fd(), file_name.as_ptr(), 0) } != 0 {
        return Err(RetentionError::Filesystem(
            "snapshot file could not be deleted",
        ));
    }
    Ok(())
}

/// Summary: retention could not establish a safe deletion plan or complete a validated deletion.
/// 保留流程无法建立安全删除计划，或无法完成经过校验的删除。
#[derive(Debug)]
pub(crate) enum RetentionError {
    /// Active journal references could not be decoded. 活动 journal 引用无法解码。
    Journal(JournalError),
    /// Injected wall clock failed. 注入的墙上时钟失败。
    Clock(String),
    /// A bounded filesystem operation failed without exposing its path. 有界文件系统操作失败，错误不暴露路径。
    Filesystem(&'static str),
    /// A deletion identity violated the snapshot naming contract. 删除标识违反快照命名契约。
    InvalidSnapshotPath,
}

impl fmt::Display for RetentionError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Journal(error) => write!(formatter, "retention journal load failed: {error}"),
            Self::Clock(error) => write!(formatter, "retention clock failed: {error}"),
            Self::Filesystem(message) => formatter.write_str(message),
            Self::InvalidSnapshotPath => {
                formatter.write_str("snapshot deletion path violates its naming contract")
            }
        }
    }
}

impl Error for RetentionError {
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        match self {
            Self::Journal(error) => Some(error),
            _ => None,
        }
    }
}

impl From<JournalError> for RetentionError {
    fn from(error: JournalError) -> Self {
        Self::Journal(error)
    }
}

#[cfg(test)]
mod tests {
    use std::os::unix::fs::symlink;

    use fouettes_agent_core::journal::JournalState;
    use fouettes_agent_core::reconciliation::{
        encode_snapshot_baseline, DataState, SnapshotBaseline,
    };
    use fouettes_agent_core::retention::RetentionCause;
    use fouettes_proto::{Intent, Saga};
    use tempfile::TempDir;

    use super::*;

    const DAY_MS: u64 = 24 * 60 * 60 * 1000;

    struct FixedClock(u64);

    impl Clock for FixedClock {
        fn now_ms(&self) -> Result<u64, String> {
            Ok(self.0)
        }
    }

    fn policy() -> RetentionPolicy {
        RetentionPolicy {
            keep_latest: 3,
            ttl_ms: 7 * DAY_MS,
            min_free_bytes: 1,
        }
    }

    fn reference(service: &str, timestamp_ms: u64, random: u8) -> SnapshotReference {
        SnapshotReference {
            service: service.to_owned(),
            snapshot_id: Ulid::generate(timestamp_ms, [random; 10])
                .expect("snapshot ULID")
                .to_string(),
        }
    }

    fn snapshot_path(root: &Path, reference: &SnapshotReference) -> PathBuf {
        root.join("snapshots")
            .join(&reference.service)
            .join(format!("{}.db", reference.snapshot_id))
    }

    fn write_snapshot(root: &Path, reference: &SnapshotReference) {
        let path = snapshot_path(root, reference);
        fs::create_dir_all(path.parent().expect("snapshot parent")).expect("snapshot directory");
        fs::write(path, b"snapshot").expect("snapshot file");
    }

    fn persist_reference(
        journal: &Journal,
        reference: &SnapshotReference,
        key: &str,
        goal_id: &str,
        state: JournalState,
        fencing_token: u64,
    ) {
        let baseline = SnapshotBaseline {
            snapshot_id: reference.snapshot_id.clone(),
            service: reference.service.clone(),
            state: DataState {
                size: 4096,
                wal_frames: 0,
            },
        };
        let work = Intent {
            intent_id: Ulid::from_bytes([fencing_token as u8; 16]),
            goal_id: goal_id.to_owned(),
            fencing_token,
            idempotency_key: key.to_owned(),
            idempotent: true,
            touches_data: true,
            verb: "db.write".to_owned(),
            target: format!("/svc/{}", reference.service),
            args: vec![0xa0],
            deadline: 100,
            saga: Saga {
                step: 0,
                compensation: vec!["db.rollback".to_owned()],
            },
        };
        journal.insert_received(&work, 1).expect("received");
        journal
            .record_snapshot_before_image(key, &encode_snapshot_baseline(&baseline), &baseline, 2)
            .expect("before-image");
        if state == JournalState::BeforeImage {
            return;
        }
        journal.record_executed(key, 3).expect("executed");
        match state {
            JournalState::Executed => {}
            JournalState::Result => journal.record_result(key, &[0xa0], 4).expect("result"),
            JournalState::Uncertain => journal
                .record_uncertain(key, "review required", 4)
                .expect("uncertain"),
            JournalState::Received | JournalState::BeforeImage => {
                panic!("state handled before execution")
            }
        }
    }

    #[test]
    fn retention_when_journal_or_goal_is_active_exempts_old_snapshot_from_deletion() {
        let directory = TempDir::new().expect("temporary directory");
        let root = directory.path().join("quarantine");
        let journal = Journal::open(&directory.path().join("agent.db")).expect("journal");
        let active_states = [
            JournalState::BeforeImage,
            JournalState::Executed,
            JournalState::Uncertain,
        ];
        let mut protected = Vec::new();
        for (index, state) in active_states.into_iter().enumerate() {
            let snapshot = reference("db", DAY_MS, index as u8 + 1);
            write_snapshot(&root, &snapshot);
            persist_reference(
                &journal,
                &snapshot,
                &format!("active-{index}"),
                "",
                state,
                index as u64 + 1,
            );
            protected.push(snapshot);
        }
        let goal_snapshot = reference("db", DAY_MS, 10);
        write_snapshot(&root, &goal_snapshot);
        persist_reference(
            &journal,
            &goal_snapshot,
            "goal-result",
            "goal-1",
            JournalState::Result,
            4,
        );
        protected.push(goal_snapshot);
        let removable = reference("db", DAY_MS, 11);
        write_snapshot(&root, &removable);
        persist_reference(
            &journal,
            &removable,
            "standalone-result",
            "",
            JournalState::Result,
            5,
        );
        let sweeper =
            SnapshotSweeper::with_clock(root.clone(), journal, policy(), FixedClock(30 * DAY_MS));
        let summary = sweeper.sweep_once().expect("sweep");
        assert_eq!(summary.deleted, 1);
        assert_eq!(summary.failed, 0);
        for snapshot in protected {
            assert!(snapshot_path(&root, &snapshot).is_file());
        }
        assert!(!snapshot_path(&root, &removable).exists());
    }

    #[test]
    fn retention_when_tree_contains_invalid_names_or_links_deletes_only_regular_contract_files() {
        let directory = TempDir::new().expect("temporary directory");
        let root = directory.path().join("quarantine");
        let journal = Journal::open(&directory.path().join("agent.db")).expect("journal");
        let valid = reference("db", 1, 1);
        write_snapshot(&root, &valid);
        let service_directory = root.join("snapshots/db");
        fs::write(service_directory.join("invalid.db"), b"invalid").expect("invalid name");
        fs::write(
            service_directory.join(format!(".{}.tmp", valid.snapshot_id)),
            b"temporary",
        )
        .expect("temporary file");
        fs::write(
            service_directory.join(format!("{}.db", valid.snapshot_id.to_ascii_lowercase())),
            b"lowercase",
        )
        .expect("lowercase file");
        let directory_name =
            service_directory.join(format!("{}.db", reference("db", 1, 2).snapshot_id));
        fs::create_dir(&directory_name).expect("snapshot-shaped directory");
        fs::write(directory_name.join("inside"), b"inside").expect("nested file");

        let outside = directory.path().join("outside.db");
        fs::write(&outside, b"outside").expect("outside file");
        let linked_file =
            service_directory.join(format!("{}.db", reference("db", 1, 3).snapshot_id));
        symlink(&outside, &linked_file).expect("file symlink");
        let outside_service = directory.path().join("outside-service");
        fs::create_dir(&outside_service).expect("outside service");
        let outside_snapshot = reference("db", 1, 4);
        let outside_snapshot_path =
            outside_service.join(format!("{}.db", outside_snapshot.snapshot_id));
        fs::write(&outside_snapshot_path, b"outside snapshot").expect("outside snapshot");
        let linked_service = root.join("snapshots/linked");
        symlink(&outside_service, &linked_service).expect("service symlink");

        let sweeper = SnapshotSweeper::with_clock(
            root.clone(),
            journal,
            RetentionPolicy {
                keep_latest: 0,
                ttl_ms: 0,
                min_free_bytes: 1,
            },
            FixedClock(2),
        );
        let summary = sweeper.sweep_once().expect("safe sweep");
        assert_eq!(summary.deleted, 1);
        assert_eq!(summary.failed, 0);
        assert!(!snapshot_path(&root, &valid).exists());
        assert!(service_directory.join("invalid.db").is_file());
        assert!(directory_name.join("inside").is_file());
        assert!(linked_file
            .symlink_metadata()
            .expect("link metadata")
            .file_type()
            .is_symlink());
        assert!(linked_service
            .symlink_metadata()
            .expect("link metadata")
            .file_type()
            .is_symlink());
        assert_eq!(fs::read(outside).expect("outside contents"), b"outside");
        assert_eq!(
            fs::read(outside_snapshot_path).expect("outside snapshot contents"),
            b"outside snapshot"
        );
    }

    #[test]
    fn retention_when_intermediate_directory_is_replaced_never_deletes_through_new_link() {
        let directory = TempDir::new().expect("temporary directory");
        let root = directory.path().join("quarantine");
        let valid = reference("db", 1, 1);
        write_snapshot(&root, &valid);
        let tree = enumerate_snapshots(&root).expect("pinned snapshot tree");
        let external = directory.path().join("external");
        fs::create_dir_all(external.join("db")).expect("external service");
        let external_snapshot = external
            .join("db")
            .join(format!("{}.db", valid.snapshot_id));
        fs::write(&external_snapshot, b"external").expect("external snapshot");
        let offline = root.join("snapshots-offline");
        fs::rename(root.join("snapshots"), &offline).expect("move original tree");
        symlink(&external, root.join("snapshots")).expect("replace with intermediate symlink");
        delete_snapshot(
            &tree,
            &SnapshotDeletion {
                reference: valid.clone(),
                cause: RetentionCause::Ttl,
            },
        )
        .expect("delete through pinned directory");
        assert_eq!(
            fs::read(external_snapshot).expect("external snapshot remains"),
            b"external"
        );
        assert!(!offline
            .join("db")
            .join(format!("{}.db", valid.snapshot_id))
            .exists());
    }

    #[test]
    fn retention_when_snapshot_root_is_missing_completes_without_creating_it() {
        let directory = TempDir::new().expect("temporary directory");
        let root = directory.path().join("missing-quarantine");
        let journal = Journal::open(&directory.path().join("agent.db")).expect("journal");
        let sweeper = SnapshotSweeper::with_clock(root.clone(), journal, policy(), FixedClock(1));
        assert_eq!(
            sweeper.sweep_once().expect("empty sweep"),
            SweepSummary::default()
        );
        assert!(!root.exists());
    }
}
