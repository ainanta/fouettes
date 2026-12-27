//! Agent-owned SQLite snapshots and their reconciliation before-images.
//! Agent 持有的 SQLite 快照及其对账 before-image。

use std::collections::BTreeMap;
use std::ffi::CString;
use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{self, Read};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::Duration;

use fouettes_agent_core::reconciliation::{
    decode_snapshot_baseline, encode_snapshot_baseline, DataState, SnapshotBaseline,
};
use fouettes_agent_core::retention::RetentionPolicy;
use fouettes_proto::{DataWriteProof, ExecutionError, Intent, Ulid};
use rusqlite::{params, Connection, OpenFlags, OptionalExtension};

use crate::state_machine::{
    BeforeImageCapture, CapturedBeforeImage, Clock, SystemClock, WriteAttributionCapture,
};

pub(crate) const BUSY_TIMEOUT: Duration = Duration::from_millis(5_000);
const PRIVATE_DIRECTORY_MODE: u32 = 0o700;
const SNAPSHOT_FILE_MODE: u32 = 0o600;

/// Summary: reads free space at the snapshot filesystem boundary.
/// 在快照文件系统边界读取可用空间。
/// Invariants: the caller injects the threshold; low space is a hard capture failure.
/// 调用方注入阈值；低空间是硬捕获失败。
pub(crate) trait DiskSpaceProbe {
    /// Summary: returns bytes available to the Agent on the volume containing `path`.
    /// 返回 `path` 所在卷上 Agent 可用的字节数。
    fn available_bytes(&self, path: &Path) -> Result<u64, ExecutionError>;
}

/// Summary: production disk-space probe backed by `statvfs`.
/// 由 `statvfs` 支撑的生产磁盘空间检查。
pub(crate) struct SystemDiskSpace;

impl DiskSpaceProbe for SystemDiskSpace {
    fn available_bytes(&self, path: &Path) -> Result<u64, ExecutionError> {
        let path = CString::new(path.as_os_str().as_bytes())
            .map_err(|_| failure("snapshot_space_unavailable", "snapshot path is invalid"))?;
        let mut statistics = std::mem::MaybeUninit::<libc::statvfs>::uninit();
        // NOTE: statvfs initializes the output only on success; failure never reads uninitialized memory. statvfs 仅在成功时初始化输出；失败路径绝不读取未初始化内存。
        if unsafe { libc::statvfs(path.as_ptr(), statistics.as_mut_ptr()) } != 0 {
            return Err(failure(
                "snapshot_space_unavailable",
                "snapshot filesystem space is unavailable",
            ));
        }
        // NOTE: the successful statvfs call initialized the structure. 成功的 statvfs 调用已初始化结构体。
        let statistics = unsafe { statistics.assume_init() };
        let available = statistics
            .f_bavail
            .checked_mul(statistics.f_frsize)
            .ok_or_else(|| {
                failure(
                    "snapshot_space_unavailable",
                    "snapshot filesystem space exceeds the supported range",
                )
            })?;
        Ok(available)
    }
}

/// Summary: supplies entropy for canonical snapshot identifiers.
/// 为规范快照标识提供熵。
pub(crate) trait SnapshotRandom {
    /// Summary: returns the 80-bit random component of one ULID.
    /// 返回单个 ULID 的 80 位随机分量。
    fn next_bytes(&self) -> [u8; 10];
}

/// Summary: production snapshot entropy isolated at the infrastructure edge.
/// 在基础设施边界隔离的生产快照熵源。
pub(crate) struct SystemSnapshotRandom;

impl SnapshotRandom for SystemSnapshotRandom {
    fn next_bytes(&self) -> [u8; 10] {
        rand::random()
    }
}

/// Summary: creates empty-map images for non-data work and mandatory SQLite snapshots for data work.
/// 为非数据工作创建空 map 镜像，为数据工作创建强制 SQLite 快照。
/// Concurrency: callers serialize captures; each capture owns a separate SQLite connection.
/// 并发：调用方串行捕获；每次捕获持有独立 SQLite 连接。
pub(crate) struct SqliteBeforeImage<D = SystemDiskSpace, C = SystemClock, R = SystemSnapshotRandom>
{
    sources: BTreeMap<String, PathBuf>,
    quarantine_root: PathBuf,
    retention_policy: RetentionPolicy,
    disk_space: D,
    clock: C,
    random: R,
}

