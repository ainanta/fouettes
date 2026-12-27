use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

use fouettes_proto::{Intent, Saga, Ulid, Value};
use rusqlite::{params, Connection};
use serde_json::Value as JsonValue;
use tempfile::TempDir;

const GOAL_ID: &str = "01ARZ3NDEKTSV4RRFFQ69G5FAV";
const HOT_WINDOW_MS: i64 = 604_800_000;

type AuditRow = (
    i64,
    String,
    String,
    String,
    String,
    i64,
    Vec<u8>,
    Option<Vec<u8>>,
    String,
    Option<String>,
);

fn run(database_path: &Path, args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_fouettes"))
        .args(args)
        .env("FOUETTES_HUB_DB_PATH", database_path)
        .output()
        .expect("run fouettes")
}

#[test]
fn goal_show_when_goal_is_cold_and_namespace_empty_renders_complete_chain() {
    let (_temp, database_path, intent_ids) = seed_complete_cold_goal();
    let before = audit_snapshot(&database_path);
    let connection = Connection::open(&database_path).expect("open seeded store");
    let hot_rows: i64 = connection
        .query_row(
            "SELECT COUNT(*) FROM goals WHERE id = ?1 AND (finished_at IS NULL OR finished_at > ?2)",
            params![GOAL_ID, 60 + HOT_WINDOW_MS],
            |row| row.get(0),
        )
        .expect("query hot projection boundary");
    assert_eq!(hot_rows, 0);
    drop(connection);

    let human = run(&database_path, &["goal", "show", GOAL_ID]);
    assert!(human.status.success(), "{}", stderr(&human));
    assert!(human.stderr.is_empty());
    let human = stdout(&human);
    for expected in [
        "Spec:",
        "Terminal result:",
        "Budget:",
        "actions: consumed=2 settled=2 in_flight=0 max=8",
        "compensation: consumed=2 settled=2 in_flight=0 max=8",
        "Locks:",
        "state: released",
        "Approval gate:",
        "status: completed",
        "Intents:",
        "[0] action",
        "[1] probe",
        "[2] compensation",
        "criterion_index=0",
        "outcome: status=failure",
        "human_approval_required",
        "Timeline:",
        "goal.accepted",
        "goal.rollback_approved",
        "goal.lock_reconciled",
        "goal.finished",
        "qid_type=128 qid_version=1",
        "verb=null",
        "failed-rolled-back",
    ] {
        assert!(
            human.contains(expected),
            "missing {expected:?} in:\n{human}"
        );
    }
    assert_eq!(audit_snapshot(&database_path), before);

    let machine = run(&database_path, &["goal", "show", GOAL_ID, "--json"]);
    assert!(machine.status.success(), "{}", stderr(&machine));
    assert!(machine.stderr.is_empty());
    let report: JsonValue = serde_json::from_slice(&machine.stdout).expect("valid JSON report");
    assert_eq!(report["schema_version"], 1);
    assert_eq!(report["goal_id"], GOAL_ID);
    assert_eq!(report["spec"]["goal"], "deploy");
    assert_eq!(report["spec"]["target"]["svc"], "web");
    assert_eq!(report["result"]["state"], "failed-rolled-back");
    assert_eq!(report["budget"]["actions_consumed"], 2);
    assert_eq!(report["budget"]["actions_settled"], 2);
    assert_eq!(report["budget"]["compensation_consumed"], 2);
    assert_eq!(report["budget"]["compensation_settled"], 2);
    assert_eq!(report["locks"]["target"]["service"], "web");
    assert_eq!(report["locks"]["state"], "released");
    assert_eq!(
        report["locks"]["reconciliation_events"][0]["detail"]["operation"],
        "release"
    );
    assert_eq!(report["approval"]["status"], "completed");
    assert_eq!(report["approval"]["original_intent_id"], intent_ids[2]);
    assert_eq!(report["approval"]["continuation_intent_id"], intent_ids[3]);

    let timeline = report["timeline"].as_array().expect("audit timeline");
    assert_eq!(timeline[0]["qid_type"], 128);
    assert_eq!(timeline[0]["qid_version"], 1);
    assert_eq!(timeline[0]["verb"], JsonValue::Null);
    assert_eq!(timeline[0]["args_hash"], "11".repeat(32));
    assert_eq!(timeline[0]["result_hash"], JsonValue::Null);
    assert_eq!(timeline[6]["result_hash"], "22".repeat(32));

    let intents = report["intents"].as_array().expect("Intent array");
    assert_eq!(intents.len(), 4);
    assert_eq!(intents[0]["role"], "action");
    assert_eq!(intents[0]["verb"], "config-apply");
    assert_eq!(intents[0]["outcome"]["status"], "result");
    assert_eq!(intents[0]["outcome"]["result"]["$hex"], "");
    assert_eq!(intents[0]["budget_settlement"]["settlement"], "result");
    assert_eq!(intents[1]["role"], "probe");
    assert_eq!(intents[1]["criterion_index"], 0);
    assert_eq!(intents[1]["outcome"]["status"], "failure");
    assert_eq!(intents[2]["role"], "compensation");
    assert_eq!(intents[2]["source_intent_id"], intent_ids[0]);
    assert_eq!(intents[2]["outcome"]["status"], "failure");
    assert!(intents[2]["outcome"]["reason"]
        .as_str()
        .expect("failure reason")
        .contains("human_approval_required"));
    assert_eq!(intents[3]["role"], "compensation");
    assert_eq!(intents[3]["outcome"]["status"], "result");
    assert_eq!(intents[3]["outcome"]["result"]["restored"], true);

    let actions: Vec<&str> = report["timeline"]
        .as_array()
        .expect("audit timeline")
        .iter()
        .map(|entry| entry["action"].as_str().expect("audit action"))
        .collect();
    assert_eq!(
        actions,
        [
            "goal.accepted",
            "goal.status_changed",
            "goal.status_changed",
            "goal.rollback_approved",
            "goal.status_changed",
            "goal.lock_reconciled",
            "goal.finished",
        ]
    );
    assert_eq!(audit_snapshot(&database_path), before);
}

