//! Agent-owned SQLite snapshots and their reconciliation before-images.
//! Agent 持有的 SQLite 快照及其对账 before-image。

use std::collections::BTreeMap;
use std::ffi::CString;
use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::Duration;

use fouettes_agent_core::reconciliation::{encode_snapshot_baseline, DataState, SnapshotBaseline};
use fouettes_proto::{ExecutionError, Intent, Ulid};
use rusqlite::{params, Connection, OpenFlags};

use crate::state_machine::{
    BeforeImageCapture, CapturedBeforeImage, Clock, SystemClock, WriteAttributionCapture,
};

const BUSY_TIMEOUT: Duration = Duration::from_millis(5_000);
const PRIVATE_DIRECTORY_MODE: u32 = 0o700;
const SNAPSHOT_FILE_MODE: u32 = 0o600;

/// Summary: reads free space at the snapshot filesystem boundary.
/// 在快照文件系统边界读取可用空间。
/// Invariants: this module records the reading but applies no threshold; retention policy owns rejection.
/// 本模块只读取数值，不应用阈值；拒绝策略由 retention 策略持有。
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

/// Summary: creates empty-map images for non-data work and mandatory SQLite snapshots for data work.
/// 为非数据工作创建空 map 镜像，为数据工作创建强制 SQLite 快照。
/// Concurrency: callers serialize captures; each capture owns a separate SQLite connection.
/// 并发：调用方串行捕获；每次捕获持有独立 SQLite 连接。
pub(crate) struct SqliteBeforeImage<D = SystemDiskSpace> {
    sources: BTreeMap<String, PathBuf>,
    quarantine_root: PathBuf,
    disk_space: D,
    clock: SystemClock,
}

impl SqliteBeforeImage<SystemDiskSpace> {
    /// Summary: constructs the production capture from locally controlled paths.
    /// 使用本地受控路径构造生产捕获器。
    pub(crate) fn new(sources: BTreeMap<String, PathBuf>, quarantine_root: PathBuf) -> Self {
        Self {
            sources,
            quarantine_root,
            disk_space: SystemDiskSpace,
            clock: SystemClock,
        }
    }
}

#[cfg(test)]
impl<D> SqliteBeforeImage<D> {
    fn with_disk_space(
        sources: BTreeMap<String, PathBuf>,
        quarantine_root: PathBuf,
        disk_space: D,
    ) -> Self {
        Self {
            sources,
            quarantine_root,
            disk_space,
            clock: SystemClock,
        }
    }
}

impl<D: DiskSpaceProbe> BeforeImageCapture for SqliteBeforeImage<D> {
    fn capture(&self, intent: &Intent) -> Result<CapturedBeforeImage, ExecutionError> {
        if !intent.touches_data {
            return Ok(CapturedBeforeImage::non_data());
        }
        let service = service_name(intent)?;
        let source = self.sources.get(service).ok_or_else(|| {
            failure(
                "snapshot_source_missing",
                "data service has no locally configured SQLite source",
            )
        })?;
        let directory = prepare_snapshot_directory(&self.quarantine_root, service)?;
        let _available_bytes = self.disk_space.available_bytes(&directory)?;
        let timestamp = self.clock.now_ms().map_err(|_| {
            failure(
                "snapshot_clock_failed",
                "snapshot identifier clock is unavailable",
            )
        })?;
        let snapshot_id = Ulid::generate(timestamp, rand::random()).map_err(|_| {
            failure(
                "snapshot_clock_failed",
                "snapshot identifier timestamp is out of range",
            )
        })?;
        create_snapshot(source, &directory, snapshot_id, service)
    }
}

impl<D: DiskSpaceProbe> WriteAttributionCapture for SqliteBeforeImage<D> {
    fn capture_after(&self, intent: &Intent) -> Result<DataState, ExecutionError> {
        let service = service_name(intent)?;
        let source = self.sources.get(service).ok_or_else(|| {
            failure(
                "write_attribution_failed",
                "data service has no locally configured SQLite source",
            )
        })?;
        measure_source(source, "write_attribution_failed")
    }
}

fn service_name(intent: &Intent) -> Result<&str, ExecutionError> {
    let service = intent.target.strip_prefix("/svc/").ok_or_else(|| {
        failure(
            "snapshot_target_invalid",
            "data Intent target must identify one service",
        )
    })?;
    let valid = !service.is_empty()
        && service.len() <= 64
        && service != "."
        && service != ".."
        && service
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"-_.".contains(&byte));
    if valid {
        Ok(service)
    } else {
        Err(failure(
            "snapshot_target_invalid",
            "data Intent target must identify one service",
        ))
    }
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

    struct CountingExecutor {
        calls: Cell<usize>,
    }

    #[async_trait(?Send)]
    impl IntentExecutor for CountingExecutor {
        async fn execute(&self, _intent: &Intent, _before_image: &[u8]) -> ResultOutcome {
            self.calls.set(self.calls.get() + 1);
            ResultOutcome::Success { output: vec![0xa0] }
        }
    }

    type TestMachine = StateMachine<SqliteBeforeImage, CountingExecutor, FixedClock>;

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
        let capture = SqliteBeforeImage::new(sources, directory.join("quarantine"));
        let machine = StateMachine::new(
            journal,
            capture,
            CountingExecutor {
                calls: Cell::new(0),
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
        assert!(matches!(response, IntentResponse::Result { .. }));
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
        assert_eq!(rows(&snapshot), rows(&source));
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
}
