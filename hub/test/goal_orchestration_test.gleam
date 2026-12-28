//// Probe scheduling, reverse compensation, approval and uncertainty integration tests.
//// probe 调度、逆序补偿、人工批准与不确定态集成测试。

import authz/identity
import cbor_gleam as cbor
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import goal/approval as goal_approval
import goal/budget
import goal/orchestration
import goal/planner
import goal/playbook
import intent
import manifest/types
import namespace/projection
import sqlight
import store/approval as approval_store
import store/budget as budget_store
import store/connection
import store/goal as goal_store
import store/migrate
import store/node_identity
import store/orchestration as orchestration_store
import store/registry
import store/response
import verb/agent_channel
import verb/runtime

@external(erlang, "store_ffi", "make_temp_dir")
fn make_temp_dir(prefix: String) -> String

@external(erlang, "store_ffi", "remove_recursive")
fn remove_recursive(path: String) -> Nil

@external(erlang, "store_ffi", "priv_dir")
fn priv_dir(app: String) -> Result(String, String)

@external(erlang, "orchestration_test_ffi", "metadata")
fn metadata_io(now: Int) -> #(BitArray, String, Int, String)

const goal_id = "01ARZ3NDEKTSV4RRFFQ69G5FAV"

const occurred_at = "2026-11-22T00:00:00.000Z"

pub fn accepted_goal_when_advanced_dispatches_durable_plan_in_order_test() {
  with_store("rollback", fn(store) {
    let assert Ok([active]) = orchestration_store.list_active_goal_ids(store)
    assert active == goal_id
    let plans =
      planner.from_actions("deploy", "web", [
        planner.Action(
          "web.first",
          cbor.encode(cbor.Map([])),
          cbor.encode(cbor.Map([])),
        ),
        planner.Action(
          "web.second",
          cbor.encode(cbor.Map([])),
          cbor.encode(cbor.Map([])),
        ),
      ])
    let assert Ok(Nil) = advance_with_plans(store, 0, plans)
    let assert [first] = actions(store)
    assert work_verb(first) == "web.first"
    record_result(store, first, 1)
    let assert Ok(Nil) = advance_with_plans(store, 1, plans)
    let assert [_, second] = actions(store)
    assert work_verb(second) == "web.second"
    record_result(store, second, 2)
    let assert Ok(Nil) = advance_with_plans(store, 2, plans)
    assert goal_status(store) == "verifying"
    let assert Ok(Nil) = advance_with_plans(store, 2, plans)
    let assert [_] = probes(store)
    Nil
  })
}

pub fn max_actions_when_plan_exceeds_limit_compensates_successful_action_test() {
  with_store_budget("rollback", 1, fn(store) {
    let plans =
      planner.from_actions("deploy", "web", [
        planner.Action(
          "web.first",
          cbor.encode(cbor.Map([])),
          cbor.encode(cbor.Map([])),
        ),
        planner.Action(
          "web.second",
          cbor.encode(cbor.Map([])),
          cbor.encode(cbor.Map([])),
        ),
      ])
    let assert Ok(Nil) = advance_with_plans(store, 0, plans)
    let assert [first] = actions(store)
    record_result(store, first, 1)
    let assert Ok(Nil) = advance_with_plans(store, 1, plans)
    let assert [inverse] = compensation_work(store)
    assert work_verb(inverse) == "web.first-undo"
    assert count_rows(store, "audit WHERE action = 'goal.budget_exceeded'") == 1
    record_result(store, inverse, 2)
    let assert Ok(Nil) = advance_with_plans(store, 2, plans)

    assert goal_status(store) == "failed-rolled-back"
    let assert Ok(entry) = budget_store.get(store, goal_id)
    assert entry.ledger.actions_settled == 1
    assert entry.ledger.compensation_reserved == 0
    assert entry.ledger.compensation_settled == 1
    assert budget.has_balanced_actions(entry.ledger)
  })
}

