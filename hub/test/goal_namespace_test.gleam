//// Goal member projections, lifecycle visibility, QIDs and audit consistency tests.
//// Goal 成员投影、生命周期可见性、QID 与审计一致性测试。

import cbor_gleam as cbor
import gleam/list
import goal_fixtures
import namespace/projection
import qid
import sqlight
import store/audit
import store/connection
import store/goal as goal_store
import store/migrate

@external(erlang, "store_ffi", "make_temp_dir")
fn make_temp_dir(prefix: String) -> String

@external(erlang, "store_ffi", "remove_recursive")
fn remove_recursive(path: String) -> Nil

@external(erlang, "store_ffi", "priv_dir")
fn priv_dir(app: String) -> Result(String, String)

const goal_id = "01ARZ3NDEKTSV4RRFFQ69G5FAV"

const occurred_at = "2026-11-22T00:00:00.000Z"

pub fn goal_projection_when_accepted_lists_members_and_immutable_spec_test() {
  with_store(fn(store) {
    goal_fixtures.ensure(store, goal_id)
    let assert Ok(goals) = read_directory(store, "/goal", 1000)
    assert list.map(goals, fn(child) { child.name }) == [goal_id, "new"]

    let assert Ok(members) = read_directory(store, "/goal/" <> goal_id, 1000)
    assert list.map(members, fn(child) { child.name })
      == ["audit-trail", "ctl", "events", "spec", "status"]
    let assert Ok([]) =
      read_directory(store, "/goal/" <> goal_id <> "/ctl", 1000)
    assert resolve(store, "/goal/" <> goal_id <> "/result", 1000)
      == Error(projection.NotFound)
    assert resolve(store, "/goal/" <> goal_id <> "/ctl/approve-rollback", 1000)
      == Error(projection.NotFound)

    let assert Ok(spec) = resolve(store, "/goal/" <> goal_id <> "/spec", 1000)
    assert spec.content == <<0xa0>>
    assert qid.version(spec.qid) == 0

    let assert Ok(status) =
      resolve(store, "/goal/" <> goal_id <> "/status", 1000)
    let assert Ok(cbor.Map(fields)) = cbor.decode(status.content)
    assert list.key_find(fields, cbor.Text("state"))
      == Ok(cbor.Text("accepted"))
    assert list.key_find(fields, cbor.Text("uncertain")) == Ok(cbor.Bool(False))
    assert list.key_find(fields, cbor.Text("awaiting_approval"))
      == Ok(cbor.Bool(False))

    let assert Ok([event]) = goal_store.list_events(store:, goal_id:)
    assert event.sequence == 1
    let assert Ok(cbor.Map(event_fields)) = cbor.decode(event.encoded)
    assert list.key_find(event_fields, cbor.Text("action"))
      == Ok(cbor.Text("goal.accepted"))

    let assert Ok(trail) =
      resolve(store, "/goal/" <> goal_id <> "/audit-trail", 1000)
    let assert Ok(cbor.Array([cbor.Map(audit_fields)])) =
      cbor.decode(trail.content)
    assert list.key_find(audit_fields, cbor.Text("action"))
      == Ok(cbor.Text("goal.accepted"))
    assert_audit_projection_matches_store(store, trail.content)
  })
}

