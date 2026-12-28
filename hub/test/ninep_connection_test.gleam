//// Connection-state and operation-dispatch tests for the 9P server.
//// 9P 服务端的连接状态与操作分派测试。

import authz/identity
import gleam/list
import ninep/handler.{Outcome} as connection
import ninep/wire
import qid
import store/connection as store_connection
import store/migrate

@external(erlang, "store_ffi", "make_temp_dir")
fn make_temp_dir(prefix: String) -> String

@external(erlang, "store_ffi", "remove_recursive")
fn remove_recursive(path: String) -> Nil

@external(erlang, "store_ffi", "priv_dir")
fn priv_dir(app: String) -> Result(String, String)

pub fn version_when_valid_negotiates_within_server_bounds_test() {
  with_store(fn(store) {
    let initial = connection.new_state(store, test_identity())
    let low = connection.handle_request(initial, version(65_540))
    assert low.response
      == wire.VersionReply(tag: 1, msize: 65_540, version: "9P2000.L")
    assert !low.close
    assert connection.msize(low.state) == 65_540

    let high = connection.handle_request(initial, version(1_000_000))
    assert high.response
      == wire.VersionReply(tag: 1, msize: 131_072, version: "9P2000.L")
    assert connection.msize(high.state) == 131_072
  })
}

pub fn version_when_protocol_differs_returns_unknown_and_closes_test() {
  with_store(fn(store) {
    let outcome =
      connection.handle_request(
        connection.new_state(store, test_identity()),
        wire.Version(tag: 9, msize: 65_540, version: "9P2000"),
      )
    assert outcome.response
      == wire.VersionReply(tag: 9, msize: 65_540, version: "unknown")
    assert outcome.close
  })
}

pub fn version_when_msize_is_below_minimum_rejects_and_closes_test() {
  with_store(fn(store) {
    let outcome =
      connection.handle_request(
        connection.new_state(store, test_identity()),
        version(65_539),
      )
    assert outcome.response == wire.ErrorReply(tag: 1, errno: 22)
    assert outcome.close
  })
}

pub fn request_before_version_when_received_is_rejected_test() {
  with_store(fn(store) {
    let outcome =
      connection.handle_request(
        connection.new_state(store, test_identity()),
        clunk(1),
      )
    assert outcome.response == wire.ErrorReply(tag: 1, errno: 71)
    assert outcome.close
  })
}

pub fn attach_and_clunk_when_fid_is_live_update_only_local_state_test() {
  with_store(fn(store) {
    let state = negotiated_state(store)
    let attached = connection.handle_request(state, attach(7))
    let assert Ok(root_qid) = qid.from_path("/", qid.Directory, 0)
    assert attached.response == wire.AttachReply(tag: 2, qid: root_qid)
    assert connection.fid_count(attached.state) == 1
    assert connection.fid_count(state) == 0

    let clunked = connection.handle_request(attached.state, clunk(7))
    assert clunked.response == wire.ClunkReply(tag: 1)
    assert connection.fid_count(clunked.state) == 0
  })
}

pub fn attach_when_fid_or_view_is_invalid_rejects_without_mutation_test() {
  with_store(fn(store) {
    let attached = connection.handle_request(negotiated_state(store), attach(7))
    let duplicate = connection.handle_request(attached.state, attach(7))
    assert duplicate.response == wire.ErrorReply(tag: 2, errno: 17)
    assert connection.fid_count(duplicate.state) == 1

    let other_view =
      connection.handle_request(
        negotiated_state(store),
        wire.Attach(
          tag: 3,
          fid: 8,
          auth_fid: 0xFFFF_FFFF,
          user: "root",
          root: "private",
          numeric_user: 0,
        ),
      )
    assert other_view.response == wire.ErrorReply(tag: 3, errno: 22)
    assert connection.fid_count(other_view.state) == 0
  })
}

pub fn clunk_when_fid_is_unknown_returns_ebadf_test() {
  with_store(fn(store) {
    let outcome = connection.handle_request(negotiated_state(store), clunk(404))
    assert outcome.response == wire.ErrorReply(tag: 1, errno: 9)
  })
}

pub fn namespace_routes_when_fid_is_unknown_return_ebadf_test() {
  with_store(fn(store) {
    let state = negotiated_state(store)
    let requests = [
      wire.Walk(tag: 1, fid: 0, new_fid: 1, names: ["svc"]),
      wire.Read(tag: 2, fid: 0, offset: 0, count: 10),
      wire.Write(tag: 3, fid: 0, offset: 0, data: <<"x">>),
      wire.Getattr(tag: 4, fid: 0, request_mask: 0x7FF),
    ]
    list.each(requests, fn(request) {
      let tag = case request {
        wire.Walk(tag:, ..)
        | wire.Read(tag:, ..)
        | wire.Write(tag:, ..)
        | wire.Getattr(tag:, ..) -> tag
        _ -> 0
      }
      let outcome = connection.handle_request(state, request)
      assert outcome.response == wire.ErrorReply(tag:, errno: 9)
      assert !outcome.close
    })
  })
}

pub fn unsupported_operations_when_dispatched_return_eopnotsupp_test() {
  with_store(fn(store) {
    let state = negotiated_state(store)
    let opcodes = [8, 12, 14, 16, 30, 32, 52, 54, 58, 124, 126, 255]
    list.each(opcodes, fn(opcode) {
      let outcome =
        connection.handle_request(state, wire.Unsupported(tag: opcode, opcode:))
      assert outcome.response == wire.ErrorReply(tag: opcode, errno: 95)
    })
  })
}

pub fn version_when_repeated_clears_connection_fids_test() {
  with_store(fn(store) {
    let attached = connection.handle_request(negotiated_state(store), attach(7))
    let reset = connection.handle_request(attached.state, version(65_540))
    assert connection.fid_count(reset.state) == 0
  })
}

pub fn malformed_frame_when_dispatched_returns_einval_with_tag_test() {
  with_store(fn(store) {
    let outcome =
      connection.handle_frame(negotiated_state(store), <<
        8:little-size(32),
        120,
        0x34,
        0x12,
        0,
      >>)
    assert outcome.response == wire.ErrorReply(tag: 0x1234, errno: 22)
    assert !outcome.close
  })
}

fn test_identity() -> identity.Identity {
  let assert Ok(value) =
    identity.assign(
      "operations-key",
      identity.Operations,
      "people",
      "operations-fingerprint",
    )
  value
}

fn version(msize: Int) -> wire.Request {
  wire.Version(tag: 1, msize:, version: "9P2000.L")
}

fn attach(fid: Int) -> wire.Request {
  wire.Attach(
    tag: 2,
    fid:,
    auth_fid: 0xFFFF_FFFF,
    user: "root",
    root: "/",
    numeric_user: 0,
  )
}

fn clunk(fid: Int) -> wire.Request {
  wire.Clunk(tag: 1, fid:)
}

fn negotiated_state(store: store_connection.Store) -> connection.State {
  let Outcome(state:, ..) =
    connection.handle_request(
      connection.new_state(store, test_identity()),
      version(65_540),
    )
  state
}

fn with_store(run: fn(store_connection.Store) -> Nil) -> Nil {
  let dir = make_temp_dir("hub-ninep-connection-test")
  let assert Ok(store) = store_connection.open(dir <> "/hub.db")
  let assert Ok(priv) = priv_dir("hub")
  let assert Ok(_) =
    migrate.migrate(store:, migrations_dir: priv <> "/migrations")
  run(store)
  let assert Ok(_) = store_connection.close(store)
  remove_recursive(dir)
}
