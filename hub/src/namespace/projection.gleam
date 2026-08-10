//// Read-only namespace projection over the static skeleton and live registries.
//// 静态骨架与实时注册表之上的只读命名空间投影。
////
//// NOTE: no directory entries are retained between calls; every registry-backed
//// resolution or read executes a fresh SQL query. 不在调用之间保留目录项；
//// 每次注册表解析或读取都执行新的 SQL 查询。

import gleam/bit_array
import gleam/dynamic/decode
import gleam/list
import gleam/option
import gleam/result
import gleam/string
import qid
import sqlight
import store/approval
import store/connection.{type Store}
import store/qid_versions
import store/response

/// Summary: namespace entry kind used by reads and synthetic attributes.
/// 读取与合成属性使用的命名空间条目类别。
pub type EntryKind {
  Directory
  File
}

/// Summary: one resolved entry and its current QID.
/// 一个已解析条目及其当前 QID。
/// Invariants: path is canonical; file content is read-only in this module.
/// 不变量：path 为规范路径；本模块中的文件内容只读。
pub type Entry {
  Entry(path: String, kind: EntryKind, qid: qid.Qid, content: BitArray)
}

/// Summary: one named child returned by a directory read.
/// 一次目录读取返回的命名子项。
pub type Child {
  Child(name: String, entry: Entry)
}

/// Summary: projection failures mapped to 9P errors by the connection layer.
/// 由连接层映射为 9P 错误的投影失败类别。
pub type ProjectionError {
  NotFound
  NotDirectory
  InvalidPath(reason: qid.PathError)
  SqlError(error: sqlight.Error)
  QidError(error: qid.QidError)
  VersionError(error: qid_versions.VersionError)
}

/// Summary: service projection identity and the class used for ctl visibility.
/// 服务投影身份及用于 ctl 可见性的类别。
pub type Service {
  Service(name: String, node_class: String)
}

/// Summary: live service source; implementations must not retain directory reads.
/// 实时服务来源；实现不得保留目录读取结果。
pub type ServiceSource =
  fn(Store) -> Result(List(Service), ProjectionError)

/// Summary: resolve against the production service source.
/// 使用生产服务来源解析路径。
pub fn resolve(
  store store: Store,
  path path: String,
) -> Result(Entry, ProjectionError) {
  resolve_from(store:, path:, services: list_services)
}

/// Summary: resolve a canonical path against explicitly supplied live services.
/// 使用显式提供的实时服务来源解析规范路径。
/// Errors: NotFound for absent paths; storage and QID failures remain typed.
/// 不存在路径返回 NotFound；存储与 QID 失败保留具体类型。
/// Side effects: invokes the source and reads current QID versions; ctl paths
/// execute fresh SQL. 调用服务来源并读取当前 QID 版本；ctl 路径执行新 SQL。
pub fn resolve_from(
  store store: Store,
  path path: String,
  services services: ServiceSource,
) -> Result(Entry, ProjectionError) {
  use canonical <- result.try(
    qid.validate_canonical_path(path) |> result.map_error(InvalidPath),
  )
  resolve_canonical(store, canonical, services)
}

/// Summary: list a directory using the production service source.
/// 使用生产服务来源列出目录。
pub fn read_directory(
  store store: Store,
  path path: String,
) -> Result(List(Child), ProjectionError) {
  read_directory_from(store:, path:, services: list_services)
}

/// Summary: list a directory in stable name order with current child QIDs.
/// 以稳定的名称顺序列出目录，并返回子项当前 QID。
/// Errors: NotFound for an absent path and NotDirectory for a file.
/// 路径不存在返回 NotFound，目标为文件返回 NotDirectory。
/// Side effects: every call invokes the service source and requeries the relevant
/// registry; no offset state is retained. 每次调用服务来源并重新查询相关注册表；
/// 不保留 offset 状态。
pub fn read_directory_from(
  store store: Store,
  path path: String,
  services services: ServiceSource,
) -> Result(List(Child), ProjectionError) {
  use entry <- result.try(resolve_from(store:, path:, services:))
  case entry.kind {
    File -> Error(NotDirectory)
    Directory -> list_children(store, entry.path, services)
  }
}

