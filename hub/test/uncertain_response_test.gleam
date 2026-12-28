//// Persistent uncertain responses, goal status and audit integration tests.
//// 持久 uncertain 响应、goal status 与审计集成测试。

import cbor_gleam as cbor
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None, Some}
import goal_fixtures
import intent
import namespace/projection
import qid
import sqlight
import store/audit
import store/connection
import store/journal
import store/migrate
import store/response

@external(erlang, "store_ffi", "make_temp_dir")
fn make_temp_dir(prefix: String) -> String

@external(erlang, "store_ffi", "remove_recursive")
fn remove_recursive(path: String) -> Nil

@external(erlang, "store_ffi", "priv_dir")
fn priv_dir(app: String) -> Result(String, String)

const uncertain_reason =
  "non-idempotent execution outcome is unknown after interruption"

pub fn uncertain_response_when_recorded_projects_status_and_stops_automation_test() {
  with_store(fn(store) {
    append_intent(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV", "key-uncertain", 7)
    let assert Ok(Nil) =
      response.record(
        store:,
        response: intent.ResponseAck(<<7, 0:120>>),
        node_name: "web",
        actor: "node-fingerprint",
        received_at: 100,
        occurred_at: "2026-11-15T00:00:00.000Z",
      )
    record_uncertain(store, 7)
    record_uncertain(store, 7)

    let assert Ok([detail]) =
      response.uncertain_details(store:, goal_id: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    assert detail.intent_id == <<7, 0:120>>
    assert detail.reason == uncertain_reason
    let assert Ok(False) =
      response.is_automatic_compensation_allowed(
        store:,
        goal_id: "01ARZ3NDEKTSV4RRFFQ69G5FAV",
      )
    let assert Ok(True) =
      response.is_automatic_compensation_allowed(store:, goal_id: "other-goal")

    let assert Ok(goals) = projection.read_directory(store:, path: "/goal")
    assert list.map(goals, fn(child) { child.name })
      == ["01ARZ3NDEKTSV4RRFFQ69G5FAV", "new"]
    let assert Ok(goal_directory) =
      projection.resolve(store:, path: "/goal/01ARZ3NDEKTSV4RRFFQ69G5FAV")
    assert goal_directory.kind == projection.Directory
    let assert Ok(status) =
      projection.resolve(
        store:,
        path: "/goal/01ARZ3NDEKTSV4RRFFQ69G5FAV/status",
      )
    let assert Ok(cbor.Map(fields)) = cbor.decode(status.content)
    let assert Ok(cbor.Bool(True)) =
      list.key_find(fields, cbor.Text("uncertain"))
    let assert Ok(cbor.Array([cbor.Map(detail_fields)])) =
      list.key_find(fields, cbor.Text("details"))
    let assert Ok(cbor.Bytes(<<7, 0:120>>)) =
      list.key_find(detail_fields, cbor.Text("intent_id"))
    let assert Ok(cbor.Text(reason)) =
      list.key_find(detail_fields, cbor.Text("reason"))
    assert reason == uncertain_reason

    let assert Ok(rows) =
      sqlight.query(
        "SELECT action, severity, actor FROM audit WHERE action = 'intent.uncertain'",
        on: connection.connection(store),
        with: [],
        expecting: audit_row_decoder(),
      )
    assert rows == [#("intent.uncertain", "emergency", "node-fingerprint")]
    let assert Ok(trail) =
      projection.resolve(
        store:,
        path: "/goal/01ARZ3NDEKTSV4RRFFQ69G5FAV/audit-trail",
      )
    let assert Ok(cbor.Array([_, _, _, cbor.Map(uncertain_audit)])) =
      cbor.decode(trail.content)
    assert list.key_find(uncertain_audit, cbor.Text("action"))
      == Ok(cbor.Text("intent.uncertain"))
    assert list.key_find(uncertain_audit, cbor.Text("path"))
      == Ok(cbor.Text("/svc/web/ctl/svc.stop"))
    assert_terminal_audit(store, "intent.uncertain", "emergency", None)

    let assert Error(_) =
      sqlight.exec(
        "DELETE FROM intent_responses",
        on: connection.connection(store),
      )
    let assert Error(response.ConflictingResponse) =
      response.record(
        store:,
        response: intent.ResponseResult(<<7, 0:120>>, <<0xa0>>),
        node_name: "web",
        actor: "node-fingerprint",
        received_at: 102,
        occurred_at: "2026-11-15T00:00:00.000Z",
      )
    let assert Ok(False) =
      response.is_automatic_compensation_allowed(
        store:,
        goal_id: "01ARZ3NDEKTSV4RRFFQ69G5FAV",
      )
    Nil
  })
}

pub fn result_response_when_replayed_preserves_original_bytes_test() {
  with_store(fn(store) {
    append_intent(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV", "key-result", 8)
    let result = <<0xa1, 0x61, 0x78, 0x01>>
    let message = intent.ResponseResult(<<8, 0:120>>, result)
    let assert Ok(Nil) =
      response.record(
        store:,
        response: message,
        node_name: "web",
        actor: "node-fingerprint",
        received_at: 100,
        occurred_at: "2026-11-15T00:00:00.000Z",
      )
    let assert Ok(Nil) =
      response.record(
        store:,
        response: message,
        node_name: "web",
        actor: "node-fingerprint",
        received_at: 101,
        occurred_at: "2026-11-15T00:00:00.000Z",
      )
    let assert Ok([stored]) =
      sqlight.query(
        "SELECT result FROM intent_responses WHERE intent_id = ?",
        on: connection.connection(store),
        with: [sqlight.blob(<<8, 0:120>>)],
        expecting: decode.at([0], decode.bit_array),
      )
    assert stored == result
    assert_terminal_audit(store, "intent.result", "info", Some(result))
    let assert Error(response.ConflictingResponse) =
      response.record(
        store:,
        response: intent.ResponseResult(<<8, 0:120>>, <<0xa0>>),
        node_name: "web",
        actor: "node-fingerprint",
        received_at: 102,
        occurred_at: "2026-11-15T00:00:00.000Z",
      )
    Nil
  })
}

pub fn failure_response_when_replayed_preserves_terminal_without_uncertainty_test() {
  with_store(fn(store) {
    append_intent(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV", "key-failure", 14)
    let message =
      intent.ResponseFailure(
        <<14, 0:120>>,
        intent.ExecutionError(
          code: "invoke_timeout",
          message: "deadline exceeded",
        ),
      )
    let assert Ok(Nil) =
      response.record(
        store:,
        response: message,
        node_name: "web",
        actor: "node-fingerprint",
        received_at: 100,
        occurred_at: "2026-11-15T00:00:00.000Z",
      )
    let assert Ok(Nil) =
      response.record(
        store:,
        response: message,
        node_name: "web",
        actor: "node-fingerprint",
        received_at: 101,
        occurred_at: "2026-11-15T00:00:00.000Z",
      )
    let assert Ok([stored]) =
      sqlight.query(
        "SELECT status, uncertain_reason FROM intent_responses WHERE intent_id = ?",
        on: connection.connection(store),
        with: [sqlight.blob(<<14, 0:120>>)],
        expecting: {
          use status <- decode.subfield([0], decode.string)
          use reason <- decode.subfield([1], decode.string)
          decode.success(#(status, reason))
        },
      )
    assert stored == #("failure", "invoke_timeout: deadline exceeded")
    assert_terminal_audit(store, "intent.failure", "error", None)
    let assert Ok(True) =
      response.is_automatic_compensation_allowed(
        store:,
        goal_id: "01ARZ3NDEKTSV4RRFFQ69G5FAV",
      )
    let assert Ok([0]) =
      sqlight.query(
        "SELECT COUNT(*) FROM audit WHERE action = 'intent.uncertain'",
        on: connection.connection(store),
        with: [],
        expecting: decode.at([0], decode.int),
      )
    let assert Error(response.ConflictingResponse) =
      response.record(
        store:,
        response: intent.ResponseResult(<<14, 0:120>>, <<0xa0>>),
        node_name: "web",
        actor: "node-fingerprint",
        received_at: 102,
        occurred_at: "2026-11-15T00:00:00.000Z",
      )
    Nil
  })
}

pub fn uncertain_response_when_audit_fails_rolls_back_terminal_row_test() {
  with_store(fn(store) {
    append_intent(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV", "key-audit", 9)
    let assert Ok(Nil) =
      sqlight.exec(
        "CREATE TRIGGER reject_uncertain_audit BEFORE INSERT ON audit WHEN NEW.action = 'intent.uncertain' BEGIN SELECT RAISE(ABORT, 'injected audit failure'); END",
        on: connection.connection(store),
      )
    let assert Error(response.SqlError(_)) =
      response.record(
        store:,
        response: intent.ResponseUncertain(<<9, 0:120>>, uncertain_reason),
        node_name: "web",
        actor: "node-fingerprint",
        received_at: 100,
        occurred_at: "2026-11-15T00:00:00.000Z",
      )
    let assert Ok([0]) =
      sqlight.query(
        "SELECT COUNT(*) FROM intent_responses",
        on: connection.connection(store),
        with: [],
        expecting: decode.at([0], decode.int),
      )
    Nil
  })
}

pub fn uncertain_response_when_store_reopens_remains_visible_test() {
  let dir = make_temp_dir("hub-uncertain-response-test")
  let path = dir <> "/hub.db"
  let assert Ok(store) = connection.open(path)
  migrate_store(store)
  append_intent(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV", "key-restart", 10)
  record_uncertain(store, 10)
  let assert Ok(_) = connection.close(store)

  let assert Ok(reopened) = connection.open(path)
  let assert Ok([detail]) =
    response.uncertain_details(
      store: reopened,
      goal_id: "01ARZ3NDEKTSV4RRFFQ69G5FAV",
    )
  assert detail.reason == uncertain_reason
  let assert Ok(False) =
    response.is_automatic_compensation_allowed(
      store: reopened,
      goal_id: "01ARZ3NDEKTSV4RRFFQ69G5FAV",
    )
  let assert Ok(status) =
    projection.resolve(
      store: reopened,
      path: "/goal/01ARZ3NDEKTSV4RRFFQ69G5FAV/status",
    )
  let assert Ok(cbor.Map(fields)) = cbor.decode(status.content)
  assert list.key_find(fields, cbor.Text("uncertain")) == Ok(cbor.Bool(True))
  let assert Ok(_) = connection.close(reopened)
  remove_recursive(dir)
}

pub fn response_when_intent_is_unknown_rejects_without_audit_test() {
  with_store(fn(store) {
    let assert Error(response.UnknownIntent) =
      response.record(
        store:,
        response: intent.ResponseUncertain(<<11, 0:120>>, uncertain_reason),
        node_name: "web",
        actor: "node-fingerprint",
        received_at: 100,
        occurred_at: "2026-11-15T00:00:00.000Z",
      )
    let assert Ok([0]) =
      sqlight.query(
        "SELECT COUNT(*) FROM audit WHERE action = 'intent.uncertain'",
        on: connection.connection(store),
        with: [],
        expecting: decode.at([0], decode.int),
      )
    Nil
  })
}

pub fn response_when_node_does_not_match_target_rejects_test() {
  with_store(fn(store) {
    append_intent(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV", "key-node", 12)
    let assert Error(response.UnexpectedNode) =
      response.record(
        store:,
        response: intent.ResponseUncertain(<<12, 0:120>>, uncertain_reason),
        node_name: "other-node",
        actor: "other-fingerprint",
        received_at: 100,
        occurred_at: "2026-11-15T00:00:00.000Z",
      )
    let assert Ok(True) =
      response.is_automatic_compensation_allowed(
        store:,
        goal_id: "01ARZ3NDEKTSV4RRFFQ69G5FAV",
      )
    Nil
  })
}

pub fn data_response_when_non_data_intent_carries_snapshot_rejects_without_terminal_test() {
  with_store(fn(store) {
    append_intent(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV", "key-non-data", 15)
    let assert Error(response.InvalidSnapshotReference) =
      response.record(
        store:,
        response: intent.ResponseDataResult(
          <<15, 0:120>>,
          <<0xa0>>,
          "01ARZ3NDEKTSV4RRFFQ69G5FAV",
        ),
        node_name: "web",
        actor: "node-fingerprint",
        received_at: 100,
        occurred_at: "2026-11-15T00:00:00.000Z",
      )
    assert_terminal_count(store, 0)
  })
}

pub fn result_response_when_goal_data_intent_lacks_snapshot_rejects_without_terminal_test() {
  with_store(fn(store) {
    append_intent_with_data(
      store,
      "01ARZ3NDEKTSV4RRFFQ69G5FAV",
      "key-data",
      16,
      True,
    )
    let assert Error(response.InvalidSnapshotReference) =
      response.record(
        store:,
        response: intent.ResponseResult(<<16, 0:120>>, <<0xa0>>),
        node_name: "web",
        actor: "node-fingerprint",
        received_at: 100,
        occurred_at: "2026-11-15T00:00:00.000Z",
      )
    assert_terminal_count(store, 0)
  })
}

pub fn rejected_response_when_recorded_skips_terminal_storage_and_uncertainty_test() {
  with_store(fn(store) {
    append_intent(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV", "key-rejected", 13)
    let assert Ok(Nil) =
      response.record(
        store:,
        response: intent.ResponseRejected(<<13, 0:120>>, "stale fencing token"),
        node_name: "web",
        actor: "node-fingerprint",
        received_at: 100,
        occurred_at: "2026-11-15T00:00:00.000Z",
      )
    let assert Ok([0]) =
      sqlight.query(
        "SELECT COUNT(*) FROM intent_responses",
        on: connection.connection(store),
        with: [],
        expecting: decode.at([0], decode.int),
      )
    let assert Ok([0]) =
      sqlight.query(
        "SELECT COUNT(*) FROM audit WHERE action = 'intent.uncertain'",
        on: connection.connection(store),
        with: [],
        expecting: decode.at([0], decode.int),
      )
    let assert Ok(True) =
      response.is_automatic_compensation_allowed(
        store:,
        goal_id: "01ARZ3NDEKTSV4RRFFQ69G5FAV",
      )
    Nil
  })
}

fn assert_terminal_count(store: connection.Store, expected: Int) -> Nil {
  let assert Ok([count]) =
    sqlight.query(
      "SELECT COUNT(*) FROM intent_responses",
      on: connection.connection(store),
      with: [],
      expecting: decode.at([0], decode.int),
    )
  assert count == expected
  Nil
}

fn assert_terminal_audit(
  store: connection.Store,
  action: String,
  severity: String,
  expected_result: option.Option(BitArray),
) -> Nil {
  let assert Ok(rows) =
    audit.list_for_goal(store:, goal_id: "01ARZ3NDEKTSV4RRFFQ69G5FAV")
  let assert [row] = list.filter(rows, fn(row) { row.action == action })
  assert row.actor == "node-fingerprint"
  assert row.path == "/svc/web/ctl/svc.stop"
  assert row.qid_type == qid.File
  assert row.qid_version == 1
  assert row.verb == Some("svc.stop")
  assert row.args_hash == Some(audit.hash_cbor(<<0xa0>>))
  assert row.result_hash == option.map(expected_result, audit.hash_cbor)
  assert row.prev_hash == None
  assert row.severity == severity
  assert row.goal_id == Some("01ARZ3NDEKTSV4RRFFQ69G5FAV")
  assert row.occurred_at == "2026-11-15T00:00:00.000Z"
  Nil
}

fn audit_row_decoder() -> decode.Decoder(#(String, String, String)) {
  use action <- decode.subfield([0], decode.string)
  use severity <- decode.subfield([1], decode.string)
  use actor <- decode.subfield([2], decode.string)
  decode.success(#(action, severity, actor))
}

fn record_uncertain(store: connection.Store, identifier: Int) -> Nil {
  let intent_id = <<identifier, 0:120>>
  let assert Ok(Nil) =
    response.record(
      store:,
      response: intent.ResponseUncertain(intent_id, uncertain_reason),
      node_name: "web",
      actor: "node-fingerprint",
      received_at: 101,
      occurred_at: "2026-11-15T00:00:00.000Z",
    )
  Nil
}

fn append_intent(
  store: connection.Store,
  goal_id: String,
  key: String,
  identifier: Int,
) -> Nil {
  append_intent_with_data(store, goal_id, key, identifier, False)
}

fn append_intent_with_data(
  store: connection.Store,
  goal_id: String,
  key: String,
  identifier: Int,
  touches_data: Bool,
) -> Nil {
  goal_fixtures.ensure(store, goal_id)
  let work_order =
    intent.Intent(
      intent_id: <<identifier, 0:120>>,
      goal_id:,
      fencing_token: 1,
      idempotency_key: key,
      idempotent: False,
      touches_data:,
      verb: "svc.stop",
      target: "/svc/web",
      args: <<0xa0>>,
      deadline: 1000,
      saga: intent.Saga(step: 0, compensation: ["svc.start"]),
    )
  let assert Ok(Nil) =
    journal.append(
      store:,
      entry: journal.Entry(
        actor: "operations-key",
        actor_fingerprint: "operations-key",
        path: "/svc/web/ctl/svc.stop",
        before_image: <<0xa0>>,
        intent: work_order,
        accepted_at: 100,
        occurred_at: "2026-11-20T00:00:00.000Z",
      ),
    )
  Nil
}

fn migrate_store(store: connection.Store) -> Nil {
  let assert Ok(priv) = priv_dir("hub")
  let assert Ok(_) =
    migrate.migrate(store:, migrations_dir: priv <> "/migrations")
  Nil
}

fn with_store(run: fn(connection.Store) -> Nil) -> Nil {
  let dir = make_temp_dir("hub-uncertain-response-test")
  let assert Ok(store) = connection.open(dir <> "/hub.db")
  migrate_store(store)
  run(store)
  let assert Ok(_) = connection.close(store)
  remove_recursive(dir)
}
