//// Durable Hub-side accepted-intent journal with journal-first semantics.
//// Hub 侧已受理 Intent 的持久化 journal，保证先落盘后发送。

import cbor_gleam as cbor
import gleam/dynamic/decode
import gleam/option.{None, Some}
import gleam/result
import goal/budget as budget_kind
import intent
import qid
import sqlight.{type Connection}
import store/audit
import store/budget
import store/connection.{type Store}
import store/qid_versions
import store/target_lock

/// Summary: one accepted write and its hub-visible before-image.
/// 一次已受理写入及其 Hub 可见的 before-image。
/// Invariants: path is the canonical ctl path whose QID version advances in the
/// same transaction. path 是规范 ctl 路径，其 QID version 在同一事务内递增。
pub type Entry {
  Entry(
    actor: String,
    actor_fingerprint: String,
    path: String,
    before_image: BitArray,
    intent: intent.Intent,
    accepted_at: Int,
    occurred_at: String,
  )
}

/// Summary: durable journal append failures.
/// 持久化 journal 追加失败类别。
pub type JournalError {
  IntentEncoding(error: intent.IntentError)
  BudgetFailed(error: budget.BudgetError)
  TargetLocked(error: target_lock.LockError)
  AuditFailed(error: audit.AuditError)
  Version(error: qid_versions.VersionError)
  SqlError(error: sqlight.Error)
}

/// Summary: append callback used by the pipeline and fault-injection tests.
/// 管道与故障注入测试使用的追加回调。
pub type Writer =
  fn(Store, Entry) -> Result(Nil, JournalError)

