//! SQLite-backed Agent journal; durable IO stays outside agent-core.
//! SQLite 支撑的 Agent journal；持久 IO 保持在 agent-core 之外。

use std::collections::BTreeSet;
use std::error::Error;
use std::fmt;
use std::path::Path;
use std::time::Duration;

use fouettes_agent_core::journal::JournalState;
use fouettes_agent_core::reconciliation::{
    decode_snapshot_baseline, AttributedWrite, DataState, SnapshotBaseline,
};
use fouettes_agent_core::retention::SnapshotReference;
use fouettes_proto::{ExecutionError, Intent, IntentError};
use rusqlite::{params, Connection, OptionalExtension, Row};

const BUSY_TIMEOUT: Duration = Duration::from_millis(5_000);
const SCHEMA_VERSION: u32 = 5;

/// Summary: one decoded journal row with all original payload bytes.
/// 一条解码后的 journal 行，保留全部原始载荷字节。
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct JournalEntry {
    /// Last durable execution state. 最后持久化的执行状态。
    pub state: JournalState,
    /// Intent decoded from the persisted deterministic CBOR. 从持久化的确定性 CBOR 解码的 Intent。
    pub intent: Intent,
    /// Original Intent bytes used to detect conflicting duplicate keys.
    /// 用于检测重复键冲突的原始 Intent 字节。
    pub intent_bytes: Vec<u8>,
    /// Captured bytes once before-image is reached. 到达 before-image 后捕获的字节。
    pub before_image: Option<Vec<u8>>,
    /// Original result bytes once result is reached. 到达 result 后的原始结果字节。
    pub result: Option<Vec<u8>>,
    /// Definitive execution failure cached at the result state.
    /// 在 result 状态缓存的确定执行失败。
    pub execution_error: Option<ExecutionError>,
    /// Human-review detail once uncertainty is reached. 到达 uncertain 后的人工审查详情。
    pub uncertain_reason: Option<String>,
}

/// Summary: selected snapshot baseline and all later successful writes in durable sequence order.
/// 指定快照基线及按持久序号排列的全部后续成功写入。
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct ReconciliationChain {
    /// Baseline identified by service and snapshot ID. 由服务与快照 ID 标识的基线。
    pub baseline: SnapshotBaseline,
    /// Successful post-write states strictly after the baseline event.
    /// 严格位于基线事件之后的成功写后状态。
    pub attributed_writes: Vec<AttributedWrite>,
}

/// Summary: owns the Agent-local SQLite journal, independent from Hub storage.
/// 持有 Agent 本地 SQLite journal，与 Hub 存储相互独立。
/// Concurrency: methods are serialized by the caller; no cross-thread sharing is provided.
/// 并发：方法由调用方串行调用，不提供跨线程共享。
pub struct Journal {
    pub(crate) connection: Connection,
}

impl Journal {
    /// Summary: opens or migrates a WAL journal with full synchronous commits.
    /// 打开或迁移 WAL journal，并启用完整同步提交。
    /// Params: `path` identifies only the Agent database, never the Hub database.
    /// `path` 仅标识 Agent 数据库，绝不指向 Hub 数据库。
    /// Errors: rejects SQLite setup, unsupported newer schemas and migration failures.
    /// 拒绝 SQLite 初始化、较新不兼容 schema 及迁移失败。
    /// Side effects: creates or upgrades the local database and its WAL sidecars.
    /// 副作用：创建或升级本地数据库及其 WAL 附属文件。
    pub fn open(path: &Path) -> Result<Self, JournalError> {
        let mut connection = Connection::open(path)?;
        connection.busy_timeout(BUSY_TIMEOUT)?;
        connection.execute_batch("PRAGMA journal_mode = WAL; PRAGMA synchronous = FULL;")?;
        let version = connection.query_row("PRAGMA user_version", [], |row| row.get(0))?;
        match version {
            0..=4 => migrate_to_latest(&mut connection, version)?,
            SCHEMA_VERSION => {}
            _ => return Err(JournalError::UnsupportedSchema(version)),
        }
        Ok(Self { connection })
    }

    /// Summary: atomically raises fencing and commits a new Intent in `received` state.
    /// 原子提升 fencing，并以 `received` 状态提交新 Intent。
    /// Returns: success only after both changes have committed in one SQLite transaction.
    /// 仅两项变更在同一 SQLite 事务中提交后返回成功。
    /// Errors: tokens not greater than the persisted epoch, duplicate keys, encoding failures
    /// and durability failures return no acknowledgement. token 不大于持久 epoch、重复键、
    /// 编码失败及持久化失败均不返回可确认结果。
    pub fn insert_received(&self, intent: &Intent, timestamp_ms: u64) -> Result<(), JournalError> {
        let encoded = intent.encode()?;
        let fencing_token = sqlite_epoch(intent.fencing_token)?;
        let updated_at = timestamp(timestamp_ms)?;
        let transaction = self.connection.unchecked_transaction()?;
        let changed = transaction.execute(
            "UPDATE fencing SET epoch = ?1 WHERE epoch < ?1",
            params![fencing_token],
        )?;
        if changed != 1 {
            let persisted = transaction
                .query_row("SELECT epoch FROM fencing", [], |row| row.get::<_, i64>(0))?;
            return Err(JournalError::FencingRejected {
                received: intent.fencing_token,
                persisted: stored_epoch(persisted)?,
            });
        }
        transaction.execute(
            "INSERT INTO journal
             (idempotency_key, state, intent, before_image, result, uncertain_reason, updated_at_ms)
             VALUES (?1, 'received', ?2, NULL, NULL, NULL, ?3)",
            params![intent.idempotency_key, encoded, updated_at],
        )?;
        transaction.commit()?;
        Ok(())
    }

    /// Summary: calibrates the admission floor from the Hub's current lease epoch.
    /// 根据 Hub 当前租约 epoch 校准准入下界。
    /// Invariants: the stored last-admitted token never regresses; the Hub epoch itself is
    /// the first admissible token, so its predecessor is the greatest safe persisted floor.
    /// 持久化的最后准入 token 绝不回退；Hub epoch 本身是首个可准入 token，
    /// 因此其前驱是不会误拒当前 epoch 的最大安全下界。
    pub fn calibrate_fencing(&self, hub_epoch: u64) -> Result<u64, JournalError> {
        let baseline = sqlite_epoch(hub_epoch.saturating_sub(1))?;
        let persisted = self.connection.query_row(
            "UPDATE fencing SET epoch = MAX(epoch, ?1) RETURNING epoch",
            params![baseline],
            |row| row.get::<_, i64>(0),
        )?;
        stored_epoch(persisted)
    }

    /// Summary: returns the persisted last-admitted fencing token.
    /// 返回持久化的最后准入 fencing token。
    #[cfg(test)]
    pub fn fencing_epoch(&self) -> Result<u64, JournalError> {
        let persisted = self
            .connection
            .query_row("SELECT epoch FROM fencing", [], |row| row.get::<_, i64>(0))?;
        stored_epoch(persisted)
    }

