use std::cell::{Cell, RefCell};
use std::fs;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use fouettes_agent_core::journal::JournalState;
use fouettes_config::{ExecutorConfig, ExecutorLaunch, SandboxConfig};
use fouettes_proto::{decode, encode, ExecutionError, Intent, IntentResponse, Saga, Ulid, Value};
use tempfile::TempDir;

use super::service_stop::ServiceRunner;
use super::*;
use crate::state_machine::{EmptyMapBeforeImage, ReceiveDisposition, StateMachine};

const SNAPSHOT_ID: &str = "01ARZ3NDEKTSV4RRFFQ69G5FAV";

struct FixedClock;

impl Clock for FixedClock {
    fn now_ms(&self) -> Result<u64, String> {
        Ok(100)
    }
}

#[derive(Clone)]
struct FakeServices {
    calls: Rc<RefCell<Vec<String>>>,
    fail_start: Rc<Cell<bool>>,
}

impl FakeServices {
    fn new() -> Self {
        Self {
            calls: Rc::new(RefCell::new(Vec::new())),
            fail_start: Rc::new(Cell::new(false)),
        }
    }
}

#[async_trait(?Send)]
impl ServiceRunner for FakeServices {
    async fn run(&self, action: &'static str, unit: &str) -> Result<(), ExecutionError> {
        self.calls.borrow_mut().push(format!("{action}:{unit}"));
        if unit == "missing.service" {
            return Err(failure("service_not_found", "injected missing service"));
        }
        if unit == "timeout.service" {
            return Err(failure("service_control_timeout", "injected timeout"));
        }
        if action == "start" && self.fail_start.get() {
            return Err(failure("service_control_failed", "injected start failure"));
        }
        Ok(())
    }
}

struct Harness {
    directory: TempDir,
    journal_path: PathBuf,
    machine: StateMachine<EmptyMapBeforeImage, BuiltinDispatcher<FakeServices>, FixedClock>,
    services: FakeServices,
}

fn harness() -> Harness {
    let directory = tempfile::tempdir().expect("temporary directory");
    let journal_path = directory.path().join("agent.db");
    let journal = Journal::open(&journal_path).expect("state journal");
    let builtin_journal = Journal::open(&journal_path).expect("builtin journal");
    let services = FakeServices::new();
    let dispatcher = BuiltinDispatcher::with_runner(
        builtin_journal,
        ExecutorSupervisor::idle(),
        services.clone(),
        directory.path().join("quarantine"),
        Arc::new(FixedClock),
    );
    let machine = StateMachine::new(journal, EmptyMapBeforeImage, dispatcher, FixedClock);
    machine.on_lease_grant(1).expect("initial lease");
    Harness {
        directory,
        journal_path,
        machine,
        services,
    }
}

fn empty_args() -> Vec<u8> {
    encode(&Value::Map(Vec::new()))
}

fn args(fields: &[(&str, &str)]) -> Vec<u8> {
    encode(&Value::Map(
        fields
            .iter()
            .map(|(name, value)| {
                (
                    Value::Text((*name).to_owned()),
                    Value::Text((*value).to_owned()),
                )
            })
            .collect(),
    ))
}

fn intent(verb: &str, key: &str, token: u64, target: &str, arguments: Vec<u8>) -> Intent {
    Intent {
        intent_id: Ulid::from_bytes([7; 16]),
        goal_id: String::new(),
        fencing_token: token,
        idempotency_key: key.to_owned(),
        idempotent: true,
        touches_data: false,
        verb: verb.to_owned(),
        target: target.to_owned(),
        args: arguments,
        deadline: 100,
        saga: Saga {
            step: 0,
            compensation: vec!["service-start".to_owned()],
        },
    }
}

async fn execute(harness: &Harness, work: &Intent) -> IntentResponse {
    let receipt = harness.machine.receive(work).expect("receipt");
    assert_eq!(receipt.disposition, ReceiveDisposition::Advance);
    assert!(matches!(receipt.response, IntentResponse::Ack { .. }));
    harness
        .machine
        .advance(&work.idempotency_key)
        .await
        .expect("terminal response")
}

fn journal_entry(harness: &Harness, key: &str) -> crate::journal::JournalEntry {
    Journal::open(&harness.journal_path)
        .expect("open verification journal")
        .load(key)
        .expect("load journal")
        .expect("journal entry")
}

fn assert_success(harness: &Harness, work: &Intent, response: &IntentResponse) {
    assert!(matches!(response, IntentResponse::Result { .. }));
    let entry = journal_entry(harness, &work.idempotency_key);
    assert_eq!(entry.state, JournalState::Result);
    assert_eq!(entry.execution_error, None);
    let duplicate = harness.machine.receive(work).expect("cached response");
    assert_eq!(duplicate.disposition, ReceiveDisposition::Complete);
    assert_eq!(&duplicate.response, response);
}

