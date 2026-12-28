//// Human approval state, authorization, audit and timeout integration tests.
//// 人工批准状态、鉴权、审计与超时集成测试。

import authz/identity
import authz/view
import cbor_gleam as cbor
import gleam/bit_array
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import goal/approval
import goal/budget
import goal/engine
import goal/playbook
import goal_fixtures
import intent
import manifest/types
import namespace/projection
import qid
import sqlight
import store/approval as approval_store
import store/audit
import store/budget as budget_store
import store/connection
import store/journal
import store/migrate
import store/node_identity
import store/response
import verb/agent_channel
import verb/pipeline
import verb/runtime

@external(erlang, "store_ffi", "make_temp_dir")
fn make_temp_dir(prefix: String) -> String

@external(erlang, "store_ffi", "remove_recursive")
fn remove_recursive(path: String) -> Nil

@external(erlang, "store_ffi", "priv_dir")
fn priv_dir(app: String) -> Result(String, String)

@external(erlang, "qid_versions_test_ffi", "run_concurrently")
fn run_concurrently(
  operations: List(fn() -> Result(approval.Accepted, approval.ApprovalError)),
) -> Result(List(Result(approval.Accepted, approval.ApprovalError)), String)

pub fn approval_when_operations_key_writes_ctl_resumes_once_and_completes_test() {
  with_store(fn(store) {
    register_node(store)
    append_rollback(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV", 7, 4_000_000_000_000)
    require_approval(store, 7, 10)
    let assert Ok(Some(gate)) =
      approval_store.get(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    assert gate.status == approval_store.AwaitingApproval
    assert gate.deadline == 4_000_000_000_000
    assert_status(
      store,
      "01ARZ3NDEKTSV4RRFFQ69G5FAV",
      "awaiting-approval",
      True,
      False,
    )

    let development = assigned(identity.Development, "development")
    let development_request =
      request("01ARZ3NDEKTSV4RRFFQ69G5FAV", development, <<"{}">>)
    let assert Error(pipeline.AuthorizationFailed(view.NotVisible)) =
      pipeline.execute(
        store:,
        services: projection.list_services,
        request: development_request,
        dependencies: pipeline.default_dependencies(),
      )

    let operations = assigned(identity.Operations, "a")
    let assert Ok(accepted) =
      pipeline.execute(
        store:,
        services: projection.list_services,
        request: request("01ARZ3NDEKTSV4RRFFQ69G5FAV", operations, <<"{}">>),
        dependencies: pipeline.default_dependencies(),
      )
    assert accepted.intent.goal_id == "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    assert accepted.body_size == 2
    assert accepted.intent.deadline == 4_000_000_000_000
    assert accepted.intent.fencing_token > 1
    assert stored_epoch(store, "web") == accepted.intent.fencing_token
    assert accepted.intent.intent_id != <<7, 0:120>>
    assert accepted.intent.idempotency_key != "rollback-7"
    assert_approval_args(accepted.intent.args, "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    let assert Ok(Some(approved)) =
      approval_store.get(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    assert approved.status == approval_store.Approved
    assert approved.continuation_intent_id == Some(accepted.intent.intent_id)
    assert_approval_audit(
      store,
      "01ARZ3NDEKTSV4RRFFQ69G5FAV",
      "info",
      string.repeat("a", 64),
    )

    let assert Ok(replayed) =
      pipeline.execute(
        store:,
        services: projection.list_services,
        request: request("01ARZ3NDEKTSV4RRFFQ69G5FAV", operations, <<"{}">>),
        dependencies: pipeline.default_dependencies(),
      )
    assert replayed.intent.intent_id == accepted.intent.intent_id
    assert replayed.intent.fencing_token == accepted.intent.fencing_token
    assert stored_epoch(store, "web") == accepted.intent.fencing_token
    assert count_rows(store, "audit WHERE action = 'goal.rollback_approved'")
      == 1
    assert count_rows(store, "twrite_journal") == 2

    let assert Ok(Nil) =
      approval_store.expire(
        store,
        4_000_000_000_001,
        "2026-11-19T00:00:00.000Z",
      )
    let assert Ok(Some(still_approved)) =
      approval_store.get(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    assert still_approved.status == approval_store.Approved
    let assert Ok(Nil) =
      response.record(
        store:,
        response: intent.ResponseResult(accepted.intent.intent_id, <<0xa0>>),
        node_name: "web",
        actor: "node-fingerprint",
        received_at: 300,
        occurred_at: "2026-11-19T00:00:00.000Z",
      )
    let assert Ok(Some(completed)) =
      approval_store.get(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    assert completed.status == approval_store.Completed
    assert_status(
      store,
      "01ARZ3NDEKTSV4RRFFQ69G5FAV",
      "completed",
      False,
      False,
    )
    let assert Error(approval.StoreError(approval_store.NotAwaiting)) =
      approval.execute(
        store,
        "01ARZ3NDEKTSV4RRFFQ69G5FAV",
        operations,
        cbor.encode(cbor.Map([])),
        fixed_dependencies(19, 400),
      )
    assert stored_epoch(store, "web") == accepted.intent.fencing_token
    Nil
  })
}

pub fn approval_when_gate_changes_after_read_rejects_stale_original_test() {
  with_store(fn(store) {
    register_node(store)
    append_rollback(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV", 7, 4_000_000_000_000)
    require_approval(store, 7, 10)
    let operations = assigned(identity.Operations, "s")
    let original = <<7, 0:120>>
    let assert Ok(accepted) =
      pipeline.execute(
        store:,
        services: projection.list_services,
        request: request(
          "01ARZ3NDEKTSV4RRFFQ69G5FAV",
          operations,
          expected_body(original),
        ),
        dependencies: pipeline.default_dependencies(),
      )
    require_approval_intent(store, accepted.intent.intent_id, 300)
    let epoch_before_stale_approval = stored_epoch(store, "web")

    let result =
      pipeline.execute(
        store:,
        services: projection.list_services,
        request: request(
          "01ARZ3NDEKTSV4RRFFQ69G5FAV",
          operations,
          expected_body(original),
        ),
        dependencies: pipeline.default_dependencies(),
      )
    assert result
      == Error(
        pipeline.ApprovalFailed(approval.StoreError(
          approval_store.OriginalChanged,
        )),
      )
    let assert Ok(Some(gate)) =
      approval_store.get(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    assert gate.status == approval_store.AwaitingApproval
    assert gate.original_intent_id == accepted.intent.intent_id
    assert gate.continuation_intent_id == None
    assert stored_epoch(store, "web") == epoch_before_stale_approval
    assert count_rows(store, "twrite_journal") == 2
    assert count_rows(store, "audit WHERE action = 'goal.rollback_approved'")
      == 1
  })
}

pub fn approval_when_deadline_arrives_commits_unresolved_and_rejects_late_write_test() {
  with_store(fn(store) {
    register_node(store)
    append_rollback(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV", 8, 100)
    require_approval(store, 8, 10)
    let assert Ok(Nil) =
      approval_store.expire(store, 99, "2026-11-19T00:00:00.000Z")
    let assert Ok(Some(waiting)) =
      approval_store.get(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    assert waiting.status == approval_store.AwaitingApproval

    let operations = assigned(identity.Operations, "b")
    let epoch_before_approval = stored_epoch(store, "web")
    let result =
      approval.execute(
        store,
        "01ARZ3NDEKTSV4RRFFQ69G5FAV",
        operations,
        cbor.encode(cbor.Map([])),
        fixed_dependencies(9, 100),
      )
    assert result == Error(approval.StoreError(approval_store.DeadlineExceeded))
    let assert Ok(Some(expired)) =
      approval_store.get(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    assert expired.status == approval_store.FailedUnresolved
    assert stored_epoch(store, "web") == epoch_before_approval
    assert_status(
      store,
      "01ARZ3NDEKTSV4RRFFQ69G5FAV",
      "failed-unresolved",
      False,
      True,
    )
    assert count_rows(store, "twrite_journal") == 1
    assert count_rows(store, "audit WHERE action = 'goal.rollback_approved'")
      == 0

    let assert Error(approval.StoreError(approval_store.NotAwaiting)) =
      approval.execute(
        store,
        "01ARZ3NDEKTSV4RRFFQ69G5FAV",
        operations,
        cbor.encode(cbor.Map([])),
        fixed_dependencies(10, 101),
      )
    assert stored_epoch(store, "web") == epoch_before_approval
    Nil
  })
}

pub fn approval_when_emergency_key_acts_records_highest_audit_severity_test() {
  with_store(fn(store) {
    register_node(store)
    append_rollback(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV", 11, 1000)
    require_approval(store, 11, 10)
    let emergency = assigned(identity.Emergency, "e")
    let assert Ok(accepted) =
      approval.execute(
        store,
        "01ARZ3NDEKTSV4RRFFQ69G5FAV",
        emergency,
        cbor.encode(cbor.Map([])),
        fixed_dependencies(12, 200),
      )
    assert accepted.intent.goal_id == "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    assert_approval_audit(
      store,
      "01ARZ3NDEKTSV4RRFFQ69G5FAV",
      "emergency",
      string.repeat("e", 64),
    )
    Nil
  })
}

pub fn approval_when_connections_are_concurrent_serializes_one_goal_continuation_test() {
  with_store(fn(store) {
    register_node(store)
    append_rollback(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV", 14, 1000)
    require_approval(store, 14, 10)
    let database_path = connection.path(store)
    let operations = assigned(identity.Operations, "d")
    let assert Ok(results) =
      run_concurrently(
        list.map([15, 16], fn(identifier) {
          fn() {
            let assert Ok(worker) = connection.open(database_path)
            let result =
              approval.execute(
                worker,
                "01ARZ3NDEKTSV4RRFFQ69G5FAV",
                operations,
                cbor.encode(cbor.Map([])),
                fixed_dependencies(identifier, 200),
              )
            let assert Ok(_) = connection.close(worker)
            result
          }
        }),
      )
    let continuations =
      list.map(results, fn(result) {
        let assert Ok(accepted) = result
        accepted.intent
      })
    let continuation_ids =
      list.map(continuations, fn(continuation) { continuation.intent_id })
    assert list.length(list.unique(continuation_ids)) == 1
    assert count_rows(store, "twrite_journal") == 2
    assert count_rows(store, "audit WHERE action = 'goal.rollback_approved'")
      == 1
    let assert Ok(Some(gate)) =
      approval_store.get(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    assert gate.status == approval_store.Approved
    let assert Ok(continuation) = list.first(continuations)
    let assert Ok(continuation_id) = list.first(continuation_ids)
    assert gate.continuation_intent_id == Some(continuation_id)
    assert stored_epoch(store, "web") == continuation.fencing_token
    assert list.all(continuations, fn(candidate) {
      candidate.fencing_token == continuation.fencing_token
    })
    Nil
  })
}

pub fn response_when_second_rollback_requests_gate_preserves_original_and_persists_failure_test() {
  with_store(fn(store) {
    register_node(store)
    append_rollback(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV", 20, 1000)
    append_rollback(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV", 21, 1000)
    require_approval(store, 20, 10)
    let operations = assigned(identity.Operations, "g")
    let assert Ok(accepted) =
      approval.execute(
        store,
        "01ARZ3NDEKTSV4RRFFQ69G5FAV",
        operations,
        cbor.encode(cbor.Map([])),
        fixed_dependencies(22, 200),
      )
    let assert Ok(Some(original_gate)) =
      approval_store.get(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV")

    require_approval(store, 21, 11)
    require_approval(store, 20, 12)

    let assert Ok(Some(unchanged_gate)) =
      approval_store.get(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    assert unchanged_gate == original_gate
    assert unchanged_gate.continuation_intent_id
      == Some(accepted.intent.intent_id)
    assert count_rows(store, "twrite_journal") == 3
    assert count_rows(store, "intent_responses") == 2
    assert count_rows(store, "audit WHERE action = 'goal.rollback_approved'")
      == 1
    assert stored_epoch(store, "web") == accepted.intent.fencing_token
    assert_terminal_failure(store, 21)
    Nil
  })
}

pub fn approval_when_approved_continuation_races_new_write_reopens_same_gate_test() {
  with_store(fn(store) {
    register_node(store)
    append_rollback(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV", 30, 1000)
    require_approval(store, 30, 10)
    let operations = assigned(identity.Operations, "r")
    let assert Ok(first) =
      approval.execute(
        store,
        "01ARZ3NDEKTSV4RRFFQ69G5FAV",
        operations,
        cbor.encode(cbor.Map([])),
        fixed_dependencies(31, 200),
      )

    require_approval(store, 31, 300)
    let assert Ok(Some(reopened)) =
      approval_store.get(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    assert reopened.status == approval_store.AwaitingApproval
    assert reopened.original_intent_id == first.intent.intent_id
    assert reopened.continuation_intent_id == None

    let assert Ok(second) =
      approval.execute(
        store,
        "01ARZ3NDEKTSV4RRFFQ69G5FAV",
        operations,
        cbor.encode(cbor.Map([])),
        fixed_dependencies(32, 400),
      )
    assert second.intent.intent_id != first.intent.intent_id
    assert second.intent.fencing_token > first.intent.fencing_token
    let assert Ok(Some(approved)) =
      approval_store.get(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    assert approved.original_intent_id == first.intent.intent_id
    assert approved.continuation_intent_id == Some(second.intent.intent_id)
    assert stored_epoch(store, "web") == second.intent.fencing_token
    assert count_rows(store, "twrite_journal") == 3
    assert count_rows(store, "intent_responses") == 2
    assert count_rows(store, "audit WHERE action = 'goal.rollback_approved'")
      == 2
    Nil
  })
}

pub fn approval_when_quarantine_restore_requires_review_uses_same_gate_test() {
  with_store(fn(store) {
    register_node(store)
    append_quarantine(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV", 17, 1000)
    require_approval(store, 17, 10)
    let operations = assigned(identity.Operations, "c")
    let assert Ok(accepted) =
      approval.execute(
        store,
        "01ARZ3NDEKTSV4RRFFQ69G5FAV",
        operations,
        cbor.encode(cbor.Map([])),
        fixed_dependencies(18, 200),
      )
    assert accepted.intent.verb == "quarantine-restore"
    assert_approval_args(accepted.intent.args, "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    Nil
  })
}

pub fn approval_when_continuation_send_fails_settles_reservation_test() {
  with_store(fn(store) {
    register_node(store)
    let goal_id = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    append_rollback(store, goal_id, 7, 4_000_000_000_000)
    require_approval(store, 7, 10)
    let dependencies =
      approval.Dependencies(..fixed_dependencies(20, 20), sender: fn(_, _) {
        Error(agent_channel.ChannelUnavailable("injected continuation failure"))
      })
    let result =
      approval.execute(
        store,
        goal_id,
        assigned(identity.Operations, "a"),
        cbor.encode(cbor.Map([])),
        dependencies,
      )
    assert result
      == Error(
        approval.SendFailed(agent_channel.ChannelUnavailable(
          "injected continuation failure",
        )),
      )
    let assert Ok(entry) = budget_store.get(store, goal_id)
    assert entry.ledger.actions_reserved == 0
    assert entry.ledger.actions_settled == 1
    assert entry.ledger.compensation_settled == 1
    let assert Ok(reservation) =
      budget_store.get_reservation(store, <<20, 0:120>>)
    assert reservation.settlement == Some(budget.DispatchFailed)
  })
}

pub fn approval_when_action_budget_is_full_allows_bounded_compensation_test() {
  with_store(fn(store) {
    register_node(store)
    let goal_id = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    goal_fixtures.ensure_with_budget(
      store,
      goal_id,
      types.BudgetLimits(..rollback_limits(), max_actions: 1),
    )
    append_rollback(store, goal_id, 7, 4_000_000_000_000)
    require_approval(store, 7, 10)
    let result =
      approval.execute(
        store,
        goal_id,
        assigned(identity.Operations, "a"),
        cbor.encode(cbor.Map([])),
        fixed_dependencies(20, 20),
      )
    let assert Ok(_) = result
    let assert Ok(entry) = budget_store.get(store, goal_id)
    assert entry.finished_at == None
    assert entry.ledger.actions_reserved == 0
    assert entry.ledger.actions_settled == 1
    assert entry.ledger.compensation_reserved == 1
    assert entry.ledger.compensation_settled == 0
    assert count_rows(store, "audit WHERE action = 'goal.budget_exceeded'") == 0
    let assert Ok(Some(gate)) = approval_store.get(store, goal_id)
    assert gate.status == approval_store.Approved
    let assert Ok(Nil) =
      approval_store.expire(
        store,
        4_000_000_000_001,
        "2026-11-19T00:00:00.000Z",
      )
    Nil
  })
}

pub fn approval_when_budget_expires_continuation_rejects_late_gate_reopen_test() {
  with_store(fn(store) {
    register_node(store)
    let goal_id = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    append_rollback(store, goal_id, 7, 4_000_000_000_000)
    require_approval(store, 7, 10)
    let assert Ok(accepted) =
      approval.execute(
        store,
        goal_id,
        assigned(identity.Operations, "a"),
        cbor.encode(cbor.Map([])),
        fixed_dependencies(20, 20),
      )
    let assert Ok([_]) =
      engine.expire(store, 4_000_000_000_000, "2026-11-19T00:00:00.000Z")
    let assert Ok(Nil) =
      response.record(
        store:,
        response: intent.ResponseFailure(
          accepted.intent.intent_id,
          intent.ExecutionError(
            code: "human_approval_required",
            message: "late concurrent write",
          ),
        ),
        node_name: "web",
        actor: "node-fingerprint",
        received_at: 4_000_000_000_001,
        occurred_at: "2026-11-19T00:00:00.000Z",
      )
    let assert Ok(Some(gate)) = approval_store.get(store, goal_id)
    assert gate.status == approval_store.FailedUnresolved
    let assert Ok(entry) = budget_store.get(store, goal_id)
    assert entry.finished_at != None
    assert entry.ledger.actions_reserved == 0
    assert entry.ledger.actions_settled == 1
    assert entry.ledger.compensation_settled == 1
  })
}

pub fn approval_when_goal_has_uncertainty_rejects_new_continuation_test() {
  with_store(fn(store) {
    register_node(store)
    append_rollback(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV", 40, 1000)
    require_approval(store, 40, 10)
    append_rollback(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV", 41, 1000)
    let assert Ok(Nil) =
      response.record(
        store:,
        response: intent.ResponseUncertain(<<41, 0:120>>, "outcome unknown"),
        node_name: "web",
        actor: "node-fingerprint",
        received_at: 11,
        occurred_at: "2026-11-19T00:00:00.000Z",
      )
    let epoch_before_approval = stored_epoch(store, "web")
    let result =
      approval.execute(
        store,
        "01ARZ3NDEKTSV4RRFFQ69G5FAV",
        assigned(identity.Operations, "a"),
        cbor.encode(cbor.Map([])),
        fixed_dependencies(42, 200),
      )
    assert result
      == Error(approval.StoreError(approval_store.AutomationBlocked))
    assert stored_epoch(store, "web") == epoch_before_approval
    assert count_rows(store, "twrite_journal") == 2
    let assert Ok(Some(gate)) =
      approval_store.get(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    assert gate.status == approval_store.AwaitingApproval
  })
}

pub fn approval_when_body_or_goal_is_invalid_rejects_before_mutation_test() {
  with_store(fn(store) {
    let operations = assigned(identity.Operations, "c")
    let assert Error(approval.InvalidBody) =
      approval.execute(
        store,
        "missing",
        operations,
        cbor.encode(cbor.Map([#(cbor.Text("unexpected"), cbor.Bool(True))])),
        fixed_dependencies(13, 200),
      )
    let assert Error(approval.GoalNotFound) =
      approval.execute(
        store,
        "missing",
        operations,
        cbor.encode(cbor.Map([])),
        fixed_dependencies(13, 200),
      )
    assert approval.goal_id_from_path("/goal/missing/ctl/approve-rollback")
      == Some("missing")
    assert approval.goal_id_from_path("/goal/missing/ctl/other") == None
    Nil
  })
}

fn require_approval(
  store: connection.Store,
  identifier: Int,
  received_at: Int,
) -> Nil {
  require_approval_intent(store, <<identifier, 0:120>>, received_at)
}

fn require_approval_intent(
  store: connection.Store,
  intent_id: BitArray,
  received_at: Int,
) -> Nil {
  let assert Ok(Nil) =
    response.record(
      store:,
      response: intent.ResponseFailure(
        intent_id,
        intent.ExecutionError(
          code: "human_approval_required",
          message: "snapshot rollback requires human approval",
        ),
      ),
      node_name: "web",
      actor: "node-fingerprint",
      received_at:,
      occurred_at: "2026-11-19T00:00:00.000Z",
    )
  Nil
}

fn append_rollback(
  store: connection.Store,
  goal_id: String,
  identifier: Int,
  deadline: Int,
) -> Nil {
  append_rollback_verb(store, goal_id, identifier, deadline, "snapshot-replace")
}

fn append_quarantine(
  store: connection.Store,
  goal_id: String,
  identifier: Int,
  deadline: Int,
) -> Nil {
  append_rollback_verb(
    store,
    goal_id,
    identifier,
    deadline,
    "quarantine-restore",
  )
}

fn append_rollback_verb(
  store: connection.Store,
  goal_id: String,
  identifier: Int,
  deadline: Int,
  verb: String,
) -> Nil {
  goal_fixtures.ensure_with_budget(store, goal_id, rollback_limits())
  let fields = case verb {
    "quarantine-restore" -> [
      #(cbor.Text("service"), cbor.Text("web")),
      #(cbor.Text("snapshot_id"), cbor.Text("01ARZ3NDEKTSV4RRFFQ69G5FAV")),
    ]
    _ -> [
      #(cbor.Text("service"), cbor.Text("web")),
      #(cbor.Text("snapshot_id"), cbor.Text("01ARZ3NDEKTSV4RRFFQ69G5FAV")),
      #(cbor.Text("unit"), cbor.Text("web.service")),
    ]
  }
  let args = cbor.encode(cbor.Map(fields))
  let work_order =
    intent.Intent(
      intent_id: <<identifier, 0:120>>,
      goal_id:,
      fencing_token: 1,
      idempotency_key: "rollback-" <> int.to_string(identifier),
      idempotent: True,
      touches_data: False,
      verb:,
      target: "/svc/web",
      args:,
      deadline:,
      saga: intent.Saga(step: 0, compensation: ["service-start"]),
    )
  let assert Ok(Nil) =
    journal.append(
      store:,
      entry: journal.Entry(
        actor: "operations-key",
        actor_fingerprint: "operations-key",
        path: "/svc/web/ctl/" <> verb,
        before_image: <<0xa0>>,
        intent: work_order,
        accepted_at: 10,
        occurred_at: "2026-11-24T00:00:00.000Z",
      ),
    )
  Nil
}

fn rollback_limits() -> types.BudgetLimits {
  types.BudgetLimits(
    ..playbook.default_limits(),
    deadline: types.Duration(milliseconds: 4_000_000_000_000),
  )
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

fn assigned(
  class: identity.KeyClass,
  fingerprint_character: String,
) -> identity.Identity {
  let assert Ok(identity) =
    identity.assign(
      "test-key",
      class,
      "people",
      string.repeat(fingerprint_character, 64),
    )
  identity
}

fn expected_body(identifier: BitArray) -> BitArray {
  bit_array.from_string(
    "{\"expected_intent_id\":{\"$bytes\":\""
    <> bit_array.base16_encode(identifier)
    <> "\"}}",
  )
}

fn request(
  goal_id: String,
  actor: identity.Identity,
  body: BitArray,
) -> pipeline.Request {
  pipeline.Request(
    path: approval_store.control_path(goal_id),
    visibility: view.for_identity(actor),
    connection_identity: actor,
    body:,
  )
}

fn fixed_dependencies(
  identifier: Int,
  accepted_at: Int,
) -> approval.Dependencies {
  approval.Dependencies(
    metadata: fn() {
      runtime.ApprovalMetadata(
        intent_id: <<identifier, 0:120>>,
        idempotency_key: "continuation-" <> int.to_string(identifier),
        accepted_at:,
        occurred_at: "2026-11-19T00:00:00.000Z",
      )
    },
    fencing_token: node_identity.next_fencing_token_in_transaction,
    sender: agent_channel.in_process_stub,
  )
}

fn assert_approval_args(args: BitArray, goal_id: String) -> Nil {
  let assert Ok(cbor.Map(entries)) = cbor.decode(args)
  let assert Ok(cbor.Map(approval_fields)) =
    list.key_find(entries, cbor.Text("approval"))
  assert list.key_find(approval_fields, cbor.Text("goal_id"))
    == Ok(cbor.Text(goal_id))
  let assert Ok(cbor.Uint(qid_path)) =
    list.key_find(approval_fields, cbor.Text("qid_path"))
  let assert Ok(expected) = qid.hash_path(approval_store.control_path(goal_id))
  assert qid_path == expected
  Nil
}

fn assert_status(
  store: connection.Store,
  goal_id: String,
  state: String,
  awaiting: Bool,
  unresolved: Bool,
) -> Nil {
  let assert Ok(entry) =
    projection.resolve_from_at(
      store:,
      path: "/goal/" <> goal_id <> "/status",
      services: projection.list_services,
      now: 100,
    )
  let assert Ok(cbor.Map(fields)) = cbor.decode(entry.content)
  assert list.key_find(fields, cbor.Text("state")) == Ok(cbor.Text(state))
  assert list.key_find(fields, cbor.Text("awaiting_approval"))
    == Ok(cbor.Bool(awaiting))
  assert list.key_find(fields, cbor.Text("failed_unresolved"))
    == Ok(cbor.Bool(unresolved))
  let assert Ok(gate) = approval_store.get(store, goal_id)
  let expected_approval_intent = case gate {
    Some(current) -> cbor.Bytes(current.original_intent_id)
    None -> cbor.Null
  }
  assert list.key_find(fields, cbor.Text("approval_intent_id"))
    == Ok(expected_approval_intent)
  let assert Ok(_) =
    projection.resolve_from_at(
      store:,
      path: "/goal/" <> goal_id <> "/ctl/approve-rollback",
      services: projection.list_services,
      now: 100,
    )
  Nil
}

fn assert_approval_audit(
  store: connection.Store,
  goal_id: String,
  severity: String,
  fingerprint: String,
) -> Nil {
  let assert Ok([row]) =
    sqlight.query(
      "SELECT actor, severity, path, qid_path, detail, qid_type, qid_version, verb, args_hash, result_hash, prev_hash FROM audit
       WHERE action = 'goal.rollback_approved'",
      on: connection.connection(store),
      with: [],
      expecting: audit_decoder(),
    )
  assert row.actor == fingerprint
  assert row.severity == severity
  assert row.path == approval_store.control_path(goal_id)
  let assert Ok(cbor.Map(fields)) = cbor.decode(row.detail)
  assert list.key_find(fields, cbor.Text("key_fingerprint"))
    == Ok(cbor.Text(fingerprint))
  let assert Ok(cbor.Map(qid_fields)) = list.key_find(fields, cbor.Text("qid"))
  assert list.key_find(qid_fields, cbor.Text("type")) == Ok(cbor.Uint(0))
  assert list.key_find(qid_fields, cbor.Text("version")) == Ok(cbor.Uint(2))
  let assert Ok(cbor.Uint(path)) = list.key_find(qid_fields, cbor.Text("path"))
  let assert Ok(expected) = qid.hash_path(row.path)
  assert path == expected
  assert row.qid_path == qid.path_hash_to_signed(expected)
  assert row.qid_type == 0
  assert row.qid_version == 2
  assert row.verb == Some("approve-rollback")
  assert row.args_hash == Some(audit.hash_cbor(<<0xa0>>))
  assert row.result_hash == None
  assert row.prev_hash == None
  Nil
}

type AuditRow {
  AuditRow(
    actor: String,
    severity: String,
    path: String,
    qid_path: Int,
    detail: BitArray,
    qid_type: Int,
    qid_version: Int,
    verb: option.Option(String),
    args_hash: option.Option(BitArray),
    result_hash: option.Option(BitArray),
    prev_hash: option.Option(BitArray),
  )
}

fn audit_decoder() -> decode.Decoder(AuditRow) {
  use actor <- decode.subfield([0], decode.string)
  use severity <- decode.subfield([1], decode.string)
  use path <- decode.subfield([2], decode.string)
  use qid_path <- decode.subfield([3], decode.int)
  use detail <- decode.subfield([4], decode.bit_array)
  use qid_type <- decode.subfield([5], decode.int)
  use qid_version <- decode.subfield([6], decode.int)
  use verb <- decode.subfield([7], decode.optional(decode.string))
  use args_hash <- decode.subfield([8], decode.optional(decode.bit_array))
  use result_hash <- decode.subfield([9], decode.optional(decode.bit_array))
  use prev_hash <- decode.subfield([10], decode.optional(decode.bit_array))
  decode.success(AuditRow(
    actor:,
    severity:,
    path:,
    qid_path:,
    detail:,
    qid_type:,
    qid_version:,
    verb:,
    args_hash:,
    result_hash:,
    prev_hash:,
  ))
}

fn stored_epoch(store: connection.Store, name: String) -> Int {
  let assert Ok([epoch]) =
    sqlight.query(
      "SELECT fencing_epoch FROM nodes WHERE name = ?",
      on: connection.connection(store),
      with: [sqlight.text(name)],
      expecting: decode.at([0], decode.int),
    )
  epoch
}

fn assert_terminal_failure(store: connection.Store, identifier: Int) -> Nil {
  let assert Ok(["failure"]) =
    sqlight.query(
      "SELECT status FROM intent_responses WHERE intent_id = ?",
      on: connection.connection(store),
      with: [sqlight.blob(<<identifier, 0:120>>)],
      expecting: decode.at([0], decode.string),
    )
  Nil
}

fn count_rows(store: connection.Store, table_and_filter: String) -> Int {
  let assert Ok([count]) =
    sqlight.query(
      "SELECT count(*) FROM " <> table_and_filter,
      on: connection.connection(store),
      with: [],
      expecting: decode.at([0], decode.int),
    )
  count
}

fn with_store(run: fn(connection.Store) -> Nil) -> Nil {
  let dir = make_temp_dir("hub-approval-gate-test")
  let assert Ok(store) = connection.open(dir <> "/hub.db")
  let assert Ok(priv) = priv_dir("hub")
  let assert Ok(_) =
    migrate.migrate(store:, migrations_dir: priv <> "/migrations")
  run(store)
  let assert Ok(_) = connection.close(store)
  remove_recursive(dir)
}