    /// Summary: atomically advances `received` to `before-image` with captured bytes.
    /// 以捕获字节原子地从 `received` 推进到 `before-image`。
    /// Errors: returns `TransitionRejected` unless the row is exactly in `received`.
    /// 除非行恰好处于 `received`，否则返回 `TransitionRejected`。
    pub fn record_before_image(
        &self,
        idempotency_key: &str,
        before_image: &[u8],
        timestamp_ms: u64,
    ) -> Result<(), JournalError> {
        let changed = self.connection.execute(
            "UPDATE journal
             SET state = 'before-image', before_image = ?2, updated_at_ms = ?3
             WHERE idempotency_key = ?1 AND state = 'received'",
            params![idempotency_key, before_image, timestamp(timestamp_ms)?],
        )?;
        require_transition(changed)
    }

    /// Summary: atomically stores a data before-image and its ordered snapshot baseline event.
    /// 原子保存数据 before-image 及其有序快照基线事件。
    /// Errors: rejects an invalid baseline, a missing state transition, or event persistence failure.
    /// 基线非法、状态迁移不匹配或事件持久化失败时返回错误。
    pub fn record_snapshot_before_image(
        &self,
        idempotency_key: &str,
        before_image: &[u8],
        baseline: &SnapshotBaseline,
        timestamp_ms: u64,
    ) -> Result<(), JournalError> {
        if decode_snapshot_baseline(before_image, &baseline.service)
            .ok()
            .flatten()
            .as_ref()
            != Some(baseline)
        {
            return Err(JournalError::InvalidSnapshotBaseline);
        }
        let (size, wal_frames) = stored_data_state(baseline.state)?;
        let transaction = self.connection.unchecked_transaction()?;
        let changed = transaction.execute(
            "UPDATE journal
             SET state = 'before-image', before_image = ?2, updated_at_ms = ?3
             WHERE idempotency_key = ?1 AND state = 'received'",
            params![idempotency_key, before_image, timestamp(timestamp_ms)?],
        )?;
        require_transition(changed)?;
        transaction.execute(
            "INSERT INTO reconciliation_events
             (idempotency_key, service, snapshot_id, event_kind, size, wal_frames)
             VALUES (?1, ?2, ?3, 'snapshot', ?4, ?5)",
            params![
                idempotency_key,
                baseline.service,
                baseline.snapshot_id,
                size,
                wal_frames
            ],
        )?;
        transaction.commit()?;
        Ok(())
    }

    /// Summary: atomically advances `before-image` to `executed` before executor invocation.
    /// 在调用 executor 前原子地从 `before-image` 推进到 `executed`。
    /// Errors: returns `TransitionRejected` unless the row is exactly in `before-image`.
    /// 除非行恰好处于 `before-image`，否则返回 `TransitionRejected`。
    pub fn record_executed(
        &self,
        idempotency_key: &str,
        timestamp_ms: u64,
    ) -> Result<(), JournalError> {
        let changed = self.connection.execute(
            "UPDATE journal SET state = 'executed', updated_at_ms = ?2
             WHERE idempotency_key = ?1 AND state = 'before-image'",
            params![idempotency_key, timestamp(timestamp_ms)?],
        )?;
        require_transition(changed)
    }

    /// Summary: atomically advances `executed` to `result` with original CBOR bytes.
    /// 以原始 CBOR 字节原子地从 `executed` 推进到 `result`。
    /// Invariants: result bytes are stored verbatim and never re-encoded.
    /// 结果字节原样存储，绝不重新编码。
    pub fn record_result(
        &self,
        idempotency_key: &str,
        result: &[u8],
        timestamp_ms: u64,
    ) -> Result<(), JournalError> {
        let changed = self.connection.execute(
            "UPDATE journal SET state = 'result', result = ?2, updated_at_ms = ?3
             WHERE idempotency_key = ?1 AND state = 'executed'",
            params![idempotency_key, result, timestamp(timestamp_ms)?],
        )?;
        require_transition(changed)
    }

    /// Summary: atomically stores successful result bytes and the matching post-write attribution.
    /// 原子保存成功结果字节及对应的写后归因。
    /// Invariants: a data result cannot commit without its earlier snapshot baseline event.
    /// 没有更早的快照基线事件时，数据结果不得提交。
    pub fn record_attributed_result(
        &self,
        idempotency_key: &str,
        result: &[u8],
        state: DataState,
        timestamp_ms: u64,
    ) -> Result<(), JournalError> {
        let (size, wal_frames) = stored_data_state(state)?;
        let transaction = self.connection.unchecked_transaction()?;
        let changed = transaction.execute(
            "UPDATE journal SET state = 'result', result = ?2, updated_at_ms = ?3
             WHERE idempotency_key = ?1 AND state = 'executed'",
            params![idempotency_key, result, timestamp(timestamp_ms)?],
        )?;
        require_transition(changed)?;
        let attributed = transaction.execute(
            "INSERT INTO reconciliation_events
             (idempotency_key, service, snapshot_id, event_kind, size, wal_frames)
             SELECT ?1, service, snapshot_id, 'write', ?2, ?3
             FROM reconciliation_events
             WHERE idempotency_key = ?1 AND event_kind = 'snapshot'",
            params![idempotency_key, size, wal_frames],
        )?;
        if attributed != 1 {
            return Err(JournalError::MissingSnapshotBaseline);
        }
        transaction.commit()?;
        Ok(())
    }

    /// Summary: atomically terminates `received` work when before-image capture fails.
    /// before-image 捕获失败时，原子终止 `received` 工作。
    /// Invariants: only structured failure details are stored; no image, execution or output is invented.
    /// 仅保存结构化失败详情；不伪造镜像、执行状态或输出。
    pub fn record_pre_execution_failure(
        &self,
        idempotency_key: &str,
        error: &ExecutionError,
        timestamp_ms: u64,
    ) -> Result<(), JournalError> {
        validate_execution_error(error)?;
        let changed = self.connection.execute(
            "UPDATE journal
             SET state = 'result', result = NULL, execution_error_code = ?2,
                 execution_error_message = ?3, updated_at_ms = ?4
             WHERE idempotency_key = ?1 AND state = 'received'",
            params![
                idempotency_key,
                error.code,
                error.message,
                timestamp(timestamp_ms)?
            ],
        )?;
        require_transition(changed)
    }

    /// Summary: atomically advances `executed` to terminal `result` with failure details.
    /// 携带失败详情原子地从 `executed` 推进到 `result` 终态。
    /// Invariants: success output and failure details are mutually exclusive; failure code is non-empty.
    /// 成功输出与失败详情互斥；失败代码非空。
    pub fn record_failure(
        &self,
        idempotency_key: &str,
        error: &ExecutionError,
        timestamp_ms: u64,
    ) -> Result<(), JournalError> {
        validate_execution_error(error)?;
        let changed = self.connection.execute(
            "UPDATE journal
             SET state = 'result', result = NULL, execution_error_code = ?2,
                 execution_error_message = ?3, updated_at_ms = ?4
             WHERE idempotency_key = ?1 AND state = 'executed'",
            params![
                idempotency_key,
                error.code,
                error.message,
                timestamp(timestamp_ms)?
            ],
        )?;
        require_transition(changed)
    }

