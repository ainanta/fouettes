//// Projection validation and static-skeleton tests.
//// 投影校验与静态骨架测试。

import cbor_gleam as cbor
import gleam/list
import gleam/option.{None}
import gleam/string
import namespace/projection
import reviewer_fixtures
import store/connection
import store/migrate
import store/node_identity
import store/registry

@external(erlang, "store_ffi", "make_temp_dir")
fn make_temp_dir(prefix: String) -> String

@external(erlang, "store_ffi", "remove_recursive")
fn remove_recursive(path: String) -> Nil

@external(erlang, "store_ffi", "priv_dir")
fn priv_dir(app: String) -> Result(String, String)

pub fn static_projection_when_empty_lists_only_reserved_skeleton_test() {
  with_store(fn(store) {
    let assert Ok(root) = projection.read_directory(store:, path: "/")
    assert list.map(root, fn(child) { child.name })
      == ["config", "goal", "intent", "node", "svc", "sys"]
    let assert Ok(goals) = projection.read_directory(store:, path: "/goal")
    assert list.map(goals, fn(child) { child.name }) == ["new"]
    assert list.all(goals, fn(child) { child.entry.kind == projection.File })
    let assert Ok([]) = projection.read_directory(store:, path: "/config")
    let assert Ok([]) = projection.read_directory(store:, path: "/node")
    let assert Ok([]) = projection.read_directory(store:, path: "/svc")
    assert projection.resolve(store:, path: "/svc/web")
      == Error(projection.NotFound)
  })
}

pub fn resolve_when_path_is_not_canonical_rejects_without_rewriting_test() {
  with_store(fn(store) {
    let paths = ["", "sys", "//sys", "/sys/", "/sys/.", "/sys/../status"]
    list.each(paths, fn(path) {
      let assert Error(projection.InvalidPath(..)) =
        projection.resolve(store:, path:)
    })
  })
}

pub fn read_directory_when_target_is_file_returns_not_directory_test() {
  with_store(fn(store) {
    assert projection.read_directory(store:, path: "/sys/status")
      == Error(projection.NotDirectory)
    assert projection.resolve(store:, path: "/goal/missing")
      == Error(projection.NotFound)
  })
}

pub fn identity_projection_when_registry_changes_updates_svc_and_node_test() {
  with_store(fn(store) {
    register_node(store, "worker", "b")
    register_node(store, "web", "a")
    let assert Ok(services) = projection.read_directory(store:, path: "/svc")
    let assert Ok(nodes) = projection.read_directory(store:, path: "/node")
    assert list.map(services, fn(child) { child.name }) == ["web", "worker"]
    assert list.map(nodes, fn(child) { child.name }) == ["web", "worker"]
    let assert Ok(service) = projection.resolve(store:, path: "/svc/web")
    let assert Ok(node) = projection.resolve(store:, path: "/node/web")
    assert service.kind == projection.Directory
    assert node.kind == projection.Directory

    let assert Ok(_) = node_identity.expire_leases(store:, now: 200)
    let assert Ok([]) = projection.read_directory(store:, path: "/svc")
    let assert Ok([]) = projection.read_directory(store:, path: "/node")
    assert projection.resolve(store:, path: "/svc/web")
      == Error(projection.NotFound)
    assert projection.resolve(store:, path: "/node/web")
      == Error(projection.NotFound)

    let assert Ok(2) =
      node_identity.renew(store:, name: "web", now: 200, ttl_ms: 100)
    let assert Ok(services) = projection.read_directory(store:, path: "/svc")
    let assert Ok(nodes) = projection.read_directory(store:, path: "/node")
    assert list.map(services, fn(child) { child.name }) == ["web"]
    assert list.map(nodes, fn(child) { child.name }) == ["web"]
  })
}

pub fn ctl_projection_when_class_filters_matches_registry_visibility_test() {
  with_store(fn(store) {
    register_node(store, "web", "c")
    register_node_for_class(store, "worker", "d", "staging")
    register_node_for_class(store, "isolated", "e", "sandbox")
    let assert Ok(Nil) =
      registry.register(
        store:,
        actor: "operations-key",
        occurred_at: "2026-11-29T00:00:00.000Z",
        verbs: list.map(
          [
            visible_test_verb("svc.stop", "prod"),
            visible_test_verb("svc.start", "prod,staging"),
          ],
          reviewer_fixtures.signed,
        ),
        verifier: reviewer_fixtures.verifier(),
      )
    assert_ctl_names_match_registry(store, "web", "prod", [
      "svc.start",
      "svc.stop",
    ])
    assert_ctl_names_match_registry(store, "worker", "staging", ["svc.start"])

    let assert Ok(Nil) =
      registry.register(
        store:,
        actor: "operations-key",
        occurred_at: "2026-11-29T00:00:01.000Z",
        verbs: [
          reviewer_fixtures.signed(visible_test_verb("svc.deploy", "prod")),
        ],
        verifier: reviewer_fixtures.verifier(),
      )
    assert_ctl_names_match_registry(store, "web", "prod", [
      "svc.deploy", "svc.start", "svc.stop",
    ])
    assert_ctl_names_match_registry(store, "isolated", "sandbox", [])

    let assert Ok(definition) =
      projection.resolve(store:, path: "/svc/web/ctl/svc.deploy")
    assert definition.content
      == cbor.encode(
        cbor.Map([
          #(cbor.Text("inverse"), cbor.Text("svc.deploy")),
          #(cbor.Text("preconditions"), cbor.Text("true")),
          #(cbor.Text("request_schema"), cbor.Bytes(<<0xA0>>)),
        ]),
      )
  })
}

fn assert_ctl_names_match_registry(
  store: connection.Store,
  service: String,
  node_class: String,
  expected: List(String),
) -> Nil {
  let assert Ok(visible) = registry.list_visible_for_class(store:, node_class:)
  let assert Ok(children) =
    projection.read_directory(store:, path: "/svc/" <> service <> "/ctl")
  assert list.map(visible, fn(verb) { verb.name }) == expected
  assert list.map(children, fn(child) { child.name }) == expected
}

fn visible_test_verb(name: String, node_classes: String) -> registry.Verb {
  registry.Verb(
    name:,
    node_classes:,
    applies_to: "svc",
    request_schema: <<0xA0>>,
    preconditions: "true",
    inverse: name,
    touches_data: 0,
    snapshot_hook: None,
    timeout_ms: 30_000,
    policy_default: "rollback",
    idempotent: 1,
    signature: <<>>,
    reviewers: "operations-key",
    registered_at: 1_764_000_000,
  )
}

fn register_node(
  store: connection.Store,
  name: String,
  fingerprint: String,
) -> Nil {
  register_node_for_class(store, name, fingerprint, "prod")
}

fn register_node_for_class(
  store: connection.Store,
  name: String,
  fingerprint: String,
  node_class: String,
) -> Nil {
  let assert Ok(1) =
    node_identity.register(
      store:,
      name:,
      certificate_fingerprint: string.repeat(fingerprint, 64),
      node_class:,
      now: 100,
      ttl_ms: 100,
    )
  Nil
}

fn with_store(run: fn(connection.Store) -> Nil) -> Nil {
  let dir = make_temp_dir("hub-namespace-projection-test")
  let assert Ok(store) = connection.open(dir <> "/hub.db")
  let assert Ok(priv) = priv_dir("hub")
  let assert Ok(_) =
    migrate.migrate(store:, migrations_dir: priv <> "/migrations")
  run(store)
  let assert Ok(_) = connection.close(store)
  remove_recursive(dir)
}