impl SqliteBeforeImage<SystemDiskSpace, SystemClock, SystemSnapshotRandom> {
    /// Summary: constructs the production capture from locally controlled paths.
    /// 使用本地受控路径构造生产捕获器。
    pub(crate) fn new(
        sources: BTreeMap<String, PathBuf>,
        quarantine_root: PathBuf,
        retention_policy: RetentionPolicy,
    ) -> Self {
        Self {
            sources,
            quarantine_root,
            retention_policy,
            disk_space: SystemDiskSpace,
            clock: SystemClock,
            random: SystemSnapshotRandom,
        }
    }
}

#[cfg(test)]
impl<D> SqliteBeforeImage<D> {
    fn with_disk_space(
        sources: BTreeMap<String, PathBuf>,
        quarantine_root: PathBuf,
        retention_policy: RetentionPolicy,
        disk_space: D,
    ) -> Self {
        Self {
            sources,
            quarantine_root,
            retention_policy,
            disk_space,
            clock: SystemClock,
            random: SystemSnapshotRandom,
        }
    }
}

#[cfg(test)]
impl<D, C, R> SqliteBeforeImage<D, C, R> {
    fn with_identity_sources(
        sources: BTreeMap<String, PathBuf>,
        quarantine_root: PathBuf,
        retention_policy: RetentionPolicy,
        disk_space: D,
        clock: C,
        random: R,
    ) -> Self {
        Self {
            sources,
            quarantine_root,
            retention_policy,
            disk_space,
            clock,
            random,
        }
    }
}

impl<D: DiskSpaceProbe, C: Clock, R: SnapshotRandom> BeforeImageCapture
    for SqliteBeforeImage<D, C, R>
{
    fn capture(&self, intent: &Intent) -> Result<CapturedBeforeImage, ExecutionError> {
        if !intent.touches_data {
            return capture_non_data(intent);
        }
        let service = service_name(intent)?;
        let source = self.sources.get(service).ok_or_else(|| {
            failure(
                "snapshot_source_missing",
                "data service has no locally configured SQLite source",
            )
        })?;
        let directory = prepare_snapshot_directory(&self.quarantine_root, service)?;
        let available_bytes = self.disk_space.available_bytes(&directory)?;
        if !self.retention_policy.has_sufficient_space(available_bytes) {
            return Err(failure(
                "snapshot_low_disk_space",
                "snapshot capability is unavailable below the disk watermark; the data-changing Intent was not executed",
            ));
        }
        let timestamp = self.clock.now_ms().map_err(|_| {
            failure(
                "snapshot_clock_failed",
                "snapshot identifier clock is unavailable",
            )
        })?;
        let snapshot_id = Ulid::generate(timestamp, self.random.next_bytes()).map_err(|_| {
            failure(
                "snapshot_clock_failed",
                "snapshot identifier timestamp is out of range",
            )
        })?;
        prepare_attribution_table(source)?;
        create_snapshot(source, &directory, snapshot_id, service)
    }
}

impl<D: DiskSpaceProbe, C, R> WriteAttributionCapture for SqliteBeforeImage<D, C, R> {
    fn capture_after(
        &self,
        intent: &Intent,
        before_image: &[u8],
        proof: Option<&DataWriteProof>,
    ) -> Result<DataState, ExecutionError> {
        let service = service_name(intent)?;
        let source = self.sources.get(service).ok_or_else(|| {
            failure(
                "write_attribution_failed",
                "data service has no locally configured SQLite source",
            )
        })?;
        let baseline = decode_snapshot_baseline(before_image, service)
            .ok()
            .flatten()
            .ok_or_else(|| {
                failure(
                    "write_attribution_missing",
                    "durable snapshot baseline is unavailable for data attribution",
                )
            })?;
        let proof = proof.ok_or_else(|| {
            failure(
                "write_attribution_missing",
                "successful data adapter returned no transaction proof",
            )
        })?;
        if proof.before_data_version != proof.after_data_version {
            return Err(failure(
                "write_attribution_conflict",
                "another connection committed during the adapter transaction window",
            ));
        }
        let before = DataState {
            size: proof.before_size,
            wal_frames: proof.before_wal_frames,
        };
        if before != baseline.state {
            return Err(failure(
                "write_attribution_conflict",
                "adapter pre-write state differs from the durable snapshot baseline",
            ));
        }
        let actual = measure_source(source, "write_attribution_failed")?;
        let after = DataState {
            size: proof.after_size,
            wal_frames: proof.after_wal_frames,
        };
        if actual != after {
            return Err(failure(
                "write_attribution_conflict",
                "Agent post-write measurement differs from the adapter proof",
            ));
        }
        verify_attribution_marker(source, intent)?;
        Ok(actual)
    }
}