    /// Summary: atomically advances `executed` to terminal `uncertain` with review detail.
    /// 携带审查详情原子地从 `executed` 推进到 uncertain 终态。
    /// Invariants: no method clears uncertainty or moves it to another state.
    /// 不存在清除 uncertain 或将其迁往其他状态的方法。
    pub fn record_uncertain(
        &self,
        idempotency_key: &str,
        reason: &str,
        timestamp_ms: u64,
    ) -> Result<(), JournalError> {
        if reason.is_empty() {
            return Err(JournalError::InvalidUncertainReason);
        }
        let changed = self.connection.execute(
            "UPDATE journal
             SET state = 'uncertain', uncertain_reason = ?2, updated_at_ms = ?3
             WHERE idempotency_key = ?1 AND state = 'executed'",
            params![idempotency_key, reason, timestamp(timestamp_ms)?],
        )?;
        require_transition(changed)
    }

    /// Summary: loads one row by its globally unique idempotency key.
    /// 按全局唯一幂等键加载一行。
    /// Errors: malformed persisted state or Intent bytes fail closed.
    /// 非法持久状态或 Intent 字节一律失败关闭。
    pub fn load(&self, idempotency_key: &str) -> Result<Option<JournalEntry>, JournalError> {
        let row = self
            .connection
            .query_row(
                "SELECT state, intent, before_image, result, uncertain_reason,
                        execution_error_code, execution_error_message FROM journal
                 WHERE idempotency_key = ?1",
                params![idempotency_key],
                read_row,
            )
            .optional()?;
        row.map(decode_row).transpose()
    }

    /// Summary: scans every durable state in stable recovery order.
    /// 按稳定恢复顺序扫描所有持久状态。
    /// Invariants: terminal rows are included so unsent responses can be reported.
    /// 包含终态行，以便补报尚未发送的响应。
    pub fn scan(&self) -> Result<Vec<JournalEntry>, JournalError> {
        let mut statement = self.connection.prepare(
            "SELECT state, intent, before_image, result, uncertain_reason,
                    execution_error_code, execution_error_message FROM journal
             ORDER BY updated_at_ms, idempotency_key",
        )?;
        let rows = statement.query_map([], read_row)?;
        let mut entries = Vec::new();
        for row in rows {
            entries.push(decode_row(row?)?);
        }
        Ok(entries)
    }

    /// Summary: loads snapshots protected by unfinished journal work or goal-bound work.
    /// 加载受未完结 journal 工作或 goal 关联工作保护的快照。
    /// Invariants: before P29 goal completion is not observable locally, so every non-empty goal ID is protected.
    /// P29 前本地无法观测 goal 完成，因此所有非空 goal ID 均受保护。
    /// Errors: malformed active baselines fail closed instead of permitting deletion.
    /// 活动基线畸形时失败关闭，不允许删除。
    pub(crate) fn active_snapshot_references(
        &self,
    ) -> Result<BTreeSet<SnapshotReference>, JournalError> {
        let mut references = BTreeSet::new();
        for entry in self.scan()? {
            if !entry.intent.touches_data
                || (entry.state == JournalState::Result && entry.intent.goal_id.is_empty())
            {
                continue;
            }
            let Some(before_image) = entry.before_image.as_deref() else {
                continue;
            };
            let service = entry
                .intent
                .target
                .strip_prefix("/svc/")
                .ok_or(JournalError::InvalidSnapshotBaseline)?;
            let baseline = decode_snapshot_baseline(before_image, service)
                .map_err(|_| JournalError::InvalidSnapshotBaseline)?
                .ok_or(JournalError::InvalidSnapshotBaseline)?;
            references.insert(SnapshotReference {
                service: baseline.service,
                snapshot_id: baseline.snapshot_id,
            });
        }
        Ok(references)
    }

    /// Summary: loads one baseline and every later successful write for the same service.
    /// 加载一份基线及同一服务此后的全部成功写入。
    /// Invariants: durable event sequence, not wall-clock timestamps, defines "after".
    /// “此后”由持久事件序号而非墙上时钟时间戳定义。
    pub fn load_reconciliation_chain(
        &self,
        service: &str,
        snapshot_id: &str,
    ) -> Result<Option<ReconciliationChain>, JournalError> {
        let baseline = self
            .connection
            .query_row(
                "SELECT sequence, size, wal_frames FROM reconciliation_events
                 WHERE service = ?1 AND snapshot_id = ?2 AND event_kind = 'snapshot'",
                params![service, snapshot_id],
                |row| {
                    Ok((
                        row.get::<_, i64>(0)?,
                        row.get::<_, i64>(1)?,
                        row.get::<_, i64>(2)?,
                    ))
                },
            )
            .optional()?;
        let Some((sequence, size, wal_frames)) = baseline else {
            return Ok(None);
        };
        let mut statement = self.connection.prepare(
            "SELECT idempotency_key, size, wal_frames FROM reconciliation_events
             WHERE service = ?1 AND sequence > ?2 AND event_kind = 'write'
             ORDER BY sequence",
        )?;
        let rows = statement.query_map(params![service, sequence], |row| {
            Ok((
                row.get::<_, String>(0)?,
                row.get::<_, i64>(1)?,
                row.get::<_, i64>(2)?,
            ))
        })?;
        let mut attributed_writes = Vec::new();
        for row in rows {
            let (idempotency_key, size, wal_frames) = row?;
            attributed_writes.push(AttributedWrite {
                idempotency_key,
                state: data_state(size, wal_frames)?,
            });
        }
        Ok(Some(ReconciliationChain {
            baseline: SnapshotBaseline {
                snapshot_id: snapshot_id.to_owned(),
                service: service.to_owned(),
                state: data_state(size, wal_frames)?,
            },
            attributed_writes,
        }))
    }
}

fn migrate_to_latest(connection: &mut Connection, from_version: u32) -> Result<(), JournalError> {
    let transaction = connection.transaction()?;
    let has_journal = transaction.query_row(
        "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'journal')",
        [],
        |row| row.get(0),
    )?;
    if has_journal {
        transaction.execute_batch(
            "DROP TRIGGER IF EXISTS journal_forward_only;
             ALTER TABLE journal RENAME TO journal_legacy;",
        )?;
        create_schema(&transaction)?;
        let uncertain_reason = if from_version == 0 {
            "NULL"
        } else {
            "uncertain_reason"
        };
        let execution_error = if from_version >= 3 {
            "execution_error_code, execution_error_message"
        } else {
            "NULL, NULL"
        };
        let insert = format!(
            "INSERT INTO journal
             (idempotency_key, state, intent, before_image, result, uncertain_reason,
              execution_error_code, execution_error_message, updated_at_ms)
             SELECT idempotency_key, state, intent, before_image, result, {uncertain_reason},
                    {execution_error}, updated_at_ms FROM journal_legacy"
        );
        transaction.execute(&insert, [])?;
        transaction.execute("DROP TABLE journal_legacy", [])?;
    } else {
        create_schema(&transaction)?;
    }
    create_fencing_schema(&transaction)?;
    create_reconciliation_schema(&transaction)?;
    backfill_snapshot_baselines(&transaction)?;
    initialize_fencing_from_journal(&transaction)?;
    transaction.pragma_update(None, "user_version", SCHEMA_VERSION)?;
    transaction.commit()?;
    Ok(())
}

