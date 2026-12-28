//// Durable terminal Intent responses, uncertainty status and compensation guards.
//// 持久 Intent 终态响应、uncertain 状态与补偿守卫。

import cbor_gleam as cbor
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import goal/budget
import intent
import qid
import sqlight.{type Connection}
import store/approval
import store/audit
import store/budget as budget_store
import store/connection.{type Store}
import store/goal as goal_store
import store/orchestration as orchestration_store
import store/qid_versions

/// Summary: one human-review item exposed by goal status.
/// goal status 暴露的一条人工审查详情。
pub type UncertainDetail {
  UncertainDetail(intent_id: BitArray, reason: String)
}

/// Summary: response persistence rejects unknown work, conflicting terminals and storage failures.
/// 响应持久化拒绝未知工作、冲突终态及存储失败。
pub type ResponseError {
  SqlError(error: sqlight.Error)
  IntentError(error: intent.IntentError)
  UnknownIntent
  UnexpectedNode
  ConflictingResponse
  InvalidSnapshotReference
  InvalidAuditPath(reason: qid.PathError)
  GoalFailed(error: goal_store.GoalError)
  BudgetFailed(error: budget_store.BudgetError)
  AuditFailed(error: audit.AuditError)
}

type JournalRow {
  JournalRow(intent: BitArray, actor: String, path: String)
}

type Terminal {
  Terminal(
    status: String,
    result: Option(BitArray),
    reason: Option(String),
    snapshot_id: Option(String),
  )
}