fn prepare_attribution_table(source: &Path) -> Result<(), ExecutionError> {
    let connection = Connection::open_with_flags(
        source,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NOFOLLOW,
    )
    .map_err(|_| {
        failure(
            "snapshot_checkpoint_failed",
            "SQLite attribution source could not be opened",
        )
    })?;
    connection.busy_timeout(BUSY_TIMEOUT).map_err(|_| {
        failure(
            "snapshot_checkpoint_failed",
            "SQLite attribution timeout could not be configured",
        )
    })?;
    let transaction = connection.unchecked_transaction().map_err(|_| {
        failure(
            "snapshot_checkpoint_failed",
            "SQLite attribution setup could not begin",
        )
    })?;
    transaction
        .execute_batch(
            "CREATE TABLE IF NOT EXISTS _fouettes_write_attribution (
                 intent_id BLOB PRIMARY KEY CHECK(length(intent_id) = 16)
             ) STRICT;",
        )
        .map_err(|_| {
            failure(
                "snapshot_checkpoint_failed",
                "SQLite attribution table could not be prepared",
            )
        })?;
    transaction
        .execute("DELETE FROM _fouettes_write_attribution", [])
        .map_err(|_| {
            failure(
                "snapshot_checkpoint_failed",
                "stale SQLite attribution could not be reset",
            )
        })?;
    transaction.commit().map_err(|_| {
        failure(
            "snapshot_checkpoint_failed",
            "SQLite attribution setup could not commit",
        )
    })
}

fn verify_attribution_marker(source: &Path, intent: &Intent) -> Result<(), ExecutionError> {
    let connection = Connection::open_with_flags(
        source,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NOFOLLOW,
    )
    .map_err(|_| {
        failure(
            "write_attribution_failed",
            "SQLite attribution source could not be reopened",
        )
    })?;
    let marker = connection
        .query_row(
            "SELECT intent_id FROM _fouettes_write_attribution WHERE intent_id = ?1",
            params![intent.intent_id.as_bytes().as_slice()],
            |row| row.get::<_, Vec<u8>>(0),
        )
        .optional()
        .map_err(|_| {
            failure(
                "write_attribution_failed",
                "SQLite attribution marker could not be read",
            )
        })?;
    if marker.as_deref() != Some(intent.intent_id.as_bytes().as_slice()) {
        return Err(failure(
            "write_attribution_missing",
            "adapter did not commit the Intent marker with its data write",
        ));
    }
    Ok(())
}

fn capture_non_data(intent: &Intent) -> Result<CapturedBeforeImage, ExecutionError> {
    let target = Path::new(&intent.target);
    if matches!(
        intent.verb.as_str(),
        "snapshot-replace" | "quarantine-restore"
    ) || intent.target.starts_with("/svc/")
        || !target.is_absolute()
    {
        return Ok(CapturedBeforeImage::non_data());
    }
    let mut source = match OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(target)
    {
        Ok(source) => source,
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            return Ok(CapturedBeforeImage::config_missing());
        }
        Err(_) => {
            return Err(failure(
                "config_before_image_failed",
                "configuration source could not be opened without following links",
            ));
        }
    };
    if !source
        .metadata()
        .map_err(|_| {
            failure(
                "config_before_image_failed",
                "configuration metadata is unavailable",
            )
        })?
        .is_file()
    {
        return Err(failure(
            "config_before_image_failed",
            "configuration before-image source must be a regular file",
        ));
    }
    let mut contents = Vec::new();
    source.read_to_end(&mut contents).map_err(|_| {
        failure(
            "config_before_image_failed",
            "configuration before-image could not be read",
        )
    })?;
    Ok(CapturedBeforeImage::config(&contents))
}

fn service_name(intent: &Intent) -> Result<&str, ExecutionError> {
    let service = intent.target.strip_prefix("/svc/").ok_or_else(|| {
        failure(
            "snapshot_target_invalid",
            "data Intent target must identify one service",
        )
    })?;
    if is_valid_service_name(service) {
        Ok(service)
    } else {
        Err(failure(
            "snapshot_target_invalid",
            "data Intent target must identify one service",
        ))
    }
}

pub(crate) fn is_valid_service_name(service: &str) -> bool {
    !service.is_empty()
        && service.len() <= 64
        && service != "."
        && service != ".."
        && service
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"-_.".contains(&byte))
}

fn prepare_snapshot_directory(root: &Path, service: &str) -> Result<PathBuf, ExecutionError> {
    fs::create_dir_all(root).map_err(|_| {
        failure(
            "snapshot_directory_failed",
            "quarantine root could not be prepared",
        )
    })?;
    let snapshots = root.join("snapshots");
    ensure_private_directory(&snapshots)?;
    let directory = snapshots.join(service);
    ensure_private_directory(&directory)?;
    Ok(directory)
}