fn resolve_canonical(
  store: Store,
  path: String,
  services: ServiceSource,
) -> Result(Entry, ProjectionError) {
  case path {
    "/" | "/svc" | "/goal" | "/node" | "/sys" -> directory(store, path)
    "/goal/new" -> file(store, path, <<>>)
    "/sys/status" -> file(store, path, <<"ok\n">>)
    _ -> resolve_service_path(store, path, services)
  }
}

fn resolve_service_path(
  store: Store,
  path: String,
  services: ServiceSource,
) -> Result(Entry, ProjectionError) {
  case string.split(path, "/") {
    ["", "goal", goal_id] -> {
      use details <- result.try(
        response.uncertain_details(store:, goal_id:)
        |> result.map_error(SqlError),
      )
      use gate <- result.try(
        approval.get(store, goal_id) |> result.map_error(SqlError),
      )
      case details, gate {
        [], option.None -> Error(NotFound)
        _, _ -> directory(store, path)
      }
    }
    ["", "goal", goal_id, "status"] -> {
      use details <- result.try(
        response.uncertain_details(store:, goal_id:)
        |> result.map_error(SqlError),
      )
      use gate <- result.try(
        approval.get(store, goal_id) |> result.map_error(SqlError),
      )
      case details, gate {
        [], option.None -> Error(NotFound)
        _, _ -> file(store, path, response.encode_goal_status(details, gate))
      }
    }
    ["", "goal", goal_id, "ctl"] -> {
      use _ <- result.try(require_gate(store, goal_id))
      directory(store, path)
    }
    ["", "goal", goal_id, "ctl", "approve-rollback"] -> {
      use _ <- result.try(require_gate(store, goal_id))
      file(store, path, <<>>)
    }
    ["", "svc", service_name] -> {
      use _service <- result.try(find_service(store, services, service_name))
      directory(store, path)
    }
    ["", "svc", service_name, "ctl"] -> {
      use _service <- result.try(find_service(store, services, service_name))
      directory(store, path)
    }
    ["", "svc", service_name, "ctl", verb_name] -> {
      use service <- result.try(find_service(store, services, service_name))
      use verbs <- result.try(list_ctl(store, service.node_class))
      case list.any(verbs, fn(name) { name == verb_name }) {
        True -> file(store, path, <<>>)
        False -> Error(NotFound)
      }
    }
    ["", "node", node_name] -> {
      use _node <- result.try(find_service(store, services, node_name))
      directory(store, path)
    }
    _ -> Error(NotFound)
  }
}

fn list_children(
  store: Store,
  path: String,
  services: ServiceSource,
) -> Result(List(Child), ProjectionError) {
  case path {
    "/" ->
      static_children(store, path, ["goal", "node", "svc", "sys"], services)
    "/goal" -> goal_children(store, path, services)
    "/sys" -> static_children(store, path, ["status"], services)
    "/node" | "/svc" -> identity_children(store, path, services)
    _ ->
      case string.split(path, "/") {
        ["", "goal", goal_id] -> {
          use gate <- result.try(
            approval.get(store, goal_id) |> result.map_error(SqlError),
          )
          let names = case gate {
            option.Some(_) -> ["ctl", "status"]
            option.None -> ["status"]
          }
          static_children(store, path, names, services)
        }
        ["", "goal", goal_id, "ctl"] -> {
          use _ <- result.try(require_gate(store, goal_id))
          static_children(store, path, ["approve-rollback"], services)
        }
        ["", "svc", service_name] -> {
          use _service <- result.try(find_service(store, services, service_name))
          static_children(store, path, ["ctl"], services)
        }
        ["", "svc", service_name, "ctl"] -> {
          use service <- result.try(find_service(store, services, service_name))
          use verbs <- result.try(list_ctl(store, service.node_class))
          list.try_map(verbs, fn(verb_name) {
            use entry <- result.try(
              file(store, child_path(path, verb_name), <<>>),
            )
            Ok(Child(name: verb_name, entry:))
          })
        }
        _ -> Error(NotFound)
      }
  }
}

fn goal_children(
  store: Store,
  path: String,
  services: ServiceSource,
) -> Result(List(Child), ProjectionError) {
  use uncertain_goal_ids <- result.try(
    response.list_uncertain_goal_ids(store:) |> result.map_error(SqlError),
  )
  use approval_goal_ids <- result.try(
    approval.list_goal_ids(store) |> result.map_error(SqlError),
  )
  let goal_ids =
    list.append(uncertain_goal_ids, approval_goal_ids)
    |> list.unique
    |> list.append(["new"])
    |> list.sort(string.compare)
  list.try_map(goal_ids, fn(goal_id) {
    use entry <- result.try(resolve_from(
      store:,
      path: child_path(path, goal_id),
      services:,
    ))
    Ok(Child(name: goal_id, entry:))
  })
}

