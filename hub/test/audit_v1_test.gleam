import gleam/bit_array
import gleam/list
import gleam/option.{None, Some}
import goal_fixtures
import namespace/projection
import qid
import store/anchor
import store/audit
import store/connection
import store/goal as goal_store
import store/migrate

const goal_id = "01ARZ3NDEKTSV4RRFFQ69G5FAV"

@external(erlang, "store_ffi", "make_temp_dir")
fn make_temp_dir(prefix: String) -> String

@external(erlang, "store_ffi", "remove_recursive")
fn remove_recursive(path: String) -> Nil

@external(erlang, "store_ffi", "priv_dir")
fn priv_dir(app: String) -> Result(String, String)

pub fn goal_lifecycle_when_audited_records_complete_field_matrix_test() {
  with_store(fn(store) {
    goal_fixtures.ensure(store, goal_id)
    let assert Ok(Nil) =
      goal_store.record_rejected(
        store:,
        actor: "operations-key",
        occurred_at: "2026-11-30T00:00:00.000Z",
        detail: <<0xa0>>,
      )
    let assert Ok(Nil) =
      goal_store.transition(
        store:,
        goal_id:,
        status: "running",
        actor: "planner",
        occurred_at: "2026-11-30T00:00:01.000Z",
        changed_at: 100,
      )
    let result = <<0xa1, 0x61, 0x78, 0x01>>
    let assert Ok(Nil) =
      goal_store.complete(
        store:,
        goal_id:,
        status: "success",
        result_bytes: result,
        actor: "planner",
        occurred_at: "2026-11-30T00:00:02.000Z",
        finished_at: 200,
      )

    let assert Ok([accepted, running, finished]) =
      audit.list_for_goal(store:, goal_id:)
    assert accepted.action == "goal.accepted"
    assert accepted.actor == "operations-key"
    assert accepted.qid_type == qid.Directory
    assert accepted.qid_version == 1
    assert accepted.verb == None
    assert accepted.args_hash == Some(audit.hash_cbor(<<0xa0>>))
    assert accepted.result_hash == None
    assert accepted.prev_hash == None
    assert accepted.goal_id == Some(goal_id)

    assert running.action == "goal.status_changed"
    assert running.qid_version == 2
    assert running.verb == None
    assert running.args_hash == None
    assert running.result_hash == None
    assert running.prev_hash == None

    assert finished.action == "goal.finished"
    assert finished.qid_version == 3
    assert finished.args_hash == None
    assert finished.result_hash == Some(audit.hash_cbor(result))
    assert finished.prev_hash == None

    let assert Ok(all_rows) =
      audit.list_range(store:, first_id: 1, last_id: 100)
    let assert [rejected] =
      list.filter(all_rows, fn(row) { row.action == "goal.rejected" })
    assert rejected.path == "/goal/new"
    assert rejected.qid_type == qid.File
    assert rejected.qid_version == 1
    assert rejected.verb == None
    assert rejected.args_hash == None
    assert rejected.result_hash == None
    assert rejected.goal_id == None
    assert rejected.prev_hash == None

    let assert Ok(trail) =
      projection.resolve_from_at(
        store:,
        path: "/goal/" <> goal_id <> "/audit-trail",
        services: fn(_) { Ok([]) },
        now: 1000,
      )
    assert trail.content
      == audit.encode_projection([accepted, running, finished])
  })
}

pub fn anchor_when_range_is_loaded_delegates_without_mutating_ledger_test() {
  with_store(fn(store) {
    goal_fixtures.ensure(store, goal_id)
    let assert Ok(Nil) =
      goal_store.transition(
        store:,
        goal_id:,
        status: "running",
        actor: "planner",
        occurred_at: "2026-11-30T00:00:01.000Z",
        changed_at: 100,
      )
    let assert Ok([first, second] as rows) =
      audit.list_for_goal(store:, goal_id:)

    let assert Ok(null_proof) =
      anchor.anchor_range(
        store:,
        first_id: first.id,
        last_id: second.id,
        anchor: anchor.null,
      )
    assert null_proof.algorithm == "null"
    assert null_proof.payload == <<>>
    assert null_proof.first_id == first.id
    assert null_proof.last_id == second.id

    let plugin = fn(range: anchor.RowRange) -> Result(
      anchor.Proof,
      anchor.AnchorError,
    ) {
      assert range.first_id == first.id
      assert range.last_id == second.id
      assert anchor.row_count(range) == 2
      Ok(anchor.Proof(
        first_id: range.first_id,
        last_id: range.last_id,
        algorithm: "test-proof",
        payload: audit.hash_cbor(audit.encode_projection(range.rows)),
      ))
    }
    let assert Ok(proof) =
      anchor.anchor_range(
        store:,
        first_id: first.id,
        last_id: second.id,
        anchor: plugin,
      )
    assert proof.algorithm == "test-proof"
    assert proof.payload == audit.hash_cbor(audit.encode_projection(rows))
    assert audit.list_for_goal(store:, goal_id:) == Ok(rows)

    let mismatched = fn(range: anchor.RowRange) {
      Ok(
        anchor.Proof(
          first_id: range.first_id + 1,
          last_id: range.last_id,
          algorithm: "test-proof",
          payload: <<>>,
        ),
      )
    }
    assert anchor.anchor_range(
        store:,
        first_id: first.id,
        last_id: second.id,
        anchor: mismatched,
      )
      == Error(anchor.ProofRangeMismatch)

    assert anchor.anchor_range(
        store:,
        first_id: 0,
        last_id: 1,
        anchor: anchor.null,
      )
      == Error(anchor.InvalidRange)
    assert anchor.anchor_range(
        store:,
        first_id: 2,
        last_id: 1,
        anchor: anchor.null,
      )
      == Error(anchor.InvalidRange)
    assert anchor.anchor_range(
        store:,
        first_id: 100,
        last_id: 101,
        anchor: anchor.null,
      )
      == Error(anchor.EmptyRange)
  })
}

pub fn hash_cbor_when_input_is_empty_map_matches_sha256_vector_test() {
  assert bit_array.base16_encode(audit.hash_cbor(<<0xa0>>))
    == "C19A797FA1FD590CD2E5B42D1CF5F246E29B91684E2F87404B81DC345C7A56A0"
}

fn with_store(run: fn(connection.Store) -> Nil) -> Nil {
  let dir = make_temp_dir("hub-audit-v1-test")
  let assert Ok(store) = connection.open(dir <> "/hub.db")
  let assert Ok(priv) = priv_dir("hub")
  let assert Ok(_) =
    migrate.migrate(store:, migrations_dir: priv <> "/migrations")
  run(store)
  let assert Ok(_) = connection.close(store)
  remove_recursive(dir)
}
