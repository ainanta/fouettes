//// Durable Hub-side accepted-intent journal with journal-first semantics.
//// Hub 侧已受理 Intent 的持久化 journal，保证先落盘后发送。

import gleam/dynamic/decode
import gleam/result
import intent
import sqlight.{type Connection}
import store/connection.{type Store}
import store/qid_versions

/// Summary: one accepted write and its hub-visible before-image.
/// 一次已受理写入及其 Hub 可见的 before-image。
/// Invariants: path is the canonical ctl path whose QID version advances in the
/// same transaction. path 是规范 ctl 路径，其 QID version 在同一事务内递增。
pub type Entry {
  Entry(
    actor: String,
    path: String,
    before_image: BitArray,
    intent: intent.Intent,
    accepted_at: Int,
  )
}

/// Summary: durable journal append failures.
/// 持久化 journal 追加失败类别。
pub type JournalError {
  IntentEncoding(error: intent.IntentError)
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
  use encoded <- result.try(
    intent.encode(entry.intent) |> result.map_error(IntentEncoding),
  )
  let conn = connection.connection(store)
  use _ <- result.try(exec(conn, "BEGIN IMMEDIATE"))
  let outcome = {
    use _ <- result.try(
      qid_versions.bump_on_write_in_transaction(store:, path: entry.path)
      |> result.map_error(Version),
    )
    insert(conn, entry, encoded)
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
