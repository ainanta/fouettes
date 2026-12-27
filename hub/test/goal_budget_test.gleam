//// Goal budget boundaries, accounting balance, replan and deadline integration tests.
//// Goal 预算边界、账务平衡、重规划与 deadline 集成测试。

import gleam/dynamic/decode
import gleam/int
import gleam/option.{None, Some}
import goal/budget
import goal/engine
import goal_fixtures
import intent
import manifest/types.{BudgetLimits, Duration}
import sqlight
import store/budget as budget_store
import store/connection
import store/journal
import store/migrate
import store/response

const goal_id = "01ARZ3NDEKTSV4RRFFQ69G5FAV"

const occurred_at = "2026-11-22T00:00:00.000Z"

@external(erlang, "store_ffi", "make_temp_dir")
fn make_temp_dir(prefix: String) -> String

@external(erlang, "store_ffi", "remove_recursive")
fn remove_recursive(path: String) -> Nil

@external(erlang, "store_ffi", "priv_dir")
fn priv_dir(app: String) -> Result(String, String)

pub fn action_budget_when_direct_dispatch_bypasses_pipeline_rejects_overdraft_test() {
  with_store(fn(store) {
    goal_fixtures.ensure_with_budget(
      store,
      goal_id,
      limits(
        max_actions: 1,
        max_replans: 0,
        deadline_ms: 1000,
        cooldown: 0,
        window: 0,
      ),
    )
    let assert Ok(Nil) = append_result(store, 1)
    let assert Error(journal.BudgetFailed(budget_store.LimitExceeded(
      budget.MaxActions,
    ))) = append_result(store, 2)
    assert count(store, "twrite_journal") == 1
    assert count(store, "goal_budget_reservations") == 1

    let assert Ok(Some(intervention)) =
      engine.intervene(
        store,
        goal_id,
        budget.MaxActions,
        "operations-key",
        occurred_at,
        100,
      )
    assert intervention.compensation_required
    let entry = ledger(store)
    assert entry.finished_at == None
    assert entry.ledger.actions_reserved == 0
    assert entry.ledger.actions_settled == 1
    assert budget.has_balanced_actions(entry.ledger)
    let assert Ok(reservation) =
      budget_store.get_reservation(store, intent_id(1))
    assert reservation.settlement == Some(budget.Intervened)
    assert intervention_audit_count(store) == 1

    let assert Ok(Nil) = append_compensation(store, 2)
    respond(store, intent.ResponseResult(intent_id(2), <<0xa0>>), 103)
    let compensated = ledger(store).ledger
    assert compensated.actions_settled == 1
    assert compensated.compensation_reserved == 0
    assert compensated.compensation_settled == 1
    assert budget.has_balanced_actions(compensated)
    let assert Error(journal.BudgetFailed(budget_store.LimitExceeded(
      budget.MaxActions,
    ))) = append_compensation(store, 3)
    assert count(store, "goal_budget_reservations") == 2
    assert budget.has_balanced_actions(ledger(store).ledger)
  })
}

pub fn terminal_responses_when_replayed_preserve_accounting_balance_test() {
  with_store(fn(store) {
    goal_fixtures.ensure_with_budget(
      store,
      goal_id,
      limits(
        max_actions: 3,
        max_replans: 0,
        deadline_ms: 1000,
        cooldown: 0,
        window: 0,
      ),
    )
    let assert Ok(Nil) = append_result(store, 1)
    respond(store, intent.ResponseResult(intent_id(1), <<0xa0>>), 101)
    respond(store, intent.ResponseResult(intent_id(1), <<0xa0>>), 102)
    assert_counts(store, reserved: 0, settled: 1)

    let failure =
      intent.ResponseFailure(
        intent_id(2),
        intent.ExecutionError(code: "invoke_failed", message: "failed"),
      )
    let assert Ok(Nil) = append_result(store, 2)
    respond(store, failure, 103)
    respond(store, failure, 104)
    assert_counts(store, reserved: 0, settled: 2)

    let assert Ok(Nil) = append_result(store, 3)
    respond(store, intent.ResponseAck(intent_id(3)), 105)
    assert_counts(store, reserved: 1, settled: 2)
    respond(store, intent.ResponseRejected(intent_id(3), "stale fencing"), 106)
    respond(store, intent.ResponseRejected(intent_id(3), "stale fencing"), 107)
    assert_counts(store, reserved: 0, settled: 3)

    let assert Error(journal.BudgetFailed(budget_store.LimitExceeded(
      budget.MaxActions,
    ))) = append_result(store, 4)
    assert count(store, "twrite_journal") == 3
  })
}