fn create_schema(connection: &Connection) -> Result<(), JournalError> {
    connection.execute_batch(
        "CREATE TABLE IF NOT EXISTS journal (
             idempotency_key TEXT PRIMARY KEY,
             state TEXT NOT NULL CHECK (state IN ('received', 'before-image', 'executed', 'result', 'uncertain')),
             intent BLOB NOT NULL,
             before_image BLOB,
             result BLOB,
             uncertain_reason TEXT,
             execution_error_code TEXT,
             execution_error_message TEXT,
             updated_at_ms INTEGER NOT NULL,
             CHECK (
                 (execution_error_code IS NULL AND execution_error_message IS NULL)
                 OR (state = 'result' AND result IS NULL AND execution_error_code IS NOT NULL
                     AND length(execution_error_code) > 0 AND execution_error_message IS NOT NULL)
             ),
             CHECK (
                 (state = 'received' AND before_image IS NULL AND result IS NULL AND uncertain_reason IS NULL)
                 OR (state = 'before-image' AND before_image IS NOT NULL AND result IS NULL AND uncertain_reason IS NULL)
                 OR (state = 'executed' AND before_image IS NOT NULL AND result IS NULL AND uncertain_reason IS NULL)
                 OR (state = 'result' AND before_image IS NULL AND result IS NULL
                     AND execution_error_code IS NOT NULL AND uncertain_reason IS NULL)
                 OR (state = 'result' AND before_image IS NOT NULL AND uncertain_reason IS NULL
                     AND (result IS NOT NULL OR execution_error_code IS NOT NULL))
                 OR (state = 'uncertain' AND before_image IS NOT NULL AND result IS NULL
                     AND uncertain_reason IS NOT NULL AND length(uncertain_reason) > 0)
             )
         );
         CREATE TRIGGER IF NOT EXISTS journal_forward_only
         BEFORE UPDATE OF state ON journal
         WHEN NOT (
             (OLD.state = 'received' AND NEW.state = 'result' AND NEW.before_image IS NULL
                 AND NEW.result IS NULL AND NEW.execution_error_code IS NOT NULL)
             OR (OLD.state = 'received' AND NEW.state = 'before-image')
             OR (OLD.state = 'before-image' AND NEW.state = 'executed')
             OR (OLD.state = 'executed' AND NEW.state = 'result')
             OR (OLD.state = 'executed' AND NEW.state = 'uncertain')
         )
         BEGIN
             SELECT RAISE(ABORT, 'journal state must move forward');
         END;",
    )?;
    Ok(())
}

fn create_reconciliation_schema(connection: &Connection) -> Result<(), JournalError> {
    connection.execute_batch(
        "CREATE TABLE IF NOT EXISTS reconciliation_events (
             sequence INTEGER PRIMARY KEY AUTOINCREMENT,
             idempotency_key TEXT NOT NULL,
             service TEXT NOT NULL,
             snapshot_id TEXT NOT NULL,
             event_kind TEXT NOT NULL CHECK (event_kind IN ('snapshot', 'write')),
             size INTEGER NOT NULL CHECK (size >= 0),
             wal_frames INTEGER NOT NULL CHECK (wal_frames >= 0),
             UNIQUE (idempotency_key, event_kind),
             UNIQUE (snapshot_id, event_kind)
         );
         CREATE INDEX IF NOT EXISTS reconciliation_chain
         ON reconciliation_events (service, sequence);",
    )?;
    Ok(())
}

fn backfill_snapshot_baselines(connection: &Connection) -> Result<(), JournalError> {
    let mut statement = connection.prepare(
        "SELECT intent, before_image FROM journal
         WHERE before_image IS NOT NULL ORDER BY updated_at_ms, idempotency_key",
    )?;
    let rows = statement.query_map([], |row| {
        Ok((row.get::<_, Vec<u8>>(0)?, row.get::<_, Vec<u8>>(1)?))
    })?;
    for row in rows {
        let (intent_bytes, before_image) = row?;
        let intent = Intent::decode(&intent_bytes)?;
        let service = intent.target.strip_prefix("/svc/").unwrap_or("");
        let baseline = decode_snapshot_baseline(&before_image, service)
            .map_err(|_| JournalError::InvalidSnapshotBaseline)?;
        match (intent.touches_data, baseline) {
            (false, None) => {}
            (true, Some(baseline)) => {
                let (size, wal_frames) = stored_data_state(baseline.state)?;
                connection.execute(
                    "INSERT INTO reconciliation_events
                     (idempotency_key, service, snapshot_id, event_kind, size, wal_frames)
                     VALUES (?1, ?2, ?3, 'snapshot', ?4, ?5)",
                    params![
                        intent.idempotency_key,
                        baseline.service,
                        baseline.snapshot_id,
                        size,
                        wal_frames
                    ],
                )?;
            }
            _ => return Err(JournalError::InvalidSnapshotBaseline),
        }
    }
    Ok(())
}

fn create_fencing_schema(connection: &Connection) -> Result<(), JournalError> {
    connection.execute_batch(
        "CREATE TABLE IF NOT EXISTS fencing (
             singleton INTEGER PRIMARY KEY CHECK (singleton = 1),
             epoch INTEGER NOT NULL CHECK (epoch >= 0)
         );
         INSERT INTO fencing (singleton, epoch)
         SELECT 1, 0 WHERE NOT EXISTS (SELECT 1 FROM fencing);",
    )?;
    Ok(())
}

fn initialize_fencing_from_journal(connection: &Connection) -> Result<(), JournalError> {
    let mut epoch = 0_u64;
    {
        let mut statement = connection.prepare("SELECT intent FROM journal")?;
        let mut rows = statement.query([])?;
        while let Some(row) = rows.next()? {
            let encoded: Vec<u8> = row.get(0)?;
            epoch = epoch.max(Intent::decode(&encoded)?.fencing_token);
        }
    }
    connection.execute(
        "UPDATE fencing SET epoch = ?1",
        params![sqlite_epoch(epoch)?],
    )?;
    Ok(())
}

fn stored_data_state(state: DataState) -> Result<(i64, i64), JournalError> {
    let size =
        i64::try_from(state.size).map_err(|_| JournalError::ReconciliationValueOutOfRange)?;
    let wal_frames =
        i64::try_from(state.wal_frames).map_err(|_| JournalError::ReconciliationValueOutOfRange)?;
    Ok((size, wal_frames))
}

fn data_state(size: i64, wal_frames: i64) -> Result<DataState, JournalError> {
    let size = u64::try_from(size).map_err(|_| JournalError::InvalidReconciliationEvent)?;
    let wal_frames =
        u64::try_from(wal_frames).map_err(|_| JournalError::InvalidReconciliationEvent)?;
    Ok(DataState { size, wal_frames })
}

fn timestamp(value: u64) -> Result<i64, JournalError> {
    i64::try_from(value).map_err(|_| JournalError::TimestampOutOfRange)
}

