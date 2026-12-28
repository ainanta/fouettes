//// Server-side authorization tests with operations and development views.
//// 使用运维与开发视图的服务端鉴权测试。

import authz/identity
import gleam/bit_array
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None}
import gleam/string
import namespace/projection
import ninep/handler as connection
import ninep/wire
import reviewer_fixtures
import sqlight
import store/connection as store_connection
import store/migrate
import store/registry
import verb/pipeline

@external(erlang, "store_ffi", "make_temp_dir")
fn make_temp_dir(prefix: String) -> String

@external(erlang, "store_ffi", "remove_recursive")
fn remove_recursive(path: String) -> Nil

@external(erlang, "store_ffi", "priv_dir")
fn priv_dir(app: String) -> Result(String, String)

pub fn walk_when_development_requests_hidden_or_missing_path_returns_enoent_test() {
  with_store(fn(store) {
    let development = attached_state(store, identity.Development)
    let hidden =
      connection.handle_request(
        development,
        walk(tag: 3, fid: 1, new_fid: 2, names: ["node"]),
      )
    assert hidden.response == wire.ErrorReply(tag: 3, errno: 2)
    let hidden_config =
      connection.handle_request(
        hidden.state,
        walk(tag: 8, fid: 1, new_fid: 2, names: ["config"]),
      )
    assert hidden_config.response == wire.ErrorReply(tag: 8, errno: 2)

    let missing =
      connection.handle_request(
        hidden_config.state,
        walk(tag: 4, fid: 1, new_fid: 2, names: ["missing"]),
      )
    assert missing.response == wire.ErrorReply(tag: 4, errno: 2)
    assert connection.fid_count(missing.state) == 1
    let assert Ok([3]) =
      sqlight.query(
        "SELECT COUNT(*) FROM audit WHERE action = 'namespace.access_rejected'",
        on: store_connection.connection(store),
        with: [],
        expecting: decode.at([0], decode.int),
      )
    let assert Ok(["test-fingerprint"]) =
      sqlight.query(
        "SELECT DISTINCT actor FROM audit WHERE action = 'namespace.access_rejected'",
        on: store_connection.connection(store),
        with: [],
        expecting: decode.at([0], decode.string),
      )

    let operations = attached_state(store, identity.Operations)
    let visible =
      connection.handle_request(
        operations,
        walk(tag: 5, fid: 1, new_fid: 2, names: ["node"]),
      )
    let assert wire.WalkReply(tag: 5, qids: [_]) = visible.response
    let config =
      connection.handle_request(
        visible.state,
        walk(tag: 6, fid: 1, new_fid: 3, names: ["config"]),
      )
    let stated =
      connection.handle_request(
        config.state,
        wire.Getattr(tag: 7, fid: 3, request_mask: 0x7FF),
      )
    let assert wire.GetattrReply(tag: 7, mode: 2_147_484_096, ..) =
      stated.response
    Nil
  })
}

pub fn readdir_when_development_reads_root_filters_before_pagination_test() {
  with_store(fn(store) {
    let development = attached_state(store, identity.Development)
    let read =
      connection.handle_request(
        development,
        wire.Read(tag: 3, fid: 1, offset: 0, count: 4096),
      )
    let assert wire.ReadReply(tag: 3, data:) = read.response
    let entries = decode_directory_entries(data)
    assert list.map(entries, fn(entry) { entry.0 })
      == ["goal", "intent", "svc", "sys"]
    assert list.map(entries, fn(entry) { entry.1 }) == [1, 2, 3, 4]

    let operations = attached_state(store, identity.Operations)
    let visible =
      connection.handle_request(
        operations,
        wire.Read(tag: 4, fid: 1, offset: 0, count: 4096),
      )
    let assert wire.ReadReply(tag: 4, data: operation_data) = visible.response
    assert list.map(decode_directory_entries(operation_data), fn(entry) {
        entry.0
      })
      == ["config", "goal", "intent", "node", "svc", "sys"]
  })
}

pub fn version_reset_when_development_reattaches_preserves_restricted_view_test() {
  with_store(fn(store) {
    let development = attached_state(store, identity.Development)
    let reset =
      connection.handle_request(
        development,
        wire.Version(tag: 3, msize: 65_540, version: "9P2000.L"),
      )
    assert connection.fid_count(reset.state) == 0
    let reattached = attach(reset.state, 4)
    let assert wire.AttachReply(tag: 4, ..) = reattached.response
    let hidden =
      connection.handle_request(
        reattached.state,
        walk(tag: 5, fid: 1, new_fid: 2, names: ["node"]),
      )
    assert hidden.response == wire.ErrorReply(tag: 5, errno: 2)
  })
}

pub fn write_when_client_ignores_read_only_mode_returns_eperm_test() {
  with_store(fn(store) {
    let state = attached_state(store, identity.Development)
    let walked =
      connection.handle_request(
        state,
        walk(tag: 3, fid: 1, new_fid: 2, names: ["sys", "status"]),
      )
    let assert wire.WalkReply(tag: 3, ..) = walked.response

    let stated =
      connection.handle_request(
        walked.state,
        wire.Getattr(tag: 4, fid: 2, request_mask: 0x7FF),
      )
    let assert wire.GetattrReply(tag: 4, mode: 256, ..) = stated.response

    let written =
      connection.handle_request(
        stated.state,
        wire.Write(tag: 5, fid: 2, offset: 0, data: <<"blocked">>),
      )
    assert written.response == wire.ErrorReply(tag: 5, errno: 1)

    let read =
      connection.handle_request(
        written.state,
        wire.Read(tag: 6, fid: 2, offset: 0, count: 3),
      )
    assert read.response == wire.ReadReply(tag: 6, data: <<"ok\n">>)
  })
}