pub fn replan_when_max_replans_is_exhausted_fails_goal_test() {
  with_store(fn(store) {
    goal_fixtures.ensure_with_budget(store, goal_id, limits(5, 0, 1000, 0, 0))
    settle_action(store, 1)
    let assert Ok(engine.ReplanRejected(budget.BudgetExceeded(budget.MaxReplans))) =
      request_replan(store, 100)
    assert replans_used(store) == 0
    assert intervention_audit_count(store) == 1
    assert ledger(store).finished_at == None
    assert budget.has_balanced_actions(ledger(store).ledger)
  })
}

pub fn replan_when_cooldown_is_not_met_fails_goal_test() {
  with_store(fn(store) {
    goal_fixtures.ensure_with_budget(store, goal_id, limits(5, 1, 1000, 3, 0))
    settle_action(store, 1)
    settle_action(store, 2)
    let assert Ok(engine.ReplanRejected(budget.CooldownViolated(1))) =
      request_replan(store, 100)
    assert replans_used(store) == 0
    assert intervention_audit_count(store) == 1
    assert budget.has_balanced_actions(ledger(store).ledger)
  })
}

pub fn replan_when_commit_window_is_not_met_fails_goal_test() {
  with_store(fn(store) {
    goal_fixtures.ensure_with_budget(store, goal_id, limits(5, 1, 1000, 2, 3))
    settle_action(store, 1)
    settle_action(store, 2)
    let assert Ok(engine.ReplanRejected(budget.CommitWindowViolated(1))) =
      request_replan(store, 100)
    assert replans_used(store) == 0
    assert intervention_audit_count(store) == 1
    assert budget.has_balanced_actions(ledger(store).ledger)
  })
}

pub fn replan_when_cooldown_and_commit_window_are_met_is_accepted_test() {
  with_store(fn(store) {
    goal_fixtures.ensure_with_budget(store, goal_id, limits(5, 1, 1000, 3, 3))
    settle_action(store, 1)
    settle_action(store, 2)
    settle_action(store, 3)
    let assert Ok(engine.ReplanAccepted(3)) = request_replan(store, 100)
    assert replans_used(store) == 1
    assert intervention_audit_count(store) == 0
    assert budget.has_balanced_actions(ledger(store).ledger)
  })
}

pub fn deadline_when_now_reaches_limit_closes_inflight_exactly_once_test() {
  with_store(fn(store) {
    goal_fixtures.ensure_with_budget(
      store,
      goal_id,
      limits(
        max_actions: 2,
        max_replans: 0,
        deadline_ms: 100,
        cooldown: 0,
        window: 0,
      ),
    )
    let assert Ok(Nil) = append_result(store, 1)
    let assert Ok(Nil) = append_result(store, 2)
    let assert Ok([]) = engine.expire(store, 99, occurred_at)
    assert_counts(store, reserved: 2, settled: 0)

    let assert Ok([intervention]) = engine.expire(store, 100, occurred_at)
    assert intervention.dimension == budget.Deadline
    assert intervention.compensation_required
    assert_counts(store, reserved: 0, settled: 2)
    assert ledger(store).finished_at == None
    let assert Ok(reservation) =
      budget_store.get_reservation(store, intent_id(1))
    assert reservation.settlement == Some(budget.Intervened)

    respond(store, intent.ResponseResult(intent_id(1), <<0xa0>>), 101)
    respond(store, intent.ResponseResult(intent_id(1), <<0xa0>>), 102)
    respond(
      store,
      intent.ResponseUncertain(intent_id(2), "late uncertainty"),
      103,
    )
    respond(
      store,
      intent.ResponseUncertain(intent_id(2), "late uncertainty"),
      104,
    )
    assert_counts(store, reserved: 0, settled: 2)
    let assert Ok([]) = engine.expire(store, 100, occurred_at)
    assert intervention_audit_count(store) == 1
  })
}

