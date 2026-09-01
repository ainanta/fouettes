import gleam/dynamic/decode.{type Decoder}
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import qid
import reviewer_fixtures
import sqlight
import store/connection.{type Store}
import store/migrate
import store/registry

@external(erlang, "store_ffi", "make_temp_dir")
fn make_temp_dir(prefix: String) -> String

@external(erlang, "store_ffi", "remove_recursive")
fn remove_recursive(path: String) -> Nil

@external(erlang, "store_ffi", "priv_dir")
fn priv_dir(app: String) -> Result(String, String)

fn migrated_store() -> #(Store, String) {
  let dir = make_temp_dir("hub-registry-test")
  let assert Ok(store) = connection.open(dir <> "/hub.db")
  let assert Ok(migrations) = priv_dir("hub")
  let assert Ok(_) =
    migrate.migrate(store:, migrations_dir: migrations <> "/migrations")
  #(store, dir)
}

fn cleanup(store: Store, dir: String) -> Nil {
  let assert Ok(_) = connection.close(store)
  remove_recursive(dir)
}

fn text_decoder() -> Decoder(String) {
  decode.at([0], decode.string)
}

fn sample_schema() -> BitArray {
  // NOTE: deterministic CBOR map {"op": "stop"} used as a stand-in CDDL
  // compilation artifact. 用确定性 CBOR map 充当 CDDL 编译物。
  <<0xA1, 0x62, 0x6F, 0x70, 0x64, 0x73, 0x74, 0x6F, 0x70>>
}

fn sample_verb(name: String, inverse: String) -> registry.Verb {
  registry.Verb(
    name:,
    node_classes: "prod,staging",
    applies_to: "svc",
    request_schema: sample_schema(),
    preconditions: "true",
    inverse:,
    touches_data: 0,
    snapshot_hook: None,
    timeout_ms: 30_000,
    policy_default: "rollback",
    idempotent: 1,
    signature: <<"stub-signature">>,
    reviewers: "operations-key",
    registered_at: 1_762_000_000,
  )
}

fn register_one(
  store: Store,
  verb: registry.Verb,
) -> Result(Nil, registry.RegisterError) {
  let prepared = case
    verb.registered_at >= 0 && verb.registered_at <= 18_446_744_073_709_551_615
  {
    True -> reviewer_fixtures.signed(verb)
    False -> verb
  }
  registry.register(
    store:,
    actor: "ops-key",
    occurred_at: "2026-11-14T00:00:00.000Z",
    verbs: [prepared],
    verifier: reviewer_fixtures.verifier(),
  )
}

fn assert_registration_left_no_rows(store: Store) -> Nil {
  let assert Ok(names) =
    sqlight.query(
      "SELECT name FROM verbs",
      on: connection.connection(store),
      with: [],
      expecting: text_decoder(),
    )
  assert names == []
  let assert Ok(rows) =
    sqlight.query(
      "SELECT action FROM audit",
      on: connection.connection(store),
      with: [],
      expecting: text_decoder(),
    )
  assert rows == []
}

pub fn register_when_policy_default_is_unknown_rejects_without_rows_test() {
  let #(store, dir) = migrated_store()
  let result =
    register_one(
      store,
      registry.Verb(
        ..sample_verb("svc.stop", "svc.stop"),
        policy_default: "loose",
      ),
    )
  assert result == Error(registry.InvalidPolicyDefault(name: "svc.stop"))
  assert_registration_left_no_rows(store)
  cleanup(store, dir)
}

pub fn register_when_inverse_is_compiled_capability_accepts_reference_test() {
  let #(store, dir) = migrated_store()
  let assert Ok(Nil) =
    register_one(store, sample_verb("db.write", "snapshot-replace"))
  cleanup(store, dir)
}

pub fn register_when_verb_is_valid_inserts_row_and_writes_audit_test() {
  let #(store, dir) = migrated_store()

  let assert Ok(_) = register_one(store, sample_verb("svc.stop", "svc.stop"))

  let assert Ok(names) =
    sqlight.query(
      "SELECT name FROM verbs",
      on: connection.connection(store),
      with: [],
      expecting: text_decoder(),
    )
  assert names == ["svc.stop"]

  let assert Ok(actions) =
    sqlight.query(
      "SELECT action FROM audit",
      on: connection.connection(store),
      with: [],
      expecting: text_decoder(),
    )
  assert actions == ["register_verb"]

  let assert Ok(paths) =
    sqlight.query(
      "SELECT path FROM audit",
      on: connection.connection(store),
      with: [],
      expecting: text_decoder(),
    )
  assert paths == ["/ctl/verbs/svc.stop"]

  cleanup(store, dir)
}

