//// Goal submission pipeline, M0 matrix, persistence and rejection audit tests.
//// Goal 提交管道、M0 矩阵、持久化与拒绝审计测试。

import authz/identity
import authz/view
import cbor_gleam as cbor
import gleam/bit_array
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import goal/m0_rejection
import goal/playbook
import goal/runtime
import goal/submission
import manifest/cbor as manifest_cbor
import manifest/parser
import manifest/types
import namespace/projection
import reviewer_fixtures
import sqlight
import store/budget as budget_store
import store/connection
import store/goal as goal_store
import store/migrate
import store/qid_versions
import store/registry

@external(erlang, "store_ffi", "make_temp_dir")
fn make_temp_dir(prefix: String) -> String

@external(erlang, "store_ffi", "remove_recursive")
fn remove_recursive(path: String) -> Nil

@external(erlang, "store_ffi", "priv_dir")
fn priv_dir(app: String) -> Result(String, String)

@external(erlang, "store_ffi", "sha256_hex")
fn sha256_hex(data: BitArray) -> String

const fixed_goal_id = "01ARZ3NDEKTSV4RRFFQ69G5FAV"

const occurred_at = "2026-11-22T00:00:00.000Z"

pub fn submit_when_delivery_is_absent_accepts_and_persists_goal_test() {
  assert_accepted(minimal_manifest(), [node_a()], "node-a")
}

pub fn submit_when_delivery_is_explicit_immediate_accepts_test() {
  assert_accepted(manifest_with("delivery: immediate\n"), [node_a()], "node-a")
}

pub fn submit_when_budget_is_narrowed_persists_effective_limits_test() {
  with_store(fn(store) {
    let source =
      manifest_with(
        "budget: { max-actions: 2, max-replans: 9, deadline: 1m, replan-cooldown: 0, plan-commit-window: 9 }\n",
      )
    let assert Ok(_) = execute(store, source, [node_a()])
    let assert Ok(entry) = budget_store.get(store, fixed_goal_id)
    assert entry.ledger.limits
      == types.BudgetLimits(
        max_actions: 2,
        max_replans: 2,
        deadline: types.Duration(milliseconds: 60_000),
        replan_cooldown: 3,
        plan_commit_window: 9,
      )
    assert entry.ledger.deadline_at == 1_762_000_060_000
    assert entry.ledger.actions_reserved == 0
    assert entry.ledger.actions_settled == 0
  })
}

pub fn rejection_rules_when_m1_is_scaffolded_expose_complete_switch_metadata_test() {
  let rules = m0_rejection.rules()
  assert list.length(rules) == 3
  list.each(rules, fn(rule) {
    assert rule.field != ""
    assert rule.capability != ""
    assert rule.m1_prerequisite != ""
    assert rule.rejection.field == rule.field
    assert rule.rejection.reserved_until == Some("M1")
  })
}

pub fn submit_when_m0_reserved_field_is_present_rejects_and_audits_test() {
  let cases = [
    #(
      manifest_with("strategy: { canary: [{ count: 1 }] }\n"),
      "reserved_strategy_canary",
      "strategy.canary",
    ),
    #(
      manifest_with("delivery: { queue: { ttl: 24h } }\n"),
      "reserved_delivery_queue",
      "delivery.queue",
    ),
    #(
      manifest_with("abort: { probe-fail-rate: 2% }\n"),
      "reserved_abort_probe_fail_rate",
      "abort.probe-fail-rate",
    ),
    #(
      manifest_with("abort: { probe-fail-rate: 0% }\n"),
      "reserved_abort_probe_fail_rate",
      "abort.probe-fail-rate",
    ),
  ]
  list.each(cases, fn(test_case) {
    with_store(fn(store) {
      let result = execute(store, test_case.0, [node_a()])
      let assert Error(submission.Rejected(actual)) = result
      assert actual.code == test_case.1
      assert actual.field == test_case.2
      assert actual.reserved_until == Some("M1")
      assert string.contains(actual.reason, "reserved until M1")
      assert_rejection_audit(
        store,
        test_case.0,
        test_case.1,
        test_case.2,
        Some("M1"),
        "deterministic-cbor",
      )
    })
  })
}