pub fn deadline_when_compensation_starts_at_expiry_uses_fresh_bounded_window_test() {
  with_store(fn(store) {
    goal_fixtures.ensure_with_budget(
      store,
      goal_id,
      limits(
        max_actions: 2,
        max_replans: 0,
        deadline_ms: 100,
        cooldown: 0,
        window: 0,
      ),
    )
    let assert Ok([_]) = engine.expire(store, 100, occurred_at)
    assert ledger(store).ledger.deadline_at == 600_100
    let assert Duration(milliseconds: 100) =
      ledger(store).ledger.limits.deadline
    let assert Ok(Nil) = append_at(store, 1, 100)
    assert_counts(store, reserved: 1, settled: 0)
  })
}

pub fn deadline_when_it_is_one_millisecond_early_does_not_expire_test() {
  with_store(fn(store) {
    goal_fixtures.ensure_with_budget(
      store,
      goal_id,
      limits(
        max_actions: 1,
        max_replans: 0,
        deadline_ms: 1,
        cooldown: 0,
        window: 0,
      ),
    )
    let assert Ok([]) = engine.expire(store, 0, occurred_at)
    assert ledger(store).finished_at == None
    let assert Ok([_]) = engine.expire(store, 1, occurred_at)
    assert ledger(store).finished_at == None
  })
}

pub fn deadline_when_replan_arrives_at_limit_rejects_before_reaper_test() {
  with_store(fn(store) {
    goal_fixtures.ensure_with_budget(
      store,
      goal_id,
      limits(
        max_actions: 1,
        max_replans: 1,
        deadline_ms: 100,
        cooldown: 0,
        window: 0,
      ),
    )
    let assert Ok(engine.ReplanAccepted(0)) = request_replan(store, 99)
    let assert Ok(engine.ReplanRejected(budget.BudgetExceeded(budget.Deadline))) =
      request_replan(store, 100)
    assert replans_used(store) == 1
    assert ledger(store).finished_at == None
    assert intervention_audit_count(store) == 1
  })
}

pub fn deadline_when_dispatch_arrives_at_limit_rejects_before_reaper_test() {
  with_store(fn(store) {
    goal_fixtures.ensure_with_budget(
      store,
      goal_id,
      limits(
        max_actions: 1,
        max_replans: 0,
        deadline_ms: 100,
        cooldown: 0,
        window: 0,
      ),
    )
    let assert Error(journal.BudgetFailed(budget_store.LimitExceeded(
      budget.Deadline,
    ))) = append_at(store, 1, 100)
    assert count(store, "twrite_journal") == 0
    assert count(store, "goal_budget_reservations") == 0
    let assert Ok(Some(_)) =
      engine.intervene(
        store,
        goal_id,
        budget.Deadline,
        "operations-key",
        occurred_at,
        100,
      )
    assert intervention_audit_count(store) == 1
  })
}

fn limits(
  max_actions max_actions: Int,
  max_replans max_replans: Int,
  deadline_ms deadline_ms: Int,
  cooldown cooldown: Int,
  window window: Int,
) -> types.BudgetLimits {
  BudgetLimits(
    max_actions:,
    max_replans:,
    deadline: Duration(milliseconds: deadline_ms),
    replan_cooldown: cooldown,
    plan_commit_window: window,
  )
}

fn append_result(
  store: connection.Store,
  identifier: Int,
) -> Result(Nil, journal.JournalError) {
  append_at(store, identifier, 0)
}

fn append_at(
  store: connection.Store,
  identifier: Int,
  accepted_at: Int,
) -> Result(Nil, journal.JournalError) {
  let work_order =
    intent.Intent(
      intent_id: intent_id(identifier),
      goal_id:,
      fencing_token: 1,
      idempotency_key: "budget-key-" <> int.to_string(identifier),
      idempotent: False,
      touches_data: False,
      verb: "svc.stop",
      target: "/svc/web",
      args: <<0xa0>>,
      deadline: 1000,
      saga: intent.Saga(step: 0, compensation: ["svc.start"]),
    )
  journal.append(
    store:,
    entry: journal.Entry(
      actor: "operations-key",
      actor_fingerprint: "operations-key",
      path: "/svc/web/ctl/svc.stop",
      before_image: <<0xa0>>,
      intent: work_order,
      accepted_at:,
      occurred_at: "2026-11-20T00:00:00.000Z",
    ),
  )
}