pub fn probes_when_stable_for_full_window_complete_success_and_consume_budget_test() {
  with_store("rollback", fn(store) {
    let action = dispatch_action(store, "web.first", 0)
    record_result(store, action, 10)
    let assert Ok(Nil) =
      orchestration.complete_actions(store, goal_id, 20, occurred_at)
    let assert Ok(Nil) = advance(store, 20)
    let assert [first_probe] = probes(store)
    assert first_probe.criterion_index == Some(0)

    let assert Ok(Nil) = advance(store, 60_020)
    assert list.length(probes(store)) == 1
    record_result(store, first_probe, 100)
    let assert Ok(Nil) = advance(store, 60_020)
    let assert [_, second_probe] = probes(store)
    record_result(store, second_probe, 60_030)
    let assert Ok(Nil) = advance(store, 120_019)
    assert goal_status(store) == "verifying"
    let assert Ok(Nil) = advance(store, 120_020)

    assert goal_status(store) == "success"
    assert list.length(probes(store)) == 2
    assert count_rows(store, "target_locks") == 0
    assert count_rows(store, "audit WHERE action = 'goal.finished'") == 1
    let assert Ok(entry) = budget_store.get(store, goal_id)
    assert entry.ledger.actions_reserved == 0
    assert entry.ledger.actions_settled == 3
    assert_terminal_result(store, "success")
  })
}

pub fn probe_failure_when_two_actions_succeeded_compensates_in_exact_reverse_order_test() {
  with_store("rollback", fn(store) {
    let first = dispatch_action(store, "web.first", 0)
    record_result(store, first, 1)
    let second = dispatch_action(store, "web.second", 2)
    record_result(store, second, 3)
    let assert Ok(Nil) =
      orchestration.complete_actions(store, goal_id, 4, occurred_at)
    let assert Ok(Nil) = advance(store, 4)
    let assert [health] = probes(store)
    record_failure(store, health, "health_failed", 5)
    let assert Ok(Nil) = advance(store, 5)

    let assert [second_inverse] = compensation_work(store)
    assert work_verb(second_inverse) == "web.second-undo"
    record_result(store, second_inverse, 6)
    let assert Ok(Nil) = advance(store, 6)
    let assert [_, first_inverse] = compensation_work(store)
    assert work_verb(first_inverse) == "web.first-undo"
    record_result(store, first_inverse, 7)
    let assert Ok(Nil) = advance(store, 7)

    assert goal_status(store) == "failed-rolled-back"
    assert list.map(compensation_work(store), work_verb)
      == ["web.second-undo", "web.first-undo"]
    assert count_rows(store, "target_locks") == 0
    assert_terminal_result(store, "failed-rolled-back")
  })
}

pub fn data_probe_failure_when_human_approves_resumes_and_finishes_rollback_test() {
  with_store("rollback", fn(store) {
    let action = dispatch_action(store, "web.data-write", 0)
    record_result(store, action, 1)
    let assert Ok(Nil) =
      orchestration.complete_actions(store, goal_id, 2, occurred_at)
    let assert Ok(Nil) = advance(store, 2)
    let assert [health] = probes(store)
    record_failure(store, health, "health_failed", 3)
    let assert Ok(Nil) = advance(store, 3)
    let assert [rollback] = compensation_work(store)
    assert work_verb(rollback) == "snapshot-replace"

    record_failure(store, rollback, "human_approval_required", 4)
    let assert Ok(Nil) = advance(store, 4)
    assert goal_status(store) == "awaiting-approval"
    assert list.length(compensation_work(store)) == 1

    let assert Ok(actor) =
      identity.assign(
        "operations",
        identity.Operations,
        "people",
        string.repeat("a", 64),
      )
    let assert Ok(approved) =
      goal_approval.execute(
        store,
        goal_id,
        actor,
        cbor.encode(cbor.Map([])),
        goal_approval.Dependencies(
          metadata: fn() { metadata(5) },
          fencing_token: node_identity.next_fencing_token_in_transaction,
          sender: agent_channel.in_process_stub,
        ),
      )
    assert approved.intent.verb == "snapshot-replace"
    assert list.length(compensation_work(store)) == 2
    let assert Ok(Some(continuation)) =
      orchestration_store.get_work(store, approved.intent.intent_id)
    record_result(store, continuation, 6)
    let assert Ok(Nil) = advance(store, 6)

    assert goal_status(store) == "failed-rolled-back"
    let assert Ok(Some(gate)) = approval_store.get(store, goal_id)
    assert gate.status == approval_store.Completed
    assert list.length(compensation_work(store)) == 2
    assert_terminal_result(store, "failed-rolled-back")
  })
}