pub fn register_when_name_is_a_builtin_rollback_rejects_every_name_test() {
  let #(store, dir) = migrated_store()
  let names = [
    "config-restore",
    "service-stop",
    "service-start",
    "quarantine-restore",
    "snapshot-replace",
  ]

  let results =
    list.map(names, fn(name) { register_one(store, sample_verb(name, name)) })
  assert results
    == list.map(names, fn(name) { Error(registry.BuiltinNameReserved(name:)) })
  assert_registration_left_no_rows(store)
  cleanup(store, dir)
}

pub fn register_when_batch_inverses_point_to_each_other_succeeds_test() {
  let #(store, dir) = migrated_store()

  let assert Ok(_) =
    registry.register(
      store:,
      actor: "ops-key",
      occurred_at: "2026-11-14T00:00:00.000Z",
      verbs: list.map(
        [
          sample_verb("svc.stop", "svc.start"),
          sample_verb("svc.start", "svc.stop"),
        ],
        reviewer_fixtures.signed,
      ),
      verifier: reviewer_fixtures.verifier(),
    )

  let assert Ok(names) =
    sqlight.query(
      "SELECT name FROM verbs ORDER BY name",
      on: connection.connection(store),
      with: [],
      expecting: text_decoder(),
    )
  assert names == ["svc.start", "svc.stop"]

  let assert Ok(actions) =
    sqlight.query(
      "SELECT action FROM audit ORDER BY id",
      on: connection.connection(store),
      with: [],
      expecting: text_decoder(),
    )
  assert actions == ["register_verb", "register_verb"]

  cleanup(store, dir)
}

pub fn register_when_inverse_is_dangling_rejects_and_rolls_back_test() {
  let #(store, dir) = migrated_store()

  let result = register_one(store, sample_verb("svc.stop", "svc.nonexistent"))
  assert result
    == Error(registry.DanglingInverse(
      name: "svc.stop",
      inverse: "svc.nonexistent",
    ))

  let assert Ok(names) =
    sqlight.query(
      "SELECT name FROM verbs",
      on: connection.connection(store),
      with: [],
      expecting: text_decoder(),
    )
  assert names == []

  let assert Ok(rows) =
    sqlight.query(
      "SELECT action FROM audit",
      on: connection.connection(store),
      with: [],
      expecting: text_decoder(),
    )
  assert rows == []

  cleanup(store, dir)
}

pub fn register_when_inverse_names_existing_verb_succeeds_test() {
  let #(store, dir) = migrated_store()
  let assert Ok(_) = register_one(store, sample_verb("svc.noop", "svc.noop"))
  let assert Ok(_) = register_one(store, sample_verb("svc.stop", "svc.noop"))

  let assert Ok(names) =
    sqlight.query(
      "SELECT name FROM verbs ORDER BY name",
      on: connection.connection(store),
      with: [],
      expecting: text_decoder(),
    )
  assert names == ["svc.noop", "svc.stop"]

  cleanup(store, dir)
}

pub fn register_when_touches_data_without_snapshot_hook_rejects_test() {
  let #(store, dir) = migrated_store()

  let verb =
    registry.Verb(..sample_verb("svc.deploy", "svc.rollback"), touches_data: 1)
  let result = register_one(store, verb)
  assert result == Error(registry.MissingSnapshotHook(name: "svc.deploy"))

  cleanup(store, dir)
}

pub fn register_when_touches_data_with_snapshot_hook_succeeds_test() {
  let #(store, dir) = migrated_store()

  let verb =
    registry.Verb(
      ..sample_verb("svc.deploy", "svc.deploy"),
      touches_data: 1,
      snapshot_hook: Some("sqlite.snapshot"),
    )
  let assert Ok(_) = register_one(store, verb)

  cleanup(store, dir)
}

