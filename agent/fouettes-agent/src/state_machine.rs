//! Durable Intent execution and startup recovery orchestration.
//! 持久 Intent 执行与启动恢复编排。

use std::error::Error;
use std::fmt;
use std::time::{SystemTime, UNIX_EPOCH};

use fouettes_agent_core::journal::{JournalState, RecoveryAction};
use fouettes_proto::{Intent, IntentResponse, Ulid};
use tracing::info;

use crate::crash_injection;
use crate::journal::{Journal, JournalEntry, JournalError};

/// Summary: captures deterministic before-image bytes before execution.
/// 在执行前捕获确定性的 before-image 字节。
/// Side effects: implementations may read current state; snapshot IO is delegated to the P23 hook.
/// 副作用：实现可读取当前状态；快照 IO 委托给 P23 钩子。
pub trait BeforeImageCapture {
    /// Summary: captures one Intent's before-image without executing it.
    /// 捕获一个 Intent 的 before-image，但不执行该 Intent。
    fn capture(&self, intent: &Intent) -> Result<Vec<u8>, String>;
}

/// Summary: executes an Intent only after its before-image is durable.
/// 仅在 before-image 持久化后执行 Intent。
pub trait IntentExecutor {
    /// Summary: returns original result CBOR bytes for one execution attempt.
    /// 返回一次执行尝试的原始结果 CBOR 字节。
    fn execute(&self, intent: &Intent, before_image: &[u8]) -> Result<Vec<u8>, String>;
}

/// Summary: resolves an interrupted executed row without implicit replay.
/// 判定中断的 executed 行，不隐式重放。
pub trait ExecutedRecovery {
    /// Summary: returns only an existing-protocol response for the unknown outcome.
    /// 对未知执行结果仅返回现有协议响应。
    fn recover(&self, intent: &Intent) -> IntentResponse;
}