/// Summary: atomically records a terminal response and its highest-level uncertainty audit.
/// 原子记录终态响应及其最高级 uncertain 审计。
/// Params: actor is the authenticated Agent fingerprint; node_name is its certificate identity;
/// both timestamps are injected. actor 为已认证 Agent 指纹；node_name 为其证书身份；
/// 两个时间值均由调用方注入。
/// Invariants: ACK and admission rejection are validated but transient; identical terminal
/// replays succeed without duplicate audit; a different terminal for the same Intent is rejected.
/// 不变量：ACK 与准入拒收经校验但不持久化；相同终态重报成功且不重复审计；
/// 同一 Intent 的不同终态一律拒绝。
pub fn record(
  store store: Store,
  response response: intent.IntentResponse,
  node_name node_name: String,
  actor actor: String,
  received_at received_at: Int,
  occurred_at occurred_at: String,
) -> Result(Nil, ResponseError) {
  let conn = connection.connection(store)
  use _ <- result.try(exec(conn, "BEGIN IMMEDIATE"))
  let outcome =
    record_in_transaction(
      store,
      conn,
      response,
      node_name,
      actor,
      received_at,
      occurred_at,
    )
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

fn record_in_transaction(
  store: Store,
  conn: Connection,
  response: intent.IntentResponse,
  node_name: String,
  actor: String,
  received_at: Int,
  occurred_at: String,
) -> Result(Nil, ResponseError) {
  use journal <- result.try(find_journal(conn, response_intent_id(response)))
  use work_order <- result.try(
    intent.decode(journal.intent) |> result.map_error(IntentError),
  )
  use _ <- result.try(require_response_node(work_order, node_name))
  case response {
    intent.ResponseAck(_) -> Ok(Nil)
    intent.ResponseRejected(intent_id, reason) -> {
      use existing <- result.try(load_terminal(conn, intent_id))
      case existing {
        // NOTE: a terminal response is immutable; a late rejection is ignored without
        // changing accounting, audit or projected event order. 终态响应不可变；迟到拒收直接忽略，
        // 不改变账务、审计或投影事件顺序。
        Some(_) -> Ok(Nil)
        None -> {
          use _ <- result.try(
            budget_store.settle_in_transaction(
              store,
              intent_id,
              work_order.goal_id,
              budget.Rejected,
              received_at,
            )
            |> result.map_error(BudgetFailed),
          )
          use _ <- result.try(record_rejection_audit(
            store,
            work_order,
            journal,
            actor,
            occurred_at,
            reason,
          ))
          orchestration_store.mark_rejected(store, intent_id, received_at)
          |> result.map_error(SqlError)
        }
      }
    }
    intent.ResponseResult(_, result) ->
      record_terminal(
        store,
        conn,
        Terminal("result", Some(result), None, None),
        response,
        work_order,
        journal,
        actor,
        received_at,
        occurred_at,
      )
    intent.ResponseDataResult(_, result, snapshot_id) ->
      record_terminal(
        store,
        conn,
        Terminal("result", Some(result), None, Some(snapshot_id)),
        response,
        work_order,
        journal,
        actor,
        received_at,
        occurred_at,
      )
    intent.ResponseFailure(_, error) ->
      record_terminal(
        store,
        conn,
        Terminal(
          "failure",
          None,
          Some(error.code <> ": " <> error.message),
          None,
        ),
        response,
        work_order,
        journal,
        actor,
        received_at,
        occurred_at,
      )
    intent.ResponseUncertain(_, reason) ->
      record_terminal(
        store,
        conn,
        Terminal("uncertain", None, Some(reason), None),
        response,
        work_order,
        journal,
        actor,
        received_at,
        occurred_at,
      )
  }
}

fn require_response_node(
  work_order: intent.Intent,
  node_name: String,
) -> Result(Nil, ResponseError) {
  case work_order.target == "/svc/" <> node_name {
    True -> Ok(Nil)
    False -> Error(UnexpectedNode)
  }
}

fn record_terminal(
  store: Store,
  conn: Connection,
  terminal: Terminal,
  response: intent.IntentResponse,
  work_order: intent.Intent,
  journal: JournalRow,
  actor: String,
  received_at: Int,
  occurred_at: String,
) -> Result(Nil, ResponseError) {
  use existing <- result.try(load_terminal(conn, response_intent_id(response)))
  case existing {
    Some(stored) if stored == terminal -> Ok(Nil)
    Some(_) -> Error(ConflictingResponse)
    None -> {
      use _ <- result.try(bind_snapshot_reference(
        store,
        response,
        work_order,
        terminal.snapshot_id,
      ))
      use _ <- result.try(insert_terminal(
        conn,
        response_intent_id(response),
        work_order.goal_id,
        terminal,
        received_at,
      ))
      let settlement = case response {
        intent.ResponseResult(_, _) | intent.ResponseDataResult(_, _, _) ->
          budget.Result
        intent.ResponseFailure(_, _) -> budget.Failure
        intent.ResponseUncertain(_, _) -> budget.Uncertain
        _ -> budget.Rejected
      }
      use _ <- result.try(
        budget_store.settle_in_transaction(
          store,
          response_intent_id(response),
          work_order.goal_id,
          settlement,
          received_at,
        )
        |> result.map_error(BudgetFailed),
      )
      use _ <- result.try(record_gate(
        store,
        response,
        work_order,
        actor,
        received_at,
        occurred_at,
      ))
      insert_terminal_audit(
        store,
        terminal,
        work_order,
        journal,
        actor,
        occurred_at,
      )
    }
  }
}

fn bind_snapshot_reference(
  store: Store,
  response: intent.IntentResponse,
  work_order: intent.Intent,
  snapshot_id: Option(String),
) -> Result(Nil, ResponseError) {
  case response, work_order.touches_data, work_order.goal_id, snapshot_id {
    intent.ResponseDataResult(..), True, "", Some(_) -> Ok(Nil)
    intent.ResponseDataResult(..), True, _, Some(snapshot_id) ->
      orchestration_store.bind_snapshot(store, work_order, snapshot_id)
      |> result.map_error(SqlError)
      |> result.replace(Nil)
    intent.ResponseResult(..), True, goal_id, None if goal_id != "" ->
      Error(InvalidSnapshotReference)
    intent.ResponseResult(..), _, _, None -> Ok(Nil)
    intent.ResponseFailure(..), _, _, None -> Ok(Nil)
    intent.ResponseUncertain(..), _, _, None -> Ok(Nil)
    _, _, _, _ -> Error(InvalidSnapshotReference)
  }
}

fn record_rejection_audit(
  store: Store,
  work_order: intent.Intent,
  journal: JournalRow,
  actor: String,
  occurred_at: String,
  reason: String,
) -> Result(Nil, ResponseError) {
  let detail =
    cbor.encode(
      cbor.Map([
        #(cbor.Text("goal_id"), cbor.Text(work_order.goal_id)),
        #(cbor.Text("intent_id"), cbor.Bytes(work_order.intent_id)),
        #(cbor.Text("reason"), cbor.Text(reason)),
      ]),
    )
  use existing <- result.try(
    sqlight.query(
      "SELECT count(*) FROM audit WHERE action = 'intent.rejected' AND detail = ?",
      on: connection.connection(store),
      with: [sqlight.blob(detail)],
      expecting: decode.at([0], decode.int),
    )
    |> result.map_error(SqlError),
  )
  case existing {
    [count] if count > 0 -> Ok(Nil)
    _ -> {
      use hash <- result.try(
        qid.hash_path(journal.path) |> result.map_error(InvalidAuditPath),
      )
      use qid_version <- result.try(current_qid_version(store, journal.path))
      let entry =
        audit.Entry(
          occurred_at:,
          actor:,
          action: "intent.rejected",
          path: journal.path,
          qid_path: qid.path_hash_to_signed(hash),
          qid_type: qid.File,
          qid_version:,
          verb: Some(work_order.verb),
          args_hash: Some(audit.hash_cbor(work_order.args)),
          result_hash: None,
          detail:,
        )
      case work_order.goal_id {
        "" ->
          audit.insert(store:, entry:)
          |> result.map_error(SqlError)
        goal_id ->
          audit.insert_for_goal(store:, entry:, goal_id:, severity: audit.Info)
          |> result.map_error(map_audit_error)
      }
    }
  }
}

fn is_data_rollback(work_order: intent.Intent) -> Bool {
  work_order.verb == "snapshot-replace"
  || work_order.verb == "quarantine-restore"
}

fn record_gate(
  store: Store,
  response: intent.IntentResponse,
  work_order: intent.Intent,
  actor: String,
  received_at: Int,
  occurred_at: String,
) -> Result(Nil, ResponseError) {
  case work_order.goal_id {
    "" ->
      record_gate_for_active_goal(
        store,
        response,
        work_order,
        actor,
        received_at,
        occurred_at,
      )
    goal_id -> {
      use is_finished <- result.try(
        goal_store.is_finished(store, goal_id) |> result.map_error(GoalFailed),
      )
      case is_finished {
        True -> Ok(Nil)
        False ->
          record_gate_for_active_goal(
            store,
            response,
            work_order,
            actor,
            received_at,
            occurred_at,
          )
      }
    }
  }
}

fn record_gate_for_active_goal(
  store: Store,
  response: intent.IntentResponse,
  work_order: intent.Intent,
  actor: String,
  received_at: Int,
  occurred_at: String,
) -> Result(Nil, ResponseError) {
  case response {
    intent.ResponseFailure(_, intent.ExecutionError(code:, ..))
      if code == "human_approval_required" && work_order.goal_id != ""
    ->
      case is_data_rollback(work_order) {
        True -> {
          use opened <- result.try(
            approval.open(store, work_order, received_at)
            |> result.map_error(SqlError),
          )
          case opened {
            False -> Ok(Nil)
            True -> {
              use _ <- result.try(
                goal_store.transition_in_transaction(
                  store:,
                  goal_id: work_order.goal_id,
                  status: "awaiting-approval",
                  actor:,
                  occurred_at:,
                  changed_at: received_at,
                )
                |> result.map_error(GoalFailed),
              )
              goal_store.open_control_in_transaction(
                store:,
                goal_id: work_order.goal_id,
              )
              |> result.map_error(GoalFailed)
            }
          }
        }
        False -> Ok(Nil)
      }
    intent.ResponseResult(_, _) | intent.ResponseDataResult(_, _, _) -> {
      use completed <- result.try(
        approval.complete(store, work_order.intent_id, received_at)
        |> result.map_error(SqlError),
      )
      case completed {
        False -> Ok(Nil)
        True -> {
          use orchestrated <- result.try(
            orchestration_store.get_state(store, work_order.goal_id)
            |> result.map_error(SqlError),
          )
          case orchestrated {
            Some(_) -> Ok(Nil)
            None ->
              goal_store.transition_in_transaction(
                store:,
                goal_id: work_order.goal_id,
                status: "completed",
                actor:,
                occurred_at:,
                changed_at: received_at,
              )
              |> result.map_error(GoalFailed)
          }
        }
      }
    }
    intent.ResponseUncertain(_, _) ->
      case work_order.goal_id {
        "" -> Ok(Nil)
        goal_id ->
          case
            goal_store.transition_in_transaction(
              store:,
              goal_id:,
              status: "uncertain",
              actor:,
              occurred_at:,
              changed_at: received_at,
            )
          {
            Ok(Nil) | Error(goal_store.AlreadyFinished(_)) -> Ok(Nil)
            Error(error) -> Error(GoalFailed(error))
          }
      }
    _ -> Ok(Nil)
  }
}

fn insert_terminal_audit(
  store: Store,
  terminal: Terminal,
  work_order: intent.Intent,
  journal: JournalRow,
  actor: String,
  occurred_at: String,
) -> Result(Nil, ResponseError) {
  use hash <- result.try(
    qid.hash_path(journal.path) |> result.map_error(InvalidAuditPath),
  )
  use qid_version <- result.try(current_qid_version(store, journal.path))
  let detail =
    cbor.encode(
      cbor.Map([
        #(cbor.Text("goal_id"), cbor.Text(work_order.goal_id)),
        #(cbor.Text("intent_id"), cbor.Bytes(work_order.intent_id)),
        #(cbor.Text("reason"), case terminal.reason {
          Some(reason) -> cbor.Text(reason)
          None -> cbor.Null
        }),
      ]),
    )
  let severity = case terminal.status {
    "uncertain" -> audit.Emergency
    "failure" -> audit.Error
    _ -> audit.Info
  }
  let entry =
    audit.Entry(
      occurred_at:,
      actor:,
      action: "intent." <> terminal.status,
      path: journal.path,
      qid_path: qid.path_hash_to_signed(hash),
      qid_type: qid.File,
      qid_version:,
      verb: Some(work_order.verb),
      args_hash: Some(audit.hash_cbor(work_order.args)),
      result_hash: option.map(terminal.result, audit.hash_cbor),
      detail:,
    )
  case work_order.goal_id {
    "" ->
      audit.insert_with_severity(store:, entry:, severity:)
      |> result.map_error(SqlError)
    goal_id ->
      audit.insert_for_goal(store:, entry:, goal_id:, severity:)
      |> result.map_error(map_audit_error)
  }
}

