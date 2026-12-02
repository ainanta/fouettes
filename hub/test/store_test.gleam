import gleam/dynamic/decode.{type Decoder}
import gleam/int
import gleam/list
import gleam/option.{type Option, None}
import gleam/string
import goal_fixtures
import qid
import simplifile
import sqlight
import store/audit
import store/connection.{type Store}
import store/migrate

@external(erlang, "store_ffi", "make_temp_dir")
fn make_temp_dir(prefix: String) -> String

@external(erlang, "store_ffi", "remove_recursive")
fn remove_recursive(path: String) -> Nil

@external(erlang, "store_ffi", "priv_dir")
fn priv_dir(app: String) -> Result(String, String)

@external(erlang, "store_ffi", "copy_files")
fn copy_files(from: String, to: String) -> Result(Nil, String)

@external(erlang, "store_ffi", "write_file")
fn write_file(path: String, content: String) -> Result(Nil, String)

@external(erlang, "store_ffi", "append_file")
fn append_file(path: String, content: String) -> Result(Nil, String)

@external(erlang, "store_ffi", "delete_file")
fn delete_file(path: String) -> Result(Nil, String)

@external(erlang, "store_ffi", "crash_insert")
fn crash_insert(path: String, sql: String) -> Result(Nil, String)

fn migrations_dir() -> String {
  let assert Ok(dir) = priv_dir("hub")
  dir <> "/migrations"
}

fn fresh_store() -> #(Store, String) {
  let dir = make_temp_dir("hub-store-test")
  let assert Ok(store) = connection.open(dir <> "/hub.db")
  #(store, dir)
}

fn migrated_store() -> #(Store, String) {
  let #(store, dir) = fresh_store()
  let assert Ok(_) = migrate.migrate(store:, migrations_dir: migrations_dir())
  #(store, dir)
}

fn text_decoder() -> Decoder(String) {
  decode.at([0], decode.string)
}

fn int_decoder() -> Decoder(Int) {
  decode.at([0], decode.int)
}

fn audit_row_decoder() -> Decoder(
  #(String, String, String, String, Int, BitArray, Option(BitArray)),
) {
  use occurred_at <- decode.subfield([0], decode.string)
  use actor <- decode.subfield([1], decode.string)
  use action <- decode.subfield([2], decode.string)
  use path <- decode.subfield([3], decode.string)
  use qid_path <- decode.subfield([4], decode.int)
  use detail <- decode.subfield([5], decode.bit_array)
  use prev_hash <- decode.subfield([6], decode.optional(decode.bit_array))
  decode.success(#(
    occurred_at,
    actor,
    action,
    path,
    qid_path,
    detail,
    prev_hash,
  ))
}

pub fn open_when_fresh_database_enforces_wal_and_pragmas_test() {
  let #(store, dir) = fresh_store()

  let assert Ok(mode) = connection.journal_mode(store)
  assert mode == "wal"

  let assert Ok(enabled) = connection.foreign_keys_enabled(store)
  assert enabled

  let assert Ok(timeout) = connection.busy_timeout(store)
  assert timeout == connection.default_busy_timeout_ms

  let assert Ok(_) = connection.close(store)
  remove_recursive(dir)
}

pub fn open_when_memory_database_rejects_wal_test() {
  let result = connection.open(":memory:")
  assert result == Error(connection.WalRejected(actual: "memory"))
}

pub fn migrate_when_run_twice_applies_each_file_once_test() {
  let #(store, dir) = migrated_store()
  let assert Ok(_) = migrate.migrate(store:, migrations_dir: migrations_dir())

  let assert Ok(rows) =
    sqlight.query(
      "SELECT checksum FROM schema_migrations",
      on: connection.connection(store),
      with: [],
      expecting: text_decoder(),
    )
  assert list.length(rows) == 17
  assert list.all(rows, fn(checksum) { string.byte_size(checksum) == 64 })

  let assert Ok(tables) =
    sqlight.query(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'audit'",
      on: connection.connection(store),
      with: [],
      expecting: text_decoder(),
    )
  assert tables == ["audit"]

  let assert Ok(triggers) =
    sqlight.query(
      "SELECT name FROM sqlite_master WHERE type = 'trigger' ORDER BY name",
      on: connection.connection(store),
      with: [],
      expecting: text_decoder(),
    )
  assert triggers
    == [
      "audit_reject_delete",
      "audit_reject_update",
      "goal_events_reject_delete",
      "goal_events_reject_update",
      "intent_responses_reject_delete",
      "intent_responses_reject_update",
    ]

  let assert Ok(_) = connection.close(store)
  remove_recursive(dir)
}

