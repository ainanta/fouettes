//! SQLite-backed measurement and journal loading for pure reconciliation decisions.
//! 为纯对账决策提供 SQLite 实测与 journal 加载。

use std::collections::BTreeMap;
use std::error::Error;
use std::fmt;
use std::fs;
use std::path::{Path, PathBuf};

use fouettes_agent_core::reconciliation::{
    DataState, Reconciler, Reconciliation, SizeWalReconciler,
};
use fouettes_proto::ExecutionError;
use rusqlite::{Connection, OpenFlags};

use crate::journal::{Journal, JournalError};
use crate::snapshot::{measure_source, BUSY_TIMEOUT};

/// Summary: measures a configured SQLite service and reconciles it against its durable attribution chain.
/// 测量配置的 SQLite 服务，并依据其持久归因链完成对账。
/// Concurrency: callers serialize journal and service access; no internal sharing is provided.
/// 调用方串行访问 journal 与服务；内部不提供共享。
pub(crate) struct SqliteReconciler<'a> {
    journal: &'a Journal,
    sources: &'a BTreeMap<String, PathBuf>,
    #[cfg(test)]
    before_lock: Option<&'a dyn Fn()>,
}

impl<'a> SqliteReconciler<'a> {
    /// Summary: borrows the Agent journal and local service map without accepting host paths from Intents.
    /// 借用 Agent journal 与本地服务映射，不接受 Intent 提供宿主机路径。
    pub(crate) fn new(journal: &'a Journal, sources: &'a BTreeMap<String, PathBuf>) -> Self {
        Self {
            journal,
            sources,
            #[cfg(test)]
            before_lock: None,
        }
    }

    #[cfg(test)]
    fn with_before_lock(self, before_lock: &'a dyn Fn()) -> Self {
        Self {
            before_lock: Some(before_lock),
            ..self
        }
    }

    /// Summary: resolves a routed service target locally or retains an absolute built-in target.
    /// 在本地解析服务路由目标，或保留内置调用的绝对目标。
    pub(crate) fn target_for(
        &self,
        service: &str,
        target: &str,
    ) -> Result<PathBuf, ReconciliationError> {
        if target == format!("/svc/{service}") {
            return self
                .sources
                .get(service)
                .cloned()
                .ok_or(ReconciliationError::MissingSource);
        }
        let path = Path::new(target);
        if path.is_absolute() {
            Ok(path.to_owned())
        } else {
            Err(ReconciliationError::TargetMismatch)
        }
    }

    /// Summary: locks the configured source against SQL writers until the guard is dropped.
    /// 锁定配置源以排斥 SQL 写入，直到 guard 被释放。
    pub(crate) fn lock_for_replace(
        &self,
        service: &str,
        target: &Path,
        expected: DataState,
    ) -> Result<RollbackWriteGuard, ReconciliationError> {
        let source = self
            .sources
            .get(service)
            .ok_or(ReconciliationError::MissingSource)?;
        if source != target {
            return Err(ReconciliationError::TargetMismatch);
        }
        #[cfg(test)]
        if let Some(before_lock) = self.before_lock {
            before_lock();
        }
        RollbackWriteGuard::lock(source, expected)
    }

    /// Summary: returns only clean or suspected-human-write; missing evidence and measurement failures are errors.
    /// 只返回 clean 或 suspected-human-write；证据缺失与测量失败均返回错误。
    /// Params: target must be the same absolute path as the configured service source.
    /// 参数 target 必须与配置的服务源绝对路径一致。
    /// Errors: unknown baselines or services, target mismatches and SQLite/journal failures never degrade to clean.
    /// 未知基线或服务、目标不匹配以及 SQLite/journal 故障绝不降级为 clean。
    pub(crate) fn reconcile(
        &self,
        service: &str,
        snapshot_id: &str,
        target: &Path,
    ) -> Result<Reconciliation, ReconciliationError> {
        let chain = self
            .journal
            .load_reconciliation_chain(service, snapshot_id)?
            .ok_or(ReconciliationError::MissingBaseline)?;
        let source = self
            .sources
            .get(service)
            .ok_or(ReconciliationError::MissingSource)?;
        if source != target {
            return Err(ReconciliationError::TargetMismatch);
        }
        let actual = measure_source(source, "reconciliation_measurement_failed")
            .map_err(ReconciliationError::Measurement)?;
        SizeWalReconciler
            .reconcile(&chain.baseline, &chain.attributed_writes, actual)
            .map_err(ReconciliationError::Decision)
    }
}

