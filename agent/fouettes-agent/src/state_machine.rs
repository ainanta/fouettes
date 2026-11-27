//! Durable Intent execution and startup recovery orchestration.
//! 持久 Intent 执行与启动恢复编排。

use std::cell::Cell;
use std::error::Error;
use std::fmt;
use std::time::{SystemTime, UNIX_EPOCH};

use async_trait::async_trait;
use fouettes_agent_core::journal::{JournalState, RecoveryAction};
use fouettes_agent_core::partition::LinkMode;
use fouettes_agent_core::reconciliation::{decode_snapshot_baseline, DataState, SnapshotBaseline};
use fouettes_proto::{
    encode, DataWriteProof, ExecutionError, Intent, IntentError, IntentResponse, ResultOutcome,
    Ulid, Value,
};
use tracing::info;

use crate::builtins::BuiltinDispatcher;
use crate::crash_injection;
use crate::journal::{Journal, JournalEntry, JournalError};
use crate::snapshot::SqliteBeforeImage;
const UNCERTAIN_REASON: &str = "non-idempotent execution outcome is unknown after interruption";
const DATA_RECOVERY_UNCERTAIN_REASON: &str =
    "data execution has no durable transaction proof after interruption";

/// Summary: captured before-image bytes and the optional structured data snapshot baseline.
/// 捕获的 before-image 字节及可选结构化数据快照基线。
#[derive(Debug)]
pub struct CapturedBeforeImage {
    /// Exact deterministic bytes persisted in the journal. 持久化到 journal 的精确确定性字节。
    pub bytes: Vec<u8>,
    /// Data baseline committed with the bytes; absent only for non-data work.
    /// 与字节共同提交的数据基线；仅非数据工作为空。
    pub snapshot: Option<SnapshotBaseline>,
}

impl CapturedBeforeImage {
    /// Summary: constructs the empty-map image used by non-data work.
    /// 构造非数据工作使用的空 map 镜像。
    pub fn non_data() -> Self {
        Self {
            bytes: vec![0xa0],
            snapshot: None,
        }
    }

    /// Summary: wraps exact configuration bytes in a typed deterministic image.
    /// 将原始配置字节包装为带类型的确定性镜像。
    pub fn config(contents: &[u8]) -> Self {
        Self {
            bytes: encode(&Value::Map(vec![(
                Value::Text("config".to_owned()),
                Value::Bytes(contents.to_vec()),
            )])),
            snapshot: None,
        }
    }

    /// Summary: represents a configuration destination that did not exist.
    /// 表示配置目标原本不存在。
    pub fn config_missing() -> Self {
        Self {
            bytes: encode(&Value::Map(vec![(
                Value::Text("config".to_owned()),
                Value::Null,
            )])),
            snapshot: None,
        }
    }
}

/// Summary: captures deterministic before-image bytes before execution.
/// 在执行前捕获确定性的 before-image 字节。
/// Side effects: implementations may read current state and create a required data snapshot.
/// 副作用：实现可读取当前状态，并创建必需的数据快照。
pub trait BeforeImageCapture {
    /// Summary: captures one Intent's before-image without executing it.
    /// 捕获一个 Intent 的 before-image，但不执行该 Intent。
    fn capture(&self, intent: &Intent) -> Result<CapturedBeforeImage, ExecutionError>;
}

/// Summary: proves and measures the post-write state required to attribute successful data work.
/// 证明并测量成功数据工作归因所需的写后状态。
/// Invariants: callers invoke capture_after only after a successful `touches_data` execution.
/// 仅在 touches_data 成功执行后调用 capture_after。
pub trait WriteAttributionCapture {
    /// Summary: verifies adapter proof and measures the current source without recording a result.
    /// 校验 adapter 证明并测量当前数据源，但不记录结果。
    fn capture_after(
        &self,
        intent: &Intent,
        before_image: &[u8],
        proof: Option<&DataWriteProof>,
    ) -> Result<DataState, ExecutionError>;
}

/// Summary: executes an Intent only after its executed state is durable.
/// 仅在 executed 状态持久化后执行 Intent。
/// Returns: a definitive success or failure suitable for durable terminal caching.
/// 返回适合持久化终态缓存的确定成功或失败。
#[async_trait(?Send)]
pub trait IntentExecutor {
    /// Summary: returns the outcome of one execution attempt without blocking the runtime.
    /// 返回一次执行尝试的结果，不阻塞异步运行时。
    async fn execute(&self, intent: &Intent, before_image: &[u8]) -> ResultOutcome;

    /// Summary: finishes outstanding work and releases execution resources.
    /// 完成未完成工作并释放执行资源。
    async fn shutdown(&mut self) {}
}

/// Summary: injects Unix milliseconds into journal transitions.
/// 向 journal 状态迁移注入 Unix 毫秒时间。
pub trait Clock: Send + Sync {
    /// Summary: returns the current Unix time in milliseconds.
    /// 返回当前 Unix 毫秒时间。
    fn now_ms(&self) -> Result<u64, String>;
}

/// Summary: production clock isolated at the infrastructure edge.
/// 隔离在基础设施边界生产的时钟。
pub struct SystemClock;