fn sqlite_epoch(value: u64) -> Result<i64, JournalError> {
    i64::try_from(value).map_err(|_| JournalError::FencingEpochOutOfRange)
}

fn stored_epoch(value: i64) -> Result<u64, JournalError> {
    u64::try_from(value).map_err(|_| JournalError::InvalidStoredFencingEpoch)
}

fn validate_execution_error(error: &ExecutionError) -> Result<(), JournalError> {
    if error.code.is_empty() {
        Err(JournalError::InvalidExecutionError)
    } else {
        Ok(())
    }
}

fn require_transition(changed: usize) -> Result<(), JournalError> {
    if changed == 1 {
        Ok(())
    } else {
        Err(JournalError::TransitionRejected)
    }
}

struct StoredRow {
    state: String,
    intent: Vec<u8>,
    before_image: Option<Vec<u8>>,
    result: Option<Vec<u8>>,
    uncertain_reason: Option<String>,
    execution_error_code: Option<String>,
    execution_error_message: Option<String>,
}

fn read_row(row: &Row<'_>) -> rusqlite::Result<StoredRow> {
    Ok(StoredRow {
        state: row.get(0)?,
        intent: row.get(1)?,
        before_image: row.get(2)?,
        result: row.get(3)?,
        uncertain_reason: row.get(4)?,
        execution_error_code: row.get(5)?,
        execution_error_message: row.get(6)?,
    })
}

fn decode_row(row: StoredRow) -> Result<JournalEntry, JournalError> {
    let state = JournalState::parse(&row.state).ok_or(JournalError::InvalidStoredState)?;
    let intent = Intent::decode(&row.intent)?;
    Ok(JournalEntry {
        state,
        intent,
        intent_bytes: row.intent,
        before_image: row.before_image,
        result: row.result,
        execution_error: match (row.execution_error_code, row.execution_error_message) {
            (Some(code), Some(message)) => Some(ExecutionError { code, message }),
            (None, None) => None,
            _ => return Err(JournalError::InvalidExecutionError),
        },
        uncertain_reason: row.uncertain_reason,
    })
}

/// Summary: journal persistence or decoding failure without payload disclosure.
/// journal 持久化或解码失败，错误不披露载荷。
#[derive(Debug)]
pub enum JournalError {
    /// SQLite rejected the operation. SQLite 拒绝了操作。
    Sqlite(rusqlite::Error),
    /// Persisted or outbound Intent encoding is invalid. 持久或外发 Intent 编码非法。
    Intent(IntentError),
    /// A conditional forward transition did not match exactly one row.
    /// 条件前向迁移未精确匹配一行。
    TransitionRejected,
    /// Stored state text is outside the five-state contract. 持久状态文本超出五状态契约。
    InvalidStoredState,
    /// Uncertainty detail must not be empty. uncertain 详情不得为空。
    InvalidUncertainReason,
    /// Execution failure details are absent, incomplete, or have an empty code.
    /// 执行失败详情缺失、不完整或代码为空。
    InvalidExecutionError,
    /// The database was created by a newer incompatible schema. 数据库由较新的不兼容 schema 创建。
    UnsupportedSchema(u32),
    /// Injected time exceeds SQLite's signed integer range. 注入时间超出 SQLite 有符号整数范围。
    TimestampOutOfRange,
    /// A new Intent did not exceed the persisted fencing token.
    /// 新 Intent 未超过持久 fencing token。
    FencingRejected {
        /// Token supplied by the rejected Intent. 被拒 Intent 携带的 token。
        received: u64,
        /// Last admitted token stored at rejection time. 拒收时持久化的最后准入 token。
        persisted: u64,
    },
    /// A fencing value exceeds SQLite's signed integer range.
    /// fencing 值超出 SQLite 有符号整数范围。
    FencingEpochOutOfRange,
    /// The singleton fencing row is missing, negative, or otherwise invalid.
    /// fencing 单行缺失、为负数或存在其他非法状态。
    InvalidStoredFencingEpoch,
    /// Snapshot before-image bytes or their service binding are invalid.
    /// 快照 before-image 字节或其服务绑定非法。
    InvalidSnapshotBaseline,
    /// Successful data work has no durable snapshot baseline to attribute against.
    /// 成功数据工作没有可归因的持久快照基线。
    MissingSnapshotBaseline,
    /// A persisted reconciliation value is negative or otherwise invalid.
    /// 持久对账数值为负或存在其他非法情况。
    InvalidReconciliationEvent,
    /// An observable value exceeds SQLite's signed integer range.
    /// 可观测数值超出 SQLite 有符号整数范围。
    ReconciliationValueOutOfRange,
}

impl fmt::Display for JournalError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Sqlite(error) => write!(formatter, "journal SQLite operation failed: {error}"),
            Self::Intent(error) => write!(formatter, "journal Intent coding failed: {error}"),
            Self::TransitionRejected => {
                formatter.write_str("journal forward transition was rejected")
            }
            Self::InvalidStoredState => formatter.write_str("journal contains an invalid state"),
            Self::InvalidUncertainReason => {
                formatter.write_str("journal uncertain reason must not be empty")
            }
            Self::InvalidExecutionError => {
                formatter.write_str("journal execution failure details are invalid")
            }
            Self::UnsupportedSchema(version) => {
                write!(
                    formatter,
                    "journal schema version {version} is not supported"
                )
            }
            Self::TimestampOutOfRange => formatter.write_str("journal timestamp exceeds i64"),
            Self::FencingRejected {
                received,
                persisted,
            } => write!(
                formatter,
                "fencing token {received} is not newer than persisted epoch {persisted}"
            ),
            Self::FencingEpochOutOfRange => {
                formatter.write_str("fencing epoch exceeds SQLite's signed integer range")
            }
            Self::InvalidStoredFencingEpoch => {
                formatter.write_str("fencing singleton row is missing or invalid")
            }
            Self::InvalidSnapshotBaseline => {
                formatter.write_str("snapshot before-image baseline is invalid")
            }
            Self::MissingSnapshotBaseline => {
                formatter.write_str("data result has no snapshot baseline for attribution")
            }
            Self::InvalidReconciliationEvent => {
                formatter.write_str("journal contains an invalid reconciliation event")
            }
            Self::ReconciliationValueOutOfRange => {
                formatter.write_str("reconciliation value exceeds SQLite's signed integer range")
            }
        }
    }
}

impl Error for JournalError {
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        match self {
            Self::Sqlite(error) => Some(error),
            Self::Intent(error) => Some(error),
            _ => None,
        }
    }
}

impl From<rusqlite::Error> for JournalError {
    fn from(error: rusqlite::Error) -> Self {
        Self::Sqlite(error)
    }
}

