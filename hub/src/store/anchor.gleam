//// Pluggable external audit anchoring over read-only, ordered row intervals.
//// 基于只读有序审计行区间的可插拔外部锚定。
////
//// NOTE: anchoring never updates audit rows or prev_hash; any external proof is
//// returned to the caller and no transport or scheduling policy lives here.
//// 锚定绝不更新审计行或 prev_hash；外部证明仅返回调用方，本模块不包含传输或调度策略。

import gleam/list
import sqlight
import store/audit
import store/connection.{type Store}

/// Summary: one inclusive audit-id interval and its authoritative rows in id order.
/// 一个闭 audit id 区间及其按 id 排序的权威行。
/// Invariants: first_id <= last_id, rows is nonempty, and no contiguity is assumed.
/// 不变量：first_id <= last_id，rows 非空，且不假定 id 连续。
pub type RowRange {
  RowRange(first_id: Int, last_id: Int, rows: List(audit.Row))
}

/// Summary: an external anchor result; algorithm "null" means no external proof exists.
/// 外部锚定结果；algorithm 为 "null" 表示不存在外部证明。
pub type Proof {
  Proof(first_id: Int, last_id: Int, algorithm: String, payload: BitArray)
}

/// Summary: replaceable anchoring implementation supplied by the server host.
/// 由服务端宿主注入的可替换锚定实现。
/// Invariants: implementations receive authoritative rows but no writable store handle.
/// 不变量：实现接收权威行，但不获得可写存储句柄。
pub type Anchor =
  fn(RowRange) -> Result(Proof, AnchorError)

/// Summary: interval, storage, or plugin failures without implicit retries.
/// 区间、存储或插件失败；不隐式重试。
pub type AnchorError {
  InvalidRange
  EmptyRange
  ProofRangeMismatch
  StoreError(error: sqlight.Error)
  PluginFailed(reason: String)
}

/// Summary: loads one read-only interval and delegates proof construction to a plugin.
/// 加载一个只读区间并委托插件构造证明。
/// Params: bounds are inclusive positive audit ids; anchor is an injected server-side function.
/// 边界为包含两端的正 audit id；anchor 为服务端注入函数。
/// Returns: the plugin proof, preserving the requested inclusive bounds.
/// 返回插件证明，并保留请求的闭区间边界。
/// Errors: InvalidRange for nonpositive or reversed bounds, EmptyRange when no rows exist,
/// ProofRangeMismatch when a plugin changes either bound, StoreError for SQL failures,
/// or the plugin's own error; no implicit retry occurs.
/// 非正或反向边界返回 InvalidRange，无行返回 EmptyRange，插件改变任一边界返回
/// ProofRangeMismatch，SQL 失败返回 StoreError，其余保留插件错误；不隐式重试。
/// Side effects: one SELECT plus explicitly supplied plugin effects; never writes audit.
/// 副作用：一次 SELECT 以及显式注入插件的副作用；绝不写审计。
pub fn anchor_range(
  store store: Store,
  first_id first_id: Int,
  last_id last_id: Int,
  anchor anchor: Anchor,
) -> Result(Proof, AnchorError) {
  case first_id > 0 && first_id <= last_id {
    False -> Error(InvalidRange)
    True ->
      case audit.list_range(store:, first_id:, last_id:) {
        Error(error) -> Error(StoreError(error))
        Ok([]) -> Error(EmptyRange)
        Ok(rows) ->
          case anchor(RowRange(first_id:, last_id:, rows:)) {
            Ok(Proof(first_id: proof_first, last_id: proof_last, ..) as proof)
              if proof_first == first_id && proof_last == last_id
            -> Ok(proof)
            Ok(_) -> Error(ProofRangeMismatch)
            Error(error) -> Error(error)
          }
      }
  }
}

/// Summary: default no-op anchor that explicitly reports the absence of an external proof.
/// 默认空锚定实现，明确报告不存在外部证明。
/// Returns: Proof with algorithm "null", empty payload and the input bounds.
/// 返回 algorithm 为 "null"、payload 为空且保留输入边界的 Proof。
/// Side effects: none; the input rows are not retained or mutated. 无副作用；不保留或修改输入行。
pub fn null(range: RowRange) -> Result(Proof, AnchorError) {
  Ok(
    Proof(
      first_id: range.first_id,
      last_id: range.last_id,
      algorithm: "null",
      payload: <<>>,
    ),
  )
}

/// Summary: returns the number of authoritative rows covered by a range.
/// 返回区间覆盖的权威行数。
pub fn row_count(range: RowRange) -> Int {
  list.length(range.rows)
}