pub fn two_data_actions_when_each_needs_approval_reopens_gate_serially_test() {
  with_store("rollback", fn(store) {
    let first = dispatch_action(store, "web.data-write", 0)
    record_result(store, first, 1)
    let second = dispatch_action(store, "web.data-write", 2)
    record_result(store, second, 3)
    let assert Ok(Nil) =
      orchestration.complete_actions(store, goal_id, 4, occurred_at)
    let assert Ok(Nil) = advance(store, 4)
    let assert [health] = probes(store)
    record_failure(store, health, "health_failed", 5)
    let assert Ok(Nil) = advance(store, 5)
    let assert [second_inverse] = compensation_work(store)
    assert second_inverse.source_intent_id == Some(second.intent_id)
    record_failure(store, second_inverse, "human_approval_required", 6)
    let assert Ok(Nil) = advance(store, 6)
    let first_continuation = approve_goal(store, 7)
    record_result(store, first_continuation, 8)
    let assert Ok(Nil) = advance(store, 8)

    let assert [_, _, first_inverse] = compensation_work(store)
    assert first_inverse.source_intent_id == Some(first.intent_id)
    record_failure(store, first_inverse, "human_approval_required", 9)
    let assert Ok(Nil) = advance(store, 9)
    assert goal_status(store) == "awaiting-approval"
    let assert Ok(Some(reopened)) = approval_store.get(store, goal_id)
    assert reopened.original_intent_id == first_inverse.intent_id
    let second_continuation = approve_goal(store, 10)
    record_result(store, second_continuation, 11)
    let assert Ok(Nil) = advance(store, 11)

    assert goal_status(store) == "failed-rolled-back"
    assert list.length(compensation_work(store)) == 4
    let assert Ok(Some(completed)) = approval_store.get(store, goal_id)
    assert completed.status == approval_store.Completed
    assert completed.original_intent_id == first_inverse.intent_id
  })
}

pub fn uncertain_during_compensation_stops_all_remaining_automatic_work_test() {
  with_store("rollback", fn(store) {
    let first = dispatch_action(store, "web.first", 0)
    record_result(store, first, 1)
    let second = dispatch_action(store, "web.second", 2)
    record_result(store, second, 3)
    let assert Ok(Nil) =
      orchestration.complete_actions(store, goal_id, 4, occurred_at)
    let assert Ok(Nil) = advance(store, 4)
    let assert [health] = probes(store)
    record_failure(store, health, "health_failed", 5)
    let assert Ok(Nil) = advance(store, 5)
    let assert [inverse] = compensation_work(store)

    let assert Ok(Nil) =
      response.record(
        store:,
        response: intent.ResponseUncertain(
          inverse.intent_id,
          "inverse outcome cannot be established",
        ),
        node_name: "web",
        actor: "node-fingerprint",
        received_at: 6,
        occurred_at:,
      )
    let assert Ok(Nil) = advance(store, 6)

    assert goal_status(store) == "failed-unresolved"
    assert list.length(compensation_work(store)) == 1
    assert count_rows(
        store,
        "audit WHERE action = 'intent.uncertain' AND severity = 'emergency'",
      )
      == 1
    let assert Ok(False) =
      response.is_automatic_compensation_allowed(store:, goal_id:)
    assert_terminal_result(store, "failed-unresolved")
  })
}

pub fn probe_failure_when_author_policy_is_abort_never_compensates_test() {
  with_store("abort", fn(store) {
    let action = dispatch_action(store, "web.first", 0)
    record_result(store, action, 1)
    let assert Ok(Nil) =
      orchestration.complete_actions(store, goal_id, 2, occurred_at)
    let assert Ok(Nil) = advance(store, 2)
    let assert [health] = probes(store)
    record_failure(store, health, "health_failed", 3)
    let assert Ok(Nil) = advance(store, 3)

    assert goal_status(store) == "failed-unresolved"
    assert compensation_work(store) == []
    assert_terminal_result(store, "failed-unresolved")
  })
}