pub fn read_when_service_ctl_is_read_write_returns_definition_and_allows_write_test() {
  with_store(fn(store) {
    register_verb(store, "svc.deploy")
    let state = attached_state(store, identity.Operations)
    let walked =
      connection.handle_request(
        state,
        walk(tag: 3, fid: 1, new_fid: 2, names: [
          "svc",
          "web",
          "ctl",
          "svc.deploy",
        ]),
      )
    let assert wire.WalkReply(tag: 3, ..) = walked.response

    let stated =
      connection.handle_request(
        walked.state,
        wire.Getattr(tag: 4, fid: 2, request_mask: 0x7FF),
      )
    let assert wire.GetattrReply(tag: 4, mode: 384, ..) = stated.response

    let read =
      connection.handle_request(
        stated.state,
        wire.Read(tag: 5, fid: 2, offset: 0, count: 1),
      )
    let assert wire.ReadReply(tag: 5, data: _) = read.response

    let written =
      connection.handle_request(
        read.state,
        wire.Write(tag: 6, fid: 2, offset: 0, data: <<"{}">>),
      )
    assert written.response == wire.WriteReply(tag: 6, count: 2)
  })
}

pub fn write_when_body_exceeds_64_kib_returns_e2big_test() {
  with_store(fn(store) {
    register_verb(store, "svc.deploy")
    let state = attached_state(store, identity.Operations)
    let walked =
      connection.handle_request(
        state,
        walk(tag: 3, fid: 1, new_fid: 2, names: [
          "svc",
          "web",
          "ctl",
          "svc.deploy",
        ]),
      )
    let body = bit_array.from_string(string.repeat("x", 65_537))
    let written =
      connection.handle_request(
        walked.state,
        wire.Write(tag: 4, fid: 2, offset: 0, data: body),
      )
    assert written.response == wire.ErrorReply(tag: 4, errno: 7)
  })
}

pub fn write_when_offset_is_nonzero_returns_einval_test() {
  with_store(fn(store) {
    register_verb(store, "svc.deploy")
    let state = attached_state(store, identity.Operations)
    let walked =
      connection.handle_request(
        state,
        walk(tag: 3, fid: 1, new_fid: 2, names: [
          "svc",
          "web",
          "ctl",
          "svc.deploy",
        ]),
      )
    let written =
      connection.handle_request(
        walked.state,
        wire.Write(tag: 4, fid: 2, offset: 1, data: <<"{}">>),
      )
    assert written.response == wire.ErrorReply(tag: 4, errno: 22)
  })
}

fn attached_state(
  store: store_connection.Store,
  key_class: identity.KeyClass,
) -> connection.State {
  let assert Ok(connection_identity) =
    identity.assign("test-key", key_class, "people", "test-fingerprint")
  let initial =
    connection.new_state_with_dependencies(
      store,
      fn(_store) { Ok([projection.Service(name: "web", node_class: "prod")]) },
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
  let attached = attach(version.state, 2)
  let assert wire.AttachReply(tag: 2, ..) = attached.response
  attached.state
}

fn attach(state: connection.State, tag: Int) -> connection.Outcome {
  connection.handle_request(
    state,
    wire.Attach(
      tag:,
      fid: 1,
      auth_fid: 0xFFFF_FFFF,
      user: "ignored-user",
      root: "/",
      numeric_user: 0,
    ),
  )
}

fn walk(
  tag tag: Int,
  fid fid: Int,
  new_fid new_fid: Int,
  names names: List(String),
) -> wire.Request {
  wire.Walk(tag:, fid:, new_fid:, names:)
}

fn decode_directory_entries(data: BitArray) -> List(#(String, Int)) {
  case data {
    <<>> -> []
    <<
      _qid_type:8,
      _version:little-size(32),
      _path:little-size(64),
      offset:little-size(64),
      _entry_type:8,
      name_length:little-size(16),
      encoded_name:bytes-size(name_length),
      rest:bits,
    >> -> {
      let assert Ok(name) = bit_array.to_string(encoded_name)
      [#(name, offset), ..decode_directory_entries(rest)]
    }
    _ -> []
  }
}

fn register_verb(store: store_connection.Store, name: String) -> Nil {
  let verb =
    registry.Verb(
      name:,
      node_classes: "prod",
      applies_to: "svc",
      request_schema: <<0xA0>>,
      preconditions: "true",
      inverse: name,
      touches_data: 0,
      snapshot_hook: None,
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

fn with_store(run: fn(store_connection.Store) -> Nil) -> Nil {
  let dir = make_temp_dir("hub-ninep-authz-test")
  let assert Ok(store) = store_connection.open(dir <> "/hub.db")
  let assert Ok(priv) = priv_dir("hub")
  let assert Ok(_) =
    migrate.migrate(store:, migrations_dir: priv <> "/migrations")
  run(store)
  let assert Ok(_) = store_connection.close(store)
  remove_recursive(dir)
}