pub fn submit_when_selector_match_count_differs_enforces_exactly_one_test() {
  with_store(fn(store) {
    let result = execute(store, minimal_manifest(), [])
    assert_rejection_code(result, "selector_no_match")
    assert_rejection_audit(
      store,
      minimal_manifest(),
      "selector_no_match",
      "target.nodes.selector",
      None,
      "deterministic-cbor",
    )
  })
  with_store(fn(store) {
    let result = execute(store, minimal_manifest(), [node_a(), node_b()])
    assert_rejection_code(result, "selector_multiple_match")
    assert_rejection_audit(
      store,
      minimal_manifest(),
      "selector_multiple_match",
      "target.nodes.selector",
      None,
      "deterministic-cbor",
    )
  })
  assert_accepted(
    manifest_with_selector("{ name: node-a }"),
    [node_a(), node_b()],
    "node-a",
  )
}

pub fn submit_when_selector_uses_scalar_labels_matches_all_dimensions_test() {
  assert_accepted(
    manifest_with_selector("{ env: prod, zone: 1, active: true }"),
    [node_a(), node_b()],
    "node-a",
  )
}

pub fn submit_when_service_is_unregistered_rejects_before_selector_test() {
  with_store(fn(store) {
    let source =
      "goal: deploy\ntarget: { svc: missing, nodes: { selector: {} } }\nsuccess: []\n"
    let result = execute(store, source, [])
    assert_rejection_code(result, "service_unregistered")
    assert_rejection_audit(
      store,
      source,
      "service_unregistered",
      "target.svc",
      None,
      "deterministic-cbor",
    )
  })
}

pub fn submit_when_probe_verb_is_unknown_rejects_and_audits_test() {
  with_store(fn(store) {
    let source = manifest_with_success("svc/web.missing")
    let result = execute(store, source, [node_a()])
    assert_rejection_code(result, "verb_unknown")
    assert_rejection_audit(
      store,
      source,
      "verb_unknown",
      "success.probe",
      None,
      "deterministic-cbor",
    )
  })
}

pub fn submit_when_probe_reference_is_malformed_rejects_test() {
  with_store(fn(store) {
    let result =
      execute(store, manifest_with_success("svc/other.healthy"), [node_a()])
    assert_rejection_code(result, "probe_reference_invalid")
    assert goal_count(store) == 0
  })
}

pub fn submit_when_probe_verb_is_registered_accepts_test() {
  with_store(fn(store) {
    register_verb(store, "svc.healthy", "svc")
    let source = manifest_with_success("svc/web.healthy")
    let assert Ok(accepted) = execute(store, source, [node_a()])
    assert accepted.goal_id == fixed_goal_id
    assert goal_count(store) == 1
  })
}

pub fn submit_when_probe_verb_does_not_apply_to_service_rejects_test() {
  with_store(fn(store) {
    register_verb(store, "svc.healthy", "me")
    let result =
      execute(store, manifest_with_success("svc/web.healthy"), [node_a()])
    assert_rejection_code(result, "verb_not_applicable")
    assert goal_count(store) == 0
  })
}

pub fn submit_when_schema_is_invalid_audits_raw_body_hash_without_goal_test() {
  with_store(fn(store) {
    let source = minimal_manifest() <> "surprise: true\n"
    let result = execute(store, source, [node_a()])
    assert_rejection_code(result, "manifest_schema_invalid")
    assert_rejection_audit(
      store,
      source,
      "manifest_schema_invalid",
      "surprise",
      None,
      "yaml-body",
    )
  })
}

pub fn submit_when_body_exceeds_limit_rejects_and_audits_test() {
  with_store(fn(store) {
    let source = string.repeat("x", 65_537)
    let result = execute(store, source, [node_a()])
    assert result == Error(submission.BodyTooLarge(size: 65_537, limit: 65_536))
    assert_rejection_audit(
      store,
      source,
      "manifest_too_large",
      submission.submission_path,
      None,
      "yaml-body",
    )
  })
}

pub fn submit_when_identity_cannot_submit_rejects_and_audits_test() {
  with_store(fn(store) {
    let source = minimal_manifest()
    let result =
      execute_with_key_class(store, source, [node_a()], identity.Emergency)
    assert result == Error(submission.AuthorizationFailed(view.NotVisible))
    assert_rejection_audit(
      store,
      source,
      "submission_not_authorized",
      submission.submission_path,
      None,
      "yaml-body",
    )
  })
}