impl Clock for SystemClock {
    fn now_ms(&self) -> Result<u64, String> {
        let duration = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(|_| "system clock precedes the Unix epoch".to_owned())?;
        u64::try_from(duration.as_millis())
            .map_err(|_| "system clock exceeds u64 milliseconds".to_owned())
    }
}

/// Summary: deterministic before-image stub containing an empty CBOR map.
/// 确定性 before-image 桩，内容为空 CBOR map。
#[cfg(test)]
pub struct EmptyMapBeforeImage;

#[cfg(test)]
impl BeforeImageCapture for EmptyMapBeforeImage {
    fn capture(&self, _intent: &Intent) -> Result<CapturedBeforeImage, ExecutionError> {
        Ok(CapturedBeforeImage::non_data())
    }
}

#[cfg(test)]
impl WriteAttributionCapture for EmptyMapBeforeImage {
    fn capture_after(
        &self,
        _intent: &Intent,
        _before_image: &[u8],
        _proof: Option<&DataWriteProof>,
    ) -> Result<DataState, ExecutionError> {
        Err(ExecutionError {
            code: "write_attribution_unavailable".to_owned(),
            message: "empty before-image capture has no data source".to_owned(),
        })
    }
}

/// Summary: tells the transport whether receipt processing should continue the original work.
/// 告知传输层接收处理后是否应继续原工作。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ReceiveDisposition {
    /// Continue a new or interrupted row through the durable state machine.
    /// 将新行或中断行继续推进持久状态机。
    Advance,
    /// The receipt already contains a terminal cached response.
    /// 接收结果已包含缓存的终态响应。
    Complete,
}

/// Summary: one protocol response plus its duplicate-aware transport action.
/// 一个协议响应及其可区分重复意图的传输动作。
pub struct Receipt {
    /// ACK, cached result, or persisted uncertainty. ACK、缓存结果或持久化 uncertain。
    pub response: IntentResponse,
    /// Whether the caller should advance or finish. 调用方应推进或结束。
    pub disposition: ReceiveDisposition,
}

/// Summary: responses generated while recovering one journal row.
/// 恢复单条 journal 行时产生的响应。
pub struct RecoveredWork {
    /// Recovered Intent identifier. 恢复的 Intent 标识。
    pub intent_id: Ulid,
    /// State found by the startup scan. 启动扫描发现的状态。
    pub state: JournalState,
    /// Existing-protocol responses awaiting an established lease.
    /// 等待租约建立的现有协议响应。
    pub responses: Vec<IntentResponse>,
}

/// Summary: coordinates strict forward transitions, execution and crash recovery.
/// 协调严格前向迁移、执行与崩溃恢复。
/// Concurrency: the caller serializes work and owns all injected implementations.
/// 并发：调用方串行处理工作并持有所有注入实现。
pub struct StateMachine<B, E, C> {
    journal: Journal,
    before_images: B,
    executor: E,
    clock: C,
    link_mode: Cell<LinkMode>,
}

/// Summary: concrete production state machine with compiled rollback and supervised execution.
/// 使用编译回滚能力与受监管执行的具体生产状态机。
pub type AgentStateMachine = StateMachine<SqliteBeforeImage, BuiltinDispatcher, SystemClock>;