impl From<IntentError> for JournalError {
    fn from(error: IntentError) -> Self {
        Self::Intent(error)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use fouettes_agent_core::reconciliation::encode_snapshot_baseline;
    use fouettes_proto::{decode, encode, Saga, Ulid, Value};
    use tempfile::TempDir;

    fn intent(key: &str) -> Intent {
        Intent {
            intent_id: Ulid::from_bytes([7; 16]),
            goal_id: String::new(),
            fencing_token: 1,
            idempotency_key: key.to_owned(),
            idempotent: false,
            touches_data: false,
            verb: "svc.stop".to_owned(),
            target: "/svc/web".to_owned(),
            args: vec![0xa0],
            deadline: 100,
            saga: Saga {
                step: 0,
                compensation: vec!["svc.start".to_owned()],
            },
        }
    }

    fn data_intent(key: &str, token: u64) -> Intent {
        Intent {
            idempotency_key: key.to_owned(),
            fencing_token: token,
            idempotent: true,
            touches_data: true,
            verb: "db.write".to_owned(),
            target: "/svc/db".to_owned(),
            ..intent(key)
        }
    }

    fn snapshot_baseline(byte: u8) -> SnapshotBaseline {
        SnapshotBaseline {
            snapshot_id: Ulid::from_bytes([byte; 16]).to_string(),
            service: "db".to_owned(),
            state: DataState {
                size: 4096,
                wal_frames: 0,
            },
        }
    }

    fn legacy_intent_bytes(intent: &Intent) -> Vec<u8> {
        let encoded = intent.encode().expect("encode Intent");
        let Value::Map(entries) = decode(&encoded).expect("decode Intent") else {
            panic!("Intent must be a map");
        };
        let entries = entries
            .into_iter()
            .filter(|(key, _)| key != &Value::Text("idempotent".to_owned()))
            .collect();
        encode(&Value::Map(entries))
    }

    fn open_journal() -> (TempDir, Journal) {
        let directory = tempfile::tempdir().expect("temporary directory");
        let journal = Journal::open(&directory.path().join("agent.db")).expect("open journal");
        (directory, journal)
    }

    #[test]
    fn journal_when_opened_uses_wal_and_stores_received_intent_bytes() {
        let (_directory, journal) = open_journal();
        let mode: String = journal
            .connection
            .query_row("PRAGMA journal_mode", [], |row| row.get(0))
            .expect("journal mode");
        assert_eq!(mode, "wal");
        journal.insert_received(&intent("key"), 10).expect("insert");
        let entry = journal.load("key").expect("load").expect("entry");
        assert_eq!(entry.state, JournalState::Received);
        assert_eq!(entry.intent, intent("key"));
        assert_eq!(entry.intent_bytes, intent("key").encode().expect("encode"));
        assert_eq!(entry.before_image, None);
        assert_eq!(entry.result, None);
        assert_eq!(entry.uncertain_reason, None);
    }

    #[test]
    fn fencing_when_token_is_equal_or_out_of_order_rejects_without_a_journal_row() {
        let (_directory, journal) = open_journal();
        journal
            .insert_received(&intent("current"), 10)
            .expect("first");
        for (key, token, persisted) in [("equal", 1, 1), ("delayed", 0, 1)] {
            let stale = Intent {
                idempotency_key: key.to_owned(),
                fencing_token: token,
                ..intent(key)
            };
            assert!(matches!(
                journal.insert_received(&stale, 11),
                Err(JournalError::FencingRejected {
                    received,
                    persisted: stored
                }) if received == token && stored == persisted
            ));
            assert!(journal.load(key).expect("load stale").is_none());
        }
        assert_eq!(journal.scan().expect("scan").len(), 1);
    }

    #[test]
    fn fencing_when_received_insert_fails_rolls_back_epoch_in_the_same_transaction() {
        let (_directory, journal) = open_journal();
        journal
            .connection
            .execute(
                "CREATE TRIGGER reject_received BEFORE INSERT ON journal
                 BEGIN SELECT RAISE(ABORT, 'injected durability failure'); END",
                [],
            )
            .expect("failure trigger");
        assert!(journal.insert_received(&intent("key"), 10).is_err());
        assert_eq!(journal.fencing_epoch().expect("epoch"), 0);
        assert!(journal.scan().expect("scan").is_empty());
    }

    #[test]
    fn fencing_when_lease_is_calibrated_never_regresses_and_survives_reopen() {
        let directory = tempfile::tempdir().expect("temporary directory");
        let path = directory.path().join("agent.db");
        {
            let journal = Journal::open(&path).expect("open");
            assert_eq!(journal.calibrate_fencing(1).expect("initial grant"), 0);
            journal
                .insert_received(&intent("first"), 10)
                .expect("first");
            assert_eq!(journal.calibrate_fencing(1).expect("same epoch"), 1);
            assert_eq!(journal.calibrate_fencing(3).expect("new epoch"), 2);
            assert!(journal.calibrate_fencing(2).is_ok());
            assert_eq!(journal.fencing_epoch().expect("epoch"), 2);
        }
        let journal = Journal::open(&path).expect("reopen");
        assert_eq!(journal.fencing_epoch().expect("persisted epoch"), 2);
        let current = Intent {
            idempotency_key: "current".to_owned(),
            fencing_token: 3,
            ..intent("current")
        };
        journal
            .insert_received(&current, 11)
            .expect("current epoch");
        assert_eq!(journal.fencing_epoch().expect("advanced epoch"), 3);
    }

    #[test]
    fn journal_when_key_is_duplicated_rejects_second_received_row() {
        let (_directory, journal) = open_journal();
        journal.insert_received(&intent("key"), 10).expect("first");
        let duplicate = Intent {
            fencing_token: 2,
            ..intent("key")
        };
        assert!(matches!(
            journal.insert_received(&duplicate, 11),
            Err(JournalError::Sqlite(_))
        ));
        assert_eq!(journal.scan().expect("scan").len(), 1);
        assert_eq!(journal.fencing_epoch().expect("rolled-back epoch"), 1);
    }

    #[test]
    fn journal_when_transition_skips_or_moves_backward_rejects_update() {
        let (_directory, journal) = open_journal();
        journal.insert_received(&intent("key"), 10).expect("insert");
        assert!(matches!(
            journal.record_executed("key", 11),
            Err(JournalError::TransitionRejected)
        ));
        journal
            .record_before_image("key", &[0xa0], 12)
            .expect("before-image");
        let backward = journal.connection.execute(
            "UPDATE journal SET state = 'received' WHERE idempotency_key = 'key'",
            [],
        );
        assert!(backward.is_err());
        assert_eq!(
            journal.load("key").expect("load").expect("entry").state,
            JournalState::BeforeImage
        );
    }

    #[test]
    fn journal_when_result_is_persisted_reopens_with_identical_raw_bytes() {
        let directory = tempfile::tempdir().expect("temporary directory");
        let path = directory.path().join("agent.db");
        let result = vec![0xa1, 0x61, 0x78, 0x01];
        {
            let journal = Journal::open(&path).expect("open");
            journal.insert_received(&intent("key"), 10).expect("insert");
            journal
                .record_before_image("key", &[0xa0], 11)
                .expect("before-image");
            journal.record_executed("key", 12).expect("executed");
            journal.record_result("key", &result, 13).expect("result");
        }
        let journal = Journal::open(&path).expect("reopen");
        let entry = journal.load("key").expect("load").expect("entry");
        assert_eq!(entry.state, JournalState::Result);
        assert_eq!(entry.result, Some(result));
    }

    #[test]
    fn journal_when_failure_is_persisted_reopens_with_structured_details() {
        let directory = tempfile::tempdir().expect("temporary directory");
        let path = directory.path().join("agent.db");
        let error = ExecutionError {
            code: "invoke_timeout".to_owned(),
            message: "deadline exceeded".to_owned(),
        };
        {
            let journal = Journal::open(&path).expect("create journal");
            journal.insert_received(&intent("key"), 10).expect("insert");
            journal
                .record_before_image("key", &[0xa0], 11)
                .expect("before-image");
            journal.record_executed("key", 12).expect("executed");
            journal.record_failure("key", &error, 13).expect("failure");
        }
        let journal = Journal::open(&path).expect("reopen");
        let entry = journal.load("key").expect("load").expect("entry");
        assert_eq!(entry.state, JournalState::Result);
        assert_eq!(entry.result, None);
        assert_eq!(entry.execution_error, Some(error));
    }

    #[test]
    fn journal_when_pre_execution_failure_is_persisted_reopens_without_an_image() {
        let directory = tempfile::tempdir().expect("temporary directory");
        let path = directory.path().join("agent.db");
        let error = ExecutionError {
            code: "snapshot_failed".to_owned(),
            message: "snapshot could not be created".to_owned(),
        };
        {
            let journal = Journal::open(&path).expect("create journal");
            journal.insert_received(&intent("key"), 10).expect("insert");
            journal
                .record_pre_execution_failure("key", &error, 11)
                .expect("pre-execution failure");
        }
        let journal = Journal::open(&path).expect("reopen");
        let entry = journal.load("key").expect("load").expect("entry");
        assert_eq!(entry.state, JournalState::Result);
        assert_eq!(entry.before_image, None);
        assert_eq!(entry.result, None);
        assert_eq!(entry.execution_error, Some(error));
    }

    #[test]
    fn journal_when_received_success_skips_before_image_rejects_update() {
        let (_directory, journal) = open_journal();
        journal.insert_received(&intent("key"), 10).expect("insert");
        let result = journal.connection.execute(
            "UPDATE journal SET state = 'result', result = x'a0' WHERE idempotency_key = 'key'",
            [],
        );
        assert!(result.is_err());
        assert_eq!(
            journal.load("key").expect("load").expect("entry").state,
            JournalState::Received
        );
    }

    #[test]
    fn journal_when_uncertain_is_persisted_reopens_without_a_clear_path() {
        let directory = tempfile::tempdir().expect("temporary directory");
        let path = directory.path().join("agent.db");
        {
            let journal = Journal::open(&path).expect("open");
            journal.insert_received(&intent("key"), 10).expect("insert");
            journal
                .record_before_image("key", &[0xa0], 11)
                .expect("before-image");
            journal.record_executed("key", 12).expect("executed");
            journal
                .record_uncertain("key", "outcome unknown", 13)
                .expect("uncertain");
        }
        let journal = Journal::open(&path).expect("reopen");
        let entry = journal.load("key").expect("load").expect("entry");
        assert_eq!(entry.state, JournalState::Uncertain);
        assert_eq!(entry.uncertain_reason.as_deref(), Some("outcome unknown"));
        assert!(journal
            .connection
            .execute(
                "UPDATE journal SET state = 'result', result = x'a0' WHERE idempotency_key = 'key'",
                [],
            )
            .is_err());
        assert_eq!(
            journal.load("key").expect("load").expect("entry").state,
            JournalState::Uncertain
        );
    }

    #[test]
    fn journal_when_legacy_schema_is_opened_migrates_without_rewriting_intent() {
        let directory = tempfile::tempdir().expect("temporary directory");
        let path = directory.path().join("agent.db");
        let legacy = legacy_intent_bytes(&intent("legacy"));
        {
            let connection = Connection::open(&path).expect("create legacy database");
            connection
                .execute_batch(
                    "CREATE TABLE journal (
                         idempotency_key TEXT PRIMARY KEY,
                         state TEXT NOT NULL CHECK (state IN ('received', 'before-image', 'executed', 'result')),
                         intent BLOB NOT NULL,
                         before_image BLOB,
                         result BLOB,
                         updated_at_ms INTEGER NOT NULL,
                         CHECK (
                             (state = 'received' AND before_image IS NULL AND result IS NULL)
                             OR (state = 'before-image' AND before_image IS NOT NULL AND result IS NULL)
                             OR (state = 'executed' AND before_image IS NOT NULL AND result IS NULL)
                             OR (state = 'result' AND before_image IS NOT NULL AND result IS NOT NULL)
                         )
                     );",
                )
                .expect("legacy schema");
            connection
                .execute(
                    "INSERT INTO journal VALUES ('legacy', 'executed', ?1, x'a0', NULL, 10)",
                    params![legacy],
                )
                .expect("legacy row");
        }
        let journal = Journal::open(&path).expect("migrate");
        let entry = journal.load("legacy").expect("load").expect("entry");
        assert_eq!(entry.state, JournalState::Executed);
        assert!(!entry.intent.idempotent);
        assert_eq!(entry.intent_bytes, legacy);
        let version: u32 = journal
            .connection
            .query_row("PRAGMA user_version", [], |row| row.get(0))
            .expect("schema version");
        assert_eq!(version, SCHEMA_VERSION);
        assert_eq!(journal.fencing_epoch().expect("migrated fencing"), 1);
    }