pub fn migrate_when_standalone_continuation_exists_splits_its_budget_test() {
  let #(store, dir) = fresh_store()
  let mdir = dir <> "/migrations"
  let assert Ok(_) = copy_files(migrations_dir(), mdir)
  let assert Ok(_) = delete_file(mdir <> "/0017_compensation_budget.sql")
  let assert Ok(_) = migrate.migrate(store:, migrations_dir: mdir)
  let goal_id = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
  goal_fixtures.ensure(store, goal_id)
  list.each([1, 2], fn(identifier) {
    let intent_id = <<identifier, 0:120>>
    let assert Ok(_) =
      sqlight.query(
        "INSERT INTO twrite_journal VALUES (?, ?, 'operations-key', '/svc/web/ctl/snapshot-replace', X'a0', X'a0', 0)",
        on: connection.connection(store),
        with: [
          sqlight.blob(intent_id),
          sqlight.text("standalone-" <> int.to_string(identifier)),
        ],
        expecting: decode.success(Nil),
      )
    let assert Ok(_) =
      sqlight.query(
        "INSERT INTO goal_budget_reservations VALUES (?, ?, 'result', 1)",
        on: connection.connection(store),
        with: [sqlight.blob(intent_id), sqlight.text(goal_id)],
        expecting: decode.success(Nil),
      )
  })
  let assert Ok(_) =
    sqlight.exec(
      "UPDATE goal_budgets SET actions_settled = 2 WHERE goal_id = '"
        <> goal_id
        <> "'",
      on: connection.connection(store),
    )
  let assert Ok(_) =
    sqlight.query(
      "INSERT INTO goal_approvals VALUES (?, ?, ?, 'completed', 1000, 1)",
      on: connection.connection(store),
      with: [
        sqlight.text(goal_id),
        sqlight.blob(<<1, 0:120>>),
        sqlight.blob(<<2, 0:120>>),
      ],
      expecting: decode.success(Nil),
    )
  let assert Ok(source) =
    simplifile.read(migrations_dir() <> "/0017_compensation_budget.sql")
  let assert Ok(_) = write_file(mdir <> "/0017_compensation_budget.sql", source)

  let assert Ok(_) = migrate.migrate(store:, migrations_dir: mdir)
  let assert Ok([#(1, 0, 1)]) =
    sqlight.query(
      "SELECT actions_settled, actions_reserved, compensation_settled FROM goal_budgets WHERE goal_id = ?",
      on: connection.connection(store),
      with: [sqlight.text(goal_id)],
      expecting: {
        use actions <- decode.subfield([0], decode.int)
        use reserved <- decode.subfield([1], decode.int)
        use compensation <- decode.subfield([2], decode.int)
        decode.success(#(actions, reserved, compensation))
      },
    )
  let assert Ok(["action", "compensation"]) =
    sqlight.query(
      "SELECT kind FROM goal_budget_reservations ORDER BY intent_id",
      on: connection.connection(store),
      with: [],
      expecting: decode.at([0], decode.string),
    )
  let assert Ok(_) = connection.close(store)
  remove_recursive(dir)
}

pub fn migrate_when_saga_scaffold_applies_creates_only_empty_state_table_test() {
  let #(store, dir) = migrated_store()
  let assert Ok(columns) =
    sqlight.query(
      "SELECT name FROM pragma_table_info('saga_states') ORDER BY cid",
      on: connection.connection(store),
      with: [],
      expecting: text_decoder(),
    )
  assert columns == ["goal_id", "step", "status", "updated_at"]

  let assert Ok(rows) =
    sqlight.query(
      "SELECT COUNT(*) FROM saga_states",
      on: connection.connection(store),
      with: [],
      expecting: int_decoder(),
    )
  assert rows == [0]

  let assert Ok(_) = connection.close(store)
  remove_recursive(dir)
}

pub fn migrate_when_applied_file_is_modified_rejects_tampering_test() {
  let #(store, dir) = fresh_store()
  let mdir = dir <> "/migrations"
  let assert Ok(_) = copy_files(migrations_dir(), mdir)
  let assert Ok(_) = migrate.migrate(store:, migrations_dir: mdir)

  let assert Ok(_) = append_file(mdir <> "/0001_infra.sql", "\n-- tampered\n")
  let result = migrate.migrate(store:, migrations_dir: mdir)
  assert result == Error(migrate.Tampered(version: 1, name: "0001_infra"))

  let assert Ok(_) = connection.close(store)
  remove_recursive(dir)
}

pub fn migrate_when_applied_file_is_missing_rejects_test() {
  let #(store, dir) = fresh_store()
  let mdir = dir <> "/migrations"
  let assert Ok(_) = copy_files(migrations_dir(), mdir)
  let assert Ok(_) = migrate.migrate(store:, migrations_dir: mdir)

  let assert Ok(_) = delete_file(mdir <> "/0001_infra.sql")
  let result = migrate.migrate(store:, migrations_dir: mdir)
  assert result == Error(migrate.MissingFile(version: 1, name: "0001_infra"))

  let assert Ok(_) = connection.close(store)
  remove_recursive(dir)
}

pub fn migrate_when_older_version_appears_late_rejects_regression_test() {
  let #(store, dir) = fresh_store()
  let mdir = dir <> "/migrations"
  let assert Ok(_) = copy_files(migrations_dir(), mdir)
  let assert Ok(_) = migrate.migrate(store:, migrations_dir: mdir)

  let assert Ok(_) =
    write_file(
      mdir <> "/0000_older.sql",
      "CREATE TABLE late_arrival (id INTEGER);\n",
    )
  let result = migrate.migrate(store:, migrations_dir: mdir)
  assert result == Error(migrate.VersionRegression(version: 0, max_applied: 17))

  let assert Ok(_) = connection.close(store)
  remove_recursive(dir)
}

pub fn migrate_when_file_has_bad_sql_rolls_back_atomically_test() {
  let #(store, dir) = fresh_store()
  let mdir = dir <> "/migrations"
  let assert Ok(_) = copy_files(migrations_dir(), mdir)
  let assert Ok(_) =
    write_file(
      mdir <> "/0018_bad.sql",
      "CREATE TABLE half_applied (id INTEGER);\nTHIS IS NOT SQL;\n",
    )

  let result = migrate.migrate(store:, migrations_dir: mdir)
  let assert Error(migrate.SqlError(_)) = result

  let assert Ok(versions) =
    sqlight.query(
      "SELECT version FROM schema_migrations",
      on: connection.connection(store),
      with: [],
      expecting: int_decoder(),
    )
  assert versions == [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17]

  let assert Ok(tables) =
    sqlight.query(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'half_applied'",
      on: connection.connection(store),
      with: [],
      expecting: text_decoder(),
    )
  assert tables == []

  let assert Ok(_) = connection.close(store)
  remove_recursive(dir)
}

pub fn audit_insert_then_update_and_delete_are_rejected_test() {
  let #(store, dir) = migrated_store()
  let conn = connection.connection(store)

  let entry =
    audit.Entry(
      occurred_at: "2026-11-08T00:00:00.000Z",
      actor: "ops-key",
      action: "deploy",
      path: "/svc/web/ctl/deploy",
      // NOTE: exercises the full signed range of qid_path (FNV-1a 64 stored as
      // signed INTEGER). 覆盖 qid_path 的有符号全区间（FNV-1a 64 按有符号存储）。
      qid_path: -1,
      qid_type: qid.File,
      qid_version: 7,
      verb: option.Some("deploy"),
      args_hash: option.Some(audit.hash_cbor(<<"cbor-payload">>)),
      result_hash: option.None,
      detail: <<"cbor-payload">>,
    )
  let assert Ok(_) = audit.insert(store:, entry:)

  let assert Error(update_error) =
    sqlight.exec("UPDATE audit SET actor = 'intruder'", on: conn)
  assert string.contains(update_error.message, "append-only")

  let assert Error(delete_error) = sqlight.exec("DELETE FROM audit", on: conn)
  assert string.contains(delete_error.message, "append-only")

  let assert Ok(rows) =
    sqlight.query(
      "SELECT occurred_at, actor, action, path, qid_path, detail, prev_hash FROM audit",
      on: conn,
      with: [],
      expecting: audit_row_decoder(),
    )
  assert rows
    == [
      #(
        "2026-11-08T00:00:00.000Z",
        "ops-key",
        "deploy",
        "/svc/web/ctl/deploy",
        -1,
        <<"cbor-payload">>,
        None,
      ),
    ]

  let assert Ok(_) = connection.close(store)
  remove_recursive(dir)
}

pub fn committed_rows_when_process_crashes_survive_test() {
  let #(store, dir) = migrated_store()
  let db_path = connection.path(store)
  let assert Ok(_) = connection.close(store)

  let assert Ok(_) =
    crash_insert(
      db_path,
      "INSERT INTO audit (occurred_at, actor, action, path, qid_path, detail) VALUES ('t', 'a', 'b', '/p', 1, X'00')",
    )

  let assert Ok(reopened) = connection.open(db_path)
  let assert Ok(counts) =
    sqlight.query(
      "SELECT COUNT(*) FROM audit",
      on: connection.connection(reopened),
      with: [],
      expecting: int_decoder(),
    )
  assert counts == [1]

  let assert Ok(_) = connection.close(reopened)
  remove_recursive(dir)
}
