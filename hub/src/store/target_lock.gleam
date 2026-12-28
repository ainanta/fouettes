//// Durable per-goal target locks at (service, node) granularity.
//// 以 (service, node) 为粒度的持久 Goal 目标锁。
////
//// NOTE: every mutation runs inside the caller's BEGIN IMMEDIATE transaction
//// together with the owning goal state change; conflict checks never run as a
//// standalone check-then-act outside that transaction.
//// 所有变更都在调用方 BEGIN IMMEDIATE 事务内与所属 Goal 状态变更一同提交；
//// 冲突检查绝不在事务外以先查后改方式单独执行。

import cbor_gleam as cbor
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string
import qid
import sqlight
import store/audit
import store/connection.{type Store}
import store/qid_versions

/// Summary: target-lock conflict and persistence failures.
/// 目标锁冲突与持久化失败类别。
pub type LockError {
  /// Another live goal already holds the target. 另一存活 Goal 已持有该目标。
  TargetBusy(target: String)
  InvalidPath(reason: qid.PathError)
  AuditFailed(error: audit.AuditError)
  SqlError(error: sqlight.Error)
}

/// Summary: lock check for one ctl target within an optional goal correlation.
/// 在一个可选 goal 关联上下文中检查一个 ctl 目标。
/// Concurrency: the production check runs inside the journal write transaction;
/// an empty goal id means a standalone write outside any goal.
/// 并发：生产检查在 journal 写事务内执行；空 goal id 表示 goal 外的独立写入。
pub type Check =
  fn(Store, String, String) -> Result(Nil, LockError)

/// Summary: outcome of the startup reconciliation between locks and goal states.
/// 启动时锁表与 Goal 状态对账的结果。
pub type Reconciliation {
  Reconciliation(released: List(String), reacquired: List(String))
}

/// Summary: acquires one (service, node) lock for a goal inside the caller's transaction.
/// 在调用方事务内为一个 Goal 获取一个 (service, node) 锁。
/// Invariants: reacquiring an already-held target is idempotent; a target held by
/// another goal yields TargetBusy and the caller's goal insertion must roll back.
/// 不变量：重复获取已持有目标幂等；目标被其他 Goal 持有时返回 TargetBusy，
/// 调用方的 Goal 插入必须整体回滚。
/// Concurrency: caller must hold BEGIN IMMEDIATE. 调用方必须持有 BEGIN IMMEDIATE。
pub fn acquire_in_transaction(
  store store: Store,
  goal_id goal_id: String,
  service service: String,
  node node: String,
) -> Result(Nil, LockError) {
  let conn = connection.connection(store)
  use holders <- result.try(
    sqlight.query(
      "SELECT goal_id FROM target_locks WHERE service = ? AND node = ?",
      on: conn,
      with: [sqlight.text(service), sqlight.text(node)],
      expecting: decode.at([0], decode.string),
    )
    |> result.map_error(SqlError),
  )
  case holders {
    [holder] if holder == goal_id -> Ok(Nil)
    [] -> insert(conn, goal_id, service, node)
    _ -> Error(TargetBusy(target: service_target(service)))
  }
}

/// Summary: releases every lock held by one goal inside the caller's transaction.
/// 在调用方事务内释放一个 Goal 持有的全部锁。
/// Invariants: idempotent; releasing an unheld goal removes nothing.
/// 不变量：幂等；对未持锁 Goal 释放不产生任何变更。
/// Concurrency: caller must hold BEGIN IMMEDIATE. 调用方必须持有 BEGIN IMMEDIATE。
pub fn release_in_transaction(
  store store: Store,
  goal_id goal_id: String,
) -> Result(Nil, LockError) {
  sqlight.query(
    "DELETE FROM target_locks WHERE goal_id = ?",
    on: connection.connection(store),
    with: [sqlight.text(goal_id)],
    expecting: decode.success(Nil),
  )
  |> result.map_error(SqlError)
  |> result.replace(Nil)
}