fn require_gate(
  store: Store,
  goal_id: String,
) -> Result(approval.Gate, ProjectionError) {
  use gate <- result.try(
    approval.get(store, goal_id) |> result.map_error(SqlError),
  )
  case gate {
    option.Some(gate) -> Ok(gate)
    option.None -> Error(NotFound)
  }
}

fn identity_children(
  store: Store,
  path: String,
  services: ServiceSource,
) -> Result(List(Child), ProjectionError) {
  use current <- result.try(services(store))
  current
  |> list.sort(fn(a, b) { string.compare(a.name, b.name) })
  |> list.try_map(fn(service) {
    use entry <- result.try(directory(store, child_path(path, service.name)))
    Ok(Child(name: service.name, entry:))
  })
}

fn static_children(
  store: Store,
  path: String,
  names: List(String),
  services: ServiceSource,
) -> Result(List(Child), ProjectionError) {
  names
  |> list.sort(string.compare)
  |> list.try_map(fn(name) {
    use entry <- result.try(resolve_from(
      store:,
      path: child_path(path, name),
      services:,
    ))
    Ok(Child(name:, entry:))
  })
}

fn child_path(parent: String, name: String) -> String {
  case parent {
    "/" -> "/" <> name
    _ -> parent <> "/" <> name
  }
}

fn directory(store: Store, path: String) -> Result(Entry, ProjectionError) {
  entry(store, path, Directory, <<>>)
}

fn file(
  store: Store,
  path: String,
  content: BitArray,
) -> Result(Entry, ProjectionError) {
  entry(store, path, File, content)
}

fn entry(
  store: Store,
  path: String,
  kind: EntryKind,
  content: BitArray,
) -> Result(Entry, ProjectionError) {
  use version <- result.try(
    qid_versions.current_version(store:, path:)
    |> result.map_error(VersionError),
  )
  use entry_qid <- result.try(
    qid.from_path(path, qid_type(kind), version) |> result.map_error(QidError),
  )
  Ok(Entry(path:, kind:, qid: entry_qid, content:))
}

fn qid_type(kind: EntryKind) -> qid.QidType {
  case kind {
    Directory -> qid.Directory
    File -> qid.File
  }
}

fn list_ctl(
  store: Store,
  node_class: String,
) -> Result(List(String), ProjectionError) {
  sqlight.query(
    "SELECT name FROM verbs WHERE instr(',' || node_classes || ',', ',' || ? || ',') > 0 ORDER BY name",
    on: connection.connection(store),
    with: [sqlight.text(node_class)],
    expecting: decode.at([0], decode.string),
  )
  |> result.map_error(SqlError)
}

fn find_service(
  store: Store,
  services: ServiceSource,
  name: String,
) -> Result(Service, ProjectionError) {
  use current <- result.try(services(store))
  list.find(current, fn(service) { service.name == name })
  |> result.replace_error(NotFound)
}

/// Summary: production identity source backed by the current node/lease join.
/// 由当前节点/租约连接查询支撑的生产身份来源。
/// Invariants: only nodes with a current lease row are visible; every call runs
/// fresh SQL and returns names in stable order. 仅持有当前租约记录的节点可见；
/// 每次调用都执行新 SQL，并以稳定名称顺序返回。
pub fn list_services(store: Store) -> Result(List(Service), ProjectionError) {
  sqlight.query(
    "SELECT nodes.name, nodes.node_class FROM nodes JOIN leases ON leases.node_name = nodes.name ORDER BY nodes.name",
    on: connection.connection(store),
    with: [],
    expecting: service_decoder(),
  )
  |> result.map_error(SqlError)
}

fn service_decoder() -> decode.Decoder(Service) {
  use name <- decode.subfield([0], decode.string)
  use node_class <- decode.subfield([1], decode.string)
  decode.success(Service(name:, node_class:))
}

/// Summary: byte length exposed by synthetic attributes.
/// 合成属性暴露的字节长度。
pub fn size(entry: Entry) -> Int {
  case entry.kind {
    Directory -> 0
    File -> bit_array.byte_size(entry.content)
  }
}