impl<B, E, C> StateMachine<B, E, C>
where
    B: BeforeImageCapture + WriteAttributionCapture,
    E: IntentExecutor,
    C: Clock,
{
    /// Summary: constructs a state machine over an initialized Agent-local journal.
    /// 在已初始化的 Agent 本地 journal 上构造状态机。
    pub fn new(journal: Journal, before_images: B, executor: E, clock: C) -> Self {
        Self {
            journal,
            before_images,
            executor,
            clock,
            link_mode: Cell::new(LinkMode::Draining),
        }
    }

    /// Summary: gracefully closes executor channels and waits for sandbox cleanup.
    /// 正常关闭 executor 通道并等待沙箱清理。
    pub async fn shutdown(&mut self) {
        self.executor.shutdown().await;
    }

    #[cfg(test)]
    pub(crate) fn journal_for_test(&self) -> &Journal {
        &self.journal
    }

    #[cfg(test)]
    pub(crate) fn executor_for_test(&self) -> &E {
        &self.executor
    }

    /// Summary: calibrates fencing from a lease grant before admitting new work.
    /// 根据租约授予校准 fencing，之后才准入新工作。
    /// Side effects: durably raises the local admission floor without ever lowering it.
    /// 副作用：持久提升本地准入下界，绝不降低该值。
    pub fn on_lease_grant(&self, hub_epoch: u64) -> Result<(), StateMachineError> {
        let persisted = self.journal.calibrate_fencing(hub_epoch)?;
        self.link_mode.set(self.link_mode.get().on_lease_granted());
        info!(
            event = "agent.fencing.calibrated",
            hub_epoch,
            persisted_epoch = persisted,
        );
        Ok(())
    }

    /// Summary: enters draining and disables new Intent admission and saga retries.
    /// 进入 draining，禁止新 Intent 准入与 saga 重试。
    pub fn on_connection_lost(&self) {
        self.link_mode
            .set(self.link_mode.get().on_connection_lost());
        info!(event = "agent.partition.draining");
    }

    /// Summary: durably records new work or deduplicates an identical existing Intent.
    /// 持久记录新工作，或对完全相同的既有 Intent 去重。
    /// Invariants: duplicate keys compare canonical semantic bytes; legacy absence of an optional
    /// field and its explicit default are equivalent, while different work is rejected.
    /// 重复键比较规范化语义字节；旧记录缺少可选字段与显式默认值等价，不同工作仍拒绝。
    pub fn receive(&self, intent: &Intent) -> Result<Receipt, StateMachineError> {
        let encoded = intent.encode()?;
        if let Some(entry) = self.journal.load(&intent.idempotency_key)? {
            if entry.intent.encode()? != encoded {
                return Err(StateMachineError::DuplicateKeyConflict);
            }
            let intent_id = entry.intent.intent_id;
            let (response, disposition) = match entry.state {
                JournalState::Received | JournalState::BeforeImage => (
                    IntentResponse::Ack { intent_id },
                    ReceiveDisposition::Advance,
                ),
                // NOTE: the serialized uplink cannot observe a live executor call here; durable executed means the prior attempt stopped and needs recovery, not an indefinite wait. 串行 uplink 在此不可能仍有执行中的 executor 调用；持久 executed 表示上次尝试已中断，必须进入恢复而不是无限等待。
                JournalState::Executed => (
                    IntentResponse::Ack { intent_id },
                    ReceiveDisposition::Advance,
                ),
                JournalState::Result => (cached_result(&entry)?, ReceiveDisposition::Complete),
                JournalState::Uncertain => {
                    (cached_uncertain(&entry)?, ReceiveDisposition::Complete)
                }
            };
            return Ok(Receipt {
                response,
                disposition,
            });
        }
        if let Some(required) = crate::builtins::idempotency(&intent.verb) {
            if intent.idempotent != required {
                return Ok(rejected(
                    intent,
                    "built-in capability has invalid idempotency metadata".to_owned(),
                ));
            }
        }
        if !self.link_mode.get().can_start_intent() {
            return Ok(rejected(
                intent,
                "uplink is draining; new Intents are prohibited".to_owned(),
            ));
        }
        let timestamp = self.clock.now_ms().map_err(StateMachineError::Clock)?;
        match self.journal.insert_received(intent, timestamp) {
            Ok(()) => {
                crash_injection::after_commit(JournalState::Received, intent.intent_id);
                Ok(Receipt {
                    response: IntentResponse::Ack {
                        intent_id: intent.intent_id,
                    },
                    disposition: ReceiveDisposition::Advance,
                })
            }
            Err(JournalError::FencingRejected {
                received,
                persisted,
            }) => Ok(rejected(
                intent,
                format!("fencing token {received} is not newer than persisted epoch {persisted}"),
            )),
            Err(error) => Err(StateMachineError::Journal(error)),
        }
    }

    /// Summary: advances one acknowledged row or returns its terminal cached response.
    /// 推进一条已确认行，或返回其缓存的终态响应。
    /// Returns: original result bytes or persistent uncertainty over the existing response channel.
    /// 通过现有响应通道返回原始结果字节或持久化 uncertain。
    pub async fn advance(
        &self,
        idempotency_key: &str,
    ) -> Result<IntentResponse, StateMachineError> {
        let entry = self
            .journal
            .load(idempotency_key)?
            .ok_or(StateMachineError::MissingEntry)?;
        match entry.state {
            JournalState::Received | JournalState::BeforeImage => self.resume_entry(entry).await,
            JournalState::Executed => self.resolve_executed(entry).await,
            JournalState::Result => cached_result(&entry),
            JournalState::Uncertain => cached_uncertain(&entry),
        }
    }

    /// Summary: completes only non-terminal accepted work while disconnected.
    /// 断链期间仅完成已接收的非终态工作。
    /// Invariants: terminal rows are not requeued, no new Intent is admitted, and saga retries
    /// remain disabled by the draining policy. 终态行不重复排队，不准入新 Intent，
    /// saga 重试仍由 draining 策略禁止。
    pub async fn drain(&self) -> Result<Vec<RecoveredWork>, StateMachineError> {
        self.recover_entries(false).await
    }

    /// Summary: scans all rows and applies state- and idempotency-specific recovery.
    /// 扫描所有行并应用按状态与幂等性区分的恢复决策。
    /// Invariants: cached terminal rows never invoke the executor; uncertainty is never auto-cleared.
    /// 缓存终态行绝不调用 executor；uncertain 绝不自动清除。
    pub async fn recover(&self) -> Result<Vec<RecoveredWork>, StateMachineError> {
        self.recover_entries(true).await
    }

    async fn recover_entries(
        &self,
        include_terminal: bool,
    ) -> Result<Vec<RecoveredWork>, StateMachineError> {
        let mut recovered = Vec::new();
        for entry in self.journal.scan()? {
            let state = entry.state;
            if !self.link_mode.get().can_finish_received()
                || (!include_terminal
                    && matches!(state, JournalState::Result | JournalState::Uncertain))
            {
                continue;
            }
            let intent_id = entry.intent.intent_id;
            let responses = match state.recovery_action(entry.intent.idempotent) {
                RecoveryAction::Resume => {
                    let mut responses = Vec::with_capacity(2);
                    if state == JournalState::Received {
                        responses.push(IntentResponse::Ack { intent_id });
                    }
                    responses.push(self.resume_entry(entry).await?);
                    responses
                }
                RecoveryAction::ReplayExecuted | RecoveryAction::MarkUncertain => {
                    vec![self.resolve_executed(entry).await?]
                }
                RecoveryAction::ReportCachedResult => vec![cached_result(&entry)?],
                RecoveryAction::ReportUncertain => vec![cached_uncertain(&entry)?],
            };
            recovered.push(RecoveredWork {
                intent_id,
                state,
                responses,
            });
        }
        Ok(recovered)
    }

    async fn resolve_executed(
        &self,
        entry: JournalEntry,
    ) -> Result<IntentResponse, StateMachineError> {
        if !entry.intent.idempotent {
            self.mark_uncertain(entry, UNCERTAIN_REASON)
        } else if entry.intent.touches_data {
            self.mark_uncertain(entry, DATA_RECOVERY_UNCERTAIN_REASON)
        } else {
            self.execute_and_record_result(entry).await
        }
    }

    async fn resume_entry(
        &self,
        mut entry: JournalEntry,
    ) -> Result<IntentResponse, StateMachineError> {
        let intent_id = entry.intent.intent_id;
        if entry.state == JournalState::Received {
            let captured = match self.before_images.capture(&entry.intent) {
                Ok(captured) => captured,
                Err(error) => return self.fail_before_execution(&entry, error),
            };
            let CapturedBeforeImage {
                bytes: before_image,
                snapshot,
            } = captured;
            let recorded = match (entry.intent.touches_data, snapshot) {
                (true, Some(baseline)) => self.journal.record_snapshot_before_image(
                    &entry.intent.idempotency_key,
                    &before_image,
                    &baseline,
                    self.clock.now_ms().map_err(StateMachineError::Clock)?,
                ),
                (false, None) => self.journal.record_before_image(
                    &entry.intent.idempotency_key,
                    &before_image,
                    self.clock.now_ms().map_err(StateMachineError::Clock)?,
                ),
                _ => {
                    return self.fail_before_execution(
                        &entry,
                        ExecutionError {
                            code: "invalid_before_image".to_owned(),
                            message: "before-image data baseline does not match the Intent"
                                .to_owned(),
                        },
                    )
                }
            };
            recorded?;
            entry.before_image = Some(before_image);
            entry.state = JournalState::BeforeImage;
            crash_injection::after_commit(JournalState::BeforeImage, intent_id);
        }
        if entry.state != JournalState::BeforeImage {
            return Err(StateMachineError::InvalidEntry);
        }
        self.journal.record_executed(
            &entry.intent.idempotency_key,
            self.clock.now_ms().map_err(StateMachineError::Clock)?,
        )?;
        entry.state = JournalState::Executed;
        self.execute_and_record_result(entry).await
    }

    fn fail_before_execution(
        &self,
        entry: &JournalEntry,
        error: ExecutionError,
    ) -> Result<IntentResponse, StateMachineError> {
        if !entry.state.can_fail_before_execution() {
            return Err(StateMachineError::InvalidEntry);
        }
        let timestamp = self.clock.now_ms().map_err(StateMachineError::Clock)?;
        self.journal.record_pre_execution_failure(
            &entry.intent.idempotency_key,
            &error,
            timestamp,
        )?;
        crash_injection::after_commit(JournalState::Result, entry.intent.intent_id);
        Ok(IntentResponse::Failure {
            intent_id: entry.intent.intent_id,
            error,
        })
    }

    async fn execute_and_record_result(
        &self,
        entry: JournalEntry,
    ) -> Result<IntentResponse, StateMachineError> {
        if entry.state != JournalState::Executed {
            return Err(StateMachineError::InvalidEntry);
        }
        let intent_id = entry.intent.intent_id;
        let before_image = entry
            .before_image
            .as_deref()
            .ok_or(StateMachineError::InvalidEntry)?;
        let outcome = self.executor.execute(&entry.intent, before_image).await;
        info!(event = "agent.intent.completed", %intent_id);
        crash_injection::after_commit(JournalState::Executed, intent_id);
        let timestamp = self.clock.now_ms().map_err(StateMachineError::Clock)?;
        let response = match outcome {
            ResultOutcome::Success {
                output,
                data_write_proof,
            } if entry.intent.touches_data => {
                match self.before_images.capture_after(
                    &entry.intent,
                    before_image,
                    data_write_proof.as_ref(),
                ) {
                    Ok(state) => {
                        self.journal.record_attributed_result(
                            &entry.intent.idempotency_key,
                            &output,
                            state,
                            timestamp,
                        )?;
                        data_result(&entry, output)?
                    }
                    Err(error) => {
                        self.journal.record_failure(
                            &entry.intent.idempotency_key,
                            &error,
                            timestamp,
                        )?;
                        IntentResponse::Failure { intent_id, error }
                    }
                }
            }
            ResultOutcome::Success {
                output,
                data_write_proof: None,
            } => {
                self.journal
                    .record_result(&entry.intent.idempotency_key, &output, timestamp)?;
                IntentResponse::Result {
                    intent_id,
                    result: output,
                }
            }
            ResultOutcome::Success {
                data_write_proof: Some(_),
                ..
            } => {
                let error = ExecutionError {
                    code: "unexpected_write_proof".to_owned(),
                    message: "non-data execution returned a SQLite write proof".to_owned(),
                };
                self.journal
                    .record_failure(&entry.intent.idempotency_key, &error, timestamp)?;
                IntentResponse::Failure { intent_id, error }
            }
            ResultOutcome::Failure { error } => {
                self.journal
                    .record_failure(&entry.intent.idempotency_key, &error, timestamp)?;
                IntentResponse::Failure { intent_id, error }
            }
        };
        crash_injection::after_commit(JournalState::Result, intent_id);
        Ok(response)
    }

    fn mark_uncertain(
        &self,
        entry: JournalEntry,
        reason: &str,
    ) -> Result<IntentResponse, StateMachineError> {
        if entry.state != JournalState::Executed {
            return Err(StateMachineError::InvalidEntry);
        }
        self.journal.record_uncertain(
            &entry.intent.idempotency_key,
            reason,
            self.clock.now_ms().map_err(StateMachineError::Clock)?,
        )?;
        crash_injection::after_commit(JournalState::Uncertain, entry.intent.intent_id);
        Ok(IntentResponse::Uncertain {
            intent_id: entry.intent.intent_id,
            reason: reason.to_owned(),
        })
    }
}