pub fn goal_projection_when_state_changes_updates_only_changed_member_qids_test() {
  with_store(fn(store) {
    goal_fixtures.ensure(store, goal_id)
    let assert Ok(spec_before) =
      resolve(store, "/goal/" <> goal_id <> "/spec", 1000)
    let assert Ok(status_before) =
      resolve(store, "/goal/" <> goal_id <> "/status", 1000)
    let assert Ok(events_before) =
      resolve(store, "/goal/" <> goal_id <> "/events", 1000)
    let assert Ok(trail_before) =
      resolve(store, "/goal/" <> goal_id <> "/audit-trail", 1000)
    assert qid.version(status_before.qid) == 0
    assert qid.version(events_before.qid) == 1
    assert qid.version(trail_before.qid) == 1

    let assert Ok(Nil) =
      goal_store.transition(
        store:,
        goal_id:,
        status: "running",
        actor: "planner",
        occurred_at:,
        changed_at: 100,
      )
    let assert Ok(spec_running) =
      resolve(store, "/goal/" <> goal_id <> "/spec", 1000)
    let assert Ok(status_running) =
      resolve(store, "/goal/" <> goal_id <> "/status", 1000)
    let assert Ok(events_running) =
      resolve(store, "/goal/" <> goal_id <> "/events", 1000)
    let assert Ok(trail_running) =
      resolve(store, "/goal/" <> goal_id <> "/audit-trail", 1000)
    assert spec_running == spec_before
    assert qid.version(status_running.qid) == 1
    assert qid.version(events_running.qid) == 2
    assert qid.version(trail_running.qid) == 2
    assert_status_state(status_running.content, "running")
    assert_audit_projection_matches_store(store, trail_running.content)

    let assert Ok(Nil) =
      goal_store.transition(
        store:,
        goal_id:,
        status: "running",
        actor: "planner",
        occurred_at:,
        changed_at: 101,
      )
    let assert Ok(status_replayed) =
      resolve(store, "/goal/" <> goal_id <> "/status", 1000)
    let assert Ok(events_replayed) =
      resolve(store, "/goal/" <> goal_id <> "/events", 1000)
    assert status_replayed == status_running
    assert events_replayed == events_running

    let result = <<0xa1, 0x61, 0x78, 0x01>>
    let assert Ok(Nil) =
      goal_store.complete(
        store:,
        goal_id:,
        status: "success",
        result_bytes: result,
        actor: "planner",
        occurred_at:,
        finished_at: 200,
      )
    let assert Ok(members) = read_directory(store, "/goal/" <> goal_id, 1000)
    assert list.map(members, fn(child) { child.name })
      == ["audit-trail", "ctl", "events", "result", "spec", "status"]
    let assert Ok(completed_result) =
      resolve(store, "/goal/" <> goal_id <> "/result", 1000)
    assert completed_result.content == result
    assert qid.version(completed_result.qid) == 1
    let assert Ok(spec_completed) =
      resolve(store, "/goal/" <> goal_id <> "/spec", 1000)
    assert spec_completed == spec_before
    let assert Ok(status_completed) =
      resolve(store, "/goal/" <> goal_id <> "/status", 1000)
    assert_status_state(status_completed.content, "success")
    assert qid.version(status_completed.qid) == 2
    let assert Ok([_, _, _]) = goal_store.list_events(store:, goal_id:)

    let assert Ok(Nil) =
      goal_store.complete(
        store:,
        goal_id:,
        status: "success",
        result_bytes: result,
        actor: "planner",
        occurred_at:,
        finished_at: 200,
      )
    let assert Ok(result_replayed) =
      resolve(store, "/goal/" <> goal_id <> "/result", 1000)
    assert result_replayed == completed_result
    let assert Ok([_, _, _]) = goal_store.list_events(store:, goal_id:)
    let assert Error(goal_store.AlreadyFinished(goal_id: rejected_id)) =
      goal_store.complete(
        store:,
        goal_id:,
        status: "success",
        result_bytes: <<0xa0>>,
        actor: "planner",
        occurred_at:,
        finished_at: 201,
      )
    assert rejected_id == goal_id
  })
}

pub fn goal_projection_when_finished_goal_turns_cold_preserves_audit_and_events_test() {
  with_store(fn(store) {
    goal_fixtures.ensure(store, goal_id)
    let finished_at = 1_000_000
    let assert Ok(Nil) =
      goal_store.complete(
        store:,
        goal_id:,
        status: "success",
        result_bytes: <<0xa0>>,
        actor: "planner",
        occurred_at:,
        finished_at:,
      )
    let hot_deadline = finished_at + 604_800_000
    let assert Ok(warm) =
      resolve(store, "/goal/" <> goal_id <> "/status", hot_deadline - 1000)
    assert_status_state(warm.content, "success")
    let assert Ok(warm_goals) =
      read_directory(store, "/goal", hot_deadline - 1000)
    assert list.map(warm_goals, fn(child) { child.name }) == [goal_id, "new"]
    let assert Ok(before_audit) = audit.list_for_goal(store:, goal_id:)
    let assert Ok(before_events) = goal_store.list_events(store:, goal_id:)

    assert resolve(store, "/goal/" <> goal_id, hot_deadline)
      == Error(projection.NotFound)
    assert resolve(store, "/goal/" <> goal_id <> "/spec", hot_deadline)
      == Error(projection.NotFound)
    assert resolve(store, "/goal/" <> goal_id, hot_deadline + 1000)
      == Error(projection.NotFound)
    let assert Ok(goals) = read_directory(store, "/goal", hot_deadline)
    assert list.map(goals, fn(child) { child.name }) == ["new"]
    let assert Ok(cold_goals) =
      read_directory(store, "/goal", hot_deadline + 1000)
    assert list.map(cold_goals, fn(child) { child.name }) == ["new"]
    let assert Ok(after_audit) = audit.list_for_goal(store:, goal_id:)
    let assert Ok(after_events) = goal_store.list_events(store:, goal_id:)
    assert after_audit == before_audit
    assert after_events == before_events
  })
}