/// Summary: durably appends before-image and Intent bytes, and bumps the ctl QID.
/// 持久化追加 before-image 与 Intent 字节，并递增 ctl QID。
/// Side effects: one BEGIN IMMEDIATE transaction; COMMIT must succeed before Ok.
/// 副作用：一个 BEGIN IMMEDIATE 事务；COMMIT 成功后才返回 Ok。
/// Errors: any encoding, insert, version, or commit failure prevents Ok; work in
/// an open transaction is rolled back. 编码、插入、版本或提交失败均不返回 Ok；
/// 已开启事务中的工作会回滚。
pub fn append(
  store store: Store,
  entry entry: Entry,
) -> Result(Nil, JournalError) {
  let conn = connection.connection(store)
  use _ <- result.try(exec(conn, "BEGIN IMMEDIATE"))
  let outcome = {
    use _version <- result.try(append_in_transaction(store, entry))
    Ok(Nil)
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

/// Summary: appends one Intent with the authoritative target-lock check in the
/// same transaction. 在同一事务内完成权威目标锁检查并追加一个 Intent。
/// Invariants: the lock check and the durable journal state change commit or roll
/// back together; a busy target leaves no journal row and no QID increment.
/// 不变量：锁检查与持久 journal 状态变更同提交或同回滚；目标忙时不留 journal 行
/// 也不递增 QID。
/// Side effects: one BEGIN IMMEDIATE transaction; COMMIT must succeed before Ok.
/// 副作用：一个 BEGIN IMMEDIATE 事务；COMMIT 成功后才返回 Ok。
pub fn append_with_target_lock(
  store store: Store,
  entry entry: Entry,
  check check: target_lock.Check,
) -> Result(Nil, JournalError) {
  let conn = connection.connection(store)
  use _ <- result.try(exec(conn, "BEGIN IMMEDIATE"))
  let outcome = {
    use _ <- result.try(
      check(store, entry.intent.target, entry.intent.goal_id)
      |> result.map_error(TargetLocked),
    )
    use _version <- result.try(append_in_transaction(store, entry))
    Ok(Nil)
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

/// Summary: appends one Intent and returns its new QID version inside the caller's transaction.
/// 在调用方事务内追加一个 Intent 并返回新的 QID 版本。
/// Concurrency: caller must hold BEGIN IMMEDIATE; this function never commits or rolls back.
/// 调用方必须持有 BEGIN IMMEDIATE；本函数不提交或回滚事务。
/// Side effects: one journal INSERT and one QID version increment.
/// 副作用：一次 journal INSERT 与一次 QID 版本递增。
pub fn append_in_transaction(
  store: Store,
  entry: Entry,
) -> Result(Int, JournalError) {
  append_with_budget_in_transaction(store, entry, budget_kind.Action)
}

/// Summary: appends a compensation or approved continuation with separate accounting.
/// 以独立账务追加补偿或批准 continuation。
/// Concurrency: caller must hold BEGIN IMMEDIATE; this function never commits or rolls back.
/// 调用方必须持有 BEGIN IMMEDIATE；本函数不提交或回滚事务。
pub fn append_compensation_in_transaction(
  store: Store,
  entry: Entry,
) -> Result(Int, JournalError) {
  append_with_budget_in_transaction(store, entry, budget_kind.Compensation)
}

fn append_with_budget_in_transaction(
  store: Store,
  entry: Entry,
  kind: budget_kind.ReservationKind,
) -> Result(Int, JournalError) {
  use encoded <- result.try(
    intent.encode(entry.intent) |> result.map_error(IntentEncoding),
  )
  use version <- result.try(
    qid_versions.bump_on_write_in_transaction(store:, path: entry.path)
    |> result.map_error(Version),
  )
  use _ <- result.try(insert(connection.connection(store), entry, encoded))
  use _ <- result.try(
    case kind {
      budget_kind.Action ->
        budget.reserve_in_transaction(store, entry.intent, entry.accepted_at)
      budget_kind.Compensation ->
        budget.reserve_compensation_in_transaction(
          store,
          entry.intent,
          entry.accepted_at,
        )
    }
    |> result.map_error(BudgetFailed),
  )
  use _ <- result.try(append_dispatch_audit(store, entry, version))
  Ok(version)
}

fn append_dispatch_audit(
  store: Store,
  entry: Entry,
  version: Int,
) -> Result(Nil, JournalError) {
  use hash <- result.try(
    qid.hash_path(entry.path)
    |> result.map_error(fn(reason) { Version(qid_versions.InvalidPath(reason)) }),
  )
  let detail =
    cbor.encode(
      cbor.Map([
        #(cbor.Text("accepted_at"), cbor.Uint(entry.accepted_at)),
        #(cbor.Text("fencing_token"), cbor.Uint(entry.intent.fencing_token)),
        #(cbor.Text("goal_id"), cbor.Text(entry.intent.goal_id)),
        #(cbor.Text("intent_id"), cbor.Bytes(entry.intent.intent_id)),
      ]),
    )
  let audit_entry =
    audit.Entry(
      occurred_at: entry.occurred_at,
      actor: entry.actor_fingerprint,
      action: "verb.dispatch_accepted",
      path: entry.path,
      qid_path: qid.path_hash_to_signed(hash),
      qid_type: qid.File,
      qid_version: version,
      verb: Some(entry.intent.verb),
      args_hash: Some(audit.hash_cbor(entry.intent.args)),
      result_hash: None,
      detail:,
    )
  case entry.intent.goal_id {
    "" ->
      audit.insert(store, audit_entry)
      |> result.map_error(fn(error) { AuditFailed(audit.SqlError(error)) })
    goal_id ->
      audit.insert_for_goal(store, audit_entry, goal_id, audit.Info)
      |> result.map_error(AuditFailed)
  }
}

fn insert(
  conn: Connection,
  entry: Entry,
  encoded: BitArray,
) -> Result(Nil, JournalError) {
  sqlight.query(
    "INSERT INTO twrite_journal (intent_id, idempotency_key, actor, path, before_image, intent, accepted_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
    on: conn,
    with: [
      sqlight.blob(entry.intent.intent_id),
      sqlight.text(entry.intent.idempotency_key),
      sqlight.text(entry.actor),
      sqlight.text(entry.path),
      sqlight.blob(entry.before_image),
      sqlight.blob(encoded),
      sqlight.int(entry.accepted_at),
    ],
    expecting: decode.success(Nil),
  )
  |> result.map_error(SqlError)
  |> result.replace(Nil)
}

fn exec(conn: Connection, sql: String) -> Result(Nil, JournalError) {
  sqlight.exec(sql, on: conn) |> result.map_error(SqlError)
}
