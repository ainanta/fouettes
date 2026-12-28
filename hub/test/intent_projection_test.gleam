//// Live Intent status, event and identifier projection tests.
//// 实时 Intent 状态、事件与标识投影测试。

import cbor_gleam as cbor
import gleam/bit_array
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import intent
import namespace/projection
import qid
import sqlight
import store/audit
import store/connection
import store/intent_projection
import store/journal
import store/migrate
import store/response

@external(erlang, "store_ffi", "make_temp_dir")
fn make_temp_dir(prefix: String) -> String

@external(erlang, "store_ffi", "remove_recursive")
fn remove_recursive(path: String) -> Nil

@external(erlang, "store_ffi", "priv_dir")
fn priv_dir(app: String) -> Result(String, String)

pub fn intent_projection_when_responses_arrive_preserves_status_and_event_prefix_test() {
  with_store(fn(store) {
    let intent_id = <<0xab, 0:120>>
    append_intent(store, intent_id)
    let encoded_id = string.lowercase(bit_array.base16_encode(intent_id))
    let base_path = "/intent/" <> encoded_id

    let assert Ok([intent_id]) = intent_projection.list_ids(store)
    let assert Ok(children) = projection.read_directory(store:, path: "/intent")
    assert list.map(children, fn(child) { child.name }) == [encoded_id]
    let assert Ok(members) = projection.read_directory(store:, path: base_path)
    assert list.map(members, fn(child) { child.name }) == ["events", "status"]

    let assert Ok(Some(accepted)) =
      intent_projection.get_status(store, intent_id)
    assert accepted.state == "accepted"
    assert accepted.goal_id == ""
    assert accepted.result == option.None
    assert accepted.received_at == option.None

    let rejection = intent.ResponseRejected(intent_id, "stale fencing token")
    record(store, rejection, 200)
    record(store, rejection, 201)
    let assert Ok(Some(rejected)) =
      intent_projection.get_status(store, intent_id)
    assert rejected.state == "rejected"
    assert rejected.reason == option.Some("stale fencing token")
    assert rejection_audit_count(store) == 1
    assert_rejection_audit(store, intent_id)

    let assert Ok(rejected_events) =
      intent_projection.list_events(store, intent_id)
    assert list.map(rejected_events, fn(event) { event.sequence }) == [1, 2]
    let rejected_bytes = encoded_events(rejected_events)
    let assert Ok(rejected_projection) =
      projection.resolve(store:, path: base_path <> "/events")
    assert rejected_projection.content == rejected_bytes

    let result = <<0xa1, 0x61, 0x78, 0x01>>
    record(store, intent.ResponseResult(intent_id, result), 300)
    let assert Ok(Some(completed)) =
      intent_projection.get_status(store, intent_id)
    assert completed.state == "result"
    assert completed.result == option.Some(result)
    assert completed.received_at == option.Some(300)

    let assert Ok(status_entry) =
      projection.resolve(store:, path: base_path <> "/status")
    let assert Ok(cbor.Map(fields)) = cbor.decode(status_entry.content)
    assert list.key_find(fields, cbor.Text("state")) == Ok(cbor.Text("result"))
    assert list.key_find(fields, cbor.Text("result")) == Ok(cbor.Bytes(result))
    assert list.key_find(fields, cbor.Text("intent_id"))
      == Ok(cbor.Bytes(intent_id))

    let assert Ok(events) = intent_projection.list_events(store, intent_id)
    assert list.map(events, fn(event) { event.sequence }) == [1, 2, 3]
    let complete_bytes = encoded_events(events)
    let prefix_size = bit_array.byte_size(rejected_bytes)
    let assert <<prefix:bytes-size(prefix_size), _rest:bytes>> = complete_bytes
    assert prefix == rejected_bytes
    list.each(events, fn(event) {
      let assert Ok(cbor.Map(event_fields)) = cbor.decode(event.encoded)
      assert list.key_find(event_fields, cbor.Text("intent_id"))
        == Ok(cbor.Bytes(intent_id))
      assert list.key_find(event_fields, cbor.Text("goal_id"))
        == Ok(cbor.Text(""))
      Nil
    })

    assert projection.resolve(store:, path: base_path <> "/missing")
      == Error(projection.NotFound)
    let uppercase = string.uppercase(encoded_id)
    assert projection.resolve(
        store:,
        path: "/intent/" <> uppercase <> "/status",
      )
      == Error(projection.NotFound)
    assert projection.resolve(
        store:,
        path: "/intent/00000000000000000000000000000000/status",
      )
      == Error(projection.NotFound)
  })
}