#[test]
fn goal_show_when_goal_is_unknown_or_store_is_missing_fails_without_creating_data() {
    let temp = TempDir::new().expect("temporary directory");
    let database_path = temp.path().join("hub.db");
    let connection = Connection::open(&database_path).expect("open store");
    migrate(&connection);

    let unknown = run(&database_path, &["goal", "show", GOAL_ID]);
    assert_eq!(unknown.status.code(), Some(1));
    assert!(unknown.stdout.is_empty());
    assert!(stderr(&unknown).contains("goal not found"));
    drop(connection);

    let missing_path = temp.path().join("missing.db");
    let missing = run(&missing_path, &["goal", "show", GOAL_ID]);
    assert_eq!(missing.status.code(), Some(1));
    assert!(missing.stdout.is_empty());
    assert!(stderr(&missing).contains("could not read hub store"));
    assert!(!missing_path.exists());
}

#[test]
fn goal_show_when_arguments_are_invalid_returns_usage_error() {
    let temp = TempDir::new().expect("temporary directory");
    let path = temp.path().join("unused.db");
    for args in [
        &["goal"][..],
        &["goal", "show"][..],
        &["goal", "unknown", GOAL_ID][..],
        &["goal", "show", "--json"][..],
        &["goal", "show", GOAL_ID, "--json", "extra"][..],
        &["goal", "show", "not-a-ulid"][..],
    ] {
        let output = run(&path, args);
        assert_eq!(output.status.code(), Some(2), "arguments: {args:?}");
        assert!(output.stdout.is_empty());
    }
    assert!(!path.exists());
}

