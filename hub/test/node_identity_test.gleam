import gleam/dynamic/decode
import gleam/list
import gleam/string
import sqlight
import store/connection.{type Store}
import store/migrate
import store/node_identity

@external(erlang, "store_ffi", "make_temp_dir")
fn make_temp_dir(prefix: String) -> String

@external(erlang, "store_ffi", "remove_recursive")
fn remove_recursive(path: String) -> Nil

@external(erlang, "store_ffi", "priv_dir")
fn priv_dir(app: String) -> Result(String, String)

pub fn allocate_epoch_when_reopened_continues_monotonically_test() {
  let #(store, dir) = migrated_store()
  let path = connection.path(store)
  let assert Ok(1) = register(store, "web", "a", 1000, 5000)
  let assert Ok(2) = node_identity.allocate_epoch(store:, name: "web")
  let assert Ok(3) = node_identity.allocate_epoch(store:, name: "web")
  let assert Ok(3) =
    node_identity.renew(store:, name: "web", now: 2000, ttl_ms: 5000)
  let assert Ok(_) = connection.close(store)

  let assert Ok(reopened) = connection.open(path)
  let assert Ok(4) = node_identity.allocate_epoch(store: reopened, name: "web")
  assert node_identity.fencing_token(store: reopened, name: "web", now: 2001)
    == Ok(4)
  cleanup(reopened, dir)
}

pub fn fencing_token_when_lease_expires_fences_exactly_once_test() {
  let #(store, dir) = migrated_store()
  let assert Ok(1) = register(store, "web", "a", 100, 100)
  assert node_identity.fencing_token(store:, name: "web", now: 199) == Ok(1)
  assert node_identity.fencing_token(store:, name: "web", now: 200)
    == Error(node_identity.NodeUnavailable("web"))
  assert stored_epoch(store, "web") == 2
  assert node_identity.expire_leases(store:, now: 200) == Ok([])
  assert stored_epoch(store, "web") == 2

  let assert Ok(2) =
    node_identity.renew(store:, name: "web", now: 200, ttl_ms: 100)
  assert node_identity.fencing_token(store:, name: "web", now: 250) == Ok(2)
  cleanup(store, dir)
}

pub fn next_fencing_token_when_lease_is_live_increases_and_expiry_blocks_test() {
  let #(store, dir) = migrated_store()
  let assert Ok(1) = register(store, "web", "a", 100, 100)
  assert node_identity.next_fencing_token(store:, name: "web", now: 150)
    == Ok(2)
  assert node_identity.next_fencing_token(store:, name: "web", now: 151)
    == Ok(3)
  assert node_identity.next_fencing_token(store:, name: "web", now: 200)
    == Error(node_identity.NodeUnavailable("web"))
  assert stored_epoch(store, "web") == 4
  cleanup(store, dir)
}

pub fn expire_leases_when_multiple_nodes_expire_returns_new_epochs_once_test() {
  let #(store, dir) = migrated_store()
  let assert Ok(1) = register(store, "web", "a", 100, 100)
  let assert Ok(1) = register(store, "worker", "b", 100, 200)
  let assert Ok(expired) = node_identity.expire_leases(store:, now: 300)
  let sorted =
    list.sort(expired, fn(a, b) { string.compare(a.node_name, b.node_name) })
  assert sorted
    == [
      node_identity.Epoch(node_name: "web", value: 2),
      node_identity.Epoch(node_name: "worker", value: 2),
    ]
  assert node_identity.expire_leases(store:, now: 200) == Ok([])
  assert stored_epoch(store, "web") == 2
  assert stored_epoch(store, "worker") == 2
  cleanup(store, dir)
}

pub fn register_when_lease_is_invalid_persists_no_node_test() {
  let #(store, dir) = migrated_store()
  assert register(store, "web", "a", 100, 0)
    == Error(node_identity.InvalidTtl(ttl_ms: 0))
  assert node_identity.allocate_epoch(store:, name: "web")
    == Error(node_identity.NodeNotFound("web"))
  cleanup(store, dir)
}