/// Summary: holds an immediate SQLite transaction across authorization and atomic replacement.
/// 在授权与原子替换期间持有 SQLite immediate 事务。
/// Invariants: construction succeeds only when the measured state still matches and no commit raced the lock.
/// 仅当实测状态仍匹配且加锁期间没有并发提交时才构造成功。
pub(crate) struct RollbackWriteGuard {
    _connection: Connection,
}

impl RollbackWriteGuard {
    fn lock(source: &Path, expected: DataState) -> Result<Self, ReconciliationError> {
        let connection = Connection::open_with_flags(
            source,
            OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_NOFOLLOW,
        )
        .map_err(|_| lock_failure("rollback source could not be opened for its write guard"))?;
        connection
            .busy_timeout(BUSY_TIMEOUT)
            .map_err(|_| lock_failure("rollback write-guard timeout could not be configured"))?;
        let (busy, wal_frames, checkpointed): (i64, i64, i64) = connection
            .query_row("PRAGMA wal_checkpoint(PASSIVE)", [], |row| {
                Ok((row.get(0)?, row.get(1)?, row.get(2)?))
            })
            .map_err(|_| lock_failure("rollback source stability could not be measured"))?;
        let size = fs::metadata(source)
            .map_err(|_| lock_failure("rollback source metadata is unavailable"))?
            .len();
        if busy != 0 || wal_frames != 0 || checkpointed != 0 || size != expected.size {
            return Err(ReconciliationError::ConcurrentWrite);
        }
        let before_version = connection
            .query_row("PRAGMA data_version", [], |row| row.get::<_, i64>(0))
            .map_err(|_| lock_failure("rollback data version could not be read"))?;
        connection
            .execute_batch("BEGIN IMMEDIATE")
            .map_err(|_| lock_failure("rollback source write lock could not be acquired"))?;
        let after_version = connection
            .query_row("PRAGMA data_version", [], |row| row.get::<_, i64>(0))
            .map_err(|_| lock_failure("rollback data version could not be revalidated"))?;
        let locked_size = fs::metadata(source)
            .map_err(|_| lock_failure("locked rollback source metadata is unavailable"))?
            .len();
        if before_version != after_version || locked_size != expected.size {
            return Err(ReconciliationError::ConcurrentWrite);
        }
        Ok(Self {
            _connection: connection,
        })
    }
}

fn lock_failure(message: &str) -> ReconciliationError {
    ReconciliationError::Measurement(ExecutionError {
        code: "rollback_lock_failed".to_owned(),
        message: message.to_owned(),
    })
}

/// Summary: reconciliation cannot produce trustworthy evidence; callers must not treat it as clean.
/// 对账无法产生可信证据；调用方不得将其视为 clean。
#[derive(Debug)]
pub(crate) enum ReconciliationError {
    /// The selected pure algorithm is unavailable. 选定的纯算法不可用。
    Decision(fouettes_agent_core::reconciliation::ReconcileError),
    /// Durable journal loading failed. 持久 journal 加载失败。
    Journal(JournalError),
    /// Selected service and snapshot have no durable baseline. 指定服务与快照没有持久基线。
    MissingBaseline,
    /// Service has no locally configured SQLite source. 服务没有本地配置的 SQLite 源。
    MissingSource,
    /// Rollback target differs from the reconciled source. 回滚目标与被对账的数据源不一致。
    TargetMismatch,
    /// Current SQLite state could not be measured completely. 当前 SQLite 状态无法完整测量。
    Measurement(ExecutionError),
    /// A write entered after reconciliation or while its write lock was acquired. 对账后或加锁期间出现写入。
    ConcurrentWrite,
}

impl fmt::Display for ReconciliationError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Decision(error) => {
                write!(
                    formatter,
                    "reconciliation algorithm is unavailable: {error}"
                )
            }
            Self::Journal(error) => {
                write!(formatter, "reconciliation journal load failed: {error}")
            }
            Self::MissingBaseline => {
                formatter.write_str("reconciliation snapshot baseline is missing")
            }
            Self::MissingSource => {
                formatter.write_str("reconciliation SQLite source is not configured")
            }
            Self::TargetMismatch => {
                formatter.write_str("rollback target differs from the configured SQLite source")
            }
            Self::Measurement(error) => {
                write!(
                    formatter,
                    "reconciliation measurement failed: {}",
                    error.code
                )
            }
            Self::ConcurrentWrite => {
                formatter.write_str("a database write raced the rollback write lock")
            }
        }
    }
}