fn seed_complete_cold_goal() -> (TempDir, PathBuf, [String; 4]) {
    let temp = TempDir::new().expect("temporary directory");
    let database_path = temp.path().join("hub.db");
    let connection = Connection::open(&database_path).expect("open store");
    migrate(&connection);
    let ids = [
        Ulid::from_bytes([1; 16]),
        Ulid::from_bytes([2; 16]),
        Ulid::from_bytes([3; 16]),
        Ulid::from_bytes([4; 16]),
    ];
    let intent_ids = ids.map(|id| id.to_string());
    let spec = cbor_map(vec![
        ("goal", Value::Text("deploy".to_owned())),
        (
            "target",
            Value::Map(vec![text_entry("svc", Value::Text("web".to_owned()))]),
        ),
        (
            "actions",
            Value::Array(vec![Value::Text("config-apply".to_owned())]),
        ),
        ("rollback", Value::Text("rollback".to_owned())),
    ]);
    let result = cbor_map(vec![
        (
            "reason",
            Value::Text("probe_failed_and_compensated".to_owned()),
        ),
        ("state", Value::Text("failed-rolled-back".to_owned())),
    ]);
    connection
        .execute(
            "INSERT INTO goals (id, actor, goal_kind, target_service, target_node, manifest_cbor, manifest_hash, status, created_at, finished_at, result) VALUES (?1, 'operations-fingerprint', 'deploy', 'web', 'web', ?2, ?3, 'failed-rolled-back', 0, 60, ?4)",
            params![GOAL_ID, spec, "11".repeat(32), result],
        )
        .expect("insert finished Goal");
    connection
        .execute(
            "INSERT INTO goal_budgets (goal_id, max_actions, max_replans, deadline_ms, deadline_at, replan_cooldown, plan_commit_window, actions_reserved, actions_settled, compensation_reserved, compensation_settled, replans_used, last_replan_step, plan_started_step) VALUES (?1, 8, 2, 600000, 600000, 3, 5, 0, 2, 0, 2, 0, 0, 0)",
            [GOAL_ID],
        )
        .expect("insert budget");

    let action = work_order(
        &ids[0],
        "config-apply",
        cbor_map(vec![("version", Value::Uint(7))]),
    );
    let probe = work_order(&ids[1], "health-check", cbor_map(vec![]));
    let rollback = work_order(
        &ids[2],
        "snapshot-replace",
        cbor_map(vec![(
            "snapshot_id",
            Value::Text("01ARZ3NDEKTSV4RRFFQ69G5FAV".to_owned()),
        )]),
    );
    let continuation = work_order(
        &ids[3],
        "snapshot-replace",
        cbor_map(vec![(
            "snapshot_id",
            Value::Text("01ARZ3NDEKTSV4RRFFQ69G5FAV".to_owned()),
        )]),
    );
    for (accepted_at, work_order) in [&action, &probe, &rollback, &continuation]
        .iter()
        .enumerate()
    {
        insert_journal(&connection, work_order, accepted_at as i64);
    }
    insert_work(
        &connection,
        &action,
        0,
        "action",
        None,
        None,
        Some(cbor_map(vec![])),
        0,
    );
    insert_work(&connection, &probe, 1, "probe", Some(0), None, None, 20);
    insert_work(
        &connection,
        &rollback,
        2,
        "compensation",
        None,
        Some(&ids[0]),
        None,
        30,
    );
    insert_work(
        &connection,
        &continuation,
        3,
        "compensation",
        None,
        Some(&ids[0]),
        None,
        50,
    );

    insert_outcome(&connection, &action, "result", Some(Vec::new()), None, 10);
    insert_outcome(
        &connection,
        &probe,
        "failure",
        None,
        Some("health_failed: service is unhealthy"),
        20,
    );
    insert_outcome(
        &connection,
        &rollback,
        "failure",
        None,
        Some("human_approval_required: data changed"),
        30,
    );
    insert_outcome(
        &connection,
        &continuation,
        "result",
        Some(cbor_map(vec![("restored", Value::Bool(true))])),
        None,
        50,
    );
    for (work_order, settlement, settled_at, kind) in [
        (&action, "result", 10, "action"),
        (&probe, "failure", 20, "action"),
        (&rollback, "failure", 30, "compensation"),
        (&continuation, "result", 50, "compensation"),
    ] {
        connection
            .execute(
                "INSERT INTO goal_budget_reservations (intent_id, goal_id, kind, settlement, settled_at) VALUES (?1, ?2, ?3, ?4, ?5)",
                params![work_order.intent_id.as_bytes().as_slice(), GOAL_ID, kind, settlement, settled_at],
            )
            .expect("insert reservation");
    }
    connection
        .execute(
            "INSERT INTO goal_approvals (goal_id, original_intent_id, continuation_intent_id, status, deadline, updated_at) VALUES (?1, ?2, ?3, 'completed', 600000, 50)",
            params![GOAL_ID, ids[2].as_bytes().as_slice(), ids[3].as_bytes().as_slice()],
        )
        .expect("insert approval");

    insert_audit(
        &connection,
        1,
        "goal.accepted",
        "operations-fingerprint",
        cbor_map(vec![
            ("goal_id", Value::Text(GOAL_ID.to_owned())),
            ("target_node", Value::Text("web".to_owned())),
            ("target_service", Value::Text("web".to_owned())),
        ]),
    );
    insert_audit(
        &connection,
        2,
        "goal.status_changed",
        "planner",
        status_detail("verifying", None),
    );
    insert_audit(
        &connection,
        3,
        "goal.status_changed",
        "node-fingerprint",
        status_detail("awaiting-approval", None),
    );
    insert_audit(
        &connection,
        4,
        "goal.rollback_approved",
        "operations-fingerprint",
        cbor_map(vec![
            (
                "continuation_intent_id",
                Value::Bytes(ids[3].as_bytes().to_vec()),
            ),
            ("goal_id", Value::Text(GOAL_ID.to_owned())),
            (
                "key_fingerprint",
                Value::Text("operations-fingerprint".to_owned()),
            ),
            (
                "original_intent_id",
                Value::Bytes(ids[2].as_bytes().to_vec()),
            ),
        ]),
    );
    insert_audit(
        &connection,
        5,
        "goal.status_changed",
        "operations-fingerprint",
        status_detail("approved", None),
    );
    insert_audit(
        &connection,
        6,
        "goal.lock_reconciled",
        "hub-startup",
        cbor_map(vec![
            ("goal_id", Value::Text(GOAL_ID.to_owned())),
            ("operation", Value::Text("release".to_owned())),
        ]),
    );
    insert_audit(
        &connection,
        7,
        "goal.finished",
        "planner",
        status_detail("failed-rolled-back", Some(60)),
    );
    drop(connection);
    (temp, database_path, intent_ids)
}