fn ensure_private_directory(path: &Path) -> Result<(), ExecutionError> {
    match DirBuilder::new().mode(PRIVATE_DIRECTORY_MODE).create(path) {
        Ok(()) => {}
        Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
        Err(_) => {
            return Err(failure(
                "snapshot_directory_failed",
                "snapshot directory could not be created",
            ))
        }
    }
    let metadata = fs::symlink_metadata(path).map_err(|_| {
        failure(
            "snapshot_directory_failed",
            "snapshot directory metadata is unavailable",
        )
    })?;
    if !metadata.is_dir() || metadata.file_type().is_symlink() {
        return Err(failure(
            "snapshot_directory_failed",
            "snapshot directory must be a real directory",
        ));
    }
    fs::set_permissions(path, fs::Permissions::from_mode(PRIVATE_DIRECTORY_MODE)).map_err(
        |_| {
            failure(
                "snapshot_directory_failed",
                "snapshot directory permissions could not be restricted",
            )
        },
    )?;
    Ok(())
}

fn create_snapshot(
    source: &Path,
    directory: &Path,
    snapshot_id: Ulid,
    service: &str,
) -> Result<CapturedBeforeImage, ExecutionError> {
    let (connection, wal_frames) = checkpoint_source(source, "snapshot_checkpoint_failed")?;
    let temporary_path = directory.join(format!(".{snapshot_id}.tmp"));
    let result = vacuum_and_finalize(
        &connection,
        source,
        &temporary_path,
        directory,
        snapshot_id,
        wal_frames,
        service,
    );
    if result.is_err() {
        let _ = fs::remove_file(&temporary_path);
    }
    result
}

/// Summary: checkpoints one configured source completely and measures its resulting observable state.
/// 对一份配置源完整执行 checkpoint，并测量其产生的可观测状态。
/// Errors: any open, checkpoint, conversion or metadata failure uses the caller's stable error code.
/// 打开、checkpoint、转换或元数据失败均使用调用方提供的稳定错误码。
pub(crate) fn measure_source(source: &Path, error_code: &str) -> Result<DataState, ExecutionError> {
    let (_connection, wal_frames) = checkpoint_source(source, error_code)?;
    let size = fs::metadata(source)
        .map_err(|_| {
            failure(
                error_code,
                "SQLite source size is unavailable after checkpoint",
            )
        })?
        .len();
    Ok(DataState { size, wal_frames })
}

fn checkpoint_source(source: &Path, error_code: &str) -> Result<(Connection, u64), ExecutionError> {
    let connection = Connection::open_with_flags(
        source,
        OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NOFOLLOW,
    )
    .map_err(|_| {
        failure(
            error_code,
            "SQLite source could not be opened for checkpoint",
        )
    })?;
    connection.busy_timeout(BUSY_TIMEOUT).map_err(|_| {
        failure(
            error_code,
            "SQLite checkpoint timeout could not be configured",
        )
    })?;
    let (busy, wal_frames, checkpointed): (i64, i64, i64) = connection
        .query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |row| {
            Ok((row.get(0)?, row.get(1)?, row.get(2)?))
        })
        .map_err(|_| failure(error_code, "SQLite checkpoint could not be completed"))?;
    if busy != 0 || wal_frames != 0 || checkpointed != 0 {
        return Err(failure(
            error_code,
            "SQLite checkpoint did not fully truncate the WAL",
        ));
    }
    let wal_frames = u64::try_from(wal_frames).map_err(|_| {
        failure(
            error_code,
            "SQLite WAL frame count is outside the supported range",
        )
    })?;
    Ok((connection, wal_frames))
}