pub fn register_when_touches_data_with_blank_snapshot_hook_rejects_test() {
  let #(store, dir) = migrated_store()

  let verb =
    registry.Verb(
      ..sample_verb("svc.deploy", "svc.deploy"),
      touches_data: 1,
      snapshot_hook: Some("  "),
    )
  let result = register_one(store, verb)
  assert result == Error(registry.MissingSnapshotHook(name: "svc.deploy"))
  assert_registration_left_no_rows(store)

  cleanup(store, dir)
}

pub fn register_when_touches_data_is_not_boolean_rejects_test() {
  let #(store, dir) = migrated_store()

  let verb =
    registry.Verb(..sample_verb("svc.deploy", "svc.deploy"), touches_data: 2)
  let result = register_one(store, verb)
  assert result == Error(registry.InvalidTouchesData(name: "svc.deploy"))
  assert_registration_left_no_rows(store)

  cleanup(store, dir)
}

pub fn register_when_registered_at_is_outside_u64_rejects_test() {
  let #(store, dir) = migrated_store()

  let negative =
    registry.Verb(
      ..sample_verb("svc.negative", "svc.negative"),
      registered_at: -1,
    )
  assert register_one(store, negative)
    == Error(registry.InvalidRegisteredAt(name: "svc.negative"))
  let overflow =
    registry.Verb(
      ..sample_verb("svc.overflow", "svc.overflow"),
      registered_at: 18_446_744_073_709_551_616,
    )
  assert register_one(store, overflow)
    == Error(registry.InvalidRegisteredAt(name: "svc.overflow"))
  assert_registration_left_no_rows(store)

  cleanup(store, dir)
}

pub fn register_when_numeric_fields_are_outside_u64_rejects_before_signing_test() {
  let #(store, dir) = migrated_store()
  let overflow = 18_446_744_073_709_551_616
  let cases = [
    #(
      registry.Verb(
        ..sample_verb("svc.timeout-low", "svc.timeout-low"),
        timeout_ms: -1,
      ),
      "timeout_ms",
    ),
    #(
      registry.Verb(
        ..sample_verb("svc.timeout-high", "svc.timeout-high"),
        timeout_ms: overflow,
      ),
      "timeout_ms",
    ),
    #(
      registry.Verb(
        ..sample_verb("svc.idempotent-low", "svc.idempotent-low"),
        idempotent: -1,
      ),
      "idempotent",
    ),
    #(
      registry.Verb(
        ..sample_verb("svc.idempotent-high", "svc.idempotent-high"),
        idempotent: overflow,
      ),
      "idempotent",
    ),
  ]
  list.each(cases, fn(test_case) {
    let #(verb, field) = test_case
    let result =
      registry.register(
        store:,
        actor: "operations-key",
        occurred_at: "2026-11-14T00:00:00.000Z",
        verbs: [verb],
        verifier: fn(_verb) {
          panic as "numeric validation must precede signing"
        },
      )
    assert result == Error(registry.NumericOutOfRange(name: verb.name, field:))
  })
  assert_registration_left_no_rows(store)
  cleanup(store, dir)
}

pub fn register_when_audit_path_is_not_canonical_rejects_and_rolls_back_test() {
  let #(store, dir) = migrated_store()

  let verb = sample_verb("svc/../bad", "svc/../bad")
  assert register_one(store, verb)
    == Error(registry.InvalidAuditPath(
      name: "svc/../bad",
      reason: qid.DotSegment,
    ))
  assert_registration_left_no_rows(store)

  cleanup(store, dir)
}

pub fn register_when_schema_is_not_parseable_rejects_test() {
  let #(store, dir) = migrated_store()

  let verb =
    registry.Verb(..sample_verb("svc.stop", "svc.stop"), request_schema: <<
      0xFF,
      0xFF,
      0xFF,
    >>)
  let result = register_one(store, verb)
  assert result == Error(registry.SchemaUnparseable(name: "svc.stop"))

  cleanup(store, dir)
}

pub fn register_when_verifier_rejects_returns_signature_invalid_test() {
  let #(store, dir) = migrated_store()

  let result =
    registry.register(
      store:,
      actor: "ops-key",
      occurred_at: "2026-11-14T00:00:00.000Z",
      verbs: [sample_verb("svc.stop", "svc.stop")],
      verifier: fn(_verb) { Error(Nil) },
    )
  assert result == Error(registry.SignatureInvalid(name: "svc.stop"))

  cleanup(store, dir)
}