fn migrate(connection: &Connection) {
    let migrations = Path::new(env!("CARGO_MANIFEST_DIR")).join("../hub/priv/migrations");
    let mut paths = fs::read_dir(migrations)
        .expect("read migrations")
        .map(|entry| entry.expect("migration entry").path())
        .collect::<Vec<_>>();
    paths.sort();
    for path in paths {
        let sql = fs::read_to_string(path).expect("migration SQL");
        connection.execute_batch(&sql).expect("apply migration");
    }
}

fn work_order(id: &Ulid, verb: &str, args: Vec<u8>) -> Intent {
    Intent {
        intent_id: *id,
        goal_id: GOAL_ID.to_owned(),
        fencing_token: u64::from(id.as_bytes()[0]),
        idempotency_key: format!("{GOAL_ID}/{id}"),
        idempotent: false,
        touches_data: verb == "snapshot-replace",
        verb: verb.to_owned(),
        target: "/svc/web".to_owned(),
        args,
        deadline: 600_000,
        saga: Saga {
            step: 0,
            compensation: vec!["config-restore".to_owned()],
        },
    }
}

fn insert_journal(connection: &Connection, work_order: &Intent, accepted_at: i64) {
    connection
        .execute(
            "INSERT INTO twrite_journal (intent_id, idempotency_key, actor, path, before_image, intent, accepted_at) VALUES (?1, ?2, 'planner', ?3, ?4, ?5, ?6)",
            params![
                work_order.intent_id.as_bytes().as_slice(),
                work_order.idempotency_key,
                format!("/svc/web/ctl/{}", work_order.verb),
                cbor_map(vec![]),
                work_order.encode().expect("encode Intent"),
                accepted_at,
            ],
        )
        .expect("insert journal");
}