fn rejected(intent: &Intent, reason: String) -> Receipt {
    Receipt {
        response: IntentResponse::Rejected {
            intent_id: intent.intent_id,
            reason,
        },
        disposition: ReceiveDisposition::Complete,
    }
}

fn cached_result(entry: &JournalEntry) -> Result<IntentResponse, StateMachineError> {
    if entry.state != JournalState::Result {
        return Err(StateMachineError::InvalidEntry);
    }
    if let Some(error) = &entry.execution_error {
        return Ok(IntentResponse::Failure {
            intent_id: entry.intent.intent_id,
            error: error.clone(),
        });
    }
    let result = entry
        .result
        .clone()
        .ok_or(StateMachineError::InvalidEntry)?;
    if entry.intent.touches_data {
        data_result(entry, result)
    } else {
        Ok(IntentResponse::Result {
            intent_id: entry.intent.intent_id,
            result,
        })
    }
}

fn data_result(entry: &JournalEntry, result: Vec<u8>) -> Result<IntentResponse, StateMachineError> {
    let service = entry
        .intent
        .target
        .strip_prefix("/svc/")
        .ok_or(StateMachineError::InvalidEntry)?;
    let before_image = entry
        .before_image
        .as_deref()
        .ok_or(StateMachineError::InvalidEntry)?;
    let baseline = decode_snapshot_baseline(before_image, service)
        .map_err(|_| StateMachineError::InvalidEntry)?
        .ok_or(StateMachineError::InvalidEntry)?;
    Ok(IntentResponse::DataResult {
        intent_id: entry.intent.intent_id,
        result,
        snapshot_id: baseline.snapshot_id,
    })
}