fn append_compensation(
  store: connection.Store,
  identifier: Int,
) -> Result(Nil, journal.JournalError) {
  let work_order =
    intent.Intent(
      intent_id: intent_id(identifier),
      goal_id:,
      fencing_token: 1,
      idempotency_key: "compensation-key-" <> int.to_string(identifier),
      idempotent: True,
      touches_data: False,
      verb: "svc.start",
      target: "/svc/web",
      args: <<0xa0>>,
      deadline: 1000,
      saga: intent.Saga(step: 0, compensation: ["svc.stop"]),
    )
  let conn = connection.connection(store)
  let assert Ok(Nil) = sqlight.exec("BEGIN IMMEDIATE", on: conn)
  let result =
    journal.append_compensation_in_transaction(
      store,
      journal.Entry(
        actor: "operations-key",
        actor_fingerprint: "operations-key",
        path: "/svc/web/ctl/svc.start",
        before_image: <<0xa0>>,
        intent: work_order,
        accepted_at: 100,
        occurred_at:,
      ),
    )
  case result {
    Ok(_) -> {
      let assert Ok(Nil) = sqlight.exec("COMMIT", on: conn)
      Ok(Nil)
    }
    Error(error) -> {
      let _ = sqlight.exec("ROLLBACK", on: conn)
      Error(error)
    }
  }
}

fn settle_action(store: connection.Store, identifier: Int) -> Nil {
  let assert Ok(Nil) = append_result(store, identifier)
  respond(
    store,
    intent.ResponseResult(intent_id(identifier), <<0xa0>>),
    100 + identifier,
  )
}

fn respond(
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
      occurred_at:,
    )
  Nil
}

fn request_replan(
  store: connection.Store,
  changed_at: Int,
) -> Result(engine.ReplanDecision, engine.EngineError) {
  engine.request_replan(
    store,
    goal_id,
    "operations-key",
    occurred_at,
    changed_at,
  )
}

fn ledger(store: connection.Store) -> budget_store.Entry {
  let assert Ok(entry) = budget_store.get(store, goal_id)
  entry
}

fn replans_used(store: connection.Store) -> Int {
  ledger(store).ledger.replans_used
}

fn assert_counts(
  store: connection.Store,
  reserved reserved: Int,
  settled settled: Int,
) -> Nil {
  let entry = ledger(store)
  assert entry.ledger.actions_reserved == reserved
  assert entry.ledger.actions_settled == settled
  assert budget.has_balanced_actions(entry.ledger)
  assert count(store, "goal_budget_reservations") == reserved + settled
  Nil
}

fn intervention_audit_count(store: connection.Store) -> Int {
  let assert Ok([count]) =
    sqlight.query(
      "SELECT COUNT(*) FROM audit WHERE action = 'goal.budget_exceeded'",
      on: connection.connection(store),
      with: [],
      expecting: decode.at([0], decode.int),
    )
  count
}

fn count(store: connection.Store, table: String) -> Int {
  let sql = case table {
    "twrite_journal" -> "SELECT COUNT(*) FROM twrite_journal"
    _ -> "SELECT COUNT(*) FROM goal_budget_reservations"
  }
  let assert Ok([count]) =
    sqlight.query(
      sql,
      on: connection.connection(store),
      with: [],
      expecting: decode.at([0], decode.int),
    )
  count
}

fn intent_id(identifier: Int) -> BitArray {
  <<identifier, 0:120>>
}

fn with_store(run: fn(connection.Store) -> Nil) -> Nil {
  let dir = make_temp_dir("hub-goal-budget-test")
  let assert Ok(store) = connection.open(dir <> "/hub.db")
  let assert Ok(priv) = priv_dir("hub")
  let assert Ok(Nil) =
    migrate.migrate(store:, migrations_dir: priv <> "/migrations")
  run(store)
  let assert Ok(_) = connection.close(store)
  remove_recursive(dir)
}
