//// Durable goal rows and their acceptance or rejection audit records.
//// 持久 Goal 行及其接受或拒绝审计记录。

import gleam/dynamic/decode
import gleam/result
import qid
import sqlight.{type Connection}
import store/audit
import store/connection.{type Store}
import store/qid_versions

/// Summary: one accepted goal ready for atomic insertion.
/// 可原子插入的一条已接受 Goal。
/// Invariants: id is a canonical uppercase ULID, manifest_cbor is deterministic,
/// manifest_hash is lowercase SHA-256 hex of those exact bytes, and status starts as accepted.
/// 不变量：id 为规范大写 ULID；manifest_cbor 为确定性编码；manifest_hash 是这些字节的小写
/// SHA-256 十六进制；初始 status 为 accepted。
pub type Goal {
  Goal(
    id: String,
    actor: String,
    goal_kind: String,
    target_service: String,
    target_node: String,
    manifest_cbor: BitArray,
    manifest_hash: String,
    status: String,
    created_at: Int,
  )
}

/// Summary: goal persistence and audit failures.
/// Goal 持久化与审计失败类别。
pub type GoalError {
  InvalidPath(reason: qid.PathError)
  VersionError(error: qid_versions.VersionError)
  SqlError(error: sqlight.Error)
}

/// Summary: inserts one goal, its acceptance audit and the control QID increment atomically.
/// 原子插入一条 Goal、其接受审计与控制 QID 增量。
/// Side effects: one BEGIN IMMEDIATE transaction; any failure rolls back every write.
/// 副作用：一个 BEGIN IMMEDIATE 事务；任何失败都会回滚全部写入。
pub fn record_accepted(
  store store: Store,
  goal goal: Goal,
  occurred_at occurred_at: String,
  detail detail: BitArray,
) -> Result(Nil, GoalError) {
  let path = "/goal/" <> goal.id
  use hash <- result.try(
    qid.hash_path(path) |> result.map_error(fn(reason) { InvalidPath(reason:) }),
  )
  let conn = connection.connection(store)
  use _ <- result.try(exec(conn, "BEGIN IMMEDIATE"))
  let outcome = {
    use _ <- result.try(
      qid_versions.bump_on_write_in_transaction(store:, path: "/goal/new")
      |> result.map_error(VersionError),
    )
    use _ <- result.try(insert_goal(conn, goal) |> result.map_error(SqlError))
    audit.insert(
      store:,
      entry: audit.Entry(
        occurred_at:,
        actor: goal.actor,
        action: "goal.accepted",
        path:,
        qid_path: qid.path_hash_to_signed(hash),
        detail:,
      ),
    )
    |> result.map_error(SqlError)
  }
  finish(conn, outcome)
}

/// Summary: appends a rejection audit without creating or modifying any goal row.
/// 追加拒绝审计，不创建或修改任何 Goal 行。
/// Side effects: one audit INSERT; the /goal/new QID is not advanced on rejection.
/// 副作用：一次审计 INSERT；拒绝时不递增 /goal/new QID。
pub fn record_rejected(
  store store: Store,
  actor actor: String,
  occurred_at occurred_at: String,
  detail detail: BitArray,
) -> Result(Nil, GoalError) {
  let path = "/goal/new"
  use hash <- result.try(
    qid.hash_path(path) |> result.map_error(fn(reason) { InvalidPath(reason:) }),
  )
  audit.insert(
    store:,
    entry: audit.Entry(
      occurred_at:,
      actor:,
      action: "goal.rejected",
      path:,
      qid_path: qid.path_hash_to_signed(hash),
      detail:,
    ),
  )
  |> result.map_error(SqlError)
}

fn insert_goal(conn: Connection, goal: Goal) -> Result(Nil, sqlight.Error) {
  sqlight.query(
    "INSERT INTO goals (id, actor, goal_kind, target_service, target_node, manifest_cbor, manifest_hash, status, created_at, finished_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)",
    on: conn,
    with: [
      sqlight.text(goal.id),
      sqlight.text(goal.actor),
      sqlight.text(goal.goal_kind),
      sqlight.text(goal.target_service),
      sqlight.text(goal.target_node),
      sqlight.blob(goal.manifest_cbor),
      sqlight.text(goal.manifest_hash),
      sqlight.text(goal.status),
      sqlight.int(goal.created_at),
    ],
    expecting: decode.success(Nil),
  )
  |> result.replace(Nil)
}

fn finish(
  conn: Connection,
  outcome: Result(Nil, GoalError),
) -> Result(Nil, GoalError) {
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

fn exec(conn: Connection, sql: String) -> Result(Nil, GoalError) {
  sqlight.exec(sql, on: conn) |> result.map_error(SqlError)
}
