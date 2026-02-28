//// Migration framework: ordered SQL files in a directory are applied once each,
//// in ascending version order, every file in its own transaction.
//// 迁移框架：目录内的 SQL 文件按版本号升序各应用一次，每个文件一个事务。
////
//// NOTE: all DDL must live in migration files under hub/priv/migrations;
//// executing CREATE TABLE outside this framework is forbidden. Applied files
//// are pinned by SHA-256: modifying or deleting them makes the next run fail.
//// 所有 DDL 必须放在 hub/priv/migrations 的迁移文件里；禁止绕过本框架执行
//// CREATE TABLE。已应用文件被 SHA-256 钉死：改动或删除会导致下次运行失败。

import gleam/bit_array
import gleam/dynamic/decode.{type Decoder}
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import sqlight.{type Connection}
import store/connection.{type Store}

@external(erlang, "store_ffi", "list_sql_files")
fn list_sql_files(dir: String) -> Result(List(String), String)

@external(erlang, "store_ffi", "read_file")
fn read_file(path: String) -> Result(BitArray, String)

@external(erlang, "store_ffi", "sha256_hex")
fn sha256_hex(data: BitArray) -> String

/// Summary: failure modes of the migration framework. 迁移框架的失败模式。
pub type MigrationError {
  /// Underlying SQLite error. 底层 SQLite 错误。
  SqlError(error: sqlight.Error)
  /// The migrations directory could not be listed. 迁移目录无法读取。
  ListDirFailed(reason: String)
  /// A migration file could not be read or is not valid UTF-8. 迁移文件无法读取或不是合法 UTF-8。
  ReadFailed(path: String, reason: String)
  /// File name does not match `<digits>_<name>.sql`. 文件名不符合 `<数字>_<名称>.sql`。
  BadFileName(file: String)
  /// Two files share a version number. 两个文件版本号重复。
  DuplicateVersion(version: Int)
  /// An applied migration's file is gone. 已应用迁移的文件丢失。
  MissingFile(version: Int, name: String)
  /// An applied migration's file changed (checksum or name mismatch).
  /// 已应用迁移的文件被改动（checksum 或名称不一致）。
  Tampered(version: Int, name: String)
  /// A never-applied file has a version below the highest applied version;
  /// applying it would be out of order. 未应用文件的版本号低于已应用最高版本，应用会乱序。
  VersionRegression(version: Int, max_applied: Int)
}

type Pending {
  Pending(version: Int, name: String, path: String)
}

type Applied {
  Applied(version: Int, name: String, checksum: String)
}

/// Summary: verify applied migrations against disk, then apply pending ones.
/// 先校验已应用迁移与磁盘一致，再应用待应用迁移。
/// Params: `dir` holds files named `<digits>_<name>.sql`; digits >= 4; versions
/// unique. dir 内文件名形如 `<数字>_<名称>.sql`，数字不少于 4 位，版本唯一。
/// Returns: Nil when every file is applied exactly once. 全部文件恰好应用一次时返回 Nil。
/// Errors: Tampered/MissingFile/VersionRegression on ledger/disk mismatch;
/// SqlError aborts the current file and rolls its transaction back.
/// 台账与磁盘不一致返回相应错误；SqlError 中止当前文件并回滚其事务。
/// Invariants: idempotent; rerunning applies nothing. 幂等：重复运行不再应用任何文件。
/// Side effects: executes DDL from pending files inside per-file transactions.
/// 副作用：在逐文件事务内执行待应用文件的 DDL。
pub fn migrate(
  store store: Store,
  migrations_dir dir: String,
) -> Result(Nil, MigrationError) {
  use paths <- result.try(
    list_sql_files(dir) |> result.map_error(ListDirFailed),
  )
  use files <- result.try(parse_files(paths))
  let sorted =
    list.sort(files, by: fn(a, b) { int.compare(a.version, b.version) })
  use _ <- result.try(check_duplicates(sorted))
  use applied <- result.try(read_applied(store))
  use _ <- result.try(verify_applied(applied, sorted))
  let pending =
    list.filter(sorted, fn(file) {
      !list.any(applied, fn(row) { row.version == file.version })
    })
  list.try_fold(pending, Nil, fn(_, file) { apply_one(store, file) })
}

fn parse_files(paths: List(String)) -> Result(List(Pending), MigrationError) {
  list.try_map(paths, parse_file)
}

/// NOTE: file name contract: `<digits>_<name>.sql`, digits >= 4, unique per
/// directory. 文件名契约：`<数字>_<名称>.sql`，数字不少于 4 位，目录内唯一。
fn parse_file(path: String) -> Result(Pending, MigrationError) {
  use base <- result.try(
    list.last(string.split(path, "/"))
    |> result.map_error(fn(_) { BadFileName(file: path) }),
  )
  let stem = string.remove_suffix(base, ".sql")
  use #(digits, name) <- result.try(
    string.split_once(stem, "_")
    |> result.map_error(fn(_) { BadFileName(file: path) }),
  )
  use version <- result.try(
    int.parse(digits) |> result.map_error(fn(_) { BadFileName(file: path) }),
  )
  case string.length(digits) >= 4 && name != "" {
    True -> Ok(Pending(version:, name: stem, path:))
    False -> Error(BadFileName(file: path))
  }
}