pub fn compensation_failure_when_another_action_remains_stops_in_reverse_order_test() {
  with_store("rollback", fn(store) {
    let first = dispatch_action(store, "web.first", 0)
    record_result(store, first, 1)
    let second = dispatch_action(store, "web.second", 2)
    record_result(store, second, 3)
    let assert Ok(Nil) =
      orchestration.complete_actions(store, goal_id, 4, occurred_at)
    let assert Ok(Nil) = advance(store, 4)
    let assert [health] = probes(store)
    record_failure(store, health, "health_failed", 5)
    let assert Ok(Nil) = advance(store, 5)
    let assert [inverse] = compensation_work(store)
    record_failure(store, inverse, "inverse_failed", 6)
    let assert Ok(Nil) = advance(store, 6)

    assert goal_status(store) == "failed-unresolved"
    assert list.map(compensation_work(store), work_verb) == ["web.second-undo"]
    assert_terminal_result(store, "failed-unresolved")
  })
}

pub fn delayed_scheduler_when_window_has_no_success_dispatches_probe_before_success_test() {
  with_store("rollback", fn(store) {
    let action = dispatch_action(store, "web.first", 0)
    record_result(store, action, 1)
    let assert Ok(Nil) =
      orchestration.complete_actions(store, goal_id, 2, occurred_at)
    let assert Ok(Nil) = advance(store, 120_002)
    assert goal_status(store) == "verifying"
    let assert [health] = probes(store)
    record_result(store, health, 120_003)
    let assert Ok(Nil) = advance(store, 120_003)
    assert goal_status(store) == "success"
    assert list.length(probes(store)) == 1
  })
}

pub fn pending_probe_when_advance_recovers_replays_original_intent_once_test() {
  with_store("rollback", fn(store) {
    let action = dispatch_action(store, "web.first", 0)
    record_result(store, action, 1)
    let assert Ok(Nil) =
      orchestration.complete_actions(store, goal_id, 2, occurred_at)
    let assert Ok(Nil) = advance(store, 2)
    let assert [health] = probes(store)
    let assert Ok(_) =
      sqlight.query(
        "UPDATE goal_work SET dispatch_status = 'pending', dispatched_at = NULL WHERE intent_id = ?",
        on: connection.connection(store),
        with: [sqlight.blob(health.intent_id)],
        expecting: decode.success(Nil),
      )

    let assert Ok(Nil) = advance(store, 2)
    let assert [recovered] = probes(store)
    assert recovered.intent_id == health.intent_id
    assert recovered.dispatch_status == orchestration_store.Sent
    assert list.length(probes(store)) == 1
  })
}

pub fn pending_action_when_advance_recovers_replays_original_intent_once_test() {
  with_store("rollback", fn(store) {
    let plans =
      planner.from_actions("deploy", "web", [
        planner.Action(
          "web.first",
          cbor.encode(cbor.Map([])),
          cbor.encode(cbor.Map([])),
        ),
      ])
    let assert Ok(Nil) = advance_with_plans(store, 0, plans)
    let assert [action] = actions(store)
    mark_pending(store, action.intent_id)

    let assert Ok(Nil) = advance_with_plans(store, 0, plans)
    let assert [recovered] = actions(store)
    assert recovered.intent_id == action.intent_id
    assert recovered.dispatch_status == orchestration_store.Sent
    assert budget_ledger(store).actions_reserved == 1
  })
}

pub fn pending_compensation_when_advance_recovers_replays_original_intent_once_test() {
  with_store("rollback", fn(store) {
    let action = dispatch_action(store, "web.first", 0)
    record_result(store, action, 1)
    let assert Ok(Nil) =
      orchestration.complete_actions(store, goal_id, 2, occurred_at)
    let assert Ok(Nil) = advance(store, 2)
    let assert [health] = probes(store)
    record_failure(store, health, "health_failed", 3)
    let assert Ok(Nil) = advance(store, 3)
    let assert [inverse] = compensation_work(store)
    mark_pending(store, inverse.intent_id)

    let assert Ok(Nil) = advance(store, 3)
    let assert [recovered] = compensation_work(store)
    assert recovered.intent_id == inverse.intent_id
    assert recovered.dispatch_status == orchestration_store.Sent
    assert budget_ledger(store).compensation_reserved == 1
  })
}