fn assert_failure(harness: &Harness, work: &Intent, response: &IntentResponse, code: &str) {
    assert!(matches!(
        response,
        IntentResponse::Failure { error: ExecutionError { code: actual, .. }, .. } if actual == code
    ));
    let entry = journal_entry(harness, &work.idempotency_key);
    assert_eq!(entry.state, JournalState::Result);
    assert_eq!(
        entry
            .execution_error
            .as_ref()
            .map(|error| error.code.as_str()),
        Some(code)
    );
    let duplicate = harness.machine.receive(work).expect("cached failure");
    assert_eq!(&duplicate.response, response);
}

fn write_snapshot(harness: &Harness, contents: &[u8]) {
    let directory = harness.directory.path().join("quarantine/snapshots/web");
    fs::create_dir_all(&directory).expect("snapshot directory");
    fs::write(directory.join(format!("{SNAPSHOT_ID}.db")), contents).expect("snapshot");
}

fn snapshot_args() -> Vec<u8> {
    args(&[("service", "web"), ("snapshot_id", SNAPSHOT_ID)])
}

fn replace_args() -> Vec<u8> {
    args(&[
        ("unit", "web.service"),
        ("service", "web"),
        ("snapshot_id", SNAPSHOT_ID),
    ])
}

#[test]
fn builtins_when_table_is_read_contains_exactly_five_idempotent_names() {
    assert_eq!(
        BUILTINS
            .iter()
            .map(|capability| capability.name)
            .collect::<Vec<_>>(),
        [
            "config-restore",
            "service-stop",
            "service-start",
            "quarantine-restore",
            "snapshot-replace"
        ]
    );
    assert!(BUILTINS.iter().all(|capability| capability.is_idempotent));
}

#[tokio::test]
async fn config_restore_when_source_exists_atomically_restores_and_journals() {
    let harness = harness();
    let target = harness.directory.path().join("service.conf");
    fs::write(&target, "current").expect("current config");
    let source = intent(
        "config-write",
        "source",
        1,
        target.to_str().expect("UTF-8"),
        empty_args(),
    );
    let journal = Journal::open(&harness.journal_path).expect("source journal");
    journal
        .insert_received(&source, 1)
        .expect("source received");
    journal
        .record_before_image("source", b"original", 2)
        .expect("source image");
    let work = intent(
        "config-restore",
        "restore",
        2,
        target.to_str().expect("UTF-8"),
        args(&[("source_key", "source")]),
    );
    let response = execute(&harness, &work).await;
    assert_success(&harness, &work, &response);
    assert_eq!(fs::read(target).expect("restored config"), b"original");
}

#[tokio::test]
async fn config_restore_when_source_is_missing_records_failure_without_writing() {
    let harness = harness();
    let target = harness.directory.path().join("service.conf");
    fs::write(&target, "current").expect("current config");
    let work = intent(
        "config-restore",
        "restore",
        1,
        target.to_str().expect("UTF-8"),
        args(&[("source_key", "missing")]),
    );
    let response = execute(&harness, &work).await;
    assert_failure(&harness, &work, &response, "before_image_not_found");
    assert_eq!(fs::read(target).expect("unchanged config"), b"current");
}

#[tokio::test]
async fn service_stop_when_service_exists_records_result_and_cached_replay() {
    let harness = harness();
    let work = intent("service-stop", "stop", 1, "web.service", empty_args());
    let response = execute(&harness, &work).await;
    assert_success(&harness, &work, &response);
    assert_eq!(
        harness.services.calls.borrow().as_slice(),
        ["stop:web.service"]
    );
}

#[tokio::test]
async fn service_stop_when_service_is_missing_or_times_out_records_failure() {
    for (unit, key, code) in [
        ("missing.service", "missing", "service_not_found"),
        ("timeout.service", "timeout", "service_control_timeout"),
    ] {
        let harness = harness();
        let work = intent("service-stop", key, 1, unit, empty_args());
        let response = execute(&harness, &work).await;
        assert_failure(&harness, &work, &response, code);
    }
}

#[tokio::test]
async fn service_start_when_service_exists_records_result_and_cached_replay() {
    let harness = harness();
    let work = intent("service-start", "start", 1, "web.service", empty_args());
    let response = execute(&harness, &work).await;
    assert_success(&harness, &work, &response);
    assert_eq!(
        harness.services.calls.borrow().as_slice(),
        ["start:web.service"]
    );
}

#[tokio::test]
async fn service_start_when_service_is_missing_records_failure() {
    let harness = harness();
    let work = intent("service-start", "start", 1, "missing.service", empty_args());
    let response = execute(&harness, &work).await;
    assert_failure(&harness, &work, &response, "service_not_found");
}