impl Error for ReconciliationError {
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        match self {
            Self::Decision(error) => Some(error),
            Self::Journal(error) => Some(error),
            _ => None,
        }
    }
}

impl From<JournalError> for ReconciliationError {
    fn from(error: JournalError) -> Self {
        Self::Journal(error)
    }
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;
    use std::path::Path;

    use async_trait::async_trait;
    use fouettes_agent_core::journal::JournalState;
    use fouettes_agent_core::reconciliation::{decode_snapshot_baseline, ReconciliationStatus};
    use fouettes_proto::{DataWriteProof, Intent, IntentResponse, ResultOutcome, Saga, Ulid};
    use rusqlite::{params, Connection};
    use tempfile::TempDir;

    use super::*;
    use crate::snapshot::{test_retention_policy, SqliteBeforeImage};
    use crate::state_machine::{
        BeforeImageCapture, Clock, IntentExecutor, ReceiveDisposition, StateMachine,
    };

    struct FixedClock;

    impl Clock for FixedClock {
        fn now_ms(&self) -> Result<u64, String> {
            Ok(100)
        }
    }

    enum AdapterBehavior {
        NoWrite,
        Write,
        MissingMarker,
        ConcurrentWrite,
        FailAfterWrite,
        RemoveSource,
    }

    struct Adapter {
        behavior: AdapterBehavior,
        source: PathBuf,
        calls: Cell<usize>,
    }

