//// Real-byte read-path tests over negotiation, attach, walk, read and getattr.
//// 覆盖协商、attach、walk、read 与 getattr 的真实字节读路径测试。

import authz/identity
import cbor_gleam as cbor
import gleam/bit_array
import gleam/list
import gleam/option.{None}
import namespace/projection
import ninep/handler.{type Outcome} as connection
import ninep/wire
import qid
import reviewer_fixtures
import store/connection as store_connection
import store/migrate
import store/qid_versions
import store/registry

@external(erlang, "store_ffi", "make_temp_dir")
fn make_temp_dir(prefix: String) -> String

@external(erlang, "store_ffi", "remove_recursive")
fn remove_recursive(path: String) -> Nil

@external(erlang, "store_ffi", "priv_dir")
fn priv_dir(app: String) -> Result(String, String)

pub fn status_path_when_walked_read_and_stat_use_real_wire_bytes_test() {
  with_store(fn(store) {
    let state = attached_state(store)
    let assert Ok(sys_qid) = qid.from_path("/sys", qid.Directory, 0)
    let assert Ok(status_qid) = qid.from_path("/sys/status", qid.File, 0)

    let walked =
      connection.handle_frame(
        state,
        walk_frame(tag: 3, fid: 1, new_fid: 2, names: ["sys", "status"]),
      )
    assert walked.response
      == wire.WalkReply(tag: 3, qids: [sys_qid, status_qid])
    assert wire.encode_response(walked.response)
      == <<35:little-size(32), 111, 3:little-size(16), 2:little-size(16)>>
      |> append(qid_bytes(sys_qid))
      |> append(qid_bytes(status_qid))
    assert connection.fid_count(walked.state) == 2

    let stated =
      connection.handle_frame(
        walked.state,
        getattr_frame(tag: 4, fid: 2, request_mask: 0x7FF),
      )
    assert stated.response
      == wire.GetattrReply(
        tag: 4,
        valid: 0x7FF,
        qid: status_qid,
        mode: 256,
        size: 3,
      )
    assert bit_array.byte_size(wire.encode_response(stated.response)) == 160

    let read =
      connection.handle_frame(
        stated.state,
        read_frame(tag: 5, fid: 2, offset: 1, count: 2),
      )
    assert read.response == wire.ReadReply(tag: 5, data: <<"k\n">>)
    assert wire.encode_response(read.response)
      == <<13:little-size(32), 117, 5:little-size(16), 2:little-size(32)>>
      |> append(<<"k\n">>)

    let eof =
      connection.handle_frame(
        read.state,
        read_frame(tag: 6, fid: 2, offset: 3, count: 20),
      )
    assert eof.response == wire.ReadReply(tag: 6, data: <<>>)
    assert wire.encode_response(eof.response)
      == <<11:little-size(32), 117, 6:little-size(16), 0:little-size(32)>>
  })
}

pub fn root_readdir_when_paginated_preserves_order_and_whole_entries_test() {
  with_store(fn(store) {
    let state = attached_state(store)
    let first =
      connection.handle_frame(
        state,
        read_frame(tag: 3, fid: 1, offset: 0, count: 4096),
      )
    let entries = decode_dirents(read_data(first))
    assert list.map(entries, fn(entry) { entry.0 })
      == ["config", "goal", "intent", "node", "svc", "sys"]
    assert list.map(entries, fn(entry) { entry.3 }) == [1, 2, 3, 4, 5, 6]
    assert list.map(entries, fn(entry) { entry.4 }) == [4, 4, 4, 4, 4, 4]
    assert_entries_match_paths(
      entries,
      ["/config", "/goal", "/intent", "/node", "/svc", "/sys"],
      qid.Directory,
    )

    let assert Ok(goal_qid) = qid.from_path("/goal", qid.Directory, 0)
    let first_size =
      bit_array.byte_size(wire.encode_directory_entry(
        name: "goal",
        qid: goal_qid,
        offset: 1,
        is_directory: True,
      ))
    let too_small =
      connection.handle_frame(
        first.state,
        read_frame(tag: 4, fid: 1, offset: 0, count: first_size - 1),
      )
    assert read_data(too_small) == <<>>

    let second =
      connection.handle_frame(
        too_small.state,
        read_frame(tag: 5, fid: 1, offset: 1, count: 4096),
      )
    let remaining = decode_dirents(read_data(second))
    assert list.map(remaining, fn(entry) { entry.0 })
      == ["goal", "intent", "node", "svc", "sys"]
    assert list.map(remaining, fn(entry) { entry.3 }) == [2, 3, 4, 5, 6]

    let past_end =
      connection.handle_frame(
        second.state,
        read_frame(tag: 6, fid: 1, offset: 99, count: 4096),
      )
    assert read_data(past_end) == <<>>
  })
}

