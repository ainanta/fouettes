//// Target-lock conflict matrix, ctl check semantics and crash reconciliation.
//// 目标锁冲突矩阵、ctl 检查语义与崩溃对账测试。

import cbor_gleam as cbor
import gleam/list
import gleam/option.{None}
import gleam/string
import goal/playbook
import sqlight
import store/audit
import store/connection
import store/goal as goal_store
import store/migrate
import store/target_lock

@external(erlang, "store_ffi", "make_temp_dir")
fn make_temp_dir(prefix: String) -> String

@external(erlang, "store_ffi", "remove_recursive")
fn remove_recursive(path: String) -> Nil

@external(erlang, "store_ffi", "priv_dir")
fn priv_dir(app: String) -> Result(String, String)

const goal_a = "01ARZ3NDEKTSV4RRFFQ69G5FAV"

const goal_b = "01ARZ3NDEKTSV4RRFFQ69G5FAW"

const occurred_at = "2026-11-22T00:00:00.000Z"

pub fn accept_when_same_service_and_node_conflicts_rolls_back_second_goal_test() {
  with_store(fn(store) {
    let assert Ok(Nil) = accept_goal(store, goal_a, "web", "web")
    assert accept_goal(store, goal_b, "web", "web")
      == Error(goal_store.TargetLocked("/svc/web"))
    let assert Ok(found) = goal_store.get_hot(store:, goal_id: goal_b, now: 0)
    assert found == None
    let assert Ok(locks) = target_lock.list_for_goal(store:, goal_id: goal_a)
    assert locks == [#("web", "web")]
  })
}

pub fn accept_when_node_differs_allows_same_service_test() {
  with_store(fn(store) {
    let assert Ok(Nil) = accept_goal(store, goal_a, "web", "web")
    let assert Ok(Nil) = accept_goal(store, goal_b, "web", "node-b")
    let assert Ok(locks) = target_lock.list_for_goal(store:, goal_id: goal_b)
    assert locks == [#("web", "node-b")]
  })
}

pub fn accept_when_service_differs_allows_same_node_test() {
  with_store(fn(store) {
    let assert Ok(Nil) = accept_goal(store, goal_a, "web", "web")
    let assert Ok(Nil) = accept_goal(store, goal_b, "db", "web")
    let assert Ok(locks) = target_lock.list_for_goal(store:, goal_id: goal_b)
    assert locks == [#("db", "web")]
  })
}

pub fn acquire_when_goal_reacquires_own_target_is_idempotent_test() {
  with_store(fn(store) {
    let assert Ok(Nil) = accept_goal(store, goal_a, "web", "web")
    let assert Ok(Nil) =
      target_lock.acquire_in_transaction(
        store:,
        goal_id: goal_a,
        service: "web",
        node: "web",
      )
    let assert Ok(locks) = target_lock.list_for_goal(store:, goal_id: goal_a)
    assert locks == [#("web", "web")]
  })
}

pub fn complete_when_goal_finishes_releases_lock_for_next_goal_test() {
  with_store(fn(store) {
    let assert Ok(Nil) = accept_goal(store, goal_a, "web", "web")
    complete_goal(store, goal_a)
    let assert Ok(locks) = target_lock.list_for_goal(store:, goal_id: goal_a)
    assert locks == []
    let assert Ok(Nil) = accept_goal(store, goal_b, "web", "web")
    let assert Ok(reacquired) =
      target_lock.list_for_goal(store:, goal_id: goal_b)
    assert reacquired == [#("web", "web")]
  })
}

pub fn check_ctl_when_standalone_write_hits_locked_service_is_busy_test() {
  with_store(fn(store) {
    let assert Ok(Nil) = accept_goal(store, goal_a, "web", "web")
    assert target_lock.check_ctl_in_transaction(store, "/svc/web", "")
      == Error(target_lock.TargetBusy("/svc/web"))
    assert target_lock.check_ctl_in_transaction(store, "/svc/web", goal_b)
      == Error(target_lock.TargetBusy("/svc/web"))
    assert target_lock.check_ctl_in_transaction(store, "/svc/web", goal_a)
      == Ok(Nil)
    assert target_lock.check_ctl_in_transaction(store, "/svc/other", "")
      == Ok(Nil)
  })
}

pub fn check_ctl_when_goal_finished_allows_standalone_and_late_writes_test() {
  with_store(fn(store) {
    let assert Ok(Nil) = accept_goal(store, goal_a, "web", "web")
    complete_goal(store, goal_a)
    assert target_lock.check_ctl_in_transaction(store, "/svc/web", "")
      == Ok(Nil)
    // NOTE: a late goal-correlated write on an unlocked target passes the lock
    // stage so the budget layer still rejects it with the finished-goal semantics.
    // 已完结 Goal 的迟到关联写入在无锁目标上放行锁阶段，由预算层按完结语义拒绝。
    assert target_lock.check_ctl_in_transaction(store, "/svc/web", goal_a)
      == Ok(Nil)
  })
}

pub fn reconcile_when_finished_goal_retains_lock_releases_and_audits_test() {
  with_store(fn(store) {
    let assert Ok(Nil) = accept_goal(store, goal_a, "web", "web")
    // NOTE: simulate a crash between the terminal state write and the lock
    // release by finishing the goal row directly, bypassing the release path.
    // 直接完结 Goal 行、绕过释放路径，模拟终态写入与锁释放之间的崩溃。
    let assert Ok(Nil) =
      sqlight.exec(
        "UPDATE goals SET status = 'failed', finished_at = 1, result = X'A0' WHERE id = '"
          <> goal_a
          <> "'",
        on: connection.connection(store),
      )
    let assert Ok(outcome) = target_lock.reconcile(store:, occurred_at:)
    assert outcome
      == target_lock.Reconciliation(released: [goal_a], reacquired: [])
    let assert Ok(locks) = target_lock.list_for_goal(store:, goal_id: goal_a)
    assert locks == []
    assert_reconcile_audit(store, goal_a, "release")
    let assert Ok(idempotent) = target_lock.reconcile(store:, occurred_at:)
    assert idempotent
      == target_lock.Reconciliation(released: [], reacquired: [])
  })
}

pub fn reconcile_when_live_goal_lost_lock_reacquires_and_audits_test() {
  with_store(fn(store) {
    let assert Ok(Nil) = accept_goal(store, goal_a, "web", "web")
    let assert Ok(Nil) =
      sqlight.exec(
        "DELETE FROM target_locks WHERE goal_id = '" <> goal_a <> "'",
        on: connection.connection(store),
      )
    let assert Ok(outcome) = target_lock.reconcile(store:, occurred_at:)
    assert outcome
      == target_lock.Reconciliation(released: [], reacquired: [goal_a])
    let assert Ok(locks) = target_lock.list_for_goal(store:, goal_id: goal_a)
    assert locks == [#("web", "web")]
    assert_reconcile_audit(store, goal_a, "acquire")
  })
}

pub fn reconcile_when_reacquisition_conflicts_aborts_and_rolls_back_test() {
  with_store(fn(store) {
    let assert Ok(Nil) = accept_goal(store, goal_a, "web", "web")
    let assert Ok(Nil) =
      sqlight.exec(
        "DELETE FROM target_locks WHERE goal_id = '" <> goal_a <> "'",
        on: connection.connection(store),
      )
    let assert Ok(Nil) = accept_goal(store, goal_b, "web", "web")
    assert target_lock.reconcile(store:, occurred_at:)
      == Error(target_lock.TargetBusy("/svc/web"))
    let assert Ok(locks_a) = target_lock.list_for_goal(store:, goal_id: goal_a)
    assert locks_a == []
    let assert Ok(locks_b) = target_lock.list_for_goal(store:, goal_id: goal_b)
    assert locks_b == [#("web", "web")]
  })
}

fn accept_goal(
  store: connection.Store,
  goal_id: String,
  service: String,
  node: String,
) -> Result(Nil, goal_store.GoalError) {
  goal_store.record_accepted(
    store:,
    goal: goal_store.Goal(
      id: goal_id,
      actor: "operations-key",
      goal_kind: "deploy",
      target_service: service,
      target_node: node,
      manifest_cbor: <<0xa0>>,
      manifest_hash: string.repeat("0", 64),
      budget: playbook.default_limits(),
      status: "accepted",
      created_at: 0,
    ),
    occurred_at:,
    detail: <<0xa0>>,
  )
}

fn complete_goal(store: connection.Store, goal_id: String) -> Nil {
  let assert Ok(Nil) =
    goal_store.complete(
      store:,
      goal_id:,
      status: "success",
      result_bytes: <<0xa0>>,
      actor: "planner",
      occurred_at:,
      finished_at: 100,
    )
  Nil
}

fn assert_reconcile_audit(
  store: connection.Store,
  goal_id: String,
  operation: String,
) -> Nil {
  let assert Ok(rows) = audit.list_for_goal(store:, goal_id:)
  let assert [row] =
    list.filter(rows, fn(row) { row.action == "goal.lock_reconciled" })
  assert row.actor == "hub-startup"
  let assert Ok(cbor.Map(fields)) = cbor.decode(row.detail)
  let assert Ok(cbor.Text(actual)) =
    list.key_find(fields, cbor.Text("operation"))
  assert actual == operation
  Nil
}

fn with_store(run: fn(connection.Store) -> Nil) -> Nil {
  let dir = make_temp_dir("hub-target-lock-test")
  let assert Ok(store) = connection.open(dir <> "/hub.db")
  let assert Ok(priv) = priv_dir("hub")
  let assert Ok(_) =
    migrate.migrate(store:, migrations_dir: priv <> "/migrations")
  run(store)
  let assert Ok(_) = connection.close(store)
  remove_recursive(dir)
}