fn cached_uncertain(entry: &JournalEntry) -> Result<IntentResponse, StateMachineError> {
    if entry.state != JournalState::Uncertain {
        return Err(StateMachineError::InvalidEntry);
    }
    Ok(IntentResponse::Uncertain {
        intent_id: entry.intent.intent_id,
        reason: entry
            .uncertain_reason
            .clone()
            .ok_or(StateMachineError::InvalidEntry)?,
    })
}

/// Summary: state-machine failure without Intent, before-image or result payload disclosure.
/// 状态机失败，不披露 Intent、before-image 或 result 载荷。
#[derive(Debug)]
pub enum StateMachineError {
    /// Durable storage failed. 持久存储失败。
    Journal(JournalError),
    /// Outbound Intent encoding failed. 外发 Intent 编码失败。
    Intent(IntentError),
    /// The acknowledged key no longer has a row. 已确认键不再具有对应行。
    MissingEntry,
    /// A duplicate key identifies different original Intent bytes.
    /// 重复键对应不同的原始 Intent 字节。
    DuplicateKeyConflict,
    /// A row does not satisfy its state invariant. 行不满足状态不变量。
    InvalidEntry,
    /// Injected clock failed. 注入时钟失败。
    Clock(String),
}

impl fmt::Display for StateMachineError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Journal(error) => write!(formatter, "{error}"),
            Self::Intent(error) => write!(formatter, "Intent encoding failed: {error}"),
            Self::MissingEntry => formatter.write_str("acknowledged journal entry is missing"),
            Self::DuplicateKeyConflict => {
                formatter.write_str("idempotency key already belongs to a different Intent")
            }
            Self::InvalidEntry => formatter.write_str("journal entry violates its state invariant"),
            Self::Clock(error) => write!(formatter, "journal clock failed: {error}"),
        }
    }
}

impl Error for StateMachineError {
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        match self {
            Self::Journal(error) => Some(error),
            Self::Intent(error) => Some(error),
            _ => None,
        }
    }
}

impl From<JournalError> for StateMachineError {
    fn from(error: JournalError) -> Self {
        Self::Journal(error)
    }
}

impl From<IntentError> for StateMachineError {
    fn from(error: IntentError) -> Self {
        Self::Intent(error)
    }
}