fn current_qid_version(
  store: Store,
  path: String,
) -> Result(Int, ResponseError) {
  qid_versions.current_version(store:, path:)
  |> result.map_error(fn(error) { AuditFailed(audit.VersionError(error)) })
}

fn map_audit_error(error: audit.AuditError) -> ResponseError {
  case error {
    audit.SqlError(error) -> SqlError(error)
    audit.VersionError(error) -> AuditFailed(audit.VersionError(error:))
  }
}

fn find_journal(
  conn: Connection,
  intent_id: BitArray,
) -> Result(JournalRow, ResponseError) {
  use rows <- result.try(
    sqlight.query(
      "SELECT intent, actor, path FROM twrite_journal WHERE intent_id = ?",
      on: conn,
      with: [sqlight.blob(intent_id)],
      expecting: journal_decoder(),
    )
    |> result.map_error(SqlError),
  )
  case rows {
    [row] -> Ok(row)
    _ -> Error(UnknownIntent)
  }
}

fn load_terminal(
  conn: Connection,
  intent_id: BitArray,
) -> Result(Option(Terminal), ResponseError) {
  use rows <- result.try(
    sqlight.query(
      "SELECT status, result, uncertain_reason, snapshot_id FROM intent_responses WHERE intent_id = ?",
      on: conn,
      with: [sqlight.blob(intent_id)],
      expecting: terminal_decoder(),
    )
    |> result.map_error(SqlError),
  )
  case rows {
    [] -> Ok(None)
    [terminal] -> Ok(Some(terminal))
    _ -> Error(ConflictingResponse)
  }
}

