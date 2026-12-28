//// Connection-local accepted-write receipt tests.
//// 连接本地写入受理回执测试。

import authz/identity
import cbor_gleam as cbor
import gleam/bit_array
import gleam/dynamic/decode
import gleam/list
import gleam/option
import gleam/string
import namespace/projection
import ninep/handler as connection
import ninep/wire
import reviewer_fixtures
import sqlight
import store/connection as store_connection
import store/migrate
import store/node_identity
import store/registry
import verb/pipeline

@external(erlang, "store_ffi", "make_temp_dir")
fn make_temp_dir(prefix: String) -> String

@external(erlang, "store_ffi", "remove_recursive")
fn remove_recursive(path: String) -> Nil

@external(erlang, "store_ffi", "priv_dir")
fn priv_dir(app: String) -> Result(String, String)

pub fn last_accepted_when_writes_succeed_or_fail_is_fresh_and_connection_local_test() {
  with_store(fn(store) {
    register_web_node(store)
    let state = attached_state(store)
    let other = attached_state(store)

    let #(empty, empty_bytes, empty_size) = read_receipt(state, 3)
    assert empty_size == bit_array.byte_size(empty_bytes)
    assert_receipt(empty_bytes, option.None, option.None, option.None)

    let written =
      write_goal(empty.state, 10, manifest_with("delivery: immediate\n"))
    let assert wire.WriteReply(tag: 13, ..) = written.response
    let assert Ok([goal_id]) =
      sqlight.query(
        "SELECT id FROM goals",
        on: store_connection.connection(store),
        with: [],
        expecting: decode.at([0], decode.string),
      )
    let #(received, receipt_bytes, receipt_size) =
      read_receipt(written.state, 20)
    assert receipt_size == bit_array.byte_size(receipt_bytes)
    assert_receipt(
      receipt_bytes,
      option.Some(goal_id),
      option.None,
      option.Some("/goal/new"),
    )

    let #(other_receipt, other_bytes, _) = read_receipt(other, 30)
    assert_receipt(other_bytes, option.None, option.None, option.None)

    let rejected =
      write_goal(
        received.state,
        40,
        manifest_with("strategy: { canary: [{ count: 1 }] }\n"),
      )
    assert rejected.response == wire.ErrorReply(tag: 43, errno: 22)
    let #(cleared, cleared_bytes, _) = read_receipt(rejected.state, 50)
    assert_receipt(cleared_bytes, option.None, option.None, option.None)

    let #(other_unchanged, other_unchanged_bytes, _) =
      read_receipt(other_receipt.state, 60)
    assert_receipt(other_unchanged_bytes, option.None, option.None, option.None)
    let assert Ok(sys_children) =
      projection.read_directory(store:, path: "/sys")
    assert list.map(sys_children, fn(child) { child.name })
      == ["last-accepted", "last-rejection", "status"]
    let _ = cleared
    let _ = other_unchanged
    Nil
  })
}

pub fn last_accepted_when_ctl_is_accepted_contains_intent_identity_test() {
  with_store(fn(store) {
    register_web_node(store)
    register_verb(store)
    let state = attached_state(store)
    let walked =
      connection.handle_request(
        state,
        wire.Walk(tag: 3, fid: 1, new_fid: 2, names: [
          "svc", "web", "ctl", "svc.deploy",
        ]),
      )
    let assert wire.WalkReply(tag: 3, ..) = walked.response
    let written =
      connection.handle_request(
        walked.state,
        wire.Write(tag: 4, fid: 2, offset: 0, data: <<"{}">>),
      )
    assert written.response == wire.WriteReply(tag: 4, count: 2)
    let assert Ok([intent_id]) =
      sqlight.query(
        "SELECT intent_id FROM twrite_journal",
        on: store_connection.connection(store),
        with: [],
        expecting: decode.at([0], decode.bit_array),
      )
    let #(_read, receipt, _) = read_receipt(written.state, 5)
    assert_receipt(
      receipt,
      option.None,
      option.Some(intent_id),
      option.Some("/svc/web/ctl/svc.deploy"),
    )
  })
}

fn assert_receipt(
  encoded: BitArray,
  goal_id: option.Option(String),
  intent_id: option.Option(BitArray),
  path: option.Option(String),
) -> Nil {
  let assert Ok(cbor.Map(fields)) = cbor.decode(encoded)
  assert list.key_find(fields, cbor.Text("goal_id"))
    == Ok(case goal_id {
      option.Some(value) -> cbor.Text(value)
      option.None -> cbor.Null
    })
  assert list.key_find(fields, cbor.Text("intent_id"))
    == Ok(case intent_id {
      option.Some(value) -> cbor.Bytes(value)
      option.None -> cbor.Null
    })
  assert list.key_find(fields, cbor.Text("path"))
    == Ok(case path {
      option.Some(value) -> cbor.Text(value)
      option.None -> cbor.Null
    })
  Nil
}

fn read_receipt(
  state: connection.State,
  tag: Int,
) -> #(connection.Outcome, BitArray, Int) {
  let walked =
    connection.handle_request(
      state,
      wire.Walk(tag:, fid: 1, new_fid: tag + 100, names: [
        "sys",
        "last-accepted",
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
  connection.handle_request(
    walked.state,
    wire.Write(
      tag: tag + 3,
      fid: tag + 100,
      offset: 0,
      data: bit_array.from_string(source),
    ),
  )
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
    connection.new_state_with_dependencies(
      store,
      fn(_) { Ok([projection.Service(name: "web", node_class: "prod")]) },
      connection_identity,
      pipeline.Dependencies(
        ..pipeline.default_dependencies(),
        fencing_token: fn(_, _, _) { Ok(1) },
      ),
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
  let assert Ok(1) = store_node_register(store)
  Nil
}

fn store_node_register(store: store_connection.Store) -> Result(Int, _) {
  node_identity.register(
    store:,
    name: "web",
    certificate_fingerprint: string.repeat("a", 64),
    node_class: "prod",
    now: 1_762_000_000_000,
    ttl_ms: 60_000,
  )
}

fn register_verb(store: store_connection.Store) -> Nil {
  let verb =
    registry.Verb(
      name: "svc.deploy",
      node_classes: "prod",
      applies_to: "svc",
      request_schema: <<0xA0>>,
      preconditions: "true",
      inverse: "svc.deploy",
      touches_data: 0,
      snapshot_hook: option.None,
      timeout_ms: 30_000,
      policy_default: "rollback",
      idempotent: 1,
      signature: <<"test-signature">>,
      reviewers: "operations-key",
      registered_at: 1_762_000_000,
    )
  let assert Ok(Nil) =
    registry.register(
      store:,
      actor: "operations-key",
      occurred_at: "2026-11-15T00:00:00.000Z",
      verbs: [reviewer_fixtures.signed(verb)],
      verifier: reviewer_fixtures.verifier(),
    )
  Nil
}

fn manifest_with(extra: String) -> String {
  "goal: deploy\ntarget: { svc: web, nodes: { selector: {} } }\nsuccess: []\n"
  <> extra
}

fn with_store(run: fn(store_connection.Store) -> Nil) -> Nil {
  let dir = make_temp_dir("hub-last-accepted-test")
  let assert Ok(store) = store_connection.open(dir <> "/hub.db")
  let assert Ok(priv) = priv_dir("hub")
  let assert Ok(_) =
    migrate.migrate(store:, migrations_dir: priv <> "/migrations")
  run(store)
  let assert Ok(_) = store_connection.close(store)
  remove_recursive(dir)
}