#[allow(clippy::too_many_arguments)]
fn insert_work(
    connection: &Connection,
    work_order: &Intent,
    sequence: i64,
    role: &str,
    criterion_index: Option<i64>,
    source: Option<&Ulid>,
    inverse_args: Option<Vec<u8>>,
    dispatched_at: i64,
) {
    connection
        .execute(
            "INSERT INTO goal_work (goal_id, intent_id, role, sequence, criterion_index, source_intent_id, inverse_args, dispatch_status, dispatched_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, 'sent', ?8)",
            params![
                GOAL_ID,
                work_order.intent_id.as_bytes().as_slice(),
                role,
                sequence,
                criterion_index,
                source.map(|id| id.as_bytes().to_vec()),
                inverse_args,
                dispatched_at,
            ],
        )
        .expect("insert Goal work");
}

fn insert_outcome(
    connection: &Connection,
    work_order: &Intent,
    status: &str,
    result: Option<Vec<u8>>,
    reason: Option<&str>,
    received_at: i64,
) {
    connection
        .execute(
            "INSERT INTO intent_responses (intent_id, goal_id, status, result, uncertain_reason, received_at) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
            params![work_order.intent_id.as_bytes().as_slice(), GOAL_ID, status, result, reason, received_at],
        )
        .expect("insert outcome");
}

fn insert_audit(connection: &Connection, id: i64, action: &str, actor: &str, detail: Vec<u8>) {
    let args_hash = (id == 1).then(|| vec![0x11_u8; 32]);
    let result_hash = (id == 7).then(|| vec![0x22_u8; 32]);
    connection
        .execute(
            "INSERT INTO audit (id, occurred_at, actor, action, path, qid_path, qid_type, qid_version, args_hash, result_hash, detail, severity, goal_id) VALUES (?1, ?2, ?3, ?4, ?5, ?6, 128, ?7, ?8, ?9, ?10, 'info', ?11)",
            params![id, format!("2026-11-22T00:00:{id:02}.000Z"), actor, action, format!("/goal/{GOAL_ID}"), id, id, args_hash, result_hash, detail, GOAL_ID],
        )
        .expect("insert audit");
}

fn status_detail(status: &str, finished_at: Option<i64>) -> Vec<u8> {
    cbor_map(vec![
        (
            "finished_at",
            finished_at.map_or(Value::Null, |value| Value::Uint(value as u64)),
        ),
        ("goal_id", Value::Text(GOAL_ID.to_owned())),
        ("status", Value::Text(status.to_owned())),
    ])
}

fn cbor_map(entries: Vec<(&str, Value)>) -> Vec<u8> {
    fouettes_proto::encode(&Value::Map(
        entries
            .into_iter()
            .map(|(key, value)| text_entry(key, value))
            .collect(),
    ))
}

fn text_entry(key: &str, value: Value) -> (Value, Value) {
    (Value::Text(key.to_owned()), value)
}

fn audit_snapshot(path: &Path) -> Vec<AuditRow> {
    let connection = Connection::open(path).expect("open audit store");
    let mut statement = connection
        .prepare("SELECT id, occurred_at, actor, action, path, qid_path, detail, prev_hash, severity, goal_id FROM audit ORDER BY id")
        .expect("prepare audit snapshot");
    statement
        .query_map([], |row| {
            Ok((
                row.get(0)?,
                row.get(1)?,
                row.get(2)?,
                row.get(3)?,
                row.get(4)?,
                row.get(5)?,
                row.get(6)?,
                row.get(7)?,
                row.get(8)?,
                row.get(9)?,
            ))
        })
        .expect("query audit snapshot")
        .collect::<Result<Vec<_>, _>>()
        .expect("decode audit snapshot")
}

fn stdout(output: &Output) -> String {
    String::from_utf8(output.stdout.clone()).expect("stdout UTF-8")
}

fn stderr(output: &Output) -> String {
    String::from_utf8(output.stderr.clone()).expect("stderr UTF-8")
}