#[cfg(test)]
mod tests {
    use fouettes_proto::{decode, encode, ExecutionError, Saga, Value};
    use rusqlite::params;
    use tempfile::TempDir;

    use super::*;

    struct FixedClock;

    impl Clock for FixedClock {
        fn now_ms(&self) -> Result<u64, String> {
            Ok(100)
        }
    }

    struct CountingExecutor {
        calls: Cell<usize>,
        result: Vec<u8>,
        should_fail: bool,
    }

    #[async_trait(?Send)]
    impl IntentExecutor for CountingExecutor {
        async fn execute(&self, _intent: &Intent, before_image: &[u8]) -> ResultOutcome {
            assert_eq!(before_image, &[0xa0]);
            self.calls.set(self.calls.get() + 1);
            if self.should_fail {
                return ResultOutcome::Failure {
                    error: ExecutionError {
                        code: "injected_failure".to_owned(),
                        message: "injected executor failure".to_owned(),
                    },
                };
            }
            ResultOutcome::Success {
                output: self.result.clone(),
                data_write_proof: None,
            }
        }
    }

    fn intent() -> Intent {
        Intent {
            intent_id: Ulid::from_bytes([7; 16]),
            goal_id: String::new(),
            fencing_token: 1,
            idempotency_key: "key".to_owned(),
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

    fn idempotent_intent() -> Intent {
        Intent {
            idempotent: true,
            ..intent()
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

    fn machine() -> (
        TempDir,
        StateMachine<EmptyMapBeforeImage, CountingExecutor, FixedClock>,
    ) {
        let directory = tempfile::tempdir().expect("temporary directory");
        let journal = Journal::open(&directory.path().join("agent.db")).expect("journal");
        let machine = StateMachine::new(
            journal,
            EmptyMapBeforeImage,
            CountingExecutor {
                calls: Cell::new(0),
                result: vec![0xa1, 0x61, 0x78, 0x01],
                should_fail: false,
            },
            FixedClock,
        );
        machine.on_lease_grant(1).expect("initial lease");
        (directory, machine)
    }

    fn receive(
        machine: &StateMachine<EmptyMapBeforeImage, CountingExecutor, FixedClock>,
        intent: &Intent,
    ) {
        let receipt = machine.receive(intent).expect("ACK");
        assert_eq!(receipt.disposition, ReceiveDisposition::Advance);
        assert!(matches!(receipt.response, IntentResponse::Ack { .. }));
    }

    #[tokio::test]
    async fn receive_when_received_commit_fails_returns_no_ack() {
        let (_directory, machine) = machine();
        machine
            .journal
            .connection
            .execute(
                "CREATE TRIGGER reject_received BEFORE INSERT ON journal
                 BEGIN SELECT RAISE(ABORT, 'injected durability failure'); END",
                [],
            )
            .expect("failure trigger");
        assert!(machine.receive(&intent()).is_err());
        assert!(machine.journal.scan().expect("scan").is_empty());
    }

    #[tokio::test]
    async fn receive_and_advance_when_commits_succeed_return_ack_then_original_result() {
        let (_directory, machine) = machine();
        receive(&machine, &intent());
        let response = machine.advance("key").await.expect("result");
        assert!(matches!(
            response,
            IntentResponse::Result { result, .. } if result == machine.executor.result
        ));
        assert_eq!(machine.executor.calls.get(), 1);
        assert_eq!(
            machine
                .journal
                .load("key")
                .expect("load")
                .expect("entry")
                .state,
            JournalState::Result
        );
    }

    #[tokio::test]
    async fn advance_when_executor_fails_persists_and_replays_cached_failure() {
        let (_directory, mut machine) = machine();
        machine.executor.should_fail = true;
        receive(&machine, &intent());
        let response = machine.advance("key").await.expect("failure response");
        assert!(matches!(
            response,
            IntentResponse::Failure { error: ExecutionError { ref code, .. }, .. }
                if code == "injected_failure"
        ));
        let entry = machine.journal.load("key").expect("load").expect("entry");
        assert_eq!(entry.state, JournalState::Result);
        assert_eq!(entry.result, None);
        assert_eq!(
            entry.execution_error,
            Some(ExecutionError {
                code: "injected_failure".to_owned(),
                message: "injected executor failure".to_owned(),
            })
        );
        let duplicate = machine.receive(&intent()).expect("cached failure");
        assert_eq!(duplicate.disposition, ReceiveDisposition::Complete);
        assert_eq!(duplicate.response, response);
        assert_eq!(machine.executor.calls.get(), 1);
    }

    #[tokio::test]
    async fn recover_when_result_was_interrupted_reports_cached_bytes_without_reexecution() {
        let (_directory, machine) = machine();
        receive(&machine, &intent());
        machine.advance("key").await.expect("result");
        assert_eq!(machine.executor.calls.get(), 1);
        let recovered = machine.recover().await.expect("recovery");
        assert_eq!(recovered.len(), 1);
        assert_eq!(recovered[0].state, JournalState::Result);
        assert!(matches!(
            &recovered[0].responses[0],
            IntentResponse::Result { result, .. } if result == &machine.executor.result
        ));
        assert_eq!(machine.executor.calls.get(), 1);
    }

    #[tokio::test]
    async fn recover_when_idempotent_executed_was_interrupted_replays_and_caches_result() {
        let (_directory, machine) = machine();
        receive(&machine, &idempotent_intent());
        machine
            .journal
            .record_before_image("key", &[0xa0], 101)
            .expect("before-image");
        machine
            .journal
            .record_executed("key", 102)
            .expect("executed");
        let recovered = machine.recover().await.expect("recovery");
        assert_eq!(machine.executor.calls.get(), 1);
        assert!(matches!(
            &recovered[0].responses[0],
            IntentResponse::Result { result, .. } if result == &machine.executor.result
        ));
        assert_eq!(
            machine
                .journal
                .load("key")
                .expect("load")
                .expect("entry")
                .state,
            JournalState::Result
        );
        machine.recover().await.expect("cached recovery");
        assert_eq!(machine.executor.calls.get(), 1);
    }

    #[tokio::test]
    async fn recover_when_non_idempotent_executed_was_interrupted_persists_uncertain() {
        let (_directory, machine) = machine();
        receive(&machine, &intent());
        machine
            .journal
            .record_before_image("key", &[0xa0], 101)
            .expect("before-image");
        machine
            .journal
            .record_executed("key", 102)
            .expect("executed");
        let recovered = machine.recover().await.expect("recovery");
        assert!(matches!(
            recovered[0].responses[0],
            IntentResponse::Uncertain { .. }
        ));
        assert_eq!(machine.executor.calls.get(), 0);
        assert_eq!(
            machine
                .journal
                .load("key")
                .expect("load")
                .expect("entry")
                .state,
            JournalState::Uncertain
        );
        let repeated = machine.recover().await.expect("repeated recovery");
        assert_eq!(repeated[0].state, JournalState::Uncertain);
        assert!(matches!(
            repeated[0].responses[0],
            IntentResponse::Uncertain { .. }
        ));
        assert_eq!(machine.executor.calls.get(), 0);
    }

    #[tokio::test]
    async fn recover_when_received_was_interrupted_returns_ack_and_completes_once() {
        let (_directory, machine) = machine();
        receive(&machine, &intent());
        let recovered = machine.recover().await.expect("recovery");
        assert_eq!(recovered.len(), 1);
        assert_eq!(recovered[0].responses.len(), 2);
        assert!(matches!(
            recovered[0].responses[0],
            IntentResponse::Ack { .. }
        ));
        assert!(matches!(
            recovered[0].responses[1],
            IntentResponse::Result { .. }
        ));
        assert_eq!(machine.executor.calls.get(), 1);
    }

    #[tokio::test]
    async fn receive_when_duplicate_preexecution_arrives_continues_one_execution() {
        let (_directory, machine) = machine();
        receive(&machine, &intent());
        let duplicate = machine.receive(&intent()).expect("duplicate ACK");
        assert_eq!(duplicate.disposition, ReceiveDisposition::Advance);
        assert!(matches!(duplicate.response, IntentResponse::Ack { .. }));
        machine.advance("key").await.expect("result");
        assert_eq!(machine.executor.calls.get(), 1);
    }

    #[tokio::test]
    async fn receive_when_duplicate_before_image_arrives_continues_one_execution() {
        let (_directory, machine) = machine();
        receive(&machine, &intent());
        machine
            .journal
            .record_before_image("key", &[0xa0], 101)
            .expect("before-image");
        let duplicate = machine.receive(&intent()).expect("duplicate ACK");
        assert_eq!(duplicate.disposition, ReceiveDisposition::Advance);
        assert!(matches!(duplicate.response, IntentResponse::Ack { .. }));
        machine.advance("key").await.expect("result");
        assert_eq!(machine.executor.calls.get(), 1);
    }

    #[tokio::test]
    async fn receive_when_duplicate_interrupted_executed_arrives_resumes_recovery_once() {
        let (_directory, machine) = machine();
        receive(&machine, &idempotent_intent());
        machine
            .journal
            .record_before_image("key", &[0xa0], 101)
            .expect("before-image");
        machine
            .journal
            .record_executed("key", 102)
            .expect("executed");
        let duplicate = machine
            .receive(&idempotent_intent())
            .expect("duplicate ACK");
        assert_eq!(duplicate.disposition, ReceiveDisposition::Advance);
        assert!(matches!(duplicate.response, IntentResponse::Ack { .. }));
        assert_eq!(machine.executor.calls.get(), 0);
        machine.advance("key").await.expect("recovered result");
        assert_eq!(machine.executor.calls.get(), 1);
    }

    #[tokio::test]
    async fn receive_when_duplicate_result_arrives_returns_identical_bytes_without_reexecution() {
        let (_directory, machine) = machine();
        receive(&machine, &intent());
        let first = machine.advance("key").await.expect("first result");
        let duplicate = machine.receive(&intent()).expect("cached result");
        assert_eq!(duplicate.disposition, ReceiveDisposition::Complete);
        assert_eq!(duplicate.response, first);
        assert_eq!(machine.executor.calls.get(), 1);
    }

    #[tokio::test]
    async fn receive_when_duplicate_uncertain_arrives_returns_same_terminal_response() {
        let (_directory, machine) = machine();
        receive(&machine, &intent());
        machine
            .journal
            .record_before_image("key", &[0xa0], 101)
            .expect("before-image");
        machine
            .journal
            .record_executed("key", 102)
            .expect("executed");
        machine.recover().await.expect("uncertain");
        let duplicate = machine.receive(&intent()).expect("cached uncertain");
        assert_eq!(duplicate.disposition, ReceiveDisposition::Complete);
        assert!(matches!(
            duplicate.response,
            IntentResponse::Uncertain { reason, .. } if reason == UNCERTAIN_REASON
        ));
        assert_eq!(machine.executor.calls.get(), 0);
    }

    #[tokio::test]
    async fn receive_when_legacy_duplicate_lacks_optional_field_accepts_same_work() {
        let (_directory, machine) = machine();
        receive(&machine, &intent());
        let legacy = legacy_intent_bytes(&intent());
        machine
            .journal
            .connection
            .execute(
                "UPDATE journal SET intent = ?1 WHERE idempotency_key = 'key'",
                params![legacy],
            )
            .expect("legacy Intent bytes");
        let duplicate = machine.receive(&intent()).expect("legacy duplicate ACK");
        assert_eq!(duplicate.disposition, ReceiveDisposition::Advance);
        assert!(matches!(duplicate.response, IntentResponse::Ack { .. }));
    }

    #[tokio::test]
    async fn receive_when_duplicate_key_has_different_intent_rejects_conflict() {
        let (_directory, machine) = machine();
        receive(&machine, &intent());
        let conflicting = Intent {
            target: "/svc/other".to_owned(),
            ..intent()
        };
        assert!(matches!(
            machine.receive(&conflicting),
            Err(StateMachineError::DuplicateKeyConflict)
        ));
    }

    #[tokio::test]
    async fn receive_when_tokens_are_equal_or_delayed_rejects_without_execution() {
        let (_directory, machine) = machine();
        receive(&machine, &intent());
        for (key, token) in [("equal", 1), ("delayed", 0)] {
            let stale = Intent {
                intent_id: Ulid::from_bytes([8; 16]),
                idempotency_key: key.to_owned(),
                fencing_token: token,
                ..intent()
            };
            let receipt = machine.receive(&stale).expect("rejection response");
            assert_eq!(receipt.disposition, ReceiveDisposition::Complete);
            assert!(matches!(
                receipt.response,
                IntentResponse::Rejected { reason, .. }
                    if reason.contains("fencing token")
            ));
            assert!(machine.journal.load(key).expect("load rejected").is_none());
        }
        assert_eq!(machine.executor.calls.get(), 0);
        machine.advance("key").await.expect("accepted result");
        assert_eq!(machine.executor.calls.get(), 1);
    }

    #[tokio::test]
    async fn drain_when_connection_is_lost_rejects_new_work_and_finishes_received_work() {
        let (_directory, machine) = machine();
        receive(&machine, &intent());
        machine.on_connection_lost();

        let duplicate = machine.receive(&intent()).expect("existing work");
        assert_eq!(duplicate.disposition, ReceiveDisposition::Advance);
        let new_work = Intent {
            intent_id: Ulid::from_bytes([9; 16]),
            idempotency_key: "new".to_owned(),
            fencing_token: 2,
            ..intent()
        };
        let rejection = machine.receive(&new_work).expect("draining rejection");
        assert_eq!(rejection.disposition, ReceiveDisposition::Complete);
        assert!(matches!(
            rejection.response,
            IntentResponse::Rejected { reason, .. } if reason.contains("draining")
        ));
        assert!(machine.journal.load("new").expect("load new").is_none());
        assert!(!machine.link_mode.get().can_retry_saga());

        let drained = machine.drain().await.expect("drain accepted work");
        assert_eq!(drained.len(), 1);
        assert_eq!(drained[0].responses.len(), 2);
        assert!(matches!(
            drained[0].responses[1],
            IntentResponse::Result { .. }
        ));
        assert_eq!(machine.executor.calls.get(), 1);
        assert!(machine.drain().await.expect("terminal drain").is_empty());
        assert_eq!(machine.executor.calls.get(), 1);
    }

    #[tokio::test]
    async fn receive_when_reconnected_uses_hub_epoch_without_regressing_to_old_work() {
        let (_directory, machine) = machine();
        receive(&machine, &intent());
        machine.on_connection_lost();
        machine.on_lease_grant(2).expect("reconnect grant");

        let delayed = Intent {
            intent_id: Ulid::from_bytes([10; 16]),
            idempotency_key: "delayed".to_owned(),
            fencing_token: 1,
            ..intent()
        };
        assert!(matches!(
            machine
                .receive(&delayed)
                .expect("delayed rejection")
                .response,
            IntentResponse::Rejected { .. }
        ));
        let current = Intent {
            intent_id: Ulid::from_bytes([11; 16]),
            idempotency_key: "current".to_owned(),
            fencing_token: 2,
            ..intent()
        };
        receive(&machine, &current);
        assert_eq!(machine.journal.fencing_epoch().expect("epoch"), 2);
        let equal = Intent {
            intent_id: Ulid::from_bytes([12; 16]),
            idempotency_key: "equal".to_owned(),
            fencing_token: 2,
            ..intent()
        };
        assert!(matches!(
            machine.receive(&equal).expect("equal rejection").response,
            IntentResponse::Rejected { .. }
        ));
    }
}
