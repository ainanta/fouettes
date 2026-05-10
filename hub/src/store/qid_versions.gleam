//// Persistent QID version counter. All mutations go through bump_on_write.
//// 持久化 QID 版本计数。所有修改必须经 bump_on_write。

import gleam/dynamic/decode
import gleam/int
import gleam/result
import qid
import sqlight
import store/connection.{type Store}

const max_version: Int = 0xFFFF_FFFF

const begin_attempts: Int = 3

/// Summary: version counter failure modes. 版本计数器的失败类别。
pub type VersionError {
  /// Path is not canonical. 路径不符合规范形式。
  InvalidPath(reason: qid.PathError)
  /// The u32 QID version cannot advance further. u32 QID 版本无法继续递增。
  VersionExhausted(path: String)
  /// Underlying SQLite error. 底层 SQLite 错误。
  SqlError(error: sqlight.Error)
}

/// Summary: returns the persisted version, or 0 when the path has no row.
/// 返回持久化版本；路径尚无记录时返回 0。
/// Errors: InvalidPath or SqlError. 返回 InvalidPath 或 SqlError。
/// Side effects: one read-only SELECT. 副作用：一次只读 SELECT。
pub fn current_version(
  store store: Store,
  path path: String,
) -> Result(Int, VersionError) {
  use _ <- result.try(
    qid.validate_canonical_path(path) |> result.map_error(InvalidPath),
  )
  let conn = connection.connection(store)
  use rows <- result.try(
    sqlight.query(
      "SELECT version FROM qid_versions WHERE path = ?",
      on: conn,
      with: [sqlight.text(path)],
      expecting: decode.at([0], decode.int),
    )
    |> result.map_error(SqlError),
  )
  case rows {
    [version] -> Ok(version)
    [] -> Ok(0)
    _ -> Error(SqlError(too_many_rows()))
  }
}

/// Summary: increments a path version inside the caller's existing transaction.
/// 在调用方已有事务内递增路径版本。
/// Concurrency: caller must hold BEGIN IMMEDIATE; this function never begins,
/// commits, or rolls back a transaction. 调用方必须持有 BEGIN IMMEDIATE；
/// 本函数不开启、提交或回滚事务。
/// Errors: leaves transaction handling to the caller on every failure.
/// 任何失败都交由调用方处理事务。
pub fn bump_on_write_in_transaction(
  store store: Store,
  path path: String,
) -> Result(Int, VersionError) {
  use _ <- result.try(
    qid.validate_canonical_path(path) |> result.map_error(InvalidPath),
  )
  bump_locked(connection.connection(store), path)
}

/// Summary: atomically initializes a path at version 1 or increments its version.
/// 原子地将路径初始化为版本 1，或递增其版本。
/// Returns: the new persisted version. 返回新的持久化版本。
/// Errors: VersionExhausted leaves the u32 maximum unchanged; no arbitrary write
/// interface exists. VersionExhausted 不改变 u32 最大值；不存在任意写接口。
/// Concurrency: BEGIN IMMEDIATE serializes writers across connections before
/// the upsert; only lock acquisition retries Busy, bounded by begin_attempts.
/// BEGIN IMMEDIATE 在 upsert 前跨连接串行化写入者；仅锁获取会重试 Busy，
/// 次数由 begin_attempts 限制。
/// Side effects: one short explicit transaction with one atomic upsert.
/// 副作用：一个短显式事务，内含一次原子 upsert。
pub fn bump_on_write(
  store store: Store,
  path path: String,
) -> Result(Int, VersionError) {
  use _ <- result.try(
    qid.validate_canonical_path(path) |> result.map_error(InvalidPath),
  )
  let conn = connection.connection(store)
  use _ <- result.try(begin_immediate(conn, begin_attempts))
  let outcome = bump_locked(conn, path)
  case outcome {
    Ok(version) ->
      case exec(conn, "COMMIT") {
        Ok(_) -> Ok(version)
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

fn begin_immediate(
  conn: sqlight.Connection,
  attempts_left: Int,
) -> Result(Nil, VersionError) {
  case exec(conn, "BEGIN IMMEDIATE") {
    Error(SqlError(sqlight.SqlightError(code: sqlight.Busy, ..))) as error ->
      case attempts_left > 1 {
        True -> begin_immediate(conn, attempts_left - 1)
        False -> error
      }
    result -> result
  }
}

fn bump_locked(
  conn: sqlight.Connection,
  path: String,
) -> Result(Int, VersionError) {
  use rows <- result.try(
    sqlight.query(
      "INSERT INTO qid_versions (path, version) VALUES (?, 1) ON CONFLICT(path) DO UPDATE SET version = qid_versions.version + 1 WHERE qid_versions.version < "
        <> int.to_string(max_version)
        <> " RETURNING version",
      on: conn,
      with: [sqlight.text(path)],
      expecting: decode.at([0], decode.int),
    )
    |> result.map_error(SqlError),
  )
  case rows {
    [version] -> Ok(version)
    [] -> Error(VersionExhausted(path:))
    _ -> Error(SqlError(too_many_rows()))
  }
}

fn exec(conn: sqlight.Connection, sql: String) -> Result(Nil, VersionError) {
  sqlight.exec(sql, on: conn) |> result.map_error(SqlError)
}

fn too_many_rows() -> sqlight.Error {
  sqlight.SqlightError(
    code: sqlight.GenericError,
    message: "qid version statement returned multiple rows",
    offset: -1,
  )
}