fn insert_terminal(
  conn: Connection,
  intent_id: BitArray,
  goal_id: String,
  terminal: Terminal,
  received_at: Int,
) -> Result(Nil, ResponseError) {
  sqlight.query(
    "INSERT INTO intent_responses (intent_id, goal_id, status, result, uncertain_reason, snapshot_id, received_at) VALUES (?, ?, ?, ?, ?, ?, ?)",
    on: conn,
    with: [
      sqlight.blob(intent_id),
      sqlight.text(goal_id),
      sqlight.text(terminal.status),
      case terminal.result {
        Some(result) -> sqlight.blob(result)
        None -> sqlight.null()
      },
      case terminal.reason {
        Some(reason) -> sqlight.text(reason)
        None -> sqlight.null()
      },
      case terminal.snapshot_id {
        Some(snapshot_id) -> sqlight.text(snapshot_id)
        None -> sqlight.null()
      },
      sqlight.int(received_at),
    ],
    expecting: decode.success(Nil),
  )
  |> result.map_error(SqlError)
  |> result.replace(Nil)
}

/// Summary: lists goal identifiers with persistent uncertainty in stable order.
/// 以稳定顺序列出具有持久 uncertain 的 goal 标识。
pub fn list_uncertain_goal_ids(
  store store: Store,
) -> Result(List(String), sqlight.Error) {
  sqlight.query(
    "SELECT DISTINCT goal_id FROM intent_responses WHERE status = 'uncertain' AND goal_id <> '' ORDER BY goal_id",
    on: connection.connection(store),
    with: [],
    expecting: decode.at([0], decode.string),
  )
}

