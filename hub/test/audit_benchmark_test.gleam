import authz/identity
import authz/view
import cbor_gleam as cbor
import gleam/dynamic/decode
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None}
import namespace/projection
import reviewer_fixtures
import sqlight
import store/connection
import store/migrate
import store/registry
import verb/pipeline

const iterations = 10_000

@external(erlang, "store_ffi", "make_temp_dir")
fn make_temp_dir(prefix: String) -> String

@external(erlang, "store_ffi", "remove_recursive")
fn remove_recursive(path: String) -> Nil

@external(erlang, "store_ffi", "priv_dir")
fn priv_dir(app: String) -> Result(String, String)

@external(erlang, "audit_benchmark_test_ffi", "elapsed_microseconds")
fn elapsed_microseconds(operation: fn() -> Nil) -> Int

pub fn pipeline_when_ten_thousand_writes_commits_within_one_minute_test() {
  let dir = make_temp_dir("hub-audit-benchmark")
  let assert Ok(store) = connection.open(dir <> "/hub.db")
  let assert Ok(priv) = priv_dir("hub")
  let assert Ok(_) =
    migrate.migrate(store:, migrations_dir: priv <> "/migrations")
  register_verb(store)
  let assert Ok(connection_identity) =
    identity.assign(
      "benchmark-key",
      identity.Operations,
      "people",
      "benchmark-fingerprint",
    )
  let request = fn() {
    pipeline.Request(
      path: "/svc/web/ctl/svc.stop",
      visibility: view.for_identity(connection_identity),
      connection_identity:,
      body: <<"{}">>,
    )
  }
  let dependencies =
    pipeline.Dependencies(
      ..pipeline.default_dependencies(),
      fencing_token: fn(_, _, _) { Ok(1) },
    )
  let elapsed =
    elapsed_microseconds(fn() {
      list.each(list.repeat(Nil, iterations), fn(_) {
        let assert Ok(_) =
          pipeline.execute(store:, services:, request: request(), dependencies:)
        Nil
      })
    })
  // NOTE: the measured closure returns after each durable commit and channel handoff;
  // no rows are buffered or disabled for this benchmark. 测量闭包在每次持久提交与通道交接后返回；
  // 基准不缓冲或禁用任何账行。
  assert elapsed < 60_000_000
  let assert Ok([count]) =
    sqlight.query(
      "SELECT COUNT(*) FROM twrite_journal",
      on: connection.connection(store),
      with: [],
      expecting: decode.at([0], decode.int),
    )
  assert count == iterations
  let assert Ok([audit_count]) =
    sqlight.query(
      "SELECT COUNT(*) FROM audit WHERE action = 'verb.dispatch_accepted'",
      on: connection.connection(store),
      with: [],
      expecting: decode.at([0], decode.int),
    )
  assert audit_count == iterations
  let rows_per_minute = iterations * 60_000_000 / int.max(elapsed, 1)
  io.println(
    "pipeline_benchmark writes="
    <> int.to_string(iterations)
    <> " audit_rows="
    <> int.to_string(audit_count)
    <> " elapsed_us="
    <> int.to_string(elapsed)
    <> " writes_per_minute="
    <> int.to_string(rows_per_minute),
  )
  let assert Ok(_) = connection.close(store)
  remove_recursive(dir)
}

fn services(
  _store: connection.Store,
) -> Result(List(projection.Service), projection.ProjectionError) {
  Ok([projection.Service(name: "web", node_class: "prod")])
}

fn register_verb(store: connection.Store) -> Nil {
  let verb =
    registry.Verb(
      name: "svc.stop",
      node_classes: "prod",
      applies_to: "svc",
      request_schema: cbor.encode(cbor.Map([])),
      preconditions: "true",
      inverse: "svc.stop",
      touches_data: 0,
      snapshot_hook: None,
      timeout_ms: 30_000,
      policy_default: "rollback",
      idempotent: 1,
      signature: <<"benchmark-signature">>,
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