pub fn intent_projection_when_rejections_vary_or_arrive_late_preserves_prefix_test() {
  with_store(fn(store) {
    let intent_id = <<0xef, 0:120>>
    append_intent(store, intent_id)
    record(store, intent.ResponseRejected(intent_id, "first rejection"), 100)
    let assert Ok(first_events) =
      intent_projection.list_events(store, intent_id)
    let first_bytes = encoded_events(first_events)
    let assert Ok(Some(first_status)) =
      intent_projection.get_status(store, intent_id)
    assert first_status.reason == Some("first rejection")

    record(store, intent.ResponseRejected(intent_id, "second rejection"), 200)
    let assert Ok(second_events) =
      intent_projection.list_events(store, intent_id)
    assert encoded_events(second_events) == first_bytes
    let assert Ok(Some(still_rejected)) =
      intent_projection.get_status(store, intent_id)
    assert still_rejected.reason == Some("first rejection")
    assert rejection_audit_count(store) == 2

    record(store, intent.ResponseResult(intent_id, <<0xa0>>), 300)
    let assert Ok(terminal_events) =
      intent_projection.list_events(store, intent_id)
    let terminal_bytes = encoded_events(terminal_events)
    record(store, intent.ResponseRejected(intent_id, "late rejection"), 400)
    let assert Ok(after_late_rejection) =
      intent_projection.list_events(store, intent_id)
    assert encoded_events(after_late_rejection) == terminal_bytes
    let assert Ok(Some(terminal)) =
      intent_projection.get_status(store, intent_id)
    assert terminal.state == "result"
    assert terminal.received_at == Some(300)
    assert rejection_audit_count(store) == 2
  })
}

pub fn intent_projection_when_failure_is_terminal_preserves_reason_test() {
  with_store(fn(store) {
    let intent_id = <<0xcd, 0:120>>
    append_intent(store, intent_id)
    record(
      store,
      intent.ResponseFailure(
        intent_id,
        intent.ExecutionError(
          code: "invoke_timeout",
          message: "deadline exceeded",
        ),
      ),
      400,
    )
    let assert Ok(Some(status)) = intent_projection.get_status(store, intent_id)
    assert status.state == "failure"
    assert status.reason == option.Some("invoke_timeout: deadline exceeded")
    assert status.result == option.None
  })
}

fn append_intent(store: connection.Store, intent_id: BitArray) -> Nil {
  let work_order =
    intent.Intent(
      intent_id:,
      goal_id: "",
      fencing_token: 1,
      idempotency_key: "intent-projection-"
        <> bit_array.base16_encode(intent_id),
      idempotent: True,
      touches_data: False,
      verb: "svc.stop",
      target: "/svc/web",
      args: <<0xa0>>,
      deadline: 4_000_000_000_000,
      saga: intent.Saga(step: 0, compensation: ["service-start"]),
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
        accepted_at: 1_762_000_000_123,
        occurred_at: "2026-11-29T00:00:00.000Z",
      ),
    )
  Nil
}

fn record(
  store: connection.Store,
  message: intent.IntentResponse,
  received_at: Int,
) -> Nil {
  let assert Ok(Nil) =
    response.record(
      store:,
      response: message,
      node_name: "web",
      actor: "node-fingerprint",
      received_at:,
      occurred_at: "2026-11-29T00:00:00.000Z",
    )
  Nil
}

fn assert_rejection_audit(store: connection.Store, intent_id: BitArray) -> Nil {
  let assert Ok(rows) = audit.list_range(store:, first_id: 1, last_id: 1000)
  let assert [row] =
    list.filter(rows, fn(row) { row.action == "intent.rejected" })
  assert row.actor == "node-fingerprint"
  assert row.path == "/svc/web/ctl/svc.stop"
  assert row.qid_type == qid.File
  assert row.qid_version == 1
  assert row.verb == Some("svc.stop")
  assert row.args_hash == Some(audit.hash_cbor(<<0xa0>>))
  assert row.result_hash == None
  assert row.prev_hash == None
  assert row.severity == "info"
  assert row.goal_id == None
  let assert Ok(cbor.Map(fields)) = cbor.decode(row.detail)
  assert list.key_find(fields, cbor.Text("intent_id"))
    == Ok(cbor.Bytes(intent_id))
  assert list.key_find(fields, cbor.Text("reason"))
    == Ok(cbor.Text("stale fencing token"))
  Nil
}

fn rejection_audit_count(store: connection.Store) -> Int {
  let assert Ok([count]) =
    sqlight.query(
      "SELECT count(*) FROM audit WHERE action = 'intent.rejected'",
      on: connection.connection(store),
      with: [],
      expecting: decode.at([0], decode.int),
    )
  count
}

fn encoded_events(events: List(intent_projection.Event)) -> BitArray {
  list.fold(events, <<>>, fn(encoded, event) {
    <<encoded:bits, event.encoded:bits>>
  })
}

fn with_store(run: fn(connection.Store) -> Nil) -> Nil {
  let dir = make_temp_dir("hub-intent-projection-test")
  let assert Ok(store) = connection.open(dir <> "/hub.db")
  let assert Ok(priv) = priv_dir("hub")
  let assert Ok(_) =
    migrate.migrate(store:, migrations_dir: priv <> "/migrations")
  run(store)
  let assert Ok(_) = connection.close(store)
  remove_recursive(dir)
}
