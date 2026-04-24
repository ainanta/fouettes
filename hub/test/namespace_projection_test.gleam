//// Projection validation and static-skeleton tests.
//// 投影校验与静态骨架测试。

import gleam/list
import namespace/projection
import store/connection
import store/migrate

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
      == ["goal", "node", "svc", "sys"]
    let assert Ok([]) = projection.read_directory(store:, path: "/goal")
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
