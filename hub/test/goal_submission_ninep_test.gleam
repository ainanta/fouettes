//// Real 9P goal submission dispatch and reserved-field Rlerror tests.
//// 真实 9P Goal 提交分派与预留字段 Rlerror 测试。

import authz/identity
import cbor_gleam as cbor
import gleam/bit_array
import gleam/dynamic/decode
import gleam/list
import gleam/string
import namespace/projection
import ninep/handler as connection
import ninep/wire
import sqlight
import store/connection as store_connection
import store/migrate
import store/node_identity

@external(erlang, "store_ffi", "make_temp_dir")
fn make_temp_dir(prefix: String) -> String

@external(erlang, "store_ffi", "remove_recursive")
fn remove_recursive(path: String) -> Nil

@external(erlang, "store_ffi", "priv_dir")
fn priv_dir(app: String) -> Result(String, String)

pub fn goal_write_when_canary_is_submitted_returns_einval_and_audits_test() {
  with_store(fn(store) {
    register_web_node(store)
    let state = attached_state(store)
    let source = manifest_with("strategy: { canary: [{ count: 1 }] }\n")
    let written = write_goal(state, 10, source)

    assert written.response == wire.ErrorReply(tag: 13, errno: 22)
    assert goal_count(store) == 0
    let #(rejected, receipt, receipt_size) = read_rejection(written.state, 20)
    assert receipt_size == bit_array.byte_size(receipt)
    let assert Ok(cbor.Map(receipt_fields)) = cbor.decode(receipt)
    assert list.key_find(receipt_fields, cbor.Text("code"))
      == Ok(cbor.Text("reserved_strategy_canary"))
    assert list.key_find(receipt_fields, cbor.Text("field"))
      == Ok(cbor.Text("strategy.canary"))
    assert list.key_find(receipt_fields, cbor.Text("reason"))
      == Ok(cbor.Text("strategy.canary is reserved until M1"))
    assert list.key_find(receipt_fields, cbor.Text("reserved_until"))
      == Ok(cbor.Text("M1"))
    let other = attached_state(store)
    let #(_other, other_receipt, _) = read_rejection(other, 30)
    assert cbor.decode(other_receipt) == Ok(cbor.Null)
    let assert Ok(rows) =
      sqlight.query(
        "SELECT actor, detail FROM audit WHERE action = 'goal.rejected'",
        on: store_connection.connection(store),
        with: [],
        expecting: rejection_decoder(),
      )
    let assert [#(actor, detail)] = rows
    assert actor == string.repeat("e", 64)
    let assert Ok(cbor.Map(fields)) = cbor.decode(detail)
    let assert Ok(cbor.Map(rejection)) =
      list.key_find(fields, cbor.Text("rejection"))
    let assert Ok(cbor.Text(code)) = list.key_find(rejection, cbor.Text("code"))
    let assert Ok(cbor.Text(reason)) =
      list.key_find(rejection, cbor.Text("reason"))
    assert code == "reserved_strategy_canary"
    assert string.contains(reason, "reserved until M1")
    let accepted =
      write_goal(rejected.state, 40, manifest_with("delivery: immediate\n"))
    let assert wire.WriteReply(tag: 43, ..) = accepted.response
    let #(_cleared, cleared_receipt, _) = read_rejection(accepted.state, 50)
    assert cbor.decode(cleared_receipt) == Ok(cbor.Null)
  })
}

pub fn goal_write_when_manifest_is_valid_returns_rwrite_and_persists_ulid_test() {
  with_store(fn(store) {
    register_web_node(store)
    let state = attached_state(store)
    let source = manifest_with("delivery: immediate\n")
    let written = write_goal(state, 20, source)

    assert written.response
      == wire.WriteReply(
        tag: 23,
        count: bit_array.byte_size(bit_array.from_string(source)),
      )
    let assert Ok(ids) =
      sqlight.query(
        "SELECT id FROM goals",
        on: store_connection.connection(store),
        with: [],
        expecting: decode.at([0], decode.string),
      )
    let assert [goal_id] = ids
    assert string.length(goal_id) == 26
    assert goal_id == string.uppercase(goal_id)
  })
}

fn write_goal(
  state: connection.State,
  tag: Int,
  source: String,
) -> connection.Outcome {
  let walked =
    connection.handle_request(
      state,
      wire.Walk(tag:, fid: 1, new_fid: tag + 100, names: ["goal", "new"]),
    )
  let assert wire.WalkReply(tag:, qids: [_, _]) = walked.response
  let stated =
    connection.handle_request(
      walked.state,
      wire.Getattr(tag: tag + 1, fid: tag + 100, request_mask: 0x7FF),
    )
  let assert wire.GetattrReply(mode: 128, ..) = stated.response
  connection.handle_request(
    stated.state,
    wire.Write(
      tag: tag + 3,
      fid: tag + 100,
      offset: 0,
      data: bit_array.from_string(source),
    ),
  )
}

fn read_rejection(
  state: connection.State,
  tag: Int,
) -> #(connection.Outcome, BitArray, Int) {
  let walked =
    connection.handle_request(
      state,
      wire.Walk(tag:, fid: 1, new_fid: tag + 100, names: [
        "sys",
        "last-rejection",
      ]),
    )
  let assert wire.WalkReply(tag:, qids: [_, _]) = walked.response
  let stated =
    connection.handle_request(
      walked.state,
      wire.Getattr(tag: tag + 1, fid: tag + 100, request_mask: 0x7FF),
    )
  let assert wire.GetattrReply(size:, ..) = stated.response
  let read =
    connection.handle_request(
      stated.state,
      wire.Read(tag: tag + 2, fid: tag + 100, offset: 0, count: 65_536),
    )
  let assert wire.ReadReply(data:, ..) = read.response
  #(read, data, size)
}

