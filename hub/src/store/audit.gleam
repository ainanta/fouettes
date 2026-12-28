//// Append-only audit table access and live per-goal read projections.
//// 只增审计表访问与按 Goal 实时读取的投影。
////
//// NOTE: append-only is enforced twice: this module exposes insert only (no
//// update/delete exists by design), and database triggers RAISE(ABORT) on
//// UPDATE/DELETE (migration 0001). append-only 双重强制：本模块刻意只暴露
//// insert（不存在 update/delete），迁移 0001 的触发器在库层拒绝 UPDATE/DELETE。
//// REF(audit): column semantics (path/qid side by side, reserved prev_hash)
//// follow docs/fouettes-spec.md §8. 列语义（path 与 qid 并排、prev_hash 预留）
//// 见 docs/fouettes-spec.md §8。

import cbor_gleam as cbor
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import qid
import sqlight
import store/connection.{type Store}
import store/qid_versions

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
/// never lives in this module. qid_path is the FNV-1a 64 bit pattern of path,
/// reinterpreted as signed, and qid_type/qid_version describe the same event-time QID.
/// occurred_at 为 RFC 3339 UTC，由调用方注入时钟。
/// qid_path 为 path 的 FNV-1a 64 位模式（按有符号解释），qid_type/qid_version
/// 与同一事件时点的 QID 对应。
pub type Entry {
  Entry(
    occurred_at: String,
    actor: String,
    action: String,
    path: String,
    qid_path: Int,
    qid_type: qid.QidType,
    qid_version: Int,
    verb: Option(String),
    args_hash: Option(BitArray),
    result_hash: Option(BitArray),
    detail: BitArray,
  )
}

/// Summary: one complete audit row exposed by the live goal projection.
/// 实时 Goal 投影暴露的一整行审计。
pub type Row {
  Row(
    id: Int,
    occurred_at: String,
    actor: String,
    action: String,
    path: String,
    qid_path: Int,
    qid_type: qid.QidType,
    qid_version: Int,
    verb: Option(String),
    args_hash: Option(BitArray),
    result_hash: Option(BitArray),
    detail: BitArray,
    prev_hash: Option(BitArray),
    severity: String,
    goal_id: Option(String),
  )
}

/// Summary: goal-scoped audit insert and QID failures.
/// Goal 关联审计插入与 QID 失败类别。
pub type AuditError {
  SqlError(error: sqlight.Error)
  VersionError(error: qid_versions.VersionError)
}

/// Summary: returns the raw SHA-256 digest of exact deterministic CBOR bytes.
/// 返回原始确定性 CBOR 字节的原始 SHA-256 摘要。
/// Params: bytes must be the exact ledger or wire representation, never JSON text.
/// bytes 必须是账本或线上原始字节，绝不得是 JSON 文本。
/// Returns: exactly 32 bytes; no hex conversion is performed. 返回恰好 32 字节，不做十六进制转换。
@external(erlang, "store_ffi", "sha256")
pub fn hash_cbor(bytes: BitArray) -> BitArray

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
  insert_row(store, entry, None, severity)
}

/// Summary: appends a goal-associated audit row and advances its projection QID.
/// 追加 Goal 关联审计并递增其投影 QID。
/// Invariants: the audit row remains the only stored audit copy; the association
/// is an indexed column in that same row. 审计行仍是唯一审计副本；关联只是同一行内的索引列。
/// Concurrency: caller must hold BEGIN IMMEDIATE; this function never starts or ends
/// a transaction. 调用方必须持有 BEGIN IMMEDIATE；本函数不开启或结束事务。
/// Side effects: one audit INSERT and one audit-trail QID increment.
/// 副作用：一次审计 INSERT 与一次 audit-trail QID 递增。
pub fn insert_for_goal(
  store store: Store,
  entry entry: Entry,
  goal_id goal_id: String,
  severity severity: Severity,
) -> Result(Nil, AuditError) {
  use _ <- result.try(
    insert_row(store, entry, Some(goal_id), severity)
    |> result.map_error(SqlError),
  )
  qid_versions.bump_on_write_in_transaction(
    store:,
    path: "/goal/" <> goal_id <> "/audit-trail",
  )
  |> result.map_error(VersionError)
  |> result.replace(Nil)
}

fn insert_row(
  store: Store,
  entry: Entry,
  goal_id: Option(String),
  severity: Severity,
) -> Result(Nil, sqlight.Error) {
  sqlight.query(
    "INSERT INTO audit (occurred_at, actor, action, path, qid_path, qid_type, qid_version, verb, args_hash, result_hash, detail, severity, goal_id) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
    on: connection.connection(store),
    with: [
      sqlight.text(entry.occurred_at),
      sqlight.text(entry.actor),
      sqlight.text(entry.action),
      sqlight.text(entry.path),
      sqlight.int(entry.qid_path),
      sqlight.int(qid.type_code(entry.qid_type)),
      sqlight.int(entry.qid_version),
      nullable_text(entry.verb),
      nullable_blob(entry.args_hash),
      nullable_blob(entry.result_hash),
      sqlight.blob(entry.detail),
      sqlight.text(severity_text(severity)),
      nullable_text(goal_id),
    ],
    expecting: decode.success(Nil),
  )
  |> result.map(fn(_) { Nil })
}