/// Summary: returns all persistent uncertainty details for one goal.
/// 返回一个 goal 的全部持久 uncertain 详情。
pub fn uncertain_details(
  store store: Store,
  goal_id goal_id: String,
) -> Result(List(UncertainDetail), sqlight.Error) {
  sqlight.query(
    "SELECT intent_id, uncertain_reason FROM intent_responses WHERE goal_id = ? AND status = 'uncertain' ORDER BY intent_id",
    on: connection.connection(store),
    with: [sqlight.text(goal_id)],
    expecting: uncertain_detail_decoder(),
  )
}

/// Summary: reports whether future automatic compensation may proceed for a goal.
/// 判断后续自动补偿是否可对一个 goal 继续。
/// Invariants: any persistent uncertainty disables automation; no clearing path exists here.
/// 任一持久 uncertain 均禁止自动处理；本模块不存在清除路径。
pub fn is_automatic_compensation_allowed(
  store store: Store,
  goal_id goal_id: String,
) -> Result(Bool, sqlight.Error) {
  use details <- result.try(uncertain_details(store:, goal_id:))
  Ok(list.is_empty(details))
}

/// Summary: encodes the current goal state with prominent uncertainty and approval-gate fields.
/// 编码当前 Goal 状态，并带醒目的 uncertain 与人工闸门字段。
/// Invariants: detail order is preserved; result payloads are never re-encoded here;
/// gate state and deadline come only from durable Hub bookkeeping.
/// 保持详情顺序；此处绝不重新编码 result 载荷；闸门状态与 deadline 仅来自 Hub 持久台账。
pub fn encode_goal_status(
  current_state: String,
  details: List(UncertainDetail),
  gate: Option(approval.Gate),
) -> BitArray {
  let #(state, awaiting_approval, failed_unresolved, deadline) = case gate {
    Some(approval.Gate(status:, deadline:, ..)) ->
      case status {
        approval.AwaitingApproval -> #(
          "awaiting-approval",
          True,
          False,
          cbor.Uint(deadline),
        )
        approval.Approved -> #("approved", False, False, cbor.Uint(deadline))
        approval.FailedUnresolved -> #(
          "failed-unresolved",
          False,
          True,
          cbor.Uint(deadline),
        )
        approval.Completed -> #(
          current_state,
          False,
          False,
          cbor.Uint(deadline),
        )
      }
    None -> #(current_state, False, False, cbor.Null)
  }
  let approval_intent_id = case gate {
    Some(approval.Gate(original_intent_id:, ..)) ->
      cbor.Bytes(original_intent_id)
    None -> cbor.Null
  }
  cbor.encode(
    cbor.Map([
      #(cbor.Text("approval_deadline"), deadline),
      #(cbor.Text("approval_intent_id"), approval_intent_id),
      #(cbor.Text("awaiting_approval"), cbor.Bool(awaiting_approval)),
      #(
        cbor.Text("details"),
        cbor.Array(
          list.map(details, fn(detail) {
            cbor.Map([
              #(cbor.Text("intent_id"), cbor.Bytes(detail.intent_id)),
              #(cbor.Text("reason"), cbor.Text(detail.reason)),
            ])
          }),
        ),
      ),
      #(cbor.Text("failed_unresolved"), cbor.Bool(failed_unresolved)),
      #(cbor.Text("state"), cbor.Text(state)),
      #(cbor.Text("uncertain"), cbor.Bool(!list.is_empty(details))),
    ]),
  )
}

