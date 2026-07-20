//! SQLite-backed measurement and journal loading for pure reconciliation decisions.
//! 为纯对账决策提供 SQLite 实测与 journal 加载。

use std::collections::BTreeMap;
use std::error::Error;
use std::fmt;
use std::path::{Path, PathBuf};

use fouettes_agent_core::reconciliation::{Reconciler, Reconciliation, SizeWalReconciler};
use fouettes_proto::ExecutionError;

use crate::journal::{Journal, JournalError};
use crate::snapshot::measure_source;

/// Summary: measures a configured SQLite service and reconciles it against its durable attribution chain.
/// 测量配置的 SQLite 服务，并依据其持久归因链完成对账。
/// Concurrency: callers serialize journal and service access; no internal sharing is provided.
/// 调用方串行访问 journal 与服务；内部不提供共享。
pub(crate) struct SqliteReconciler<'a> {
    journal: &'a Journal,
    sources: &'a BTreeMap<String, PathBuf>,
}

impl<'a> SqliteReconciler<'a> {
    /// Summary: borrows the Agent journal and local service map without accepting host paths from Intents.
    /// 借用 Agent journal 与本地服务映射，不接受 Intent 提供宿主机路径。
    pub(crate) fn new(journal: &'a Journal, sources: &'a BTreeMap<String, PathBuf>) -> Self {
        Self { journal, sources }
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
        Ok(SizeWalReconciler.reconcile(&chain.baseline, &chain.attributed_writes, actual))
    }
}

/// Summary: reconciliation cannot produce trustworthy evidence; callers must not treat it as clean.
/// 对账无法产生可信证据；调用方不得将其视为 clean。
#[derive(Debug)]
pub(crate) enum ReconciliationError {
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
}

impl fmt::Display for ReconciliationError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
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
        }
    }
}

impl Error for ReconciliationError {
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        match self {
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
    use fouettes_proto::{Intent, IntentResponse, ResultOutcome, Saga, Ulid};
    use rusqlite::Connection;
    use tempfile::TempDir;

    use super::*;
    use crate::snapshot::SqliteBeforeImage;
    use crate::state_machine::{Clock, IntentExecutor, ReceiveDisposition, StateMachine};

    struct FixedClock;

    impl Clock for FixedClock {
        fn now_ms(&self) -> Result<u64, String> {
            Ok(100)
        }
    }

    enum AdapterBehavior {
        NoWrite,
        Write,
        FailAfterWrite,
        RemoveSource,
    }

    struct Adapter {
        behavior: AdapterBehavior,
        source: PathBuf,
        calls: Cell<usize>,
    }

    #[async_trait(?Send)]
    impl IntentExecutor for Adapter {
        async fn execute(&self, _intent: &Intent, _before_image: &[u8]) -> ResultOutcome {
            self.calls.set(self.calls.get() + 1);
            match self.behavior {
                AdapterBehavior::NoWrite => {}
                AdapterBehavior::Write => {
                    let connection = Connection::open(&self.source).expect("adapter connection");
                    connection
                        .execute("INSERT INTO items (value) VALUES ('adapter')", [])
                        .expect("adapter write");
                }
                AdapterBehavior::FailAfterWrite => {
                    let connection = Connection::open(&self.source).expect("adapter connection");
                    connection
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
                    std::fs::remove_file(&self.source).expect("remove source after execution");
                }
            }
            ResultOutcome::Success { output: vec![0xa0] }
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
        let capture = SqliteBeforeImage::new(sources.clone(), directory.join("quarantine"));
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
        assert!(matches!(response, IntentResponse::Result { .. }));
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