pub fn rejected_probe_when_admission_fails_triggers_rollback_and_settles_budget_test() {
  with_store("rollback", fn(store) {
    let action = dispatch_action(store, "web.first", 0)
    record_result(store, action, 1)
    let assert Ok(Nil) =
      orchestration.complete_actions(store, goal_id, 2, occurred_at)
    let assert Ok(Nil) = advance(store, 2)
    let assert [health] = probes(store)
    let assert Ok(Nil) =
      response.record(
        store:,
        response: intent.ResponseRejected(
          health.intent_id,
          "stale fencing token",
        ),
        node_name: "web",
        actor: "node-fingerprint",
        received_at: 3,
        occurred_at:,
      )
    let assert Ok(Nil) = advance(store, 3)
    let assert [inverse] = compensation_work(store)
    assert work_verb(inverse) == "web.first-undo"
    let assert Ok(rejected) =
      budget_store.get_reservation(store, health.intent_id)
    assert rejected.settlement == Some(budget.Rejected)
    let assert Ok(updated) =
      orchestration_store.get_work(store, health.intent_id)
    assert updated
      == Some(
        orchestration_store.Work(
          ..health,
          dispatch_status: orchestration_store.Failed,
        ),
      )
    record_result(store, inverse, 4)
    let assert Ok(Nil) = advance(store, 4)
    assert goal_status(store) == "failed-rolled-back"
    let assert Ok(entry) = budget_store.get(store, goal_id)
    assert entry.ledger.actions_reserved == 0
    assert entry.ledger.actions_settled == 2
    assert entry.ledger.compensation_reserved == 0
    assert entry.ledger.compensation_settled == 1
  })
}

pub fn pending_resend_when_channel_fails_settles_dispatch_failure_test() {
  with_store("rollback", fn(store) {
    let action = dispatch_action(store, "web.first", 0)
    record_result(store, action, 1)
    let assert Ok(Nil) =
      orchestration.complete_actions(store, goal_id, 2, occurred_at)
    let assert Ok(Nil) = advance(store, 2)
    let assert [health] = probes(store)
    let assert Ok(_) =
      sqlight.query(
        "UPDATE goal_work SET dispatch_status = 'pending', dispatched_at = NULL WHERE intent_id = ?",
        on: connection.connection(store),
        with: [sqlight.blob(health.intent_id)],
        expecting: decode.success(Nil),
      )

    let failing_sender = fn(_, _) {
      Error(agent_channel.ChannelUnavailable("injected recovery failure"))
    }
    let assert Error(_) = advance_with_sender(store, 2, failing_sender)
    let assert Ok(reservation) =
      budget_store.get_reservation(store, health.intent_id)
    assert reservation.settlement == Some(budget.DispatchFailed)
  })
}

fn dispatch_action(
  store: connection.Store,
  verb: String,
  now: Int,
) -> orchestration_store.Work {
  let inverse_args = case verb {
    "web.data-write" ->
      cbor.encode(
        cbor.Map([
          #(cbor.Text("service"), cbor.Text("web")),
          #(cbor.Text("unit"), cbor.Text("web.service")),
        ]),
      )
    _ -> cbor.encode(cbor.Map([]))
  }
  let assert Ok(accepted) =
    orchestration.dispatch_action(
      store,
      projection.list_services,
      goal_id,
      "/svc/web/ctl/" <> verb,
      cbor.encode(cbor.Map([])),
      inverse_args,
      now,
      dependencies(now),
    )
  let assert Ok(Some(work)) =
    orchestration_store.get_work(store, accepted.intent.intent_id)
  work
}

fn advance(
  store: connection.Store,
  now: Int,
) -> Result(Nil, orchestration.OrchestrationError) {
  orchestration.advance(
    store,
    projection.list_services,
    goal_id,
    now,
    occurred_at,
    dependencies(now),
  )
}

fn advance_with_sender(
  store: connection.Store,
  now: Int,
  sender: agent_channel.Sender,
) -> Result(Nil, orchestration.OrchestrationError) {
  orchestration.advance(
    store,
    projection.list_services,
    goal_id,
    now,
    occurred_at,
    orchestration.Dependencies(..dependencies(now), sender:),
  )
}

fn advance_with_plans(
  store: connection.Store,
  now: Int,
  plans: planner.Plans,
) -> Result(Nil, orchestration.OrchestrationError) {
  orchestration.advance(
    store,
    projection.list_services,
    goal_id,
    now,
    occurred_at,
    orchestration.Dependencies(..dependencies(now), plans:),
  )
}

