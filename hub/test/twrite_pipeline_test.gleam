import authz/identity
import authz/view
import cbor_gleam as cbor
import gleam/bit_array
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import goal/budget
import goal/playbook
import goal_fixtures
import intent
import manifest/types
import namespace/projection
import qid
import reviewer_fixtures
import sqlight
import store/audit
import store/budget as budget_store
import store/connection
import store/journal
import store/migrate
import store/node_identity
import store/qid_versions
import store/registry
import store/target_lock
import verb/agent_channel
import verb/pipeline
import verb/precondition
import verb/runtime

@external(erlang, "store_ffi", "make_temp_dir")
fn make_temp_dir(prefix: String) -> String

@external(erlang, "store_ffi", "remove_recursive")
fn remove_recursive(path: String) -> Nil

@external(erlang, "store_ffi", "priv_dir")
fn priv_dir(app: String) -> Result(String, String)

@external(erlang, "twrite_pipeline_test_ffi", "reset")
fn reset_trace() -> Nil

@external(erlang, "twrite_pipeline_test_ffi", "record_stage")
fn record_stage(stage: String) -> Nil

@external(erlang, "twrite_pipeline_test_ffi", "record_send")
fn record_send(bytes: BitArray) -> Nil

@external(erlang, "twrite_pipeline_test_ffi", "trace")
fn call_trace() -> List(String)

@external(erlang, "twrite_pipeline_test_ffi", "sent")
fn sent_messages() -> List(BitArray)

pub fn execute_when_body_exceeds_limit_rejects_before_authorization_test() {
  with_store(fn(store) {
    reset_trace()
    let body = bit_array.from_string(string.repeat("x", 65_537))
    let result = execute(store, "/sys/status", body, default_dependencies())
    assert result == Error(pipeline.BodyTooLarge(size: 65_537, limit: 65_536))
    assert call_trace() == []
    assert sent_messages() == []
  })
}

pub fn execute_when_view_denies_write_rejects_before_dispatch_test() {
  with_store(fn(store) {
    reset_trace()
    let result = execute(store, "/sys/status", <<"{}">>, default_dependencies())
    assert result == Error(pipeline.AuthorizationFailed(view.OperationDenied))
    assert call_trace() == []
    assert sent_messages() == []
  })
}

pub fn execute_when_verb_is_unregistered_rejects_before_lock_test() {
  with_store(fn(store) {
    reset_trace()
    let result =
      execute(store, "/svc/web/ctl/missing", <<"{}">>, default_dependencies())
    assert result
      == Error(pipeline.RegistryFailed(registry.VerbNotFound("missing")))
    assert call_trace() == []
    assert sent_messages() == []
  })
}

pub fn execute_when_goal_verb_is_unregistered_preserves_action_budget_test() {
  with_store(fn(store) {
    reset_trace()
    let goal_id = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    goal_fixtures.ensure(store, goal_id)
    let dependencies =
      pipeline.Dependencies(..default_dependencies(), context: fn(_, _) {
        runtime.IntentContext(
          ..fixed_context_with_id(<<19:128>>),
          goal_id:,
          idempotency_key: "goal-missing-verb",
        )
      })
    let result = execute(store, "/svc/web/ctl/missing", <<"{}">>, dependencies)
    assert result
      == Error(pipeline.RegistryFailed(registry.VerbNotFound("missing")))
    let assert Ok(entry) = budget_store.get(store, goal_id)
    assert entry.ledger.actions_reserved == 0
    assert entry.ledger.actions_settled == 0
    assert journal_count(store) == 0
    assert sent_messages() == []
  })
}