pub fn submit_when_target_is_locked_rejects_then_accepts_after_release_test() {
  with_store(fn(store) {
    let source = minimal_manifest()
    let assert Ok(_) = execute(store, source, [node_a()])
    let second_id = "01ARZ3NDEKTSV4RRFFQ69G5FAW"
    let result = execute_with_goal_id(store, source, [node_a()], second_id)
    let assert Error(submission.Rejected(actual)) = result
    assert actual.code == "target_locked"
    assert actual.field == "target"
    assert actual.reserved_until == None
    assert goal_count(store) == 1
    let assert Ok(rows) =
      sqlight.query(
        "SELECT detail FROM audit WHERE action = 'goal.rejected'",
        on: connection.connection(store),
        with: [],
        expecting: decode.at([0], decode.bit_array),
      )
    let assert [detail] = rows
    let assert Ok(cbor.Map(fields)) = cbor.decode(detail)
    let assert Ok(cbor.Map(rejection_fields)) =
      list.key_find(fields, cbor.Text("rejection"))
    let assert Ok(cbor.Text("target_locked")) =
      list.key_find(rejection_fields, cbor.Text("code"))
    let assert Ok(version) =
      qid_versions.current_version(store:, path: submission.submission_path)
    assert version == 1
    let assert Ok(Nil) =
      goal_store.complete(
        store:,
        goal_id: fixed_goal_id,
        status: "success",
        result_bytes: <<0xA0>>,
        actor: "planner",
        occurred_at:,
        finished_at: 2,
      )
    let assert Ok(accepted) =
      execute_with_goal_id(store, source, [node_a()], second_id)
    assert accepted.goal_id == second_id
    assert goal_count(store) == 2
  })
}

pub fn record_accepted_when_goal_insert_fails_rolls_back_qid_and_audit_test() {
  with_store(fn(store) {
    let goal =
      goal_store.Goal(
        id: fixed_goal_id,
        actor: actor_fingerprint(),
        goal_kind: "deploy",
        target_service: "web",
        target_node: "node-a",
        manifest_cbor: <<0xA0>>,
        manifest_hash: "not-a-sha256-hash",
        budget: playbook.default_limits(),
        status: "accepted",
        created_at: 1_762_000_000_000,
      )
    let assert Error(goal_store.SqlError(_)) =
      goal_store.record_accepted(store:, goal:, occurred_at:, detail: <<0xA0>>)
    assert goal_count(store) == 0
    let assert Ok(version) =
      qid_versions.current_version(store:, path: submission.submission_path)
    assert version == 0
    let assert Ok(audits) =
      sqlight.query(
        "SELECT count(*) FROM audit WHERE action = 'goal.accepted'",
        on: connection.connection(store),
        with: [],
        expecting: decode.at([0], decode.int),
      )
    assert audits == [0]
  })
}

pub fn runtime_metadata_when_generated_uses_canonical_uppercase_ulid_test() {
  let metadata = runtime.metadata()
  assert string.length(metadata.goal_id) == 26
  assert metadata.goal_id == string.uppercase(metadata.goal_id)
  assert string.to_graphemes(metadata.goal_id)
    |> list.all(fn(character) {
      string.contains("0123456789ABCDEFGHJKMNPQRSTVWXYZ", character)
    })
  assert metadata.created_at >= 0
  assert metadata.occurred_at != ""
}

fn assert_accepted(
  source: String,
  nodes: List(submission.Node),
  expected_node: String,
) {
  with_store(fn(store) {
    let assert Ok(accepted) = execute(store, source, nodes)
    assert accepted.goal_id == fixed_goal_id
    assert accepted.body_size
      == bit_array.byte_size(bit_array.from_string(source))
    let assert Ok(rows) =
      sqlight.query(
        "SELECT id, actor, goal_kind, target_service, target_node, manifest_cbor, manifest_hash, status, created_at, finished_at FROM goals",
        on: connection.connection(store),
        with: [],
        expecting: goal_decoder(),
      )
    let assert Ok(manifest) = parser.parse(source)
    let encoded = manifest_cbor.encode(manifest)
    assert rows
      == [
        #(
          fixed_goal_id,
          actor_fingerprint(),
          "deploy",
          "web",
          expected_node,
          encoded,
          sha256_hex(encoded),
          "accepted",
          1_762_000_000_000,
          None,
        ),
      ]
    let assert Ok(audits) =
      sqlight.query(
        "SELECT actor, action, path FROM audit WHERE action = 'goal.accepted'",
        on: connection.connection(store),
        with: [],
        expecting: audit_decoder(),
      )
    assert audits
      == [#(actor_fingerprint(), "goal.accepted", "/goal/" <> fixed_goal_id)]
    let assert Ok(version) =
      qid_versions.current_version(store:, path: submission.submission_path)
    assert version == 1
  })
}