pub fn register_when_signed_content_is_tampered_rejects_signature_test() {
  let #(store, dir) = migrated_store()
  let signed = reviewer_fixtures.signed(sample_verb("svc.stop", "svc.stop"))
  let tampered = registry.Verb(..signed, name: "svc.changed")
  let result =
    registry.register(
      store:,
      actor: "operations-key",
      occurred_at: "2026-11-14T00:00:00.000Z",
      verbs: [tampered],
      verifier: reviewer_fixtures.verifier(),
    )
  assert result == Error(registry.SignatureInvalid(name: "svc.changed"))
  assert_registration_left_no_rows(store)
  cleanup(store, dir)
}

pub fn verifier_when_reviewer_is_unknown_untrusted_or_revoked_rejects_test() {
  let verify = reviewer_fixtures.verifier()
  let unknown =
    reviewer_fixtures.signed(
      registry.Verb(
        ..sample_verb("svc.unknown", "svc.unknown"),
        reviewers: "missing-key",
      ),
    )
  let wrong_ca =
    reviewer_fixtures.signed_with(
      registry.Verb(
        ..sample_verb("svc.wrong", "svc.wrong"),
        reviewers: "wrong-key",
      ),
      "wrong-key",
    )
  let revoked =
    reviewer_fixtures.signed_with(
      registry.Verb(
        ..sample_verb("svc.revoked", "svc.revoked"),
        reviewers: "revoked-key",
      ),
      "revoked-key",
    )
  assert verify(unknown) == Error(Nil)
  assert verify(wrong_ca) == Error(Nil)
  assert verify(revoked) == Error(Nil)
}

pub fn register_when_second_verb_fails_rolls_back_first_test() {
  let #(store, dir) = migrated_store()

  let result =
    registry.register(
      store:,
      actor: "ops-key",
      occurred_at: "2026-11-14T00:00:00.000Z",
      verbs: list.map(
        [
          sample_verb("svc.good", "svc.good"),
          registry.Verb(..sample_verb("svc.bad", "svc.bad"), touches_data: 1),
        ],
        reviewer_fixtures.signed,
      ),
      verifier: reviewer_fixtures.verifier(),
    )
  assert result == Error(registry.MissingSnapshotHook(name: "svc.bad"))

  let assert Ok(names) =
    sqlight.query(
      "SELECT name FROM verbs",
      on: connection.connection(store),
      with: [],
      expecting: text_decoder(),
    )
  assert names == []

  cleanup(store, dir)
}

// NOTE: NOT NULL rejection paths below exercise the DDL directly via raw SQL;
// NULL inverse is a database-level constraint, never an application fallback.
// 以下 NOT NULL 拒绝路径用裸 SQL 直接验证 DDL；inverse 为 NULL 是库层约束，不是应用层兜底。

fn base_insert_sql() -> String {
  "INSERT INTO verbs (name, node_classes, applies_to, request_schema, preconditions, inverse, touches_data, snapshot_hook, timeout_ms, policy_default, idempotent, signature, reviewers, registered_at) VALUES ("
}

fn insert_with_null(column: String) -> String {
  let columns = [
    #("name", "'svc.x'"),
    #("node_classes", "'prod'"),
    #("applies_to", "'svc'"),
    #("request_schema", "X'00'"),
    #("preconditions", "'true'"),
    #("inverse", "'svc.y'"),
    #("touches_data", "0"),
    #("snapshot_hook", "'sqlite.snapshot'"),
    #("timeout_ms", "1000"),
    #("policy_default", "'rollback'"),
    #("idempotent", "1"),
    #("signature", "X'00'"),
    #("reviewers", "'ops-key'"),
    #("registered_at", "0"),
  ]
  let values =
    list.map(columns, fn(pair) {
      case pair.0 == column {
        True -> "NULL"
        False -> pair.1
      }
    })
  base_insert_sql() <> string.join(values, ", ") <> ")"
}

fn assert_not_null_rejected(store: Store, column: String) -> Nil {
  let result =
    sqlight.exec(insert_with_null(column), on: connection.connection(store))
  case result {
    Error(error) -> {
      assert string.contains(error.message, "NOT NULL")
    }
    Ok(_) -> panic as "expected NOT NULL constraint rejection"
  }
}