#[tokio::test]
async fn quarantine_restore_when_snapshot_exists_replaces_target_and_journals() {
    let harness = harness();
    write_snapshot(&harness, b"database");
    let target = harness.directory.path().join("service.db");
    fs::write(&target, b"current").expect("current database");
    let work = intent(
        "quarantine-restore",
        "restore",
        1,
        target.to_str().expect("UTF-8"),
        snapshot_args(),
    );
    let response = execute(&harness, &work).await;
    assert_success(&harness, &work, &response);
    assert_eq!(fs::read(target).expect("restored database"), b"database");
}

#[tokio::test]
async fn quarantine_restore_when_snapshot_is_missing_preserves_target() {
    let harness = harness();
    let target = harness.directory.path().join("service.db");
    fs::write(&target, b"current").expect("current database");
    let work = intent(
        "quarantine-restore",
        "restore",
        1,
        target.to_str().expect("UTF-8"),
        snapshot_args(),
    );
    let response = execute(&harness, &work).await;
    assert_failure(&harness, &work, &response, "snapshot_not_found");
    assert_eq!(fs::read(target).expect("unchanged database"), b"current");
}

#[tokio::test]
async fn snapshot_replace_when_snapshot_exists_stops_replaces_starts_and_journals() {
    let harness = harness();
    write_snapshot(&harness, b"database");
    let target = harness.directory.path().join("service.db");
    fs::write(&target, b"current").expect("current database");
    let work = intent(
        "snapshot-replace",
        "replace",
        1,
        target.to_str().expect("UTF-8"),
        replace_args(),
    );
    let response = execute(&harness, &work).await;
    assert_success(&harness, &work, &response);
    let IntentResponse::Result { result, .. } = &response else {
        panic!("snapshot replacement must return result bytes");
    };
    assert_eq!(
        decode(result).expect("decode downtime result"),
        Value::Map(vec![(
            Value::Text("downtime_ms".to_owned()),
            Value::Uint(0),
        )])
    );
    assert_eq!(fs::read(target).expect("restored database"), b"database");
    assert_eq!(
        harness.services.calls.borrow().as_slice(),
        ["stop:web.service", "start:web.service"]
    );
}

#[tokio::test]
async fn snapshot_replace_when_snapshot_is_missing_never_stops_service() {
    let harness = harness();
    let target = harness.directory.path().join("service.db");
    let work = intent(
        "snapshot-replace",
        "replace",
        1,
        target.to_str().expect("UTF-8"),
        replace_args(),
    );
    let response = execute(&harness, &work).await;
    assert_failure(&harness, &work, &response, "snapshot_not_found");
    assert!(harness.services.calls.borrow().is_empty());
}

#[tokio::test]
async fn snapshot_replace_when_replacement_fails_attempts_start_and_records_failure() {
    let harness = harness();
    write_snapshot(&harness, b"database");
    let target = harness.directory.path().join("missing/service.db");
    let work = intent(
        "snapshot-replace",
        "replace",
        1,
        target.to_str().expect("UTF-8"),
        replace_args(),
    );
    let response = execute(&harness, &work).await;
    assert_failure(&harness, &work, &response, "snapshot_replace_failed");
    assert_eq!(
        harness.services.calls.borrow().as_slice(),
        ["stop:web.service", "start:web.service"]
    );
}

#[tokio::test]
async fn builtin_when_idempotency_metadata_is_false_is_rejected_without_journal() {
    let harness = harness();
    let mut work = intent("service-stop", "stop", 1, "web.service", empty_args());
    work.idempotent = false;
    let receipt = harness.machine.receive(&work).expect("rejection");
    assert_eq!(receipt.disposition, ReceiveDisposition::Complete);
    assert!(matches!(receipt.response, IntentResponse::Rejected { .. }));
    assert!(Journal::open(&harness.journal_path)
        .expect("journal")
        .load("stop")
        .expect("load")
        .is_none());
}

#[tokio::test]
async fn executor_registration_when_verb_is_builtin_is_rejected_before_launch() {
    for capability in BUILTINS {
        let config = ExecutorConfig {
            launches: vec![ExecutorLaunch {
                name: "conflict".to_owned(),
                program: Path::new("/unused").to_path_buf(),
                args: Vec::new(),
                verbs: vec![capability.name.to_owned()],
            }],
            handshake_timeout: Duration::from_secs(1),
            health_timeout: Duration::from_secs(1),
            termination_grace: Duration::from_secs(1),
            restart_initial: Duration::from_secs(1),
            restart_max: Duration::from_secs(1),
            max_restarts: 1,
            sandbox: SandboxConfig::default(),
        };
        let (events, _receiver) = tokio::sync::mpsc::unbounded_channel();
        assert!(ExecutorSupervisor::start(&config, events).is_err());
    }
}