fn assert_rejection_code(
  result: Result(submission.Accepted, submission.SubmissionError),
  expected: String,
) {
  let assert Error(submission.Rejected(actual)) = result
  assert actual.code == expected
}

fn assert_rejection_audit(
  store: connection.Store,
  source: String,
  expected_code: String,
  expected_field: String,
  expected_reserved: Option(String),
  expected_hash_source: String,
) {
  let assert Ok(rows) =
    sqlight.query(
      "SELECT actor, action, path, detail FROM audit WHERE action = 'goal.rejected'",
      on: connection.connection(store),
      with: [],
      expecting: rejection_audit_decoder(),
    )
  let assert [#(actor, action, path, detail)] = rows
  assert actor == actor_fingerprint()
  assert action == "goal.rejected"
  assert path == submission.submission_path
  let assert Ok(cbor.Map(fields)) = cbor.decode(detail)
  let assert Ok(cbor.Text(hash)) =
    list.key_find(fields, cbor.Text("manifest_hash"))
  let assert Ok(cbor.Text(hash_source)) =
    list.key_find(fields, cbor.Text("manifest_hash_source"))
  assert hash_source == expected_hash_source
  let expected_hash = case hash_source {
    "deterministic-cbor" -> {
      let assert Ok(manifest) = parser.parse(source)
      sha256_hex(manifest_cbor.encode(manifest))
    }
    _ -> sha256_hex(bit_array.from_string(source))
  }
  assert hash == expected_hash
  let assert Ok(cbor.Map(rejection_fields)) =
    list.key_find(fields, cbor.Text("rejection"))
  let assert Ok(cbor.Text(code)) =
    list.key_find(rejection_fields, cbor.Text("code"))
  let assert Ok(cbor.Text(field)) =
    list.key_find(rejection_fields, cbor.Text("field"))
  let assert Ok(cbor.Text(reason)) =
    list.key_find(rejection_fields, cbor.Text("reason"))
  assert code == expected_code
  assert field == expected_field
  assert reason != ""
  let assert Ok(reserved) =
    list.key_find(rejection_fields, cbor.Text("reserved_until"))
  assert reserved
    == case expected_reserved {
      Some(version) -> cbor.Text(version)
      None -> cbor.Null
    }
  assert goal_count(store) == 0
  assert projection.resolve(store:, path: "/goal/" <> fixed_goal_id)
    == Error(projection.NotFound)
  let assert Ok(version) =
    qid_versions.current_version(store:, path: submission.submission_path)
  assert version == 0
}

fn execute(
  store: connection.Store,
  source: String,
  nodes: List(submission.Node),
) -> Result(submission.Accepted, submission.SubmissionError) {
  execute_with_key_class(store, source, nodes, identity.Development)
}

fn execute_with_key_class(
  store: connection.Store,
  source: String,
  nodes: List(submission.Node),
  key_class: identity.KeyClass,
) -> Result(submission.Accepted, submission.SubmissionError) {
  execute_with(store, source, nodes, key_class, fixed_goal_id)
}

fn execute_with_goal_id(
  store: connection.Store,
  source: String,
  nodes: List(submission.Node),
  goal_id: String,
) -> Result(submission.Accepted, submission.SubmissionError) {
  execute_with(store, source, nodes, identity.Development, goal_id)
}

fn execute_with(
  store: connection.Store,
  source: String,
  nodes: List(submission.Node),
  key_class: identity.KeyClass,
  goal_id: String,
) -> Result(submission.Accepted, submission.SubmissionError) {
  let assert Ok(connection_identity) =
    identity.assign("developer", key_class, "people", actor_fingerprint())
  submission.execute(
    store:,
    services: fn(_) {
      Ok([projection.Service(name: "web", node_class: "prod")])
    },
    request: submission.Request(
      visibility: view.for_identity(connection_identity),
      connection_identity:,
      body: bit_array.from_string(source),
    ),
    dependencies: submission.Dependencies(
      nodes: fn(_) { Ok(nodes) },
      rejection_clock: fn() { occurred_at },
      metadata: fn() {
        runtime.Metadata(goal_id:, occurred_at:, created_at: 1_762_000_000_000)
      },
      playbook: playbook.defaults,
    ),
  )
}

fn minimal_manifest() -> String {
  manifest_with("")
}

fn manifest_with(extra: String) -> String {
  "goal: deploy\ntarget: { svc: web, nodes: { selector: {} } }\nsuccess: []\n"
  <> extra
}

fn manifest_with_selector(selector: String) -> String {
  "goal: deploy\ntarget: { svc: web, nodes: { selector: "
  <> selector
  <> " } }\nsuccess: []\n"
}

fn manifest_with_success(probe: String) -> String {
  "goal: deploy\ntarget: { svc: web, nodes: { selector: {} } }\nsuccess: [ { probe: "
  <> probe
  <> ", duration: 1s } ]\n"
}

fn node_a() -> submission.Node {
  submission.Node(name: "node-a", node_class: "prod", labels: [
    #("name", types.SelectorText("node-a")),
    #("node_class", types.SelectorText("prod")),
    #("env", types.SelectorText("prod")),
    #("zone", types.SelectorInt(1)),
    #("active", types.SelectorBool(True)),
  ])
}

fn node_b() -> submission.Node {
  submission.Node(name: "node-b", node_class: "staging", labels: [
    #("name", types.SelectorText("node-b")),
    #("node_class", types.SelectorText("staging")),
    #("env", types.SelectorText("staging")),
    #("zone", types.SelectorInt(2)),
    #("active", types.SelectorBool(False)),
  ])
}

fn actor_fingerprint() -> String {
  string.repeat("d", 64)
}

fn goal_count(store: connection.Store) -> Int {
  let assert Ok(rows) =
    sqlight.query(
      "SELECT count(*) FROM goals",
      on: connection.connection(store),
      with: [],
      expecting: decode.at([0], decode.int),
    )
  let assert [count] = rows
  count
}

fn goal_decoder() -> decode.Decoder(
  #(
    String,
    String,
    String,
    String,
    String,
    BitArray,
    String,
    String,
    Int,
    Option(Int),
  ),
) {
  use id <- decode.subfield([0], decode.string)
  use actor <- decode.subfield([1], decode.string)
  use kind <- decode.subfield([2], decode.string)
  use service <- decode.subfield([3], decode.string)
  use node <- decode.subfield([4], decode.string)
  use manifest <- decode.subfield([5], decode.bit_array)
  use hash <- decode.subfield([6], decode.string)
  use status <- decode.subfield([7], decode.string)
  use created_at <- decode.subfield([8], decode.int)
  use finished_at <- decode.subfield([9], decode.optional(decode.int))
  decode.success(#(
    id,
    actor,
    kind,
    service,
    node,
    manifest,
    hash,
    status,
    created_at,
    finished_at,
  ))
}