pub fn ctl_readdir_when_registry_changes_is_immediately_visible_test() {
  with_store(fn(store) {
    let state = attached_state(store)
    let walked =
      connection.handle_frame(
        state,
        walk_frame(tag: 3, fid: 1, new_fid: 2, names: ["svc", "web", "ctl"]),
      )
    let assert wire.WalkReply(tag: 3, qids: [_svc, _web, _ctl]) =
      walked.response
    assert connection.fid_count(walked.state) == 2

    let empty =
      connection.handle_frame(
        walked.state,
        read_frame(tag: 4, fid: 2, offset: 0, count: 4096),
      )
    assert read_data(empty) == <<>>

    register_verb(store, "svc.stop", "prod,staging")
    register_verb(store, "svc.deploy", "prod")
    register_verb(store, "svc.restart", "staging")

    let visible =
      connection.handle_frame(
        empty.state,
        read_frame(tag: 5, fid: 2, offset: 0, count: 4096),
      )
    let entries = decode_dirents(read_data(visible))
    assert list.map(entries, fn(entry) { entry.0 })
      == ["svc.deploy", "svc.stop"]
    assert_entries_match_paths(
      entries,
      ["/svc/web/ctl/svc.deploy", "/svc/web/ctl/svc.stop"],
      qid.File,
    )

    register_verb(store, "svc.audit", "prod")
    let changed =
      connection.handle_frame(
        visible.state,
        read_frame(tag: 6, fid: 2, offset: 0, count: 4096),
      )
    let current = decode_dirents(read_data(changed))
    assert list.map(current, fn(entry) { entry.0 })
      == ["svc.audit", "svc.deploy", "svc.stop"]
    assert list.map(current, fn(entry) { entry.3 }) == [1, 2, 3]

    let verb =
      connection.handle_frame(
        changed.state,
        walk_frame(tag: 7, fid: 2, new_fid: 3, names: ["svc.audit"]),
      )
    let assert Ok(verb_qid) =
      qid.from_path("/svc/web/ctl/svc.audit", qid.File, 0)
    assert verb.response == wire.WalkReply(tag: 7, qids: [verb_qid])
    let definition =
      cbor.encode(
        cbor.Map([
          #(cbor.Text("inverse"), cbor.Text("svc.audit")),
          #(cbor.Text("preconditions"), cbor.Text("true")),
          #(cbor.Text("request_schema"), cbor.Bytes(<<0xA0>>)),
        ]),
      )
    let stated =
      connection.handle_frame(
        verb.state,
        getattr_frame(tag: 8, fid: 3, request_mask: 0x7FF),
      )
    assert stated.response
      == wire.GetattrReply(
        tag: 8,
        valid: 0x7FF,
        qid: verb_qid,
        mode: 384,
        size: bit_array.byte_size(definition),
      )
    let read =
      connection.handle_frame(
        stated.state,
        read_frame(tag: 9, fid: 3, offset: 0, count: 4096),
      )
    assert read_data(read) == definition
  })
}