fn dependencies(now: Int) -> orchestration.Dependencies {
  orchestration.Dependencies(
    metadata: fn() { metadata(now) },
    fencing_token: node_identity.next_fencing_token,
    sender: agent_channel.in_process_stub,
    occurred_at: fn() { occurred_at },
    plans: planner.empty(),
  )
}

fn metadata(now: Int) -> runtime.ApprovalMetadata {
  let #(intent_id, idempotency_key, accepted_at, occurred_at) = metadata_io(now)
  runtime.ApprovalMetadata(
    intent_id:,
    idempotency_key:,
    accepted_at:,
    occurred_at:,
  )
}

fn approve_goal(store: connection.Store, now: Int) -> orchestration_store.Work {
  let assert Ok(actor) =
    identity.assign(
      "operations",
      identity.Operations,
      "people",
      string.repeat("a", 64),
    )
  let assert Ok(approved) =
    goal_approval.execute(
      store,
      goal_id,
      actor,
      cbor.encode(cbor.Map([])),
      goal_approval.Dependencies(
        metadata: fn() { metadata(now) },
        fencing_token: node_identity.next_fencing_token_in_transaction,
        sender: agent_channel.in_process_stub,
      ),
    )
  let assert Ok(Some(continuation)) =
    orchestration_store.get_work(store, approved.intent.intent_id)
  continuation
}

fn record_result(
  store: connection.Store,
  work: orchestration_store.Work,
  now: Int,
) -> Nil {
  let assert Ok(work_order) = intent.decode(work.encoded_intent)
  let result = cbor.encode(cbor.Map([]))
  let message = case work_order.touches_data {
    True -> intent.ResponseDataResult(work.intent_id, result, goal_id)
    False -> intent.ResponseResult(work.intent_id, result)
  }
  let assert Ok(Nil) =
    response.record(
      store:,
      response: message,
      node_name: "web",
      actor: "node-fingerprint",
      received_at: now,
      occurred_at:,
    )
  Nil
}

fn record_failure(
  store: connection.Store,
  work: orchestration_store.Work,
  code: String,
  now: Int,
) -> Nil {
  let assert Ok(Nil) =
    response.record(
      store:,
      response: intent.ResponseFailure(
        work.intent_id,
        intent.ExecutionError(code:, message: "injected execution failure"),
      ),
      node_name: "web",
      actor: "node-fingerprint",
      received_at: now,
      occurred_at:,
    )
  Nil
}

fn actions(store: connection.Store) -> List(orchestration_store.Work) {
  let assert Ok(work) =
    orchestration_store.list_work(store, goal_id, orchestration_store.Action)
  work
}

fn probes(store: connection.Store) -> List(orchestration_store.Work) {
  let assert Ok(work) =
    orchestration_store.list_work(store, goal_id, orchestration_store.Probe)
  work
}

fn compensation_work(
  store: connection.Store,
) -> List(orchestration_store.Work) {
  let assert Ok(work) =
    orchestration_store.list_work(
      store,
      goal_id,
      orchestration_store.Compensation,
    )
  work
}

fn work_verb(work: orchestration_store.Work) -> String {
  let assert Ok(work_order) = intent.decode(work.encoded_intent)
  work_order.verb
}

fn mark_pending(store: connection.Store, intent_id: BitArray) -> Nil {
  let assert Ok(_) =
    sqlight.query(
      "UPDATE goal_work SET dispatch_status = 'pending', dispatched_at = NULL WHERE intent_id = ?",
      on: connection.connection(store),
      with: [sqlight.blob(intent_id)],
      expecting: decode.success(Nil),
    )
  Nil
}

fn budget_ledger(store: connection.Store) -> budget.Ledger {
  let assert Ok(entry) = budget_store.get(store, goal_id)
  entry.ledger
}

fn goal_status(store: connection.Store) -> String {
  let assert Ok(Some(goal)) = goal_store.get_hot(store:, goal_id:, now: 200_000)
  goal.status
}

