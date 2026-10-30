//// Synthetic mode-bit presentation, separate from authorization decisions.
//// 与鉴权决策分离的合成 mode 位展示。

import gleam/list
import gleam/string
import namespace/projection.{type Entry}

const directory_permissions: Int = 320

const config_directory_permissions: Int = 448

const status_permissions: Int = 256

const ctl_permissions: Int = 128

const service_ctl_permissions: Int = 384

const directory_flag: Int = 2_147_483_648

/// Summary: returns display-only permissions for a resolved namespace entry.
/// 返回已解析命名空间条目的纯展示权限。
/// Invariants: these bits never participate in authorization; config rules apply
/// only to directory entries and do not expose configuration contents.
/// 不变量：这些位从不参与鉴权；config 规则仅适用于目录条目，
/// 不暴露配置内容。
pub fn for_entry(entry: Entry) -> Int {
  case entry.kind {
    projection.Directory ->
      case is_config_path(entry.path) {
        True -> directory_flag + config_directory_permissions
        False -> directory_flag + directory_permissions
      }
    projection.File ->
      case entry.path == "/goal/new" || is_approval_path(entry.path) {
        True -> ctl_permissions
        False ->
          case is_service_ctl_path(entry.path) {
            True -> service_ctl_permissions
            False -> status_permissions
          }
      }
  }
}

fn is_approval_path(path: String) -> Bool {
  case string.split(path, "/") {
    ["", "goal", goal_id, "ctl", "approve-rollback"] -> goal_id != ""
    _ -> False
  }
}

fn is_service_ctl_path(path: String) -> Bool {
  case string.split(path, "/") {
    ["", "svc", service, "ctl", verb] -> service != "" && verb != ""
    _ -> False
  }
}

fn is_config_path(path: String) -> Bool {
  string.split(path, "/")
  |> list.contains("config")
}