/// Summary: reads one goal's audit rows directly from the authoritative table.
/// 直接从审计事实表读取一个 Goal 的审计行。
/// Invariants: rows are ordered by audit id; associated rows come first-class from
/// goal_id while legacy unassociated rows use canonical goal-path boundaries.
/// 行按 audit id 排序；关联行通过 goal_id 读取，旧未关联行使用规范 Goal 路径边界。
/// Side effects: one fresh SELECT per call and no retained or materialized copy.
/// 副作用：每次调用执行新的 SELECT，不保留或物化副本。
pub fn list_for_goal(
  store store: Store,
  goal_id goal_id: String,
) -> Result(List(Row), sqlight.Error) {
  let goal_path = "/goal/" <> goal_id
  sqlight.query(
    select_columns()
      <> " WHERE goal_id = ? OR (goal_id IS NULL AND (path = ? OR path LIKE ?)) ORDER BY id",
    on: connection.connection(store),
    with: [
      sqlight.text(goal_id),
      sqlight.text(goal_path),
      sqlight.text(goal_path <> "/%"),
    ],
    expecting: row_decoder(),
  )
}

/// Summary: reads an inclusive audit-id interval in stable id order.
/// 按稳定 id 顺序读取闭区间审计行。
/// Params: bounds are inclusive; callers validate their ordering before querying.
/// 边界均包含在区间内；调用方须在查询前校验顺序。
/// Side effects: one fresh SELECT and no writes. 副作用：一次新的 SELECT，不写入。
pub fn list_range(
  store store: Store,
  first_id first_id: Int,
  last_id last_id: Int,
) -> Result(List(Row), sqlight.Error) {
  sqlight.query(
    select_columns() <> " WHERE id >= ? AND id <= ? ORDER BY id",
    on: connection.connection(store),
    with: [sqlight.int(first_id), sqlight.int(last_id)],
    expecting: row_decoder(),
  )
}

fn select_columns() -> String {
  "SELECT id, occurred_at, actor, action, path, qid_path, qid_type, qid_version, verb, args_hash, result_hash, detail, prev_hash, severity, goal_id FROM audit"
}

/// Summary: encodes projected audit rows as one deterministic CBOR array.
/// 将投影审计行编码为一个确定性 CBOR 数组。
/// Invariants: input order and original detail bytes are preserved exactly.
/// 不变量：精确保留输入顺序与原始 detail 字节。
pub fn encode_projection(rows: List(Row)) -> BitArray {
  cbor.encode(cbor.Array(list.map(rows, encode_row)))
}

fn encode_row(row: Row) -> cbor.Value {
  cbor.Map([
    #(cbor.Text("action"), cbor.Text(row.action)),
    #(cbor.Text("actor"), cbor.Text(row.actor)),
    #(cbor.Text("args_hash"), optional_bytes(row.args_hash)),
    #(cbor.Text("detail"), cbor.Bytes(row.detail)),
    #(cbor.Text("goal_id"), optional_text(row.goal_id)),
    #(cbor.Text("id"), cbor.Uint(row.id)),
    #(cbor.Text("occurred_at"), cbor.Text(row.occurred_at)),
    #(cbor.Text("path"), cbor.Text(row.path)),
    #(cbor.Text("prev_hash"), optional_bytes(row.prev_hash)),
    #(cbor.Text("qid_path"), signed_integer(row.qid_path)),
    #(cbor.Text("qid_type"), cbor.Uint(qid.type_code(row.qid_type))),
    #(cbor.Text("qid_version"), cbor.Uint(row.qid_version)),
    #(cbor.Text("result_hash"), optional_bytes(row.result_hash)),
    #(cbor.Text("severity"), cbor.Text(row.severity)),
    #(cbor.Text("verb"), optional_text(row.verb)),
  ])
}

fn optional_bytes(value: Option(BitArray)) -> cbor.Value {
  case value {
    Some(bytes) -> cbor.Bytes(bytes)
    None -> cbor.Null
  }
}

fn optional_text(value: Option(String)) -> cbor.Value {
  case value {
    Some(text) -> cbor.Text(text)
    None -> cbor.Null
  }
}

fn signed_integer(value: Int) -> cbor.Value {
  case value >= 0 {
    True -> cbor.Uint(value)
    False -> cbor.Nint(-1 - value)
  }
}

fn row_decoder() -> decode.Decoder(Row) {
  use id <- decode.subfield([0], decode.int)
  use occurred_at <- decode.subfield([1], decode.string)
  use actor <- decode.subfield([2], decode.string)
  use action <- decode.subfield([3], decode.string)
  use path <- decode.subfield([4], decode.string)
  use qid_path <- decode.subfield([5], decode.int)
  use qid_type <- decode.subfield([6], qid_type_decoder())
  use qid_version <- decode.subfield([7], decode.int)
  use verb <- decode.subfield([8], decode.optional(decode.string))
  use args_hash <- decode.subfield([9], decode.optional(decode.bit_array))
  use result_hash <- decode.subfield([10], decode.optional(decode.bit_array))
  use detail <- decode.subfield([11], decode.bit_array)
  use prev_hash <- decode.subfield([12], decode.optional(decode.bit_array))
  use severity <- decode.subfield([13], decode.string)
  use goal_id <- decode.subfield([14], decode.optional(decode.string))
  decode.success(Row(
    id:,
    occurred_at:,
    actor:,
    action:,
    path:,
    qid_path:,
    qid_type:,
    qid_version:,
    verb:,
    args_hash:,
    result_hash:,
    detail:,
    prev_hash:,
    severity:,
    goal_id:,
  ))
}

fn qid_type_decoder() -> decode.Decoder(qid.QidType) {
  decode.int
  |> decode.map(fn(code) {
    case code {
      0x80 -> qid.Directory
      _ -> qid.File
    }
  })
}

fn nullable_text(value: Option(String)) -> sqlight.Value {
  case value {
    Some(text) -> sqlight.text(text)
    None -> sqlight.null()
  }
}

fn nullable_blob(value: Option(BitArray)) -> sqlight.Value {
  case value {
    Some(bytes) -> sqlight.blob(bytes)
    None -> sqlight.null()
  }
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