/// Summary: injects Unix milliseconds into journal transitions.
/// 向 journal 状态迁移注入 Unix 毫秒时间。
pub trait Clock {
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

/// Summary: P17 deterministic before-image stub containing an empty CBOR map.
/// P17 确定性 before-image 桩，内容为空 CBOR map。
pub struct EmptyMapBeforeImage;

impl BeforeImageCapture for EmptyMapBeforeImage {
    fn capture(&self, _intent: &Intent) -> Result<Vec<u8>, String> {
        Ok(vec![0xa0])
    }
}

/// Summary: P17 executor stub returning an empty CBOR map without external effects.
/// P17 executor 桩，返回空 CBOR map，不产生外部副作用。
pub struct EmptyMapExecutor;

impl IntentExecutor for EmptyMapExecutor {
    fn execute(&self, _intent: &Intent, _before_image: &[u8]) -> Result<Vec<u8>, String> {
        Ok(vec![0xa0])
    }
}

/// Summary: conservative P17 stub that never replays an executed interruption.
/// 保守的 P17 桩，绝不重放 executed 中断。
pub struct UncertainExecutedRecovery;

impl ExecutedRecovery for UncertainExecutedRecovery {
    fn recover(&self, intent: &Intent) -> IntentResponse {
        IntentResponse::Uncertain {
            intent_id: intent.intent_id,
            reason: "executed outcome awaits idempotency resolution".to_owned(),
        }
    }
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
pub struct StateMachine<B, E, R, C> {
    journal: Journal,
    before_images: B,
    executor: E,
    executed_recovery: R,
    clock: C,
}

/// Summary: concrete production state machine with the P17 execution stubs.
/// 使用 P17 执行桩的具体生产状态机。
pub type AgentStateMachine =
    StateMachine<EmptyMapBeforeImage, EmptyMapExecutor, UncertainExecutedRecovery, SystemClock>;

impl<B, E, R, C> StateMachine<B, E, R, C>
where
    B: BeforeImageCapture,
    E: IntentExecutor,
    R: ExecutedRecovery,
    C: Clock,
{
    /// Summary: constructs a state machine over an initialized Agent-local journal.
    /// 在已初始化的 Agent 本地 journal 上构造状态机。
    pub fn new(
        journal: Journal,
        before_images: B,
        executor: E,
        executed_recovery: R,
        clock: C,
    ) -> Self {
        Self {
            journal,
            before_images,
            executor,
            executed_recovery,
            clock,
        }
    }

    /// Summary: durably records `received` and only then returns an ACK.
    /// 持久记录 `received`，成功后才返回 ACK。
    /// Errors: any persistence or clock failure returns no response.
    /// 任何持久化或时钟失败均不返回响应。
    pub fn receive(&self, intent: &Intent) -> Result<IntentResponse, StateMachineError> {
        self.journal.insert_received(
            intent,
            self.clock.now_ms().map_err(StateMachineError::Clock)?,
        )?;
        crash_injection::after_commit(JournalState::Received, intent.intent_id);
        Ok(IntentResponse::Ack {
            intent_id: intent.intent_id,
        })
    }

    /// Summary: advances one acknowledged row through result persistence.
    /// 将一条已确认行推进至 result 持久化。
    /// Returns: original result bytes, ready to send over the existing response channel.
    /// 返回原始结果字节，可通过现有响应通道发送。
    pub fn advance(&self, idempotency_key: &str) -> Result<IntentResponse, StateMachineError> {
        let entry = self
            .journal
            .load(idempotency_key)?
            .ok_or(StateMachineError::MissingEntry)?;
        self.advance_entry(entry)
    }

    /// Summary: scans all rows and applies the state-specific recovery decision.
    /// 扫描所有行并应用按状态区分的恢复决策。
    /// Invariants: executed rows are never directly replayed; result rows never invoke the executor.
    /// executed 行绝不直接重放；result 行绝不调用 executor。
    pub fn recover(&self) -> Result<Vec<RecoveredWork>, StateMachineError> {
        let mut recovered = Vec::new();
        for entry in self.journal.scan()? {
            let state = entry.state;
            let intent_id = entry.intent.intent_id;
            let responses = match state.recovery_action() {
                RecoveryAction::Resume => {
                    let mut responses = Vec::with_capacity(2);
                    if state == JournalState::Received {
                        responses.push(IntentResponse::Ack { intent_id });
                    }
                    responses.push(self.advance_entry(entry)?);
                    responses
                }
                RecoveryAction::ResolveExecuted => {
                    vec![self.executed_recovery.recover(&entry.intent)]
                }
                RecoveryAction::ReportCachedResult => vec![IntentResponse::Result {
                    intent_id,
                    result: entry.result.ok_or(StateMachineError::InvalidEntry)?,
                }],
            };
            recovered.push(RecoveredWork {
                intent_id,
                state,
                responses,
            });
        }
        Ok(recovered)
    }

    fn advance_entry(&self, mut entry: JournalEntry) -> Result<IntentResponse, StateMachineError> {
        let intent_id = entry.intent.intent_id;
        if entry.state == JournalState::Received {
            let before_image = self
                .before_images
                .capture(&entry.intent)
                .map_err(StateMachineError::BeforeImage)?;
            self.journal.record_before_image(
                &entry.intent.idempotency_key,
                &before_image,
                self.clock.now_ms().map_err(StateMachineError::Clock)?,
            )?;
            entry.before_image = Some(before_image);
            entry.state = JournalState::BeforeImage;
            crash_injection::after_commit(JournalState::BeforeImage, intent_id);
        }
        if entry.state != JournalState::BeforeImage {
            return Err(StateMachineError::InvalidEntry);
        }
        let before_image = entry
            .before_image
            .as_deref()
            .ok_or(StateMachineError::InvalidEntry)?;
        let result = self
            .executor
            .execute(&entry.intent, before_image)
            .map_err(StateMachineError::Execution)?;
        info!(event = "agent.executor.completed", %intent_id);
        self.journal.record_executed(
            &entry.intent.idempotency_key,
            self.clock.now_ms().map_err(StateMachineError::Clock)?,
        )?;
        crash_injection::after_commit(JournalState::Executed, intent_id);
        self.journal.record_result(
            &entry.intent.idempotency_key,
            &result,
            self.clock.now_ms().map_err(StateMachineError::Clock)?,
        )?;
        crash_injection::after_commit(JournalState::Result, intent_id);
        Ok(IntentResponse::Result { intent_id, result })
    }
}

/// Summary: state-machine failure without Intent, before-image or result payload disclosure.
/// 状态机失败，不披露 Intent、before-image 或 result 载荷。
#[derive(Debug)]
pub enum StateMachineError {
    /// Durable storage failed. 持久存储失败。
    Journal(JournalError),
    /// The acknowledged key no longer has a row. 已确认键不再具有对应行。
    MissingEntry,
    /// A row does not satisfy its state invariant. 行不满足状态不变量。
    InvalidEntry,
    /// Before-image capture failed before execution. 执行前 before-image 捕获失败。
    BeforeImage(String),
    /// Executor failed before an executed transition. executed 迁移前 executor 失败。
    Execution(String),
    /// Injected clock failed. 注入时钟失败。
    Clock(String),
}

impl fmt::Display for StateMachineError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Journal(error) => write!(formatter, "{error}"),
            Self::MissingEntry => formatter.write_str("acknowledged journal entry is missing"),
            Self::InvalidEntry => formatter.write_str("journal entry violates its state invariant"),
            Self::BeforeImage(error) => write!(formatter, "before-image capture failed: {error}"),
            Self::Execution(error) => write!(formatter, "Intent execution failed: {error}"),
            Self::Clock(error) => write!(formatter, "journal clock failed: {error}"),
        }
    }
}

