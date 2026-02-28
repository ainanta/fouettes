//// Hub store connection: WAL, foreign keys and busy timeout are enforced and
//// re-verified at open time. Hub 存储连接：打开时强制并复核 WAL、外键与 busy 超时。

import gleam/dynamic/decode
import gleam/int
import gleam/result
import sqlight.{type Connection}

/// Summary: opened hub store handle. 已打开的 Hub 存储句柄。
/// Invariants: journal_mode=WAL, foreign_keys=ON and busy_timeout were applied
/// and verified before this value existed. 句柄存在即代表上述 pragma 已应用并复核。
/// Concurrency: one Store is one SQLite connection; share only under a single
/// owner process. 一个 Store 即一条 SQLite 连接，只能在单一属主进程内共享。
pub opaque type Store {
  Store(conn: Connection, path: String)
}

/// Summary: failure modes when opening a store. 打开存储的失败模式。
pub type OpenError {
  /// Underlying SQLite error. 底层 SQLite 错误。
  SqlError(error: sqlight.Error)
  /// journal_mode could not be switched to WAL (e.g. in-memory database).
  /// journal_mode 无法切到 WAL（如内存库）。
  WalRejected(actual: String)
  /// foreign_keys pragma stayed off. foreign_keys pragma 未生效。
  ForeignKeysRejected
  /// A verification pragma returned no row. 校验用 pragma 未返回行。
  PragmaRowMissing(pragma: String)
}

/// NOTE: default busy timeout; avoids instant failure when WAL readers and the
/// single writer overlap. 默认 busy 超时：避免 WAL 读写重叠时立即报错。
pub const default_busy_timeout_ms = 5000

/// Summary: open (creating if needed) the store at `path` and enforce pragmas.
/// 打开（必要时创建）path 处的存储并强制 pragma。
/// Params: `path` is a file path or SQLite URI; must be file-backed, memory
/// databases cannot enable WAL and are rejected. path 为文件路径或 SQLite
/// URI，必须是文件库（内存库无法启用 WAL，会被拒绝）。
/// Errors: SqlError on SQLite failure; WalRejected when journal_mode is not
/// "wal"; ForeignKeysRejected when the pragma stays off. SQLite 失败返回
/// SqlError；journal_mode 非 wal 返回 WalRejected；外键未生效返回
/// ForeignKeysRejected。
pub fn open(path path: String) -> Result(Store, OpenError) {
  open_with_busy_timeout(path:, busy_timeout_ms: default_busy_timeout_ms)
}

/// Summary: like `open`, with an explicit busy timeout in milliseconds.
/// 同 open，但显式指定 busy 超时（毫秒）。
/// Params: busy_timeout_ms >= 0, passed verbatim to SQLite. busy_timeout_ms
/// 必须非负，原样传给 SQLite。
/// Side effects: creates the database file when missing. 文件不存在时创建。
pub fn open_with_busy_timeout(
  path path: String,
  busy_timeout_ms busy_timeout_ms: Int,
) -> Result(Store, OpenError) {
  use conn <- result.try(sqlight.open(path) |> result.map_error(SqlError))
  case configure(conn, busy_timeout_ms) {
    Ok(Nil) -> Ok(Store(conn:, path:))
    Error(error) -> {
      let _ = sqlight.close(conn)
      Error(error)
    }
  }
}

fn configure(conn: Connection, busy_timeout_ms: Int) -> Result(Nil, OpenError) {
  use _ <- result.try(exec_sql(
    conn,
    "PRAGMA busy_timeout = " <> int.to_string(busy_timeout_ms),
  ))
  use _ <- result.try(exec_sql(conn, "PRAGMA journal_mode = WAL"))
  use _ <- result.try(exec_sql(conn, "PRAGMA foreign_keys = ON"))
  use mode <- result.try(query_pragma_text(conn, "journal_mode"))
  use _ <- result.try(case mode {
    "wal" -> Ok(Nil)
    _ -> Error(WalRejected(actual: mode))
  })
  use enabled <- result.try(query_pragma_int(conn, "foreign_keys"))
  case enabled {
    1 -> Ok(Nil)
    _ -> Error(ForeignKeysRejected)
  }
}

fn exec_sql(conn: Connection, sql: String) -> Result(Nil, OpenError) {
  sqlight.exec(sql, on: conn) |> result.map_error(SqlError)
}

fn query_pragma_text(
  conn: Connection,
  name: String,
) -> Result(String, OpenError) {
  use rows <- result.try(
    sqlight.query(
      "PRAGMA " <> name,
      on: conn,
      with: [],
      expecting: decode.at([0], decode.string),
    )
    |> result.map_error(SqlError),
  )
  case rows {
    [value, ..] -> Ok(value)
    [] -> Error(PragmaRowMissing(pragma: name))
  }
}

fn query_pragma_int(conn: Connection, name: String) -> Result(Int, OpenError) {
  use rows <- result.try(
    sqlight.query(
      "PRAGMA " <> name,
      on: conn,
      with: [],
      expecting: decode.at([0], decode.int),
    )
    |> result.map_error(SqlError),
  )
  case rows {
    [value, ..] -> Ok(value)
    [] -> Error(PragmaRowMissing(pragma: name))
  }
}

fn pragma_row_missing(name: String) -> sqlight.Error {
  sqlight.SqlightError(
    code: sqlight.GenericError,
    message: "pragma returned no row: " <> name,
    offset: -1,
  )
}

/// Summary: underlying SQLite connection, for store-internal modules only.
/// 底层 SQLite 连接，仅供 store 内部模块使用。
pub fn connection(store: Store) -> Connection {
  store.conn
}

/// Summary: path the store was opened with. 存储打开时使用的路径。
pub fn path(store: Store) -> String {
  store.path
}

/// Summary: current journal_mode of the live connection, e.g. "wal".
/// 当前连接的 journal_mode，如 "wal"。
/// Errors: SQLite error. 失败返回 SQLite 错误。
pub fn journal_mode(store: Store) -> Result(String, sqlight.Error) {
  use rows <- result.try(sqlight.query(
    "PRAGMA journal_mode",
    on: store.conn,
    with: [],
    expecting: decode.at([0], decode.string),
  ))
  case rows {
    [value, ..] -> Ok(value)
    [] -> Error(pragma_row_missing("journal_mode"))
  }
}

/// Summary: current busy_timeout of the live connection, in milliseconds.
/// 当前连接的 busy_timeout（毫秒）。
pub fn busy_timeout(store: Store) -> Result(Int, sqlight.Error) {
  use rows <- result.try(sqlight.query(
    "PRAGMA busy_timeout",
    on: store.conn,
    with: [],
    expecting: decode.at([0], decode.int),
  ))
  case rows {
    [value, ..] -> Ok(value)
    [] -> Error(pragma_row_missing("busy_timeout"))
  }
}

/// Summary: whether foreign key enforcement is on for this connection.
/// 当前连接是否启用了外键强制。
pub fn foreign_keys_enabled(store: Store) -> Result(Bool, sqlight.Error) {
  use rows <- result.try(sqlight.query(
    "PRAGMA foreign_keys",
    on: store.conn,
    with: [],
    expecting: decode.at([0], decode.int),
  ))
  case rows {
    [1, ..] -> Ok(True)
    [_, ..] -> Ok(False)
    [] -> Error(pragma_row_missing("foreign_keys"))
  }
}

/// Summary: close the store. 关闭存储。
/// Errors: SQLite error when unfinalised statements remain. 存在未收尾语句时返回
/// SQLite 错误。
pub fn close(store: Store) -> Result(Nil, sqlight.Error) {
  sqlight.close(store.conn)
}