fn vacuum_and_finalize(
    connection: &Connection,
    source: &Path,
    temporary_path: &Path,
    directory: &Path,
    snapshot_id: Ulid,
    wal_frames: u64,
    service: &str,
) -> Result<CapturedBeforeImage, ExecutionError> {
    let temporary = temporary_path.to_str().ok_or_else(|| {
        failure(
            "snapshot_create_failed",
            "snapshot destination path is not valid UTF-8",
        )
    })?;
    connection
        .execute("VACUUM INTO ?1", params![temporary])
        .map_err(|_| {
            failure(
                "snapshot_create_failed",
                "SQLite VACUUM INTO could not create a snapshot",
            )
        })?;
    let (busy, remaining_wal, checkpointed): (i64, i64, i64) = connection
        .query_row("PRAGMA wal_checkpoint(PASSIVE)", [], |row| {
            Ok((row.get(0)?, row.get(1)?, row.get(2)?))
        })
        .map_err(|_| {
            failure(
                "snapshot_source_changed",
                "source stability could not be verified after VACUUM INTO",
            )
        })?;
    if busy != 0 || remaining_wal != 0 || checkpointed != 0 {
        return Err(failure(
            "snapshot_source_changed",
            "source received a concurrent write while its snapshot was generated",
        ));
    }
    let snapshot = OpenOptions::new()
        .write(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(temporary_path)
        .map_err(|_| {
            failure(
                "snapshot_finalize_failed",
                "completed snapshot could not be opened",
            )
        })?;
    snapshot
        .set_permissions(fs::Permissions::from_mode(SNAPSHOT_FILE_MODE))
        .and_then(|()| snapshot.sync_all())
        .map_err(|_| {
            failure(
                "snapshot_finalize_failed",
                "completed snapshot could not be synchronized",
            )
        })?;
    let final_path = directory.join(format!("{snapshot_id}.db"));
    fs::hard_link(temporary_path, &final_path).map_err(|_| {
        failure(
            "snapshot_finalize_failed",
            "snapshot identifier could not be published without replacement",
        )
    })?;
    fs::remove_file(temporary_path).map_err(|_| {
        failure(
            "snapshot_finalize_failed",
            "temporary snapshot name could not be removed",
        )
    })?;
    File::open(directory)
        .and_then(|directory| directory.sync_all())
        .map_err(|_| {
            failure(
                "snapshot_finalize_failed",
                "snapshot directory could not be synchronized",
            )
        })?;
    let size = fs::metadata(source)
        .map_err(|_| {
            failure(
                "snapshot_baseline_failed",
                "SQLite source size is unavailable after snapshot",
            )
        })?
        .len();
    let baseline = SnapshotBaseline {
        snapshot_id: snapshot_id.to_string(),
        service: service.to_owned(),
        state: DataState { size, wal_frames },
    };
    Ok(CapturedBeforeImage {
        bytes: encode_snapshot_baseline(&baseline),
        snapshot: Some(baseline),
    })
}

fn failure(code: &str, message: &str) -> ExecutionError {
    ExecutionError {
        code: code.to_owned(),
        message: message.to_owned(),
    }
}

#[cfg(test)]
pub(crate) fn test_retention_policy() -> RetentionPolicy {
    RetentionPolicy {
        keep_latest: 3,
        ttl_ms: 7 * 24 * 60 * 60 * 1000,
        min_free_bytes: 1,
    }
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;

    use async_trait::async_trait;
    use fouettes_agent_core::journal::JournalState;
    use fouettes_proto::{decode, IntentResponse, ResultOutcome, Saga, Value};
    use tempfile::TempDir;

    use super::*;
    use crate::journal::Journal;
    use crate::state_machine::{IntentExecutor, ReceiveDisposition, StateMachine};

    struct FixedClock;

    impl Clock for FixedClock {
        fn now_ms(&self) -> Result<u64, String> {
            Ok(100)
        }
    }

    struct FixedRandom;

    impl SnapshotRandom for FixedRandom {
        fn next_bytes(&self) -> [u8; 10] {
            [42; 10]
        }
    }

    fn prove_data_write(source: &Path, intent: &Intent) -> DataWriteProof {
        let connection = Connection::open(source).expect("adapter connection");
        let before_data_version = connection
            .query_row("PRAGMA data_version", [], |row| row.get(0))
            .expect("before data version");
        let checkpoint: (i64, i64, i64) = connection
            .query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |row| {
                Ok((row.get(0)?, row.get(1)?, row.get(2)?))
            })
            .expect("adapter before checkpoint");
        assert_eq!(checkpoint, (0, 0, 0));
        let before_size = fs::metadata(source).expect("before metadata").len();
        let transaction = connection
            .unchecked_transaction()
            .expect("adapter transaction");
        transaction
            .execute("INSERT INTO items(value) VALUES ('adapter')", [])
            .expect("adapter data write");
        transaction
            .execute(
                "INSERT OR REPLACE INTO _fouettes_write_attribution(intent_id) VALUES (?1)",
                params![intent.intent_id.as_bytes().as_slice()],
            )
            .expect("adapter attribution marker");
        transaction.commit().expect("adapter commit");
        let checkpoint: (i64, i64, i64) = connection
            .query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |row| {
                Ok((row.get(0)?, row.get(1)?, row.get(2)?))
            })
            .expect("adapter after checkpoint");
        assert_eq!(checkpoint, (0, 0, 0));
        let after_size = fs::metadata(source).expect("after metadata").len();
        let after_data_version = connection
            .query_row("PRAGMA data_version", [], |row| row.get(0))
            .expect("after data version");
        DataWriteProof {
            before_size,
            before_wal_frames: 0,
            before_data_version,
            after_size,
            after_wal_frames: 0,
            after_data_version,
        }
    }

    struct CountingExecutor {
        calls: Cell<usize>,
        source: Option<PathBuf>,
    }

    #[async_trait(?Send)]
    impl IntentExecutor for CountingExecutor {
        async fn execute(&self, intent: &Intent, _before_image: &[u8]) -> ResultOutcome {
            self.calls.set(self.calls.get() + 1);
            let data_write_proof = if intent.touches_data {
                Some(prove_data_write(
                    self.source.as_ref().expect("data executor source"),
                    intent,
                ))
            } else {
                None
            };
            ResultOutcome::Success {
                output: vec![0xa0],
                data_write_proof,
            }
        }
    }

    type TestMachine = StateMachine<
        SqliteBeforeImage<SystemDiskSpace, FixedClock, FixedRandom>,
        CountingExecutor,
        FixedClock,
    >;

    fn intent(touches_data: bool) -> Intent {
        Intent {
            intent_id: Ulid::from_bytes([7; 16]),
            goal_id: String::new(),
            fencing_token: 1,
            idempotency_key: "key".to_owned(),
            idempotent: true,
            touches_data,
            verb: "db.write".to_owned(),
            target: "/svc/db".to_owned(),
            args: vec![0xa0],
            deadline: 100,
            saga: Saga {
                step: 0,
                compensation: vec!["db.rollback".to_owned()],
            },
        }
    }

    fn machine(directory: &Path, sources: BTreeMap<String, PathBuf>) -> TestMachine {
        let journal = Journal::open(&directory.join("agent.db")).expect("journal");
        let source = sources.get("db").cloned();
        let capture = SqliteBeforeImage::with_identity_sources(
            sources,
            directory.join("quarantine"),
            test_retention_policy(),
            SystemDiskSpace,
            FixedClock,
            FixedRandom,
        );
        let machine = StateMachine::new(
            journal,
            capture,
            CountingExecutor {
                calls: Cell::new(0),
                source,
            },
            FixedClock,
        );
        machine.on_lease_grant(1).expect("initial lease");
        machine
    }

    fn receive(machine: &TestMachine, work: &Intent) {
        let receipt = machine.receive(work).expect("receipt");
        assert_eq!(receipt.disposition, ReceiveDisposition::Advance);
        assert!(matches!(receipt.response, IntentResponse::Ack { .. }));
    }

    fn create_source(path: &Path) -> Connection {
        let connection = Connection::open(path).expect("source database");
        connection
            .execute_batch(
                "PRAGMA journal_mode = WAL;
                 PRAGMA synchronous = FULL;
                 CREATE TABLE items (id INTEGER PRIMARY KEY, value TEXT NOT NULL);
                 INSERT INTO items (value) VALUES ('before'), ('snapshot');",
            )
            .expect("populate source in WAL");
        connection
    }

    fn rows(connection: &Connection) -> Vec<(i64, String)> {
        let mut statement = connection
            .prepare("SELECT id, value FROM items ORDER BY id")
            .expect("prepare table comparison");
        statement
            .query_map([], |row| Ok((row.get(0)?, row.get(1)?)))
            .expect("query table comparison")
            .map(|row| row.expect("table row"))
            .collect()
    }

    fn before_image_fields(bytes: &[u8]) -> BTreeMap<String, Value> {
        let Value::Map(entries) = decode(bytes).expect("snapshot before-image CBOR") else {
            panic!("before-image must be a map");
        };
        entries
            .into_iter()
            .map(|(key, value)| {
                let Value::Text(key) = key else {
                    panic!("before-image key must be text");
                };
                (key, value)
            })
            .collect()
    }

    #[tokio::test]
    async fn snapshot_when_data_intent_succeeds_preserves_tables_baseline_and_permissions() {
        let directory = TempDir::new().expect("temporary directory");
        let source_path = directory.path().join("source.db");
        let source = create_source(&source_path);
        let machine = machine(
            directory.path(),
            BTreeMap::from([("db".to_owned(), source_path.clone())]),
        );
        let work = intent(true);
        receive(&machine, &work);
        let response = machine.advance("key").await.expect("snapshot result");
        assert!(
            matches!(response, IntentResponse::DataResult { .. }),
            "{response:?}"
        );
        assert_eq!(machine.executor_for_test().calls.get(), 1);

        let entry = machine
            .journal_for_test()
            .load("key")
            .expect("load")
            .expect("entry");
        assert_eq!(entry.state, JournalState::Result);
        let fields = before_image_fields(entry.before_image.as_deref().expect("image"));
        let Value::Text(snapshot_id) = &fields["snapshot_id"] else {
            panic!("snapshot_id must be text");
        };
        let parsed_id = Ulid::parse(snapshot_id).expect("canonical snapshot ULID");
        assert_eq!(
            parsed_id,
            Ulid::generate(100, [42; 10]).expect("fixed snapshot ULID")
        );
        assert_eq!(parsed_id.to_string(), *snapshot_id);
        assert_eq!(
            fields["size"],
            Value::Uint(fs::metadata(&source_path).expect("source metadata").len())
        );
        assert_eq!(fields["wal_frames"], Value::Uint(0));
        assert_eq!(
            fs::metadata(source_path.with_extension("db-wal"))
                .expect("WAL metadata")
                .len(),
            0
        );

        let snapshot_directory = directory.path().join("quarantine/snapshots/db");
        let snapshot_path = snapshot_directory.join(format!("{snapshot_id}.db"));
        for path in [
            directory.path().join("quarantine/snapshots"),
            snapshot_directory,
        ] {
            assert_eq!(
                fs::metadata(path)
                    .expect("directory metadata")
                    .permissions()
                    .mode()
                    & 0o777,
                0o700
            );
        }
        assert_eq!(
            fs::metadata(&snapshot_path)
                .expect("snapshot metadata")
                .permissions()
                .mode()
                & 0o777,
            0o600
        );
        let snapshot = Connection::open(snapshot_path).expect("open snapshot");
        assert_eq!(
            rows(&snapshot),
            vec![(1, "before".to_owned()), (2, "snapshot".to_owned())]
        );
        assert_eq!(rows(&source).len(), 3);
    }

    #[tokio::test]
    async fn snapshot_when_source_cannot_checkpoint_blocks_execution_and_replays_failure() {
        let directory = TempDir::new().expect("temporary directory");
        let machine = machine(
            directory.path(),
            BTreeMap::from([("db".to_owned(), directory.path().join("missing.db"))]),
        );
        let work = intent(true);
        receive(&machine, &work);
        let response = machine.advance("key").await.expect("snapshot failure");
        assert!(matches!(
            response,
            IntentResponse::Failure { error: ExecutionError { ref code, .. }, .. }
                if code == "snapshot_checkpoint_failed"
        ));
        assert_eq!(machine.executor_for_test().calls.get(), 0);
        let entry = machine
            .journal_for_test()
            .load("key")
            .expect("load")
            .expect("entry");
        assert_eq!(entry.state, JournalState::Result);
        assert_eq!(entry.before_image, None);
        let duplicate = machine.receive(&work).expect("cached failure");
        assert_eq!(duplicate.disposition, ReceiveDisposition::Complete);
        assert_eq!(duplicate.response, response);
        assert_eq!(machine.executor_for_test().calls.get(), 0);
    }

    #[test]
    fn snapshot_when_config_intent_has_file_target_captures_typed_original_bytes() {
        let directory = TempDir::new().expect("temporary directory");
        let target = directory.path().join("service.conf");
        fs::write(&target, b"original\0bytes").expect("config fixture");
        let capture = SqliteBeforeImage::new(
            BTreeMap::new(),
            directory.path().join("quarantine"),
            test_retention_policy(),
        );
        let mut work = intent(false);
        work.target = target.to_string_lossy().into_owned();
        let captured = capture.capture(&work).expect("config before-image");
        assert_eq!(captured.snapshot, None);
        let Value::Map(entries) = decode(&captured.bytes).expect("typed config image") else {
            panic!("config image must be a map");
        };
        assert_eq!(
            entries,
            [(
                Value::Text("config".to_owned()),
                Value::Bytes(b"original\0bytes".to_vec())
            )]
        );
    }

    #[test]
    fn snapshot_when_config_target_is_missing_captures_typed_absence() {
        let directory = TempDir::new().expect("temporary directory");
        let target = directory.path().join("missing.conf");
        let capture = SqliteBeforeImage::new(
            BTreeMap::new(),
            directory.path().join("quarantine"),
            test_retention_policy(),
        );
        let mut work = intent(false);
        work.target = target.to_string_lossy().into_owned();
        let captured = capture.capture(&work).expect("missing config image");
        let Value::Map(entries) = decode(&captured.bytes).expect("missing config CBOR") else {
            panic!("missing config image must be a map");
        };
        assert_eq!(entries, [(Value::Text("config".to_owned()), Value::Null)]);
    }

    #[test]
    fn snapshot_when_absolute_target_is_sqlite_rollback_keeps_empty_non_data_image() {
        let directory = TempDir::new().expect("temporary directory");
        let target = directory.path().join("source.db");
        create_source(&target);
        let capture = SqliteBeforeImage::new(
            BTreeMap::new(),
            directory.path().join("quarantine"),
            test_retention_policy(),
        );
        for verb in ["snapshot-replace", "quarantine-restore"] {
            let mut work = intent(false);
            work.verb = verb.to_owned();
            work.target = target.to_string_lossy().into_owned();
            let captured = capture.capture(&work).expect("rollback non-data image");
            assert_eq!(captured.bytes, vec![0xa0]);
            assert_eq!(captured.snapshot, None);
        }
    }

    #[tokio::test]
    async fn snapshot_when_intent_does_not_touch_data_keeps_empty_map_image() {
        let directory = TempDir::new().expect("temporary directory");
        let machine = machine(directory.path(), BTreeMap::new());
        receive(&machine, &intent(false));
        machine.advance("key").await.expect("non-data result");
        let entry = machine
            .journal_for_test()
            .load("key")
            .expect("load")
            .expect("entry");
        assert_eq!(entry.before_image, Some(vec![0xa0]));
        assert_eq!(machine.executor_for_test().calls.get(), 1);
        assert!(!directory.path().join("quarantine").exists());
    }

    struct UnavailableSpace;

    impl DiskSpaceProbe for UnavailableSpace {
        fn available_bytes(&self, _path: &Path) -> Result<u64, ExecutionError> {
            Err(failure(
                "snapshot_space_unavailable",
                "injected space probe failure",
            ))
        }
    }

    #[test]
    fn snapshot_when_space_probe_fails_does_not_checkpoint_source() {
        let directory = TempDir::new().expect("temporary directory");
        let source_path = directory.path().join("source.db");
        let _source = create_source(&source_path);
        let capture = SqliteBeforeImage::with_disk_space(
            BTreeMap::from([("db".to_owned(), source_path.clone())]),
            directory.path().join("quarantine"),
            test_retention_policy(),
            UnavailableSpace,
        );
        let error = capture.capture(&intent(true)).expect_err("space failure");
        assert_eq!(error.code, "snapshot_space_unavailable");
        assert!(
            fs::metadata(source_path.with_extension("db-wal"))
                .expect("WAL remains")
                .len()
                > 0
        );
    }

    struct FixedSpace(u64);

    impl DiskSpaceProbe for FixedSpace {
        fn available_bytes(&self, _path: &Path) -> Result<u64, ExecutionError> {
            Ok(self.0)
        }
    }

    #[tokio::test]
    async fn snapshot_when_space_is_below_watermark_blocks_intent_before_checkpoint_and_execution()
    {
        let directory = TempDir::new().expect("temporary directory");
        let source_path = directory.path().join("source.db");
        let _source = create_source(&source_path);
        let capture = SqliteBeforeImage::with_disk_space(
            BTreeMap::from([("db".to_owned(), source_path.clone())]),
            directory.path().join("quarantine"),
            RetentionPolicy {
                min_free_bytes: 1025,
                ..test_retention_policy()
            },
            FixedSpace(1024),
        );
        let journal = Journal::open(&directory.path().join("agent.db")).expect("journal");
        let machine = StateMachine::new(
            journal,
            capture,
            CountingExecutor {
                calls: Cell::new(0),
                source: Some(source_path.clone()),
            },
            FixedClock,
        );
        machine.on_lease_grant(1).expect("initial lease");
        let work = intent(true);
        let receipt = machine.receive(&work).expect("low-space receipt");
        assert_eq!(receipt.disposition, ReceiveDisposition::Advance);
        assert!(matches!(receipt.response, IntentResponse::Ack { .. }));
        let response = machine.advance("key").await.expect("low-space response");
        assert!(matches!(
            response,
            IntentResponse::Failure { error: ExecutionError { ref code, ref message }, .. }
                if code == "snapshot_low_disk_space"
                    && message.contains("data-changing Intent was not executed")
        ));
        assert_eq!(machine.executor_for_test().calls.get(), 0);
        assert!(
            fs::metadata(source_path.with_extension("db-wal"))
                .expect("WAL remains")
                .len()
                > 0
        );
        let entry = machine
            .journal_for_test()
            .load("key")
            .expect("load")
            .expect("entry");
        assert_eq!(entry.state, JournalState::Result);
        assert_eq!(entry.before_image, None);
    }
}