impl Error for StateMachineError {
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        match self {
            Self::Journal(error) => Some(error),
            _ => None,
        }
    }
}

impl From<JournalError> for StateMachineError {
    fn from(error: JournalError) -> Self {
        Self::Journal(error)
    }
}

#[cfg(test)]
mod tests {
    use std::cell::Cell;

    use fouettes_proto::Saga;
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
    }

    impl IntentExecutor for CountingExecutor {
        fn execute(&self, _intent: &Intent, before_image: &[u8]) -> Result<Vec<u8>, String> {
            assert_eq!(before_image, &[0xa0]);
            self.calls.set(self.calls.get() + 1);
            Ok(self.result.clone())
        }
    }

    fn intent() -> Intent {
        Intent {
            intent_id: Ulid::from_bytes([7; 16]),
            goal_id: String::new(),
            fencing_token: 1,
            idempotency_key: "key".to_owned(),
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

    fn machine() -> (
        TempDir,
        StateMachine<EmptyMapBeforeImage, CountingExecutor, UncertainExecutedRecovery, FixedClock>,
    ) {
        let directory = tempfile::tempdir().expect("temporary directory");
        let journal = Journal::open(&directory.path().join("agent.db")).expect("journal");
        let machine = StateMachine::new(
            journal,
            EmptyMapBeforeImage,
            CountingExecutor {
                calls: Cell::new(0),
                result: vec![0xa1, 0x61, 0x78, 0x01],
            },
            UncertainExecutedRecovery,
            FixedClock,
        );
        (directory, machine)
    }

    #[test]
    fn receive_when_received_commit_fails_returns_no_ack() {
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

    #[test]
    fn receive_and_advance_when_commits_succeed_return_ack_then_original_result() {
        let (_directory, machine) = machine();
        assert!(matches!(
            machine.receive(&intent()).expect("ACK"),
            IntentResponse::Ack { .. }
        ));
        let response = machine.advance("key").expect("result");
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

    #[test]
    fn recover_when_result_was_interrupted_reports_cached_bytes_without_reexecution() {
        let (_directory, machine) = machine();
        machine.receive(&intent()).expect("ACK");
        machine.advance("key").expect("result");
        assert_eq!(machine.executor.calls.get(), 1);
        let recovered = machine.recover().expect("recovery");
        assert_eq!(recovered.len(), 1);
        assert_eq!(recovered[0].state, JournalState::Result);
        assert!(matches!(
            &recovered[0].responses[0],
            IntentResponse::Result { result, .. } if result == &machine.executor.result
        ));
        assert_eq!(machine.executor.calls.get(), 1);
    }

    #[test]
    fn recover_when_executed_was_interrupted_uses_stub_without_reexecution() {
        let (_directory, machine) = machine();
        machine.receive(&intent()).expect("ACK");
        machine
            .journal
            .record_before_image("key", &[0xa0], 101)
            .expect("before-image");
        machine
            .journal
            .record_executed("key", 102)
            .expect("executed");
        let recovered = machine.recover().expect("recovery");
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
            JournalState::Executed
        );
    }

    #[test]
    fn recover_when_received_was_interrupted_returns_ack_and_completes_once() {
        let (_directory, machine) = machine();
        machine.receive(&intent()).expect("ACK");
        let recovered = machine.recover().expect("recovery");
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
}