pub fn goal_transition_when_audit_fails_rolls_back_status_event_and_qids_test() {
  with_store(fn(store) {
    goal_fixtures.ensure(store, goal_id)
    let assert Ok(Nil) =
      sqlight.exec(
        "CREATE TRIGGER reject_goal_transition_audit BEFORE INSERT ON audit WHEN NEW.action = 'goal.status_changed' BEGIN SELECT RAISE(ABORT, 'injected transition audit failure'); END",
        on: connection.connection(store),
      )
    let assert Error(goal_store.SqlError(_)) =
      goal_store.transition(
        store:,
        goal_id:,
        status: "running",
        actor: "planner",
        occurred_at:,
        changed_at: 100,
      )
    let assert Ok(status) =
      resolve(store, "/goal/" <> goal_id <> "/status", 1000)
    let assert Ok(events) =
      resolve(store, "/goal/" <> goal_id <> "/events", 1000)
    let assert Ok(trail) =
      resolve(store, "/goal/" <> goal_id <> "/audit-trail", 1000)
    assert_status_state(status.content, "accepted")
    assert qid.version(status.qid) == 0
    assert qid.version(events.qid) == 1
    assert qid.version(trail.qid) == 1
    let assert Ok([_]) = goal_store.list_events(store:, goal_id:)
    let assert Ok([_]) = audit.list_for_goal(store:, goal_id:)
    Nil
  })
}

pub fn goal_events_when_mutated_directly_reject_update_and_delete_test() {
  with_store(fn(store) {
    goal_fixtures.ensure(store, goal_id)
    let assert Error(_) =
      sqlight.exec(
        "UPDATE goal_events SET event_cbor = X'A0'",
        on: connection.connection(store),
      )
    let assert Error(_) =
      sqlight.exec("DELETE FROM goal_events", on: connection.connection(store))
    let assert Ok([event]) = goal_store.list_events(store:, goal_id:)
    assert event.sequence == 1
  })
}

fn assert_audit_projection_matches_store(
  store: connection.Store,
  content: BitArray,
) -> Nil {
  let assert Ok(rows) = audit.list_for_goal(store:, goal_id:)
  assert content == audit.encode_projection(rows)
}

fn assert_status_state(content: BitArray, expected: String) -> Nil {
  let assert Ok(cbor.Map(fields)) = cbor.decode(content)
  assert list.key_find(fields, cbor.Text("state")) == Ok(cbor.Text(expected))
}

fn resolve(
  store: connection.Store,
  path: String,
  now: Int,
) -> Result(projection.Entry, projection.ProjectionError) {
  projection.resolve_from_at(store:, path:, services: fn(_) { Ok([]) }, now:)
}

fn read_directory(
  store: connection.Store,
  path: String,
  now: Int,
) -> Result(List(projection.Child), projection.ProjectionError) {
  projection.read_directory_from_at(
    store:,
    path:,
    services: fn(_) { Ok([]) },
    now:,
  )
}

fn with_store(run: fn(connection.Store) -> Nil) -> Nil {
  let dir = make_temp_dir("hub-goal-namespace-test")
  let assert Ok(store) = connection.open(dir <> "/hub.db")
  let assert Ok(priv) = priv_dir("hub")
  let assert Ok(_) =
    migrate.migrate(store:, migrations_dir: priv <> "/migrations")
  run(store)
  let assert Ok(_) = connection.close(store)
  remove_recursive(dir)
}