fn assert_terminal_result(store: connection.Store, expected: String) -> Nil {
  let assert Ok(Some(goal)) = goal_store.get_hot(store:, goal_id:, now: 200_000)
  let assert Some(result_bytes) = goal.result
  let assert Ok(cbor.Map(fields)) = cbor.decode(result_bytes)
  assert list.key_find(fields, cbor.Text("state")) == Ok(cbor.Text(expected))
  Nil
}

fn count_rows(store: connection.Store, table: String) -> Int {
  let assert Ok([count]) =
    sqlight.query(
      "SELECT COUNT(*) FROM " <> table,
      on: connection.connection(store),
      with: [],
      expecting: decode.at([0], decode.int),
    )
  count
}

fn with_store(policy: String, run: fn(connection.Store) -> Nil) -> Nil {
  with_store_budget(policy, 50, run)
}

fn with_store_budget(
  policy: String,
  max_actions: Int,
  run: fn(connection.Store) -> Nil,
) -> Nil {
  let dir = make_temp_dir("hub-goal-orchestration-test")
  let assert Ok(store) = connection.open(dir <> "/hub.db")
  let assert Ok(priv) = priv_dir("hub")
  let assert Ok(_) =
    migrate.migrate(store:, migrations_dir: priv <> "/migrations")
  register_node(store)
  register_verbs(store, policy)
  create_goal(store, max_actions)
  run(store)
  let assert Ok(_) = connection.close(store)
  remove_recursive(dir)
}

fn create_goal(store: connection.Store, max_actions: Int) -> Nil {
  let limits = types.BudgetLimits(..playbook.default_limits(), max_actions:)
  let manifest =
    cbor.encode(
      cbor.Map([
        #(
          cbor.Text("success"),
          cbor.Array([
            cbor.Map([
              #(cbor.Text("probe"), cbor.Text("svc/web.healthy")),
              #(cbor.Text("duration"), cbor.Uint(120_000)),
            ]),
          ]),
        ),
        #(
          cbor.Text("rollback"),
          cbor.Map([
            #(cbor.Text("scope"), cbor.Text("failed-stage")),
            #(cbor.Text("approval"), cbor.Text("human-if-data-written")),
          ]),
        ),
      ]),
    )
  let assert Ok(Nil) =
    goal_store.record_accepted(
      store:,
      goal: goal_store.Goal(
        id: goal_id,
        actor: "operations-key",
        goal_kind: "deploy",
        target_service: "web",
        target_node: "web",
        manifest_cbor: manifest,
        manifest_hash: string.repeat("0", 64),
        budget: limits,
        status: "accepted",
        created_at: 0,
      ),
      occurred_at:,
      detail: cbor.encode(cbor.Map([])),
    )
  Nil
}

fn register_node(store: connection.Store) -> Nil {
  let assert Ok(_) =
    node_identity.register(
      store:,
      name: "web",
      certificate_fingerprint: string.repeat("f", 64),
      node_class: "prod",
      now: 0,
      ttl_ms: 10_000_000_000_000,
    )
  Nil
}

fn register_verbs(store: connection.Store, policy: String) -> Nil {
  let verbs = [
    verb("web.first", "web.first-undo", policy, False),
    verb("web.first-undo", "web.first", "rollback", False),
    verb("web.second", "web.second-undo", policy, False),
    verb("web.second-undo", "web.second", "rollback", False),
    verb("web.data-write", "snapshot-replace", policy, True),
    verb("svc.healthy", "web.noop", policy, False),
    verb("web.noop", "web.noop", "rollback", False),
  ]
  let assert Ok(Nil) =
    registry.register(store, "registry-owner", occurred_at, verbs, fn(_) {
      Ok(Nil)
    })
  Nil
}

fn verb(
  name: String,
  inverse: String,
  policy: String,
  touches_data: Bool,
) -> registry.Verb {
  registry.Verb(
    name:,
    node_classes: "prod",
    applies_to: "svc",
    request_schema: cbor.encode(cbor.Text("any")),
    preconditions: "true",
    inverse:,
    touches_data: case touches_data {
      True -> 1
      False -> 0
    },
    snapshot_hook: case touches_data {
      True -> Some("sqlite")
      False -> None
    },
    timeout_ms: 60_000,
    policy_default: policy,
    idempotent: 1,
    signature: <<>>,
    reviewers: "reviewer",
    registered_at: 0,
  )
}
