//// Append-only audit for server-side namespace authorization denials.
//// 服务端命名空间鉴权拒绝的只增审计。

import authz/identity.{type Identity}
import authz/view
import cbor_gleam as cbor
import gleam/option
import gleam/result
import gleam/string
import qid
import sqlight
import store/audit
import store/connection.{type Store}
import store/qid_versions

/// Summary: appends one authorization denial without exposing path existence to the caller.
/// 追加一次鉴权拒绝，不向调用方泄露路径存在性。
/// Params: timestamps and event-time QID type are supplied by the connection boundary.
/// 时间戳与事件时 QID 类型由连接边界提供。
/// Side effects: commits one audit row and, for Goal paths, advances audit-trail QID.
/// 提交一条审计；Goal 路径同时递增 audit-trail QID。
pub fn record(
  store: Store,
  actor: Identity,
  path: String,
  kind: qid.QidType,
  operation: String,
  error: view.AuthError,
  occurred_at: String,
) -> Result(Nil, audit.AuditError) {
  case qid.validate_canonical_path(path) {
    Error(_) -> Ok(Nil)
    Ok(_) -> {
      let conn = connection.connection(store)
      use _ <- result.try(exec(conn, "BEGIN IMMEDIATE"))
      let outcome = {
        use hash <- result.try(
          qid.hash_path(path)
          |> result.map_error(fn(reason) {
            audit.VersionError(qid_versions.InvalidPath(reason))
          }),
        )
        use version <- result.try(
          qid_versions.current_version(store:, path:)
          |> result.map_error(audit.VersionError),
        )
        let goal_id = goal_id_from_path(path)
        let detail =
          cbor.encode(
            cbor.Map([
              #(cbor.Text("goal_id"), cbor.Text(goal_id)),
              #(cbor.Text("operation"), cbor.Text(operation)),
              #(cbor.Text("reason"), cbor.Text(reason(error))),
            ]),
          )
        let entry =
          audit.Entry(
            occurred_at:,
            actor: identity.fingerprint(actor),
            action: "namespace.access_rejected",
            path:,
            qid_path: qid.path_hash_to_signed(hash),
            qid_type: kind,
            qid_version: version,
            verb: option.None,
            args_hash: option.None,
            result_hash: option.None,
            detail:,
          )
        case goal_id {
          "" ->
            audit.insert_with_severity(store, entry, audit.Warning)
            |> result.map_error(audit.SqlError)
          value -> audit.insert_for_goal(store, entry, value, audit.Warning)
        }
      }
      case outcome {
        Ok(Nil) ->
          case exec(conn, "COMMIT") {
            Ok(Nil) -> Ok(Nil)
            Error(error) -> {
              let _ = sqlight.exec("ROLLBACK", on: conn)
              Error(error)
            }
          }
        Error(error) -> {
          let _ = sqlight.exec("ROLLBACK", on: conn)
          Error(error)
        }
      }
    }
  }
}

fn goal_id_from_path(path: String) -> String {
  case string.split(path, "/") {
    ["", "goal", goal_id, ..] -> goal_id
    _ -> ""
  }
}

fn reason(error: view.AuthError) -> String {
  case error {
    view.NotVisible -> "not_visible"
    view.OperationDenied -> "operation_denied"
  }
}

fn exec(
  conn: sqlight.Connection,
  sql: String,
) -> Result(Nil, audit.AuditError) {
  sqlight.exec(sql, on: conn) |> result.map_error(audit.SqlError)
}