pub fn ddl_when_duplicate_name_rejects_test() {
  let #(store, dir) = migrated_store()
  let assert Ok(_) =
    sqlight.exec(insert_with_null(""), on: connection.connection(store))
  // NOTE: name is PRIMARY KEY, so duplicate names hit the UNIQUE constraint.
  // name 是 PRIMARY KEY，重名触发唯一性约束。
  let result =
    sqlight.exec(insert_with_null(""), on: connection.connection(store))
  case result {
    Error(error) -> {
      assert string.contains(error.message, "UNIQUE")
    }
    Ok(_) -> panic as "expected UNIQUE constraint rejection"
  }
  cleanup(store, dir)
}

pub fn ddl_when_node_classes_is_null_rejects_test() {
  let #(store, dir) = migrated_store()
  assert_not_null_rejected(store, "node_classes")
  cleanup(store, dir)
}

pub fn ddl_when_applies_to_is_null_rejects_test() {
  let #(store, dir) = migrated_store()
  assert_not_null_rejected(store, "applies_to")
  cleanup(store, dir)
}

pub fn ddl_when_request_schema_is_null_rejects_test() {
  let #(store, dir) = migrated_store()
  assert_not_null_rejected(store, "request_schema")
  cleanup(store, dir)
}

pub fn ddl_when_preconditions_is_null_rejects_test() {
  let #(store, dir) = migrated_store()
  assert_not_null_rejected(store, "preconditions")
  cleanup(store, dir)
}

pub fn ddl_when_inverse_is_null_rejects_test() {
  let #(store, dir) = migrated_store()
  assert_not_null_rejected(store, "inverse")
  cleanup(store, dir)
}

pub fn ddl_when_touches_data_is_null_rejects_test() {
  let #(store, dir) = migrated_store()
  assert_not_null_rejected(store, "touches_data")
  cleanup(store, dir)
}

pub fn ddl_when_timeout_ms_is_null_rejects_test() {
  let #(store, dir) = migrated_store()
  assert_not_null_rejected(store, "timeout_ms")
  cleanup(store, dir)
}

pub fn ddl_when_policy_default_is_null_rejects_test() {
  let #(store, dir) = migrated_store()
  assert_not_null_rejected(store, "policy_default")
  cleanup(store, dir)
}

pub fn ddl_when_idempotent_is_null_rejects_test() {
  let #(store, dir) = migrated_store()
  assert_not_null_rejected(store, "idempotent")
  cleanup(store, dir)
}

pub fn ddl_when_signature_is_null_rejects_test() {
  let #(store, dir) = migrated_store()
  assert_not_null_rejected(store, "signature")
  cleanup(store, dir)
}

pub fn ddl_when_reviewers_is_null_rejects_test() {
  let #(store, dir) = migrated_store()
  assert_not_null_rejected(store, "reviewers")
  cleanup(store, dir)
}

pub fn ddl_when_registered_at_is_null_rejects_test() {
  let #(store, dir) = migrated_store()
  assert_not_null_rejected(store, "registered_at")
  cleanup(store, dir)
}

pub fn ddl_when_snapshot_hook_is_null_for_non_data_verb_accepts_test() {
  let #(store, dir) = migrated_store()
  let assert Ok(_) =
    sqlight.exec(
      base_insert_sql()
        <> "'svc.x', 'prod', 'svc', X'00', 'true', 'svc.y', 0, NULL, 1000, 'rollback', 1, X'00', 'ops-key', 0)",
      on: connection.connection(store),
    )
  cleanup(store, dir)
}

pub fn audit_qid_path_matches_fnv1a64_reference_test() {
  let #(store, dir) = migrated_store()
  let assert Ok(_) = register_one(store, sample_verb("svc.stop", "svc.stop"))

  let assert Ok(rows) =
    sqlight.query(
      "SELECT qid_path FROM audit WHERE path = '/ctl/verbs/svc.stop'",
      on: connection.connection(store),
      with: [],
      expecting: decode.at([0], decode.int),
    )
  // NOTE: reference value computed independently (Python FNV-1a 64 of
  // "/ctl/verbs/svc.stop", signed reinterpretation); pins the hash so a later
  // shared-qid refactor cannot silently change audit rows.
  // 参考值独立计算，钉死哈希，防止后续共享 qid 重构悄悄改动审计行。
  assert rows == [1_063_135_867_701_553_299]

  cleanup(store, dir)
}
