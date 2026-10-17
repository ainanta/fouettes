use std::path::{Path, PathBuf};
use std::process::{Command, Output};

use rusqlite::{params, Connection};
use tempfile::TempDir;

fn run(database_path: &Path, node_class: &str) -> Output {
    Command::new(env!("CARGO_BIN_EXE_fouettes"))
        .args(["render-prompt", "--class", node_class])
        .env("FOUETTES_HUB_DB_PATH", database_path)
        .output()
        .expect("run fouettes render-prompt")
}

fn store() -> (TempDir, PathBuf) {
    let temporary = TempDir::new().expect("temporary directory");
    let database_path = temporary.path().join("hub.db");
    let connection = Connection::open(&database_path).expect("open store");
    connection
        .execute_batch(include_str!("../../hub/priv/migrations/0002_verbs.sql"))
        .expect("create verb registry");
    (temporary, database_path)
}

#[allow(clippy::too_many_arguments)]
fn insert_verb(
    database_path: &Path,
    name: &str,
    node_classes: &str,
    schema: &[u8],
    preconditions: &str,
    inverse: &str,
    timeout_ms: i64,
    policy_default: &str,
    idempotent: i64,
) {
    let connection = Connection::open(database_path).expect("open seeded store");
    connection
        .execute(
            "INSERT INTO verbs (name, node_classes, applies_to, request_schema, preconditions, inverse, touches_data, snapshot_hook, timeout_ms, policy_default, idempotent, signature, reviewers, registered_at) VALUES (?1, ?2, 'svc', ?3, ?4, ?5, 0, NULL, ?6, ?7, ?8, X'00', 'test-reviewer', 0)",
            params![
                name,
                node_classes,
                schema,
                preconditions,
                inverse,
                timeout_ms,
                policy_default,
                idempotent
            ],
        )
        .expect("insert verb");
}

fn schema(entries: &[(&str, &str)]) -> Vec<u8> {
    fouettes_proto::encode(&fouettes_proto::Value::Map(
        entries
            .iter()
            .map(|(name, kind)| {
                (
                    fouettes_proto::Value::Text((*name).to_owned()),
                    fouettes_proto::Value::Text((*kind).to_owned()),
                )
            })
            .collect(),
    ))
}

#[test]
fn render_prompt_when_classes_overlap_filters_sorts_and_renders_registry_rows() {
    let (_temporary, database_path) = store();
    insert_verb(
        &database_path,
        "svc.rollback",
        "people",
        &schema(&[]),
        "deployed",
        "svc.deploy",
        5_000,
        "abort",
        1,
    );
    insert_verb(
        &database_path,
        "svc.deploy",
        "prod,people",
        &schema(&[("message", "text"), ("port", "uint")]),
        "ready",
        "svc.rollback",
        30_000,
        "rollback",
        0,
    );
    insert_verb(
        &database_path,
        "db.write",
        "prod",
        &schema(&[("value", "text")]),
        "snapshot_ready",
        "snapshot-replace",
        10_000,
        "rollback",
        0,
    );
    insert_verb(
        &database_path,
        "svc.staging",
        "staging",
        &schema(&[]),
        "true",
        "svc.staging",
        1_000,
        "abort",
        1,
    );

    let people = run(&database_path, "people");
    assert!(people.status.success(), "{}", stderr(&people));
    assert!(people.stderr.is_empty());
    let people = stdout(&people);
    let deploy = people.find("## \"svc.deploy\"").expect("deploy card");
    let rollback = people.find("## \"svc.rollback\"").expect("rollback card");
    assert!(deploy < rollback, "cards must be ordered by verb name");
    for expected in [
        "# Verb cards for \"people\"",
        "- verb: \"svc.deploy\"",
        "- applies_to: \"svc\"",
        "- parameters: {\"message\":\"text\",\"port\":\"uint\"}",
        "- preconditions: \"ready\"",
        "- inverse: \"svc.rollback\"",
        "- timeout_ms: 30000",
        "- policy_default: \"rollback\"",
        "- idempotent: 0",
        "- ttlMs: 30000",
        "status and task results use ttlMs=0",
    ] {
        assert!(people.contains(expected), "missing {expected:?}:\n{people}");
    }
    assert!(!people.contains("db.write"));
    assert!(!people.contains("svc.staging"));
    assert!(!people.contains("test-reviewer"));

    let prod = stdout(&run(&database_path, "prod"));
    let db_write = prod.find("## \"db.write\"").expect("database card");
    let deploy = prod.find("## \"svc.deploy\"").expect("deploy card");
    assert!(db_write < deploy);
    assert!(!prod.contains("## \"svc.rollback\""));
    assert!(!prod.contains("## \"svc.staging\""));
}

#[test]
fn render_prompt_when_class_has_no_complete_token_match_explains_empty_set() {
    let (_temporary, database_path) = store();
    insert_verb(
        &database_path,
        "svc.deploy",
        "prod",
        &schema(&[]),
        "true",
        "svc.deploy",
        30_000,
        "rollback",
        1,
    );
    for node_class in ["rod", "production", "sandbox"] {
        let output = run(&database_path, node_class);
        assert!(output.status.success(), "{}", stderr(&output));
        assert_eq!(
            stdout(&output),
            format!(
                "# Verb cards for \"{node_class}\"\n\nNo verbs are registered for node class \"{node_class}\".\n"
            )
        );
    }
}

#[test]
fn render_prompt_when_schema_is_invalid_rejects_entire_document() {
    let (_temporary, database_path) = store();
    insert_verb(
        &database_path,
        "svc.bad",
        "prod",
        &[0xff],
        "true",
        "svc.bad",
        30_000,
        "rollback",
        1,
    );
    let output = run(&database_path, "prod");
    assert_eq!(output.status.code(), Some(1));
    assert!(output.stdout.is_empty());
    assert!(stderr(&output).contains("invalid request schema for verb svc.bad"));
}

#[test]
fn render_prompt_when_arguments_are_invalid_or_store_is_missing_does_not_create_data() {
    let temporary = TempDir::new().expect("temporary directory");
    let database_path = temporary.path().join("missing.db");
    for args in [
        &["render-prompt"][..],
        &["render-prompt", "prod"][..],
        &["render-prompt", "--class"][..],
        &["render-prompt", "--class", ""][..],
        &["render-prompt", "--class", "prod", "extra"][..],
    ] {
        let output = Command::new(env!("CARGO_BIN_EXE_fouettes"))
            .args(args)
            .env("FOUETTES_HUB_DB_PATH", &database_path)
            .output()
            .expect("run invalid command");
        assert_eq!(output.status.code(), Some(2), "arguments: {args:?}");
        assert!(output.stdout.is_empty());
        assert!(!database_path.exists());
    }

    let missing = run(&database_path, "prod");
    assert_eq!(missing.status.code(), Some(1));
    assert!(missing.stdout.is_empty());
    assert!(stderr(&missing).contains("could not read hub store"));
    assert!(!database_path.exists());
}

fn stdout(output: &Output) -> String {
    String::from_utf8(output.stdout.clone()).expect("stdout UTF-8")
}

fn stderr(output: &Output) -> String {
    String::from_utf8(output.stderr.clone()).expect("stderr UTF-8")
}