pub fn execute_when_arguments_violate_schema_rejects_before_conditions_test() {
  with_store(fn(store) {
    reset_trace()
    let schema_bytes =
      cbor.encode(cbor.Map([#(cbor.Text("value"), cbor.Text("uint"))]))
    register_verb(store, "svc.deploy", schema_bytes, "true")
    let args = <<"{\"value\":\"wrong\"}">>
    let result =
      execute(store, "/svc/web/ctl/svc.deploy", args, default_dependencies())
    let assert Error(pipeline.BridgeFailed(_)) = result
    assert_rejection_audit(
      store,
      "/svc/web/ctl/svc.deploy",
      "svc.deploy",
      "bridge_failed",
      None,
    )
    assert call_trace() == []
    assert sent_messages() == []
  })
}

pub fn default_conditions_when_lease_projection_has_nodes_exposes_online_facts_test() {
  with_store(fn(store) {
    let dependencies = pipeline.default_dependencies()
    let assert Ok(context) =
      dependencies.conditions(store, fn(_) {
        Ok([projection.Service(name: "web", node_class: "prod")])
      })
    assert context.services == ["web"]
    assert context.online_nodes == ["web"]
    assert context.states == []
  })
}

pub fn execute_when_precondition_is_false_rejects_before_lock_test() {
  with_store(fn(store) {
    reset_trace()
    register_verb(store, "svc.stop", <<0xA0>>, "false")
    let result =
      execute(store, "/svc/web/ctl/svc.stop", <<"{}">>, default_dependencies())
    assert result == Error(pipeline.PreconditionFailed(expression: "false"))
    assert_rejection_audit(
      store,
      "/svc/web/ctl/svc.stop",
      "svc.stop",
      "precondition_failed",
      Some(audit.hash_cbor(<<0xa0>>)),
    )
    assert call_trace() == ["conditions"]
    assert sent_messages() == []
  })
}

pub fn execute_when_target_is_locked_rejects_before_journal_test() {
  with_store(fn(store) {
    reset_trace()
    register_verb(store, "svc.stop", <<0xA0>>, "true")
    goal_fixtures.ensure(store, "01ARZ3NDEKTSV4RRFFQ69G5FAV")
    let result =
      execute(store, "/svc/web/ctl/svc.stop", <<"{}">>, default_dependencies())
    assert result
      == Error(pipeline.TargetLockFailed(target_lock.TargetBusy("/svc/web")))
    assert call_trace() == ["conditions", "context", "journal"]
    assert journal_count(store) == 0
    assert sent_messages() == []
  })
}

pub fn execute_when_journal_commit_fails_produces_no_agent_traffic_test() {
  with_store(fn(store) {
    reset_trace()
    register_verb(store, "svc.stop", <<0xA0>>, "true")
    let failure =
      sqlight.SqlightError(
        code: sqlight.GenericError,
        message: "injected journal failure",
        offset: -1,
      )
    let dependencies =
      pipeline.Dependencies(..default_dependencies(), journal: fn(_, _) {
        record_stage("journal")
        Error(journal.SqlError(failure))
      })
    let result = execute(store, "/svc/web/ctl/svc.stop", <<"{}">>, dependencies)
    assert result == Error(pipeline.JournalFailed(journal.SqlError(failure)))
    assert call_trace() == ["conditions", "context", "journal"]
    assert journal_count(store) == 0
    assert sent_messages() == []
  })
}

pub fn execute_when_dispatch_audit_fails_rolls_back_journal_and_qid_test() {
  with_store(fn(store) {
    reset_trace()
    register_verb(store, "svc.stop", <<0xA0>>, "true")
    let assert Ok(Nil) =
      sqlight.exec(
        "CREATE TRIGGER reject_dispatch_audit BEFORE INSERT ON audit WHEN NEW.action = 'verb.dispatch_accepted' BEGIN SELECT RAISE(ABORT, 'injected dispatch audit failure'); END",
        on: connection.connection(store),
      )
    let result =
      execute(store, "/svc/web/ctl/svc.stop", <<"{}">>, default_dependencies())
    let assert Error(pipeline.AuditFailed(audit.SqlError(_))) = result
    assert call_trace() == ["conditions", "context", "journal"]
    assert journal_count(store) == 0
    assert sent_messages() == []
    let assert Ok(version) =
      qid_versions.current_version(store:, path: "/svc/web/ctl/svc.stop")
    assert version == 0
  })
}

pub fn execute_when_rejection_audit_fails_returns_audit_error_test() {
  with_store(fn(store) {
    reset_trace()
    register_verb(store, "svc.stop", <<0xA0>>, "false")
    let assert Ok(Nil) =
      sqlight.exec(
        "CREATE TRIGGER reject_rejection_audit BEFORE INSERT ON audit WHEN NEW.action = 'verb.dispatch_rejected' BEGIN SELECT RAISE(ABORT, 'injected rejection audit failure'); END",
        on: connection.connection(store),
      )
    let result =
      execute(store, "/svc/web/ctl/svc.stop", <<"{}">>, default_dependencies())
    let assert Error(pipeline.AuditFailed(audit.SqlError(_))) = result
    assert call_trace() == ["conditions"]
    assert journal_count(store) == 0
    assert sent_messages() == []
  })
}

pub fn execute_when_real_journal_insert_conflicts_does_not_send_twice_test() {
  with_store(fn(store) {
    reset_trace()
    register_verb(store, "svc.stop", <<0xA0>>, "true")
    let dependencies = default_dependencies()
    let assert Ok(_) =
      execute(store, "/svc/web/ctl/svc.stop", <<"{}">>, dependencies)
    let assert Error(pipeline.JournalFailed(_)) =
      execute(store, "/svc/web/ctl/svc.stop", <<"{}">>, dependencies)
    assert list.length(sent_messages()) == 1
    assert journal_count(store) == 1
    let assert Ok(version) =
      qid_versions.current_version(store:, path: "/svc/web/ctl/svc.stop")
    assert version == 1
  })
}

pub fn execute_when_intent_encoding_fails_after_journal_stub_does_not_send_test() {
  with_store(fn(store) {
    reset_trace()
    register_verb(store, "svc.stop", <<0xA0>>, "true")
    let dependencies =
      pipeline.Dependencies(
        ..default_dependencies(),
        context: fn(_, _) { fixed_context_with_id(<<1, 2, 3>>) },
        journal: fn(_, _) {
          record_stage("journal")
          Ok(Nil)
        },
      )
    let result = execute(store, "/svc/web/ctl/svc.stop", <<"{}">>, dependencies)
    let assert Error(pipeline.IntentEncodingFailed(intent.InvalidField(
      "intent_id",
    ))) = result
    assert call_trace() == ["conditions", "journal"]
    assert sent_messages() == []
  })
}

pub fn execute_when_send_fails_returns_error_after_durable_journal_test() {
  with_store(fn(store) {
    reset_trace()
    register_verb(store, "svc.stop", <<0xA0>>, "true")
    let dependencies =
      pipeline.Dependencies(..default_dependencies(), sender: fn(_, _) {
        record_stage("send")
        Error(agent_channel.ChannelUnavailable("injected send failure"))
      })
    let result = execute(store, "/svc/web/ctl/svc.stop", <<"{}">>, dependencies)
    assert result
      == Error(
        pipeline.SendFailed(agent_channel.ChannelUnavailable(
          "injected send failure",
        )),
      )
    assert journal_count(store) == 1
    assert audit_action_count(store, "verb.dispatch_accepted") == 1
    assert audit_action_count(store, "verb.dispatch_rejected") == 0
    assert sent_messages() == []
  })
}

pub fn execute_when_goal_send_fails_settles_dispatch_reservation_test() {
  with_store(fn(store) {
    reset_trace()
    register_verb(store, "svc.stop", <<0xA0>>, "true")
    let goal_id = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    goal_fixtures.ensure(store, goal_id)
    let context =
      runtime.IntentContext(
        ..fixed_context_with_id(<<21:128>>),
        goal_id:,
        accepted_at: 100,
        idempotency_key: "goal-send-failure",
      )
    let dependencies =
      pipeline.Dependencies(
        ..default_dependencies(),
        context: fn(_, _) { context },
        sender: fn(_, _) {
          Error(agent_channel.ChannelUnavailable("injected goal send failure"))
        },
      )
    let result = execute(store, "/svc/web/ctl/svc.stop", <<"{}">>, dependencies)
    assert result
      == Error(
        pipeline.SendFailed(agent_channel.ChannelUnavailable(
          "injected goal send failure",
        )),
      )
    let assert Ok(entry) = budget_store.get(store, goal_id)
    assert entry.ledger.actions_reserved == 0
    assert entry.ledger.actions_settled == 1
    assert budget.has_balanced_actions(entry.ledger)
    let assert Ok(reservation) = budget_store.get_reservation(store, <<21:128>>)
    assert reservation.settlement == Some(budget.DispatchFailed)
  })
}

pub fn execute_when_goal_action_limit_is_full_marks_compensation_without_second_send_test() {
  with_store(fn(store) {
    reset_trace()
    register_verb(store, "svc.stop", <<0xA0>>, "true")
    let goal_id = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
    goal_fixtures.ensure_with_budget(
      store,
      goal_id,
      types.BudgetLimits(..playbook.default_limits(), max_actions: 1),
    )
    let first =
      pipeline.Dependencies(..default_dependencies(), context: fn(_, _) {
        runtime.IntentContext(
          ..fixed_context_with_id(<<31:128>>),
          goal_id:,
          accepted_at: 100,
          idempotency_key: "goal-action-one",
        )
      })
    let assert Ok(_) = execute(store, "/svc/web/ctl/svc.stop", <<"{}">>, first)
    let second =
      pipeline.Dependencies(..default_dependencies(), context: fn(_, _) {
        runtime.IntentContext(
          ..fixed_context_with_id(<<32:128>>),
          goal_id:,
          accepted_at: 100,
          idempotency_key: "goal-action-two",
        )
      })
    let result = execute(store, "/svc/web/ctl/svc.stop", <<"{}">>, second)
    assert result == Error(pipeline.BudgetExceeded(budget.MaxActions))
    assert journal_count(store) == 1
    assert list.length(sent_messages()) == 1
    let assert Ok(entry) = budget_store.get(store, goal_id)
    assert entry.finished_at == None
    assert entry.ledger.actions_reserved == 0
    assert entry.ledger.actions_settled == 1
    let assert Ok(reservation) = budget_store.get_reservation(store, <<31:128>>)
    assert reservation.settlement == Some(budget.Intervened)
  })
}

pub fn execute_when_all_stages_pass_persists_before_sending_test() {
  with_store(fn(store) {
    reset_trace()
    register_verb(
      store,
      "svc.stop",
      <<0xA0>>,
      "service_exists(\"web\") && state_equals(\"/svc/web\", \"running\") && node_online(\"node-a\")",
    )
    let assert Ok(accepted) =
      execute(store, "/svc/web/ctl/svc.stop", <<"{}">>, default_dependencies())
    assert call_trace() == ["conditions", "context", "journal", "send"]
    assert accepted.body_size == 2
    assert accepted.intent.verb == "svc.stop"
    assert accepted.intent.target == "/svc/web"
    assert accepted.intent.args == <<0xA0>>
    assert accepted.intent.fencing_token == 7
    assert accepted.intent.idempotent == True
    assert accepted.intent.touches_data == False
    assert accepted.intent.saga.compensation == ["svc.stop"]

    let assert [encoded] = sent_messages()
    assert intent.decode(encoded) == Ok(accepted.intent)
    let assert Ok(#(stored_before, stored_intent, actor)) =
      journal_payload(store)
    assert stored_before == accepted.before_image
    assert stored_intent == encoded
    assert actor == "test-key"
    let assert Ok(version) =
      qid_versions.current_version(store:, path: "/svc/web/ctl/svc.stop")
    assert version == 1
    assert_accepted_audit(store, accepted.intent.intent_id)
  })
}

pub fn execute_when_external_json_is_typed_stores_canonical_cbor_test() {
  with_store(fn(store) {
    reset_trace()
    register_verb(
      store,
      "svc.deploy",
      cbor.encode(
        cbor.Map([
          #(cbor.Text("count"), cbor.Text("uint")),
          #(cbor.Text("name"), cbor.Text("text")),
        ]),
      ),
      "true",
    )
    let body = <<"{\"name\":\"web\",\"count\":1.0}">>
    let assert Ok(accepted) =
      execute(store, "/svc/web/ctl/svc.deploy", body, default_dependencies())
    let expected =
      cbor.encode(
        cbor.Map([
          #(cbor.Text("name"), cbor.Text("web")),
          #(cbor.Text("count"), cbor.Uint(1)),
        ]),
      )
    assert accepted.body_size == bit_array.byte_size(body)
    assert accepted.intent.args == expected
    assert bit_array.base16_encode(expected)
      == "A2646E616D656377656265636F756E7401"
    let assert [encoded] = sent_messages()
    let assert Ok(decoded) = intent.decode(encoded)
    assert decoded.args == expected
  })
}

pub fn execute_when_internal_goal_receives_cbor_bypasses_json_bridge_test() {
  with_store(fn(store) {
    reset_trace()
    register_verb(store, "svc.stop", <<0xA0>>, "true")
    let assert Ok(accepted) =
      pipeline.execute_internal(
        store:,
        services:,
        path: "/svc/web/ctl/svc.stop",
        body: <<0xA0>>,
        actor: "planner",
        goal_id: "",
        dependencies: default_dependencies(),
      )
    assert accepted.body_size == 1
    assert accepted.intent.args == <<0xA0>>
  })
}

pub fn execute_when_registered_verb_touches_data_marks_outbound_intent_test() {
  with_store(fn(store) {
    reset_trace()
    register_data_verb(store, "db.write", <<0xA0>>, "true")
    let assert Ok(accepted) =
      execute(store, "/svc/web/ctl/db.write", <<"{}">>, default_dependencies())
    assert accepted.intent.touches_data == True
    let assert [encoded] = sent_messages()
    let assert Ok(decoded) = intent.decode(encoded)
    assert decoded.touches_data == True
  })
}

pub fn execute_when_identity_layer_allocates_strictly_increasing_tokens_test() {
  with_store(fn(store) {
    reset_trace()
    register_verb(store, "svc.stop", <<0xA0>>, "true")
    register_node(store, 30_000)
    let assert Ok(2) = node_identity.allocate_epoch(store:, name: "web")
    let dependencies =
      pipeline.Dependencies(
        ..default_dependencies(),
        fencing_token: node_identity.next_fencing_token,
      )
    let assert Ok(accepted) =
      execute(store, "/svc/web/ctl/svc.stop", <<"{}">>, dependencies)
    assert accepted.intent.fencing_token == 3
    let second_dependencies =
      pipeline.Dependencies(..dependencies, context: fn(_, _) {
        runtime.IntentContext(
          ..fixed_context_with_id(<<9:128>>),
          idempotency_key: "second-fixed-idempotency-key",
        )
      })
    let assert Ok(next) =
      execute(store, "/svc/web/ctl/svc.stop", <<"{}">>, second_dependencies)
    assert next.intent.fencing_token == 4
    let encoded = sent_messages()
    assert list.length(encoded) == 2
    let assert Ok(first_decoded) = list.first(encoded)
    let assert Ok(first_decoded) = intent.decode(first_decoded)
    assert first_decoded.fencing_token == 3
  })
}

pub fn execute_when_lease_is_expired_fences_and_does_not_journal_test() {
  with_store(fn(store) {
    reset_trace()
    register_verb(store, "svc.stop", <<0xA0>>, "true")
    register_node_at(store, 1_761_999_999_999, 1)
    let dependencies =
      pipeline.Dependencies(
        ..default_dependencies(),
        fencing_token: node_identity.next_fencing_token,
      )
    let result = execute(store, "/svc/web/ctl/svc.stop", <<"{}">>, dependencies)
    assert result
      == Error(pipeline.FencingFailed(node_identity.NodeUnavailable("web")))
    assert_rejection_audit(
      store,
      "/svc/web/ctl/svc.stop",
      "svc.stop",
      "fencing_failed",
      Some(audit.hash_cbor(<<0xa0>>)),
    )
    let assert Ok(3) = node_identity.allocate_epoch(store:, name: "web")
    assert call_trace() == ["conditions", "context"]
    assert journal_count(store) == 0
    assert sent_messages() == []
  })
}

pub fn execute_when_body_is_exactly_64_kib_accepts_test() {
  with_store(fn(store) {
    reset_trace()
    register_verb(store, "svc.deploy", cbor.encode(cbor.Text("text")), "true")
    let payload = bit_array.from_string(string.repeat("x", 65_534))
    let body = <<34, payload:bits, 34>>
    let assert Ok(accepted) =
      execute(store, "/svc/web/ctl/svc.deploy", body, default_dependencies())
    assert accepted.body_size == 65_536
    assert list.length(sent_messages()) == 1
  })
}

fn assert_accepted_audit(store: connection.Store, intent_id: BitArray) -> Nil {
  let assert Ok(rows) = audit.list_range(store:, first_id: 1, last_id: 1000)
  let assert [row] =
    list.filter(rows, fn(row) { row.action == "verb.dispatch_accepted" })
  assert row.actor == "test-fingerprint"
  assert row.action == "verb.dispatch_accepted"
  assert row.path == "/svc/web/ctl/svc.stop"
  assert row.qid_type == qid.File
  assert row.qid_version == 1
  assert row.verb == Some("svc.stop")
  assert row.args_hash == Some(audit.hash_cbor(<<0xa0>>))
  assert row.result_hash == None
  assert row.prev_hash == None
  assert row.severity == "info"
  assert row.goal_id == None
  let assert Ok(cbor.Map(fields)) = cbor.decode(row.detail)
  assert list.key_find(fields, cbor.Text("intent_id"))
    == Ok(cbor.Bytes(intent_id))
  Nil
}

fn assert_rejection_audit(
  store: connection.Store,
  path: String,
  verb: String,
  reason: String,
  expected_args: option.Option(BitArray),
) -> Nil {
  let assert Ok(rows) = audit.list_range(store:, first_id: 1, last_id: 1000)
  let assert [row] =
    list.filter(rows, fn(row) { row.action == "verb.dispatch_rejected" })
  assert row.actor == "test-fingerprint"
  assert row.path == path
  assert row.qid_type == qid.File
  assert row.qid_version == 0
  assert row.verb == Some(verb)
  assert row.args_hash == expected_args
  assert row.result_hash == None
  assert row.prev_hash == None
  assert row.severity == "warning"
  assert row.goal_id == None
  let assert Ok(cbor.Map(fields)) = cbor.decode(row.detail)
  assert list.key_find(fields, cbor.Text("reason")) == Ok(cbor.Text(reason))
  Nil
}

fn default_dependencies() -> pipeline.Dependencies {
  pipeline.Dependencies(
    conditions: fn(_, _) {
      record_stage("conditions")
      Ok(
        precondition.Context(
          services: ["web"],
          states: [#("/svc/web", "running")],
          online_nodes: ["node-a"],
        ),
      )
    },
    context: fn(_, _) {
      record_stage("context")
      fixed_context_with_id(<<
        0,
        1,
        2,
        3,
        4,
        5,
        6,
        7,
        8,
        9,
        10,
        11,
        12,
        13,
        14,
        15,
      >>)
    },
    fencing_token: fn(_, _, _) { Ok(7) },
    journal: fn(store, entry) {
      record_stage("journal")
      journal.append_with_target_lock(
        store,
        entry,
        target_lock.check_ctl_in_transaction,
      )
    },
    sender: fn(_node_name, bytes) {
      record_send(bytes)
      record_stage("send")
      Ok(Nil)
    },
    occurred_at: fn() { "2026-11-22T00:00:00.000Z" },
  )
}

fn fixed_context_with_id(intent_id: BitArray) -> runtime.IntentContext {
  runtime.IntentContext(
    intent_id:,
    goal_id: "",
    idempotency_key: "fixed-idempotency-key",
    accepted_at: 1_762_000_000_000,
    deadline: 1_762_000_030_000,
    saga: intent.Saga(step: 0, compensation: ["svc.stop"]),
  )
}

fn execute(
  store: connection.Store,
  path: String,
  body: BitArray,
  dependencies: pipeline.Dependencies,
) -> Result(pipeline.Accepted, pipeline.PipelineError) {
  let assert Ok(connection_identity) =
    identity.assign(
      "test-key",
      identity.Operations,
      "people",
      "test-fingerprint",
    )
  pipeline.execute(
    store:,
    services:,
    request: pipeline.Request(
      path:,
      visibility: view.for_identity(connection_identity),
      connection_identity:,
      body:,
    ),
    dependencies:,
  )
}

fn services(
  _store: connection.Store,
) -> Result(List(projection.Service), projection.ProjectionError) {
  Ok([projection.Service(name: "web", node_class: "prod")])
}

fn register_node(store: connection.Store, ttl_ms: Int) -> Nil {
  register_node_at(store, 1_762_000_000_000, ttl_ms)
}

fn register_node_at(store: connection.Store, now: Int, ttl_ms: Int) -> Nil {
  let assert Ok(1) =
    node_identity.register(
      store:,
      name: "web",
      certificate_fingerprint: string.repeat("a", 64),
      node_class: "prod",
      now:,
      ttl_ms:,
    )
  Nil
}

fn register_verb(
  store: connection.Store,
  name: String,
  request_schema: BitArray,
  preconditions: String,
) -> Nil {
  register_verb_with_data(store, name, request_schema, preconditions, False)
}

fn register_data_verb(
  store: connection.Store,
  name: String,
  request_schema: BitArray,
  preconditions: String,
) -> Nil {
  register_verb_with_data(store, name, request_schema, preconditions, True)
}

fn register_verb_with_data(
  store: connection.Store,
  name: String,
  request_schema: BitArray,
  preconditions: String,
  touches_data: Bool,
) -> Nil {
  let verb =
    registry.Verb(
      name:,
      node_classes: "prod",
      applies_to: "svc",
      request_schema:,
      preconditions:,
      inverse: name,
      touches_data: case touches_data {
        True -> 1
        False -> 0
      },
      snapshot_hook: case touches_data {
        True -> option.Some("sqlite.snapshot")
        False -> None
      },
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

fn journal_count(store: connection.Store) -> Int {
  let assert Ok(rows) =
    sqlight.query(
      "SELECT count(*) FROM twrite_journal",
      on: connection.connection(store),
      with: [],
      expecting: decode.at([0], decode.int),
    )
  let assert [count] = rows
  count
}

fn audit_action_count(store: connection.Store, action: String) -> Int {
  let assert Ok([count]) =
    sqlight.query(
      "SELECT count(*) FROM audit WHERE action = ?",
      on: connection.connection(store),
      with: [sqlight.text(action)],
      expecting: decode.at([0], decode.int),
    )
  count
}

fn journal_payload(
  store: connection.Store,
) -> Result(#(BitArray, BitArray, String), sqlight.Error) {
  use rows <- result.try(sqlight.query(
    "SELECT before_image, intent, actor FROM twrite_journal",
    on: connection.connection(store),
    with: [],
    expecting: payload_decoder(),
  ))
  let assert [payload] = rows
  Ok(payload)
}

fn payload_decoder() -> decode.Decoder(#(BitArray, BitArray, String)) {
  use before <- decode.subfield([0], decode.bit_array)
  use encoded <- decode.subfield([1], decode.bit_array)
  use actor <- decode.subfield([2], decode.string)
  decode.success(#(before, encoded, actor))
}

fn with_store(run: fn(connection.Store) -> Nil) -> Nil {
  let dir = make_temp_dir("hub-twrite-pipeline-test")
  let assert Ok(store) = connection.open(dir <> "/hub.db")
  let assert Ok(priv) = priv_dir("hub")
  let assert Ok(_) =
    migrate.migrate(store:, migrations_dir: priv <> "/migrations")
  run(store)
  let assert Ok(_) = connection.close(store)
  remove_recursive(dir)
}