/// Summary: authoritative ctl lock check inside the journal write transaction.
/// journal 写事务内的权威 ctl 锁检查。
/// Invariants: a standalone write (empty goal id) is rejected with TargetBusy
/// whenever any goal locks the target service; a goal-correlated write passes
/// when its own goal holds the lock or the target is unlocked, so late writes
/// of an already-finished goal still reach the budget layer for rejection.
/// 不变量：任何 Goal 锁定目标服务时，独立写入（空 goal id）以 TargetBusy 拒绝；
/// goal 关联写入在本 Goal 持锁或目标无锁时放行，使已完结 Goal 的迟到写入
/// 仍进入预算层被拒绝。
/// Concurrency: caller must hold BEGIN IMMEDIATE. 调用方必须持有 BEGIN IMMEDIATE。
pub fn check_ctl_in_transaction(
  store store: Store,
  target target: String,
  goal_id goal_id: String,
) -> Result(Nil, LockError) {
  case string.split(target, "/") {
    ["", "svc", service] -> {
      use holders <- result.try(
        sqlight.query(
          "SELECT goal_id FROM target_locks WHERE service = ?",
          on: connection.connection(store),
          with: [sqlight.text(service)],
          expecting: decode.at([0], decode.string),
        )
        |> result.map_error(SqlError),
      )
      case goal_id {
        "" ->
          case holders {
            [] -> Ok(Nil)
            _ -> Error(TargetBusy(target:))
          }
        _ ->
          case list.all(holders, fn(holder) { holder == goal_id }) {
            True -> Ok(Nil)
            False -> Error(TargetBusy(target:))
          }
      }
    }
    _ -> Ok(Nil)
  }
}

