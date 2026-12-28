//// Real 9P goal-event stream pagination and append-prefix stability tests.
//// 真实 9P Goal 事件流分页与追加前缀稳定性测试。

import authz/identity
import cbor_gleam as cbor
import gleam/bit_array
import gleam/int
import gleam/list
import goal_fixtures
import ninep/handler.{type Outcome} as connection
import ninep/wire
import store/connection as store_connection
import store/goal as goal_store
import store/migrate

@external(erlang, "store_ffi", "make_temp_dir")
fn make_temp_dir(prefix: String) -> String

@external(erlang, "store_ffi", "remove_recursive")
fn remove_recursive(path: String) -> Nil

@external(erlang, "store_ffi", "priv_dir")
fn priv_dir(app: String) -> Result(String, String)

const goal_id = "01ARZ3NDEKTSV4RRFFQ69G5FAV"

pub fn events_when_offsets_are_read_out_of_order_reassemble_exactly_test() {
  with_store(fn(store) {
    goal_fixtures.ensure(store, goal_id)
    let state = attached_state(store)
    let walked =
      connection.handle_frame(
        state,
        walk_frame(tag: 3, fid: 1, new_fid: 2, names: [
          "goal",
          goal_id,
          "events",
        ]),
      )
    let assert wire.WalkReply(tag: 3, qids: [_, _, _]) = walked.response

    let initial =
      connection.handle_frame(
        walked.state,
        read_frame(tag: 4, fid: 2, offset: 0, count: 65_536),
      )
    let initial_bytes = read_data(initial)
    let initial_size = bit_array.byte_size(initial_bytes)
    let assert Ok(Nil) =
      goal_store.transition(
        store:,
        goal_id:,
        status: "running",
        actor: "planner",
        occurred_at: "2026-11-22T00:00:00.000Z",
        changed_at: 100,
      )
    let assert Ok(Nil) =
      goal_store.transition(
        store:,
        goal_id:,
        status: "verifying",
        actor: "planner",
        occurred_at: "2026-11-22T00:00:01.000Z",
        changed_at: 200,
      )

    let complete =
      connection.handle_frame(
        initial.state,
        read_frame(tag: 5, fid: 2, offset: 0, count: 65_536),
      )
    let complete_bytes = read_data(complete)
    let complete_size = bit_array.byte_size(complete_bytes)
    assert complete_size > initial_size
    let assert <<prefix:bytes-size(initial_size), _rest:bytes>> = complete_bytes
    assert prefix == initial_bytes

    let tail =
      connection.handle_frame(
        complete.state,
        read_frame(tag: 6, fid: 2, offset: 16, count: complete_size - 16),
      )
    let first =
      connection.handle_frame(
        tail.state,
        read_frame(tag: 7, fid: 2, offset: 0, count: 7),
      )
    let middle =
      connection.handle_frame(
        first.state,
        read_frame(tag: 8, fid: 2, offset: 7, count: 9),
      )
    let reassembled =
      [
        #(16, read_data(tail)),
        #(0, read_data(first)),
        #(7, read_data(middle)),
      ]
      |> list.sort(fn(left, right) { int.compare(left.0, right.0) })
      |> list.fold(<<>>, fn(encoded, page) { <<encoded:bits, page.1:bits>> })
    assert reassembled == complete_bytes

    let repeated =
      connection.handle_frame(
        middle.state,
        read_frame(tag: 9, fid: 2, offset: 7, count: 9),
      )
    assert read_data(repeated) == read_data(middle)
    let eof =
      connection.handle_frame(
        repeated.state,
        read_frame(tag: 10, fid: 2, offset: complete_size, count: 100),
      )
    assert read_data(eof) == <<>>

    let assert Ok(events) = goal_store.list_events(store:, goal_id:)
    assert list.map(events, fn(event) { event.sequence }) == [1, 2, 3]
    let stored_bytes =
      list.fold(events, <<>>, fn(encoded, event) {
        <<encoded:bits, event.encoded:bits>>
      })
    assert stored_bytes == complete_bytes
    list.each(events, fn(event) {
      let assert Ok(cbor.Map(_)) = cbor.decode(event.encoded)
      Nil
    })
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
      fn(_) { Ok([]) },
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

fn request_frame(opcode: Int, tag: Int, body: BitArray) -> BitArray {
  let size = bit_array.byte_size(body) + 7
  <<size:little-size(32), opcode:8, tag:little-size(16), body:bits>>
}

fn string_bytes(value: String) -> BitArray {
  let encoded = bit_array.from_string(value)
  <<bit_array.byte_size(encoded):little-size(16), encoded:bits>>
}

fn append(left: BitArray, right: BitArray) -> BitArray {
  <<left:bits, right:bits>>
}

fn with_store(run: fn(store_connection.Store) -> Nil) -> Nil {
  let dir = make_temp_dir("hub-goal-events-ninep-test")
  let assert Ok(store) = store_connection.open(dir <> "/hub.db")
  let assert Ok(priv) = priv_dir("hub")
  let assert Ok(_) =
    migrate.migrate(store:, migrations_dir: priv <> "/migrations")
  run(store)
  let assert Ok(_) = store_connection.close(store)
  remove_recursive(dir)
}