pub fn walk_when_segments_are_invalid_or_leave_directory_rejects_cleanly_test() {
  with_store(fn(store) {
    let state = attached_state(store)
    let invalid =
      connection.handle_frame(
        state,
        walk_frame(tag: 3, fid: 1, new_fid: 2, names: [".."]),
      )
    assert invalid.response == wire.ErrorReply(tag: 3, errno: 2)
    assert connection.fid_count(invalid.state) == 1

    let assert Ok(sys_qid) = qid.from_path("/sys", qid.Directory, 0)
    let partial =
      connection.handle_frame(
        invalid.state,
        walk_frame(tag: 4, fid: 1, new_fid: 2, names: ["sys", ".."]),
      )
    assert partial.response == wire.WalkReply(tag: 4, qids: [sys_qid])
    assert connection.fid_count(partial.state) == 1

    let file =
      connection.handle_frame(
        partial.state,
        walk_frame(tag: 5, fid: 1, new_fid: 2, names: ["sys", "status"]),
      )
    let escaped =
      connection.handle_frame(
        file.state,
        walk_frame(tag: 6, fid: 2, new_fid: 3, names: ["child"]),
      )
    assert escaped.response == wire.ErrorReply(tag: 6, errno: 20)
    assert connection.fid_count(escaped.state) == 2

    let duplicate =
      connection.handle_frame(
        escaped.state,
        walk_frame(tag: 7, fid: 1, new_fid: 2, names: ["goal"]),
      )
    assert duplicate.response == wire.ErrorReply(tag: 7, errno: 17)

    let cloned =
      connection.handle_frame(
        duplicate.state,
        walk_frame(tag: 8, fid: 1, new_fid: 4, names: []),
      )
    let assert Ok(root_qid) = qid.from_path("/", qid.Directory, 0)
    assert cloned.response == wire.WalkReply(tag: 8, qids: [])
    assert connection.fid_count(cloned.state) == 3
    let cloned_stat =
      connection.handle_frame(
        cloned.state,
        getattr_frame(tag: 9, fid: 4, request_mask: 0x7FF),
      )
    assert cloned_stat.response
      == wire.GetattrReply(
        tag: 9,
        valid: 0x7FF,
        qid: root_qid,
        mode: 2_147_483_968,
        size: 0,
      )
  })
}