pub fn register_when_certificate_fingerprint_is_reused_rejects_test() {
  let #(store, dir) = migrated_store()
  let assert Ok(1) = register(store, "web", "a", 100, 100)
  let assert Error(node_identity.SqlError(_)) =
    register(store, "worker", "a", 100, 100)
  assert node_identity.fencing_token(store:, name: "web", now: 100) == Ok(1)
  cleanup(store, dir)
}

pub fn establish_lease_when_identity_matches_registers_and_renews_test() {
  let #(store, dir) = migrated_store()
  let fingerprint = string.repeat("a", 64)
  let assert Ok(node_identity.Lease(fencing_token: 1, expires_at: 1100)) =
    node_identity.establish_lease(
      store:,
      name: "web",
      certificate_fingerprint: fingerprint,
      node_class: "prod",
      now: 1000,
      ttl_ms: 100,
    )
  let assert Ok(node_identity.Lease(fencing_token: 1, expires_at: 1250)) =
    node_identity.establish_lease(
      store:,
      name: "web",
      certificate_fingerprint: fingerprint,
      node_class: "prod",
      now: 1050,
      ttl_ms: 200,
    )
  cleanup(store, dir)
}

pub fn establish_lease_when_identity_changes_rejects_without_renewal_test() {
  let #(store, dir) = migrated_store()
  let assert Ok(1) = register(store, "web", "a", 1000, 100)
  assert node_identity.establish_lease(
      store:,
      name: "web",
      certificate_fingerprint: string.repeat("b", 64),
      node_class: "prod",
      now: 1001,
      ttl_ms: 100,
    )
    == Error(node_identity.NodeIdentityMismatch(name: "web"))
  assert node_identity.establish_lease(
      store:,
      name: "web",
      certificate_fingerprint: string.repeat("a", 64),
      node_class: "staging",
      now: 1001,
      ttl_ms: 100,
    )
    == Error(node_identity.NodeIdentityMismatch(name: "web"))
  assert node_identity.fencing_token(store:, name: "web", now: 1001) == Ok(1)
  cleanup(store, dir)
}

pub fn establish_lease_when_previous_lease_expired_fences_once_test() {
  let #(store, dir) = migrated_store()
  let fingerprint = string.repeat("a", 64)
  let assert Ok(node_identity.Lease(fencing_token: 1, expires_at: 1100)) =
    node_identity.establish_lease(
      store:,
      name: "web",
      certificate_fingerprint: fingerprint,
      node_class: "prod",
      now: 1000,
      ttl_ms: 100,
    )
  let assert Ok(node_identity.Lease(fencing_token: 2, expires_at: 1200)) =
    node_identity.establish_lease(
      store:,
      name: "web",
      certificate_fingerprint: fingerprint,
      node_class: "prod",
      now: 1100,
      ttl_ms: 100,
    )
  assert stored_epoch(store, "web") == 2
  cleanup(store, dir)
}

fn register(
  store: Store,
  name: String,
  fingerprint_character: String,
  now: Int,
  ttl_ms: Int,
) -> Result(Int, node_identity.IdentityError) {
  node_identity.register(
    store:,
    name:,
    certificate_fingerprint: string.repeat(fingerprint_character, 64),
    node_class: "prod",
    now:,
    ttl_ms:,
  )
}

fn stored_epoch(store: Store, name: String) -> Int {
  let assert Ok(rows) =
    sqlight.query(
      "SELECT fencing_epoch FROM nodes WHERE name = ?",
      on: connection.connection(store),
      with: [sqlight.text(name)],
      expecting: decode.at([0], decode.int),
    )
  let assert [epoch] = rows
  epoch
}

fn migrated_store() -> #(Store, String) {
  let dir = make_temp_dir("hub-node-identity-test")
  let assert Ok(store) = connection.open(dir <> "/hub.db")
  let assert Ok(priv) = priv_dir("hub")
  let assert Ok(_) =
    migrate.migrate(store:, migrations_dir: priv <> "/migrations")
  #(store, dir)
}

fn cleanup(store: Store, dir: String) -> Nil {
  let assert Ok(_) = connection.close(store)
  remove_recursive(dir)
}