fn attached_state(store: store_connection.Store) -> connection.State {
  let assert Ok(connection_identity) =
    identity.assign(
      "developer",
      identity.Development,
      "people",
      string.repeat("e", 64),
    )
  let initial =
    connection.new_state_with_services(
      store,
      fn(_) { Ok([projection.Service(name: "web", node_class: "prod")]) },
      connection_identity,
    )
  let version =
    connection.handle_request(
      initial,
      wire.Version(tag: 1, msize: 65_540, version: "9P2000.L"),
    )
  let assert wire.VersionReply(tag: 1, ..) = version.response
  let attached =
    connection.handle_request(
      version.state,
      wire.Attach(
        tag: 2,
        fid: 1,
        auth_fid: 0xFFFF_FFFF,
        user: "ignored-user",
        root: "/",
        numeric_user: 0,
      ),
    )
  let assert wire.AttachReply(tag: 2, ..) = attached.response
  attached.state
}

fn register_web_node(store: store_connection.Store) -> Nil {
  let assert Ok(1) =
    node_identity.register(
      store:,
      name: "web",
      certificate_fingerprint: string.repeat("a", 64),
      node_class: "prod",
      now: 1_762_000_000_000,
      ttl_ms: 60_000,
    )
  Nil
}

fn manifest_with(extra: String) -> String {
  "goal: deploy\ntarget: { svc: web, nodes: { selector: {} } }\nsuccess: []\n"
  <> extra
}

fn goal_count(store: store_connection.Store) -> Int {
  let assert Ok(rows) =
    sqlight.query(
      "SELECT count(*) FROM goals",
      on: store_connection.connection(store),
      with: [],
      expecting: decode.at([0], decode.int),
    )
  let assert [count] = rows
  count
}

fn rejection_decoder() -> decode.Decoder(#(String, BitArray)) {
  use actor <- decode.subfield([0], decode.string)
  use detail <- decode.subfield([1], decode.bit_array)
  decode.success(#(actor, detail))
}

fn with_store(run: fn(store_connection.Store) -> Nil) -> Nil {
  let dir = make_temp_dir("hub-goal-submission-ninep-test")
  let assert Ok(store) = store_connection.open(dir <> "/hub.db")
  let assert Ok(priv) = priv_dir("hub")
  let assert Ok(_) =
    migrate.migrate(store:, migrations_dir: priv <> "/migrations")
  run(store)
  let assert Ok(_) = store_connection.close(store)
  remove_recursive(dir)
}