    #[test]
    fn journal_when_v1_is_opened_preserves_uncertainty_and_fences_old_tokens() {
        let directory = tempfile::tempdir().expect("temporary directory");
        let path = directory.path().join("agent.db");
        {
            let journal = Journal::open(&path).expect("create current schema");
            journal
                .insert_received(&intent("legacy"), 10)
                .expect("insert");
            journal
                .record_before_image("legacy", &[0xa0], 11)
                .expect("before-image");
            journal.record_executed("legacy", 12).expect("executed");
            journal
                .record_uncertain("legacy", "outcome unknown", 13)
                .expect("uncertain");
            journal
                .connection
                .execute_batch(
                    "PRAGMA user_version = 1;
                     DROP TABLE fencing;
                     DROP TABLE reconciliation_events;",
                )
                .expect("simulate v1");
        }
        let journal = Journal::open(&path).expect("migrate v1");
        let entry = journal.load("legacy").expect("load").expect("entry");
        assert_eq!(entry.state, JournalState::Uncertain);
        assert_eq!(entry.uncertain_reason.as_deref(), Some("outcome unknown"));
        assert_eq!(journal.fencing_epoch().expect("migrated fencing"), 1);
        let delayed = Intent {
            idempotency_key: "delayed".to_owned(),
            ..intent("delayed")
        };
        assert!(matches!(
            journal.insert_received(&delayed, 14),
            Err(JournalError::FencingRejected { .. })
        ));
    }