    impl Adapter {
        fn prove_commit(
            &self,
            intent: &Intent,
            write: bool,
            marker: bool,
            concurrent: bool,
        ) -> DataWriteProof {
            let connection = Connection::open(&self.source).expect("adapter connection");
            let before_data_version = connection
                .query_row("PRAGMA data_version", [], |row| row.get::<_, i64>(0))
                .expect("before data version");
            let checkpoint: (i64, i64, i64) = connection
                .query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |row| {
                    Ok((row.get(0)?, row.get(1)?, row.get(2)?))
                })
                .expect("adapter before checkpoint");
            assert_eq!(checkpoint, (0, 0, 0));
            let before_size = std::fs::metadata(&self.source)
                .expect("before metadata")
                .len();
            let transaction = connection
                .unchecked_transaction()
                .expect("adapter transaction");
            if write {
                transaction
                    .execute(
                        "WITH RECURSIVE sequence(value) AS (
                             VALUES (1) UNION ALL SELECT value + 1 FROM sequence WHERE value < 1000
                         )
                         INSERT INTO items (value)
                         SELECT printf('adapter-%d', value) FROM sequence",
                        [],
                    )
                    .expect("adapter write");
            }
            if marker {
                transaction
                    .execute(
                        "INSERT OR REPLACE INTO _fouettes_write_attribution(intent_id) VALUES (?1)",
                        params![intent.intent_id.as_bytes().as_slice()],
                    )
                    .expect("adapter attribution marker");
            }
            transaction.commit().expect("adapter commit");
            if concurrent {
                Connection::open(&self.source)
                    .expect("human connection")
                    .execute("INSERT INTO items (value) VALUES ('human')", [])
                    .expect("concurrent human write");
            }
            let checkpoint: (i64, i64, i64) = connection
                .query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |row| {
                    Ok((row.get(0)?, row.get(1)?, row.get(2)?))
                })
                .expect("adapter after checkpoint");
            assert_eq!(checkpoint, (0, 0, 0));
            let after_size = std::fs::metadata(&self.source)
                .expect("after metadata")
                .len();
            let after_data_version = connection
                .query_row("PRAGMA data_version", [], |row| row.get::<_, i64>(0))
                .expect("after data version");
            DataWriteProof {
                before_size,
                before_wal_frames: 0,
                before_data_version: u64::try_from(before_data_version).expect("version"),
                after_size,
                after_wal_frames: 0,
                after_data_version: u64::try_from(after_data_version).expect("version"),
            }
        }
    }

    #[async_trait(?Send)]
    impl IntentExecutor for Adapter {
        async fn execute(&self, intent: &Intent, _before_image: &[u8]) -> ResultOutcome {
            self.calls.set(self.calls.get() + 1);
            let data_write_proof = match self.behavior {
                AdapterBehavior::NoWrite => Some(self.prove_commit(intent, false, true, false)),
                AdapterBehavior::Write => Some(self.prove_commit(intent, true, true, false)),
                AdapterBehavior::MissingMarker => {
                    Some(self.prove_commit(intent, true, false, false))
                }
                AdapterBehavior::ConcurrentWrite => {
                    Some(self.prove_commit(intent, true, true, true))
                }
                AdapterBehavior::FailAfterWrite => {
                    Connection::open(&self.source)
                        .expect("adapter connection")
                        .execute("INSERT INTO items (value) VALUES ('failed-adapter')", [])
                        .expect("adapter write before failure");
                    return ResultOutcome::Failure {
                        error: ExecutionError {
                            code: "injected_failure".to_owned(),
                            message: "injected adapter failure".to_owned(),
                        },
                    };
                }
                AdapterBehavior::RemoveSource => {
                    let proof = self.prove_commit(intent, true, true, false);
                    std::fs::remove_file(&self.source).expect("remove source after execution");
                    Some(proof)
                }
            };
            ResultOutcome::Success {
                output: vec![0xa0],
                data_write_proof,
            }
        }
    }

    type TestMachine = StateMachine<SqliteBeforeImage, Adapter, FixedClock>;

    fn intent() -> Intent {
        Intent {
            intent_id: Ulid::from_bytes([7; 16]),
            goal_id: String::new(),
            fencing_token: 1,
            idempotency_key: "key".to_owned(),
            idempotent: true,
            touches_data: true,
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

    fn create_source(path: &Path) {
        Connection::open(path)
            .expect("source connection")
            .execute_batch(
                "PRAGMA journal_mode = WAL;
                 PRAGMA synchronous = FULL;
                 CREATE TABLE items (id INTEGER PRIMARY KEY, value TEXT NOT NULL);
                 INSERT INTO items (value) VALUES ('baseline');",
            )
            .expect("source schema");
    }

    fn machine(
        directory: &Path,
        source: &Path,
        behavior: AdapterBehavior,
    ) -> (TestMachine, BTreeMap<String, PathBuf>) {
        let sources = BTreeMap::from([("db".to_owned(), source.to_owned())]);
        let journal = Journal::open(&directory.join("agent.db")).expect("journal");
        let capture = SqliteBeforeImage::new(
            sources.clone(),
            directory.join("quarantine"),
            test_retention_policy(),
        );
        let machine = StateMachine::new(
            journal,
            capture,
            Adapter {
                behavior,
                source: source.to_owned(),
                calls: Cell::new(0),
            },
            FixedClock,
        );
        machine.on_lease_grant(1).expect("lease");
        (machine, sources)
    }

    #[tokio::test]
    async fn reconcile_when_no_unattributed_write_exists_returns_clean() {
        let directory = TempDir::new().expect("temporary directory");
        let source = directory.path().join("source.db");
        create_source(&source);
        let (machine, sources) = machine(directory.path(), &source, AdapterBehavior::NoWrite);
        let work = intent();
        let receipt = machine.receive(&work).expect("receive");
        assert_eq!(receipt.disposition, ReceiveDisposition::Advance);
        let response = machine.advance("key").await.expect("execution");
        assert!(matches!(response, IntentResponse::DataResult { .. }));
        let snapshot_id = persisted_snapshot_id(&machine);
        let result = SqliteReconciler::new(machine.journal_for_test(), &sources)
            .reconcile("db", &snapshot_id, &source)
            .expect("reconciliation");
        assert_eq!(result.status, ReconciliationStatus::Clean);
        assert_eq!(result.evidence.attributed_writes, 1);
    }

    #[tokio::test]
    async fn reconcile_when_file_changes_outside_journal_returns_suspected_human_write() {
        let directory = TempDir::new().expect("temporary directory");
        let source = directory.path().join("source.db");
        create_source(&source);
        let (machine, sources) = machine(directory.path(), &source, AdapterBehavior::NoWrite);
        let receipt = machine.receive(&intent()).expect("receive");
        assert_eq!(receipt.disposition, ReceiveDisposition::Advance);
        machine.advance("key").await.expect("execution");
        let snapshot_id = persisted_snapshot_id(&machine);
        Connection::open(&source)
            .expect("manual connection")
            .execute(
                "WITH RECURSIVE sequence(value) AS (
                     VALUES (1) UNION ALL SELECT value + 1 FROM sequence WHERE value < 1000
                 )
                 INSERT INTO items (value)
                 SELECT printf('manual-%d', value) FROM sequence",
                [],
            )
            .expect("manual write");
        let result = SqliteReconciler::new(machine.journal_for_test(), &sources)
            .reconcile("db", &snapshot_id, &source)
            .expect("reconciliation");
        assert_eq!(result.status, ReconciliationStatus::SuspectedHumanWrite);
        assert_ne!(result.evidence.expected, result.evidence.actual);
    }

    #[tokio::test]
    async fn reconcile_when_adapter_write_has_post_write_attribution_returns_clean() {
        let directory = TempDir::new().expect("temporary directory");
        let source = directory.path().join("source.db");
        create_source(&source);
        let (machine, sources) = machine(directory.path(), &source, AdapterBehavior::Write);
        machine.receive(&intent()).expect("receive");
        machine.advance("key").await.expect("execution");
        let snapshot_id = persisted_snapshot_id(&machine);
        let result = SqliteReconciler::new(machine.journal_for_test(), &sources)
            .reconcile("db", &snapshot_id, &source)
            .expect("reconciliation");
        assert_eq!(result.status, ReconciliationStatus::Clean);
        assert_eq!(result.evidence.attributed_writes, 1);
        assert_eq!(result.evidence.last_idempotency_key.as_deref(), Some("key"));
        assert_eq!(machine.executor_for_test().calls.get(), 1);
    }

    #[tokio::test]
    async fn attributed_result_when_adapter_proof_is_missing_or_concurrent_write_occurs_fails_closed(
    ) {
        for (behavior, expected_code) in [
            (AdapterBehavior::MissingMarker, "write_attribution_missing"),
            (
                AdapterBehavior::ConcurrentWrite,
                "write_attribution_conflict",
            ),
        ] {
            let directory = TempDir::new().expect("temporary directory");
            let source = directory.path().join("source.db");
            create_source(&source);
            let (machine, sources) = machine(directory.path(), &source, behavior);
            let work = intent();
            machine.receive(&work).expect("receive");
            let response = machine.advance("key").await.expect("terminal failure");
            assert!(
                matches!(
                    response,
                    IntentResponse::Failure { error: ExecutionError { ref code, .. }, .. }
                        if code == expected_code
                ),
                "unexpected response: {response:?}"
            );
            let snapshot_id = persisted_snapshot_id(&machine);
            let chain = machine
                .journal_for_test()
                .load_reconciliation_chain("db", &snapshot_id)
                .expect("chain")
                .expect("baseline");
            assert!(chain.attributed_writes.is_empty());
            let verdict = SqliteReconciler::new(machine.journal_for_test(), &sources)
                .reconcile("db", &snapshot_id, &source)
                .expect("rollback reconciliation");
            assert_eq!(verdict.status, ReconciliationStatus::SuspectedHumanWrite);
        }
    }

    #[tokio::test]
    async fn rollback_when_write_races_reconciliation_requires_fresh_approval() {
        let directory = TempDir::new().expect("temporary directory");
        let source = directory.path().join("source.db");
        create_source(&source);
        let (machine, sources) = machine(directory.path(), &source, AdapterBehavior::Write);
        let work = intent();
        machine.receive(&work).expect("receive");
        let response = machine.advance("key").await.expect("adapter result");
        assert!(matches!(response, IntentResponse::DataResult { .. }));
        let snapshot_id = persisted_snapshot_id(&machine);
        let concurrent_write = || {
            Connection::open(&source)
                .expect("human connection")
                .execute(
                    "WITH RECURSIVE sequence(value) AS (
                         VALUES (1) UNION ALL SELECT value + 1 FROM sequence WHERE value < 1000
                     )
                     INSERT INTO items (value)
                     SELECT printf('racing-%d', value) FROM sequence",
                    [],
                )
                .expect("write between reconciliation and lock");
        };
        let reconciler = SqliteReconciler::new(machine.journal_for_test(), &sources)
            .with_before_lock(&concurrent_write);
        let error = crate::builtins::snapshot_replace::lock_allowed(
            &reconciler,
            &work,
            "db",
            &snapshot_id,
            &source,
            None,
        )
        .err()
        .expect("racing write must not leave an approved guard");
        assert_eq!(error.code, "human_approval_required");
    }

    #[tokio::test]
    async fn recovery_when_interrupted_data_write_has_no_proof_marks_uncertain_without_replay() {
        let directory = TempDir::new().expect("temporary directory");
        let source = directory.path().join("source.db");
        create_source(&source);
        let (machine, sources) = machine(directory.path(), &source, AdapterBehavior::Write);
        let work = intent();
        machine.receive(&work).expect("receive");
        let capture = SqliteBeforeImage::new(
            sources,
            directory.path().join("quarantine"),
            test_retention_policy(),
        );
        let captured = capture.capture(&work).expect("snapshot");
        machine
            .journal_for_test()
            .record_snapshot_before_image(
                "key",
                &captured.bytes,
                &captured.snapshot.expect("baseline"),
                1,
            )
            .expect("before-image");
        machine
            .journal_for_test()
            .record_executed("key", 2)
            .expect("executed");

        let recovered = machine.recover().await.expect("recovery");
        assert_eq!(recovered.len(), 1);
        assert!(matches!(
            recovered[0].responses.as_slice(),
            [IntentResponse::Uncertain { reason, .. }]
                if reason == "data execution has no durable transaction proof after interruption"
        ));
        assert_eq!(machine.executor_for_test().calls.get(), 0);
        assert_eq!(
            machine
                .journal_for_test()
                .load("key")
                .expect("load")
                .expect("entry")
                .state,
            JournalState::Uncertain
        );
    }

    #[tokio::test]
    async fn attributed_result_when_adapter_fails_does_not_record_successful_write() {
        let directory = TempDir::new().expect("temporary directory");
        let source = directory.path().join("source.db");
        create_source(&source);
        let (machine, _sources) =
            machine(directory.path(), &source, AdapterBehavior::FailAfterWrite);
        machine.receive(&intent()).expect("receive");
        let response = machine.advance("key").await.expect("adapter failure");
        assert!(matches!(
            response,
            IntentResponse::Failure { error: ExecutionError { ref code, .. }, .. }
                if code == "injected_failure"
        ));
        let snapshot_id = persisted_snapshot_id(&machine);
        let chain = machine
            .journal_for_test()
            .load_reconciliation_chain("db", &snapshot_id)
            .expect("chain")
            .expect("baseline");
        assert!(chain.attributed_writes.is_empty());
    }

    #[tokio::test]
    async fn attributed_result_when_post_write_measurement_fails_is_not_cached_as_success() {
        let directory = TempDir::new().expect("temporary directory");
        let source = directory.path().join("source.db");
        create_source(&source);
        let (machine, sources) = machine(directory.path(), &source, AdapterBehavior::RemoveSource);
        machine.receive(&intent()).expect("receive");
        let response = machine.advance("key").await.expect("measurement failure");
        assert!(matches!(
            response,
            IntentResponse::Failure { error: ExecutionError { ref code, .. }, .. }
                if code == "write_attribution_failed"
        ));
        let entry = machine
            .journal_for_test()
            .load("key")
            .expect("load")
            .expect("entry");
        assert_eq!(entry.state, JournalState::Result);
        assert_eq!(entry.result, None);
        let snapshot_id =
            decode_snapshot_baseline(entry.before_image.as_deref().expect("before-image"), "db")
                .expect("baseline")
                .expect("data baseline")
                .snapshot_id;
        let chain = machine
            .journal_for_test()
            .load_reconciliation_chain("db", &snapshot_id)
            .expect("chain")
            .expect("baseline");
        assert!(chain.attributed_writes.is_empty());
        assert!(SqliteReconciler::new(machine.journal_for_test(), &sources)
            .reconcile("db", &snapshot_id, &source)
            .is_err());
    }

    fn persisted_snapshot_id(machine: &TestMachine) -> String {
        let entry = machine
            .journal_for_test()
            .load("key")
            .expect("load")
            .expect("entry");
        decode_snapshot_baseline(entry.before_image.as_deref().expect("before-image"), "db")
            .expect("valid baseline")
            .expect("data baseline")
            .snapshot_id
    }
}
