//// Identity-derived path visibility and server-side operation authorization.
//// 身份派生的路径可见性与服务端操作鉴权。

import authz/identity.{type Identity}
import gleam/list
import gleam/string

/// Summary: namespace operations subject to authorization.
/// 需要鉴权的命名空间操作。
pub type Operation {
  Walk
  Read
  Write
  Stat
}

/// Summary: authorization failures without resource-existence details.
/// 不携带资源存在性细节的鉴权失败。
pub type AuthError {
  NotVisible
  OperationDenied
}

/// Summary: one identity and its visible path set.
/// 一个身份及其可见路径集合。
/// Invariants: the root entry grants access to `/` only; every other entry also
/// covers descendants on canonical path-segment boundaries.
/// 不变量：根条目仅授予 `/` 的访问权；其他条目还覆盖规范路径段边界内的后代。
pub opaque type View {
  View(identity: Identity, visible_paths: List(String))
}

/// Summary: computes the M0 view for an assigned identity.
/// 为已分配身份计算 M0 视图。
/// Invariants: audit identities receive no visible paths; emergency identities retain only
/// the goal approval channel. Visibility never grants other verb-level privileges.
/// 不变量：审计身份没有可见路径；紧急身份仅保留 goal 批准通道；可见性不授予其他动词权限。
pub fn for_identity(value: Identity) -> View {
  let visible_paths = case identity.key_class(value) {
    identity.Operations -> [
      "/",
      "/config",
      "/goal",
      "/intent",
      "/node",
      "/svc",
      "/sys",
    ]
    identity.Development -> ["/", "/goal", "/intent", "/svc", "/sys"]
    identity.Emergency -> ["/", "/goal"]
    identity.Audit -> []
  }
  View(identity: value, visible_paths:)
}

/// Summary: checks whether a canonical path belongs to the view.
/// 检查规范路径是否属于视图。
pub fn is_visible(view: View, path: String) -> Bool {
  case
    { is_approval_path(path) && !can_approve(view.identity) }
    || { path == "/goal/new" && !can_submit(view.identity) }
  {
    True -> False
    False ->
      list.any(view.visible_paths, fn(visible_path) {
        case visible_path {
          "/" -> path == "/"
          _ ->
            path == visible_path
            || string.starts_with(path, visible_path <> "/")
        }
      })
  }
}

/// Summary: authorizes an operation independently of synthetic mode bits.
/// 独立于合成 mode 位鉴权一个操作。
/// Errors: invisible paths return NotVisible; visible read-only or write-only
/// entries return OperationDenied for the conflicting operation.
/// 不可见路径返回 NotVisible；可见的只读或只写条目在冲突操作上返回 OperationDenied。
pub fn authorize(
  view: View,
  path: String,
  operation: Operation,
) -> Result(Nil, AuthError) {
  case is_visible(view, path) {
    False -> Error(NotVisible)
    True ->
      case operation {
        Walk | Stat -> Ok(Nil)
        Read ->
          case is_write_only_file_path(path) {
            True -> Error(OperationDenied)
            False -> Ok(Nil)
          }
        Write ->
          case is_write_only_file_path(path) || is_service_ctl_path(path) {
            True -> Ok(Nil)
            False -> Error(OperationDenied)
          }
      }
  }
}

fn can_approve(value: Identity) -> Bool {
  case identity.key_class(value) {
    identity.Operations | identity.Emergency -> True
    identity.Audit | identity.Development -> False
  }
}

fn can_submit(value: Identity) -> Bool {
  case identity.key_class(value) {
    identity.Operations | identity.Development -> True
    identity.Audit | identity.Emergency -> False
  }
}

fn is_approval_path(path: String) -> Bool {
  case string.split(path, "/") {
    ["", "goal", goal_id, "ctl", "approve-rollback"] -> goal_id != ""
    _ -> False
  }
}

fn is_write_only_file_path(path: String) -> Bool {
  path == "/goal/new" || is_approval_path(path)
}

fn is_service_ctl_path(path: String) -> Bool {
  case string.split(path, "/") {
    ["", "svc", service, "ctl", verb] -> service != "" && verb != ""
    _ -> False
  }
}