pub fn qid_when_version_advances_is_consistent_across_operations_test() {
  with_store(fn(store) {
    let assert Ok(1) = qid_versions.bump_on_write(store:, path: "/sys/status")
    let state = attached_state(store)
    let walked =
      connection.handle_frame(
        state,
        walk_frame(tag: 3, fid: 1, new_fid: 2, names: ["sys"]),
      )
    let listed =
      connection.handle_frame(
        walked.state,
        read_frame(tag: 4, fid: 2, offset: 0, count: 4096),
      )
    let entries = decode_dirents(read_data(listed))
    let assert Ok(receipt_qid) =
      qid.from_path("/sys/last-accepted", qid.File, 0)
    let assert Ok(rejection_qid) =
      qid.from_path("/sys/last-rejection", qid.File, 0)
    let assert Ok(status_qid) = qid.from_path("/sys/status", qid.File, 1)
    assert list.map(entries, fn(entry) { #(entry.0, entry.1, entry.2) })
      == [
        #("last-accepted", qid.path(receipt_qid), 0),
        #("last-rejection", qid.path(rejection_qid), 0),
        #("status", qid.path(status_qid), 1),
      ]

    let file =
      connection.handle_frame(
        listed.state,
        walk_frame(tag: 5, fid: 2, new_fid: 3, names: ["status"]),
      )
    assert file.response == wire.WalkReply(tag: 5, qids: [status_qid])
    let stated =
      connection.handle_frame(
        file.state,
        getattr_frame(tag: 6, fid: 3, request_mask: 0x7FF),
      )
    assert stated.response
      == wire.GetattrReply(
        tag: 6,
        valid: 0x7FF,
        qid: status_qid,
        mode: 256,
        size: 3,
      )
  })
}

fn attached_state(store: store_connection.Store) -> connection.State {
  let assert Ok(connection_identity) =
    identity.assign(
      "operations-key",
      identity.Operations,
      "people",
      "operations-fingerprint",
    )
  let initial =
    connection.new_state_with_services(
      store,
      fn(_store) { Ok([projection.Service(name: "web", node_class: "prod")]) },
      connection_identity,
    )
  let version =
    connection.handle_frame(
      initial,
      request_frame(100, 1, <<
        65_540:little-size(32),
        8:little-size(16),
        "9P2000.L":utf8,
      >>),
    )
  let assert wire.VersionReply(tag: 1, ..) = version.response
  let body =
    <<1:little-size(32), 0xFFFF_FFFF:little-size(32)>>
    |> append(string_bytes("root"))
    |> append(string_bytes("/"))
    |> append(<<0:little-size(32)>>)
  let attached =
    connection.handle_frame(version.state, request_frame(104, 2, body))
  let assert wire.AttachReply(tag: 2, ..) = attached.response
  attached.state
}

fn read_data(outcome: Outcome) -> BitArray {
  let assert wire.ReadReply(tag:, data:) = outcome.response
  let encoded = wire.encode_response(outcome.response)
  let assert <<
    _size:little-size(32),
    117,
    actual_tag:little-size(16),
    count:little-size(32),
    bytes:bytes-size(count),
  >> = encoded
  assert actual_tag == tag
  assert bytes == data
  data
}

fn assert_entries_match_paths(
  entries: List(#(String, Int, Int, Int, Int, Int)),
  paths: List(String),
  expected_type: qid.QidType,
) -> Nil {
  let expected_type_code = case expected_type {
    qid.Directory -> 0x80
    qid.File -> 0
  }
  let expected =
    list.map(paths, fn(path) {
      let assert Ok(value) = qid.from_path(path, expected_type, 0)
      #(qid.path(value), 0, expected_type_code)
    })
  assert list.map(entries, fn(entry) { #(entry.1, entry.2, entry.5) })
    == expected
}

fn decode_dirents(data: BitArray) -> List(#(String, Int, Int, Int, Int, Int)) {
  case data {
    <<>> -> []
    <<
      qid_type:8,
      version:little-size(32),
      path:little-size(64),
      offset:little-size(64),
      entry_type:8,
      name_length:little-size(16),
      encoded_name:bytes-size(name_length),
      rest:bits,
    >> -> {
      let assert Ok(name) = bit_array.to_string(encoded_name)
      [
        #(name, path, version, offset, entry_type, qid_type),
        ..decode_dirents(rest)
      ]
    }
    _ -> []
  }
}

fn register_verb(
  store: store_connection.Store,
  name: String,
  classes: String,
) -> Nil {
  let verb =
    registry.Verb(
      name:,
      node_classes: classes,
      applies_to: "svc",
      request_schema: <<0xA0>>,
      preconditions: "true",
      inverse: name,
      touches_data: 0,
      snapshot_hook: None,
      timeout_ms: 30_000,
      policy_default: "rollback",
      idempotent: 1,
      signature: <<"stub-signature">>,
      reviewers: "operations-key",
      registered_at: 1_762_000_000,
    )
  let assert Ok(Nil) =
    registry.register(
      store:,
      actor: "ops-key",
      occurred_at: "2026-11-15T00:00:00.000Z",
      verbs: [reviewer_fixtures.signed(verb)],
      verifier: reviewer_fixtures.verifier(),
    )
  Nil
}

fn walk_frame(
  tag tag: Int,
  fid fid: Int,
  new_fid new_fid: Int,
  names names: List(String),
) -> BitArray {
  let encoded_names =
    list.fold(names, <<>>, fn(acc, name) { append(acc, string_bytes(name)) })
  let body =
    <<
      fid:little-size(32),
      new_fid:little-size(32),
      list.length(names):little-size(16),
    >>
    |> append(encoded_names)
  request_frame(110, tag, body)
}

fn read_frame(
  tag tag: Int,
  fid fid: Int,
  offset offset: Int,
  count count: Int,
) -> BitArray {
  request_frame(116, tag, <<
    fid:little-size(32),
    offset:little-size(64),
    count:little-size(32),
  >>)
}

fn getattr_frame(
  tag tag: Int,
  fid fid: Int,
  request_mask mask: Int,
) -> BitArray {
  request_frame(24, tag, <<fid:little-size(32), mask:little-size(64)>>)
}

fn request_frame(opcode: Int, tag: Int, body: BitArray) -> BitArray {
  let size = bit_array.byte_size(body) + 7
  <<size:little-size(32), opcode:8, tag:little-size(16), body:bits>>
}

fn string_bytes(value: String) -> BitArray {
  let encoded = bit_array.from_string(value)
  <<bit_array.byte_size(encoded):little-size(16), encoded:bits>>
}

fn qid_bytes(value: qid.Qid) -> BitArray {
  let type_code = case qid.qid_type(value) {
    qid.File -> 0
    qid.Directory -> 0x80
  }
  <<
    type_code:8,
    qid.version(value):little-size(32),
    qid.path(value):little-size(64),
  >>
}

fn append(left: BitArray, right: BitArray) -> BitArray {
  <<left:bits, right:bits>>
}

fn with_store(run: fn(store_connection.Store) -> Nil) -> Nil {
  let dir = make_temp_dir("hub-ninep-read-path-test")
  let assert Ok(store) = store_connection.open(dir <> "/hub.db")
  let assert Ok(priv) = priv_dir("hub")
  let assert Ok(_) =
    migrate.migrate(store:, migrations_dir: priv <> "/migrations")
  run(store)
  let assert Ok(_) = store_connection.close(store)
  remove_recursive(dir)
}