fn response_intent_id(response: intent.IntentResponse) -> BitArray {
  case response {
    intent.ResponseAck(intent_id) -> intent_id
    intent.ResponseResult(intent_id, _) -> intent_id
    intent.ResponseDataResult(intent_id, _, _) -> intent_id
    intent.ResponseFailure(intent_id, _) -> intent_id
    intent.ResponseUncertain(intent_id, _) -> intent_id
    intent.ResponseRejected(intent_id, _) -> intent_id
  }
}

fn journal_decoder() -> decode.Decoder(JournalRow) {
  use encoded <- decode.subfield([0], decode.bit_array)
  use actor <- decode.subfield([1], decode.string)
  use path <- decode.subfield([2], decode.string)
  decode.success(JournalRow(intent: encoded, actor:, path:))
}

fn terminal_decoder() -> decode.Decoder(Terminal) {
  use status <- decode.subfield([0], decode.string)
  use result <- decode.subfield([1], decode.optional(decode.bit_array))
  use reason <- decode.subfield([2], decode.optional(decode.string))
  use snapshot_id <- decode.subfield([3], decode.optional(decode.string))
  decode.success(Terminal(status:, result:, reason:, snapshot_id:))
}

fn uncertain_detail_decoder() -> decode.Decoder(UncertainDetail) {
  use intent_id <- decode.subfield([0], decode.bit_array)
  use reason <- decode.subfield([1], decode.string)
  decode.success(UncertainDetail(intent_id:, reason:))
}

fn exec(conn: Connection, sql: String) -> Result(Nil, ResponseError) {
  sqlight.exec(sql, on: conn) |> result.map_error(SqlError)
}