/// Summary: reconciles lock rows with authoritative goal states at startup.
/// 启动时依据权威 Goal 状态对账锁表。
/// Invariants: locks of finished goals are deleted and audited; live goals
/// missing their lock reacquire it in the same transaction; a reacquisition
/// conflict aborts reconciliation and must abort startup.
/// 不变量：已完结 Goal 的锁被删除并审计；存活 Goal 缺失的锁在同一事务内补回；
/// 补锁冲突会中止对账且必须中止启动。
/// Side effects: one BEGIN IMMEDIATE transaction with deletes, inserts and
/// per-goal reconciliation audit rows. 副作用：一个 BEGIN IMMEDIATE 事务，
/// 含删除、插入与逐 Goal 对账审计行。
pub fn reconcile(
  store store: Store,
  occurred_at occurred_at: String,
) -> Result(Reconciliation, LockError) {
  let conn = connection.connection(store)
  use _ <- result.try(exec(conn, "BEGIN IMMEDIATE"))
  let outcome = {
    use stale <- result.try(
      sqlight.query(
        "SELECT DISTINCT goal_id FROM target_locks WHERE goal_id NOT IN (SELECT id FROM goals WHERE finished_at IS NULL) ORDER BY goal_id",
        on: conn,
        with: [],
        expecting: decode.at([0], decode.string),
      )
      |> result.map_error(SqlError),
    )
    use _ <- result.try(
      list.try_fold(stale, Nil, fn(_, goal_id) {
        use _ <- result.try(release_in_transaction(store:, goal_id:))
        reconcile_audit(store, goal_id, "release", occurred_at)
      }),
    )
    use missing <- result.try(
      sqlight.query(
        "SELECT id, target_service, target_node FROM goals WHERE finished_at IS NULL AND id NOT IN (SELECT goal_id FROM target_locks) ORDER BY id",
        on: conn,
        with: [],
        expecting: missing_decoder(),
      )
      |> result.map_error(SqlError),
    )
    use reacquired <- result.try(
      list.try_fold(missing, [], fn(acc, row) {
        let #(goal_id, service, node) = row
        use _ <- result.try(acquire_in_transaction(
          store:,
          goal_id:,
          service:,
          node:,
        ))
        use _ <- result.try(reconcile_audit(
          store,
          goal_id,
          "acquire",
          occurred_at,
        ))
        Ok([goal_id, ..acc])
      }),
    )
    Ok(Reconciliation(released: stale, reacquired: list.reverse(reacquired)))
  }
  case outcome {
    Ok(value) ->
      case exec(conn, "COMMIT") {
        Ok(Nil) -> Ok(value)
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

/// Summary: current lock rows for one goal in stable target order.
/// 按目标稳定顺序列出一个 Goal 的当前锁行。
pub fn list_for_goal(
  store store: Store,
  goal_id goal_id: String,
) -> Result(List(#(String, String)), LockError) {
  sqlight.query(
    "SELECT service, node FROM target_locks WHERE goal_id = ? ORDER BY service, node",
    on: connection.connection(store),
    with: [sqlight.text(goal_id)],
    expecting: pair_decoder(),
  )
  |> result.map_error(SqlError)
}

fn insert(
  conn: sqlight.Connection,
  goal_id: String,
  service: String,
  node: String,
) -> Result(Nil, LockError) {
  // NOTE: the unique index is the last-resort single-holder guard; mapping any
  // insert failure here to TargetBusy would hide genuine storage errors, so only
  // the conflict SELECT above reports busy. 唯一索引是单持有者的最后防线；
  // 此处任何插入失败若都映射为 TargetBusy 会掩盖真实存储错误，故忙仅由上方冲突查询报告。
  sqlight.query(
    "INSERT INTO target_locks (goal_id, service, node) VALUES (?, ?, ?)",
    on: conn,
    with: [sqlight.text(goal_id), sqlight.text(service), sqlight.text(node)],
    expecting: decode.success(Nil),
  )
  |> result.map_error(SqlError)
  |> result.replace(Nil)
}

fn reconcile_audit(
  store: Store,
  goal_id: String,
  operation: String,
  occurred_at: String,
) -> Result(Nil, LockError) {
  let path = "/goal/" <> goal_id
  use hash <- result.try(
    qid.hash_path(path) |> result.map_error(fn(reason) { InvalidPath(reason:) }),
  )
  use qid_version <- result.try(
    qid_versions.current_version(store:, path:)
    |> result.map_error(fn(error) { AuditFailed(audit.VersionError(error)) }),
  )
  let detail =
    cbor.encode(
      cbor.Map([
        #(cbor.Text("goal_id"), cbor.Text(goal_id)),
        #(cbor.Text("operation"), cbor.Text(operation)),
      ]),
    )
  audit.insert_for_goal(
    store:,
    entry: audit.Entry(
      occurred_at:,
      actor: "hub-startup",
      action: "goal.lock_reconciled",
      path:,
      qid_path: qid.path_hash_to_signed(hash),
      qid_type: qid.Directory,
      qid_version:,
      verb: None,
      args_hash: None,
      result_hash: None,
      detail:,
    ),
    goal_id:,
    severity: audit.Notice,
  )
  |> result.map_error(AuditFailed)
}

fn service_target(service: String) -> String {
  "/svc/" <> service
}

fn missing_decoder() -> decode.Decoder(#(String, String, String)) {
  use goal_id <- decode.subfield([0], decode.string)
  use service <- decode.subfield([1], decode.string)
  use node <- decode.subfield([2], decode.string)
  decode.success(#(goal_id, service, node))
}

fn pair_decoder() -> decode.Decoder(#(String, String)) {
  use service <- decode.subfield([0], decode.string)
  use node <- decode.subfield([1], decode.string)
  decode.success(#(service, node))
}

fn exec(conn: sqlight.Connection, sql: String) -> Result(Nil, LockError) {
  sqlight.exec(sql, on: conn) |> result.map_error(SqlError)
}
