//// Append-only audit table access. 只增审计表访问。
////
//// NOTE: append-only is enforced twice: this module exposes insert only (no
//// update/delete exists by design), and database triggers RAISE(ABORT) on
//// UPDATE/DELETE (migration 0001). append-only 双重强制：本模块刻意只暴露
//// insert（不存在 update/delete），迁移 0001 的触发器在库层拒绝 UPDATE/DELETE。
//// REF(audit): column semantics (path/qid side by side, reserved prev_hash)
//// follow docs/fouettes-spec.md §8. 列语义（path 与 qid 并排、prev_hash 预留）
//// 见 docs/fouettes-spec.md §8。

import gleam/dynamic/decode
import gleam/result
import sqlight
import store/connection.{type Store}

/// Summary: audit severity in BEAM logger order, with Emergency highest.
/// 按 BEAM logger 顺序排列的审计级别，Emergency 为最高级。
pub type Severity {
  Debug
  Info
  Notice
  Warning
  Error
  Critical
  Alert
  Emergency
}

/// Summary: one audit row to append. 一条待追加的审计记录。
/// Invariants: occurred_at is RFC 3339 UTC, injected by the caller; the clock
/// never lives in this module. occurred_at 为 RFC 3339 UTC，由调用方注入时钟。
/// qid_path is the FNV-1a 64 bit pattern of path, reinterpreted as signed.
/// qid_path 为 path 的 FNV-1a 64 位模式（按有符号解释）。
pub type Entry {
  Entry(
    occurred_at: String,
    actor: String,
    action: String,
    path: String,
    qid_path: Int,
    detail: BitArray,
  )
}

/// Summary: append one audit row at the ordinary Info level.
/// 以普通 Info 级别追加一条审计记录。
/// Errors: SQLite error; retryable after fixing the cause. 失败返回 SQLite 错误，修复原因后可重试。
/// Side effects: one INSERT, subject to the caller's transaction boundary.
/// 副作用：一次 INSERT，事务边界由调用方决定。
pub fn insert(
  store store: Store,
  entry entry: Entry,
) -> Result(Nil, sqlight.Error) {
  insert_with_severity(store:, entry:, severity: Info)
}

/// Summary: append one audit row with an explicit severity.
/// 以显式级别追加一条审计记录。
/// Params: every Entry field maps 1:1 to a column; prev_hash stays NULL.
/// Entry 各字段与列一一对应；prev_hash 保持 NULL。
/// Side effects: one INSERT, subject to the caller's transaction boundary.
/// 副作用：一次 INSERT，事务边界由调用方决定。
pub fn insert_with_severity(
  store store: Store,
  entry entry: Entry,
  severity severity: Severity,
) -> Result(Nil, sqlight.Error) {
  sqlight.query(
    "INSERT INTO audit (occurred_at, actor, action, path, qid_path, detail, severity) VALUES (?, ?, ?, ?, ?, ?, ?)",
    on: connection.connection(store),
    with: [
      sqlight.text(entry.occurred_at),
      sqlight.text(entry.actor),
      sqlight.text(entry.action),
      sqlight.text(entry.path),
      sqlight.int(entry.qid_path),
      sqlight.blob(entry.detail),
      sqlight.text(severity_text(severity)),
    ],
    expecting: decode.success(Nil),
  )
  |> result.map(fn(_) { Nil })
}

fn severity_text(severity: Severity) -> String {
  case severity {
    Debug -> "debug"
    Info -> "info"
    Notice -> "notice"
    Warning -> "warning"
    Error -> "error"
    Critical -> "critical"
    Alert -> "alert"
    Emergency -> "emergency"
  }
}
