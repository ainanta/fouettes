//// QID version persistence and independent-connection concurrency tests.
//// QID 版本持久化与独立连接并发测试。

import gleam/dynamic/decode
import gleam/int
import gleam/list
import qid
import sqlight
import store/connection.{type Store}
import store/migrate
import store/qid_versions

@external(erlang, "store_ffi", "make_temp_dir")
fn make_temp_dir(prefix: String) -> String

@external(erlang, "store_ffi", "remove_recursive")
fn remove_recursive(path: String) -> Nil

@external(erlang, "store_ffi", "priv_dir")
fn priv_dir(app: String) -> Result(String, String)

@external(erlang, "qid_versions_test_ffi", "run_concurrently")
fn run_concurrently(
  operations: List(fn() -> Result(Int, qid_versions.VersionError)),
) -> Result(List(Result(Int, qid_versions.VersionError)), String)

fn migrated_store() -> #(Store, String) {
  let dir = make_temp_dir("hub-qid-versions-test")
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

pub fn current_version_when_path_has_no_row_returns_zero_test() {
  let #(store, dir) = migrated_store()
  assert qid_versions.current_version(store:, path: "/svc/web") == Ok(0)
  cleanup(store, dir)
}

pub fn bump_on_write_when_called_repeatedly_increments_and_survives_reopen_test() {
  let #(store, dir) = migrated_store()
  let db_path = connection.path(store)
  assert qid_versions.bump_on_write(store:, path: "/svc/web") == Ok(1)
  assert qid_versions.bump_on_write(store:, path: "/svc/web") == Ok(2)
  assert qid_versions.current_version(store:, path: "/svc/other") == Ok(0)
  let assert Ok(_) = connection.close(store)

  let assert Ok(reopened) = connection.open(db_path)
  assert qid_versions.current_version(reopened, path: "/svc/web") == Ok(2)
  assert qid_versions.bump_on_write(reopened, path: "/svc/web") == Ok(3)
  cleanup(reopened, dir)
}

pub fn bump_on_write_when_path_is_not_canonical_rejects_test() {
  let #(store, dir) = migrated_store()
  let expected = Error(qid_versions.InvalidPath(reason: qid.TrailingSlash))
  assert qid_versions.bump_on_write(store:, path: "/svc/") == expected
  assert qid_versions.current_version(store:, path: "/svc/") == expected
  cleanup(store, dir)
}

pub fn bump_on_write_when_u32_is_exhausted_keeps_maximum_test() {
  let #(store, dir) = migrated_store()
  let assert Ok(_) =
    sqlight.query(
      "INSERT INTO qid_versions (path, version) VALUES (?, ?)",
      on: connection.connection(store),
      with: [sqlight.text("/svc/web"), sqlight.int(0xFFFF_FFFF)],
      expecting: decode.success(Nil),
    )
  assert qid_versions.bump_on_write(store:, path: "/svc/web")
    == Error(qid_versions.VersionExhausted(path: "/svc/web"))
  assert qid_versions.current_version(store:, path: "/svc/web")
    == Ok(0xFFFF_FFFF)
  cleanup(store, dir)
}

pub fn bump_on_write_when_connections_are_concurrent_is_atomic_test() {
  let #(store, dir) = migrated_store()
  let db_path = connection.path(store)
  let expected = [1, 2, 3, 4, 5, 6, 7, 8]
  let operations =
    list.map(expected, fn(_) {
      fn() {
        let assert Ok(worker) = connection.open(db_path)
        let result = qid_versions.bump_on_write(worker, path: "/svc/web")
        let assert Ok(_) = connection.close(worker)
        result
      }
    })
  let assert Ok(results) = run_concurrently(operations)
  let versions =
    list.map(results, fn(result) {
      let assert Ok(version) = result
      version
    })
  assert list.sort(versions, int.compare) == expected
  assert qid_versions.current_version(store:, path: "/svc/web") == Ok(8)
  cleanup(store, dir)
}