fn check_duplicates(sorted: List(Pending)) -> Result(Nil, MigrationError) {
  case sorted {
    [a, b, ..] if a.version == b.version ->
      Error(DuplicateVersion(version: a.version))
    [_, ..rest] -> check_duplicates(rest)
    _ -> Ok(Nil)
  }
}

fn read_applied(store: Store) -> Result(List(Applied), MigrationError) {
  let conn = connection.connection(store)
  use exists <- result.try(table_exists(conn))
  case exists {
    False -> Ok([])
    True ->
      sqlight.query(
        "SELECT version, name, checksum FROM schema_migrations ORDER BY version",
        on: conn,
        with: [],
        expecting: applied_decoder(),
      )
      |> result.map_error(SqlError)
  }
}

fn table_exists(conn: Connection) -> Result(Bool, MigrationError) {
  use rows <- result.try(
    sqlight.query(
      "SELECT name FROM sqlite_master WHERE type = 'table' AND name = 'schema_migrations'",
      on: conn,
      with: [],
      expecting: decode.at([0], decode.string),
    )
    |> result.map_error(SqlError),
  )
  Ok(rows != [])
}

fn applied_decoder() -> Decoder(Applied) {
  use version <- decode.subfield([0], decode.int)
  use name <- decode.subfield([1], decode.string)
  use checksum <- decode.subfield([2], decode.string)
  decode.success(Applied(version:, name:, checksum:))
}

fn verify_applied(
  applied: List(Applied),
  files: List(Pending),
) -> Result(Nil, MigrationError) {
  use _ <- result.try(
    list.try_fold(applied, Nil, fn(_, row) {
      case list.find(files, fn(file) { file.version == row.version }) {
        Error(Nil) -> Error(MissingFile(version: row.version, name: row.name))
        Ok(file) -> verify_file(file, row)
      }
    }),
  )
  // NOTE: a new file below the highest applied version would apply out of
  // order; reject it instead. 低于已应用最高版本的新文件会乱序应用，直接拒绝。
  let max_applied =
    list.fold(applied, 0, fn(acc, row) { int.max(acc, row.version) })
  list.try_fold(files, Nil, fn(_, file) {
    let already_applied =
      list.any(applied, fn(row) { row.version == file.version })
    case file.version < max_applied && !already_applied {
      True -> Error(VersionRegression(version: file.version, max_applied:))
      False -> Ok(Nil)
    }
  })
}

fn verify_file(file: Pending, row: Applied) -> Result(Nil, MigrationError) {
  use content <- result.try(
    read_file(file.path)
    |> result.map_error(fn(reason) { ReadFailed(path: file.path, reason:) }),
  )
  case sha256_hex(content) == row.checksum && file.name == row.name {
    True -> Ok(Nil)
    False -> Error(Tampered(version: row.version, name: row.name))
  }
}

fn apply_one(store: Store, file: Pending) -> Result(Nil, MigrationError) {
  let conn = connection.connection(store)
  use content <- result.try(
    read_file(file.path)
    |> result.map_error(fn(reason) { ReadFailed(path: file.path, reason:) }),
  )
  let checksum = sha256_hex(content)
  use sql <- result.try(
    bit_array.to_string(content)
    |> result.map_error(fn(_) {
      ReadFailed(path: file.path, reason: "invalid utf-8")
    }),
  )
  use _ <- result.try(exec(conn, "BEGIN IMMEDIATE"))
  let outcome = {
    use _ <- result.try(exec(conn, sql))
    use _ <- result.try(record(conn, file, checksum))
    Ok(Nil)
  }
  case outcome {
    Ok(Nil) -> exec(conn, "COMMIT")
    Error(error) -> {
      let _ = sqlight.exec("ROLLBACK", on: conn)
      Error(error)
    }
  }
}

fn record(
  conn: Connection,
  file: Pending,
  checksum: String,
) -> Result(Nil, MigrationError) {
  sqlight.query(
    "INSERT INTO schema_migrations (version, name, checksum) VALUES (?, ?, ?)",
    on: conn,
    with: [
      sqlight.int(file.version),
      sqlight.text(file.name),
      sqlight.text(checksum),
    ],
    expecting: decode.success(Nil),
  )
  |> result.map_error(SqlError)
  |> result.map(fn(_) { Nil })
}

fn exec(conn: Connection, sql: String) -> Result(Nil, MigrationError) {
  sqlight.exec(sql, on: conn) |> result.map_error(SqlError)
}