fn audit_decoder() -> decode.Decoder(#(String, String, String)) {
  use actor <- decode.subfield([0], decode.string)
  use action <- decode.subfield([1], decode.string)
  use path <- decode.subfield([2], decode.string)
  decode.success(#(actor, action, path))
}

fn rejection_audit_decoder() -> decode.Decoder(
  #(String, String, String, BitArray),
) {
  use actor <- decode.subfield([0], decode.string)
  use action <- decode.subfield([1], decode.string)
  use path <- decode.subfield([2], decode.string)
  use detail <- decode.subfield([3], decode.bit_array)
  decode.success(#(actor, action, path, detail))
}

fn register_verb(
  store: connection.Store,
  name: String,
  applies_to: String,
) -> Nil {
  let verb =
    registry.Verb(
      name:,
      node_classes: "prod",
      applies_to:,
      request_schema: <<0xA0>>,
      preconditions: "true",
      inverse: name,
      touches_data: 0,
      snapshot_hook: None,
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
      occurred_at:,
      verbs: [reviewer_fixtures.signed(verb)],
      verifier: reviewer_fixtures.verifier(),
    )
  Nil
}

fn with_store(run: fn(connection.Store) -> Nil) -> Nil {
  let dir = make_temp_dir("hub-goal-submission-test")
  let assert Ok(store) = connection.open(dir <> "/hub.db")
  let assert Ok(priv) = priv_dir("hub")
  let assert Ok(_) =
    migrate.migrate(store:, migrations_dir: priv <> "/migrations")
  run(store)
  let assert Ok(_) = connection.close(store)
  remove_recursive(dir)
}