    #[test]
    fn journal_when_v2_is_opened_migrates_success_bytes_and_fencing() {
        let directory = tempfile::tempdir().expect("temporary directory");
        let path = directory.path().join("agent.db");
        {
            let journal = Journal::open(&path).expect("create journal");
            journal.insert_received(&intent("v2"), 10).expect("insert");
            journal
                .record_before_image("v2", &[0xa0], 11)
                .expect("before-image");
            journal.record_executed("v2", 12).expect("executed");
            journal
                .record_result("v2", &[0xa1, 0x61, 0x78, 0x01], 13)
                .expect("result");
            journal
                .connection
                .execute_batch(
                    "PRAGMA user_version = 2;
                     DROP TABLE reconciliation_events;",
                )
                .expect("simulate v2");
        }
        let journal = Journal::open(&path).expect("migrate v2");
        let entry = journal.load("v2").expect("load").expect("entry");
        assert_eq!(entry.result, Some(vec![0xa1, 0x61, 0x78, 0x01]));
        assert_eq!(entry.execution_error, None);
        assert_eq!(journal.fencing_epoch().expect("epoch"), 1);
        assert_eq!(SCHEMA_VERSION, 5);
    }

    #[test]
    fn journal_when_v3_is_opened_migrates_existing_failure_and_fencing() {
        let directory = tempfile::tempdir().expect("temporary directory");
        let path = directory.path().join("agent.db");
        let error = ExecutionError {
            code: "injected_failure".to_owned(),
            message: "injected failure".to_owned(),
        };
        {
            let journal = Journal::open(&path).expect("create journal");
            journal.insert_received(&intent("v3"), 10).expect("insert");
            journal
                .record_before_image("v3", &[0xa0], 11)
                .expect("before-image");
            journal.record_executed("v3", 12).expect("executed");
            journal.record_failure("v3", &error, 13).expect("failure");
            journal
                .connection
                .execute_batch(
                    "PRAGMA user_version = 3;
                     DROP TABLE reconciliation_events;",
                )
                .expect("simulate v3");
        }
        let journal = Journal::open(&path).expect("migrate v3");
        let entry = journal.load("v3").expect("load").expect("entry");
        assert_eq!(entry.state, JournalState::Result);
        assert_eq!(entry.execution_error, Some(error));
        assert_eq!(journal.fencing_epoch().expect("migrated fencing"), 1);
        let version: u32 = journal
            .connection
            .query_row("PRAGMA user_version", [], |row| row.get(0))
            .expect("schema version");
        assert_eq!(version, 5);
    }

    #[test]
    fn reconciliation_chain_when_data_results_succeed_preserves_durable_write_order() {
        let (_directory, journal) = open_journal();
        let first_baseline = snapshot_baseline(9);
        let second_baseline = snapshot_baseline(10);
        for (key, token, baseline, size) in [
            ("first", 1, &first_baseline, 8192),
            ("second", 2, &second_baseline, 12288),
        ] {
            journal
                .insert_received(&data_intent(key, token), 10)
                .expect("insert data work");
            journal
                .record_snapshot_before_image(
                    key,
                    &encode_snapshot_baseline(baseline),
                    baseline,
                    11,
                )
                .expect("snapshot baseline");
            journal.record_executed(key, 12).expect("executed");
            journal
                .record_attributed_result(
                    key,
                    &[0xa0],
                    DataState {
                        size,
                        wal_frames: 0,
                    },
                    13,
                )
                .expect("attributed result");
        }

        let chain = journal
            .load_reconciliation_chain("db", &first_baseline.snapshot_id)
            .expect("load chain")
            .expect("first baseline");
        assert_eq!(chain.baseline, first_baseline);
        assert_eq!(chain.attributed_writes.len(), 2);
        assert_eq!(chain.attributed_writes[0].idempotency_key, "first");
        assert_eq!(chain.attributed_writes[1].idempotency_key, "second");
        assert_eq!(chain.attributed_writes[1].state.size, 12288);
        let later = journal
            .load_reconciliation_chain("db", &second_baseline.snapshot_id)
            .expect("load later chain")
            .expect("second baseline");
        assert_eq!(later.attributed_writes.len(), 1);
        assert_eq!(later.attributed_writes[0].idempotency_key, "second");
        assert!(journal
            .load_reconciliation_chain("db", &snapshot_baseline(11).snapshot_id)
            .expect("missing chain")
            .is_none());
    }

    #[test]
    fn attributed_result_when_event_insert_fails_rolls_back_result_commit() {
        let (_directory, journal) = open_journal();
        let baseline = snapshot_baseline(9);
        journal
            .insert_received(&data_intent("key", 1), 10)
            .expect("insert");
        journal
            .record_snapshot_before_image(
                "key",
                &encode_snapshot_baseline(&baseline),
                &baseline,
                11,
            )
            .expect("baseline");
        journal.record_executed("key", 12).expect("executed");
        journal
            .connection
            .execute(
                "CREATE TRIGGER reject_attribution BEFORE INSERT ON reconciliation_events
                 WHEN NEW.event_kind = 'write'
                 BEGIN SELECT RAISE(ABORT, 'injected attribution failure'); END",
                [],
            )
            .expect("failure trigger");
        assert!(journal
            .record_attributed_result("key", &[0xa0], baseline.state, 13)
            .is_err());
        let entry = journal.load("key").expect("load").expect("entry");
        assert_eq!(entry.state, JournalState::Executed);
        assert_eq!(entry.result, None);
        let chain = journal
            .load_reconciliation_chain("db", &baseline.snapshot_id)
            .expect("chain")
            .expect("baseline");
        assert!(chain.attributed_writes.is_empty());
    }

    #[test]
    fn reconciliation_when_v4_is_opened_backfills_only_known_snapshot_baselines() {
        let directory = tempfile::tempdir().expect("temporary directory");
        let path = directory.path().join("agent.db");
        let baseline = snapshot_baseline(9);
        {
            let journal = Journal::open(&path).expect("create journal");
            journal
                .insert_received(&data_intent("key", 1), 10)
                .expect("insert");
            journal
                .record_snapshot_before_image(
                    "key",
                    &encode_snapshot_baseline(&baseline),
                    &baseline,
                    11,
                )
                .expect("baseline");
            journal.record_executed("key", 12).expect("executed");
            journal
                .record_attributed_result("key", &[0xa0], baseline.state, 13)
                .expect("result");
            journal
                .connection
                .execute_batch(
                    "PRAGMA user_version = 4;
                     DROP TABLE reconciliation_events;",
                )
                .expect("simulate v4 without write attribution");
        }
        let journal = Journal::open(&path).expect("migrate v4");
        let chain = journal
            .load_reconciliation_chain("db", &baseline.snapshot_id)
            .expect("load migrated chain")
            .expect("backfilled baseline");
        assert_eq!(chain.baseline, baseline);
        assert!(chain.attributed_writes.is_empty());
        let version: u32 = journal
            .connection
            .query_row("PRAGMA user_version", [], |row| row.get(0))
            .expect("schema version");
        assert_eq!(version, SCHEMA_VERSION);
    }

    #[test]
    fn journal_when_timestamp_exceeds_sqlite_range_rejects_insert() {
        let (_directory, journal) = open_journal();
        assert!(matches!(
            journal.insert_received(&intent("key"), u64::MAX),
            Err(JournalError::TimestampOutOfRange)
        ));
    }
}
