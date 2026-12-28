//// Durable goal approval gates and serialized rollback continuations.
//// 持久 goal 人工闸门与串行回滚续作。

import cbor_gleam as cbor
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import intent
import qid
import sqlight.{type Connection}
import store/audit
import store/connection.{type Store}
import store/goal as goal_store
import store/journal
import store/node_identity
import store/orchestration as orchestration_store

/// Summary: durable approval states exposed by goal status.
/// goal status 暴露的持久批准状态。
pub type GateStatus {
  AwaitingApproval
  Approved
  FailedUnresolved
  Completed
}

/// Summary: one goal's pending or resolved rollback approval.
/// 一个 goal 待处理或已解决的回滚批准。
pub type Gate {
  Gate(
    goal_id: String,
    original_intent_id: BitArray,
    continuation_intent_id: Option(BitArray),
    status: GateStatus,
    deadline: Int,
    updated_at: Int,
  )
}

/// Summary: approval persistence and transition failures.
/// 批准持久化与状态迁移失败。
pub type ApprovalError {
  SqlError(error: sqlight.Error)
  IntentError(error: intent.IntentError)
  JournalError(error: journal.JournalError)
  InvalidQid(error: qid.QidError)
  NotAwaiting
  OriginalChanged
  AutomationBlocked
  DeadlineExceeded
  InvalidContinuation
  FencingFailed(error: node_identity.IdentityError)
  GoalFailed(error: goal_store.GoalError)
  AuditFailed(error: audit.AuditError)
}

/// Summary: returns the canonical write-only approval control path.
/// 返回规范只写批准控制路径。
pub fn control_path(goal_id: String) -> String {
  "/goal/" <> goal_id <> "/ctl/approve-rollback"
}

/// Summary: opens the only automatic gate entry for a data rollback failure.
/// 为数据回滚失败打开唯一的自动闸门入口。
/// Invariants: an active gate is never replaced by an independent original; only its current
/// approved continuation may reopen after a concurrent write. A completed gate may advance to
/// the next serial compensation step. Every terminal response persists.
/// 活跃闸门绝不替换独立 original；仅当前已批准 continuation 遇到新并发写入时可重开。
/// 已完成闸门允许进入下一个串行补偿步骤。每个终态响应均可持久化。
/// Returns: True only when a gate was inserted or reopened; an independent original
/// leaves an active gate unchanged and returns False. 仅实际插入或重开闸门返回 True；
/// 独立 original 不改变活跃闸门并返回 False。
/// Side effects: at most one INSERT or conditional reopen inside the caller's response transaction.
/// 副作用：在调用方响应事务内至多执行一次 INSERT 或条件重开。
pub fn open(
  store: Store,
  work_order: intent.Intent,
  received_at: Int,
) -> Result(Bool, sqlight.Error) {
  sqlight.query(
    "INSERT INTO goal_approvals
     (goal_id, original_intent_id, status, deadline, updated_at)
     VALUES (?, ?, 'awaiting-approval', ?, ?)
     ON CONFLICT(goal_id) DO UPDATE SET
       original_intent_id = excluded.original_intent_id,
       continuation_intent_id = NULL,
       status = 'awaiting-approval',
       updated_at = excluded.updated_at
     WHERE (goal_approvals.status = 'approved'
       AND goal_approvals.continuation_intent_id = excluded.original_intent_id)
       OR goal_approvals.status = 'completed'
     RETURNING goal_id",
    on: connection.connection(store),
    with: [
      sqlight.text(work_order.goal_id),
      sqlight.blob(work_order.intent_id),
      sqlight.int(work_order.deadline),
      sqlight.int(received_at),
    ],
    expecting: decode.at([0], decode.string),
  )
  |> result.map(fn(rows) { !list.is_empty(rows) })
}

/// Summary: loads one goal gate without changing its state.
/// 读取一个 goal 闸门且不改变状态。
pub fn get(
  store: Store,
  goal_id: String,
) -> Result(Option(Gate), sqlight.Error) {
  use rows <- result.try(sqlight.query(
    "SELECT goal_id, original_intent_id, continuation_intent_id, status, deadline, updated_at
       FROM goal_approvals WHERE goal_id = ?",
    on: connection.connection(store),
    with: [sqlight.text(goal_id)],
    expecting: gate_decoder(),
  ))
  case rows {
    [] -> Ok(None)
    [gate] -> Ok(Some(gate))
    _ ->
      Error(sqlight.SqlightError(
        code: sqlight.GenericError,
        message: "goal primary key returned multiple rows",
        offset: -1,
      ))
  }
}

/// Summary: finds a gate by its original failed rollback Intent.
/// 通过原始失败回滚 Intent 查找闸门。
pub fn get_by_original(
  store: Store,
  original_intent_id: BitArray,
) -> Result(Option(Gate), sqlight.Error) {
  use rows <- result.try(sqlight.query(
    "SELECT goal_id, original_intent_id, continuation_intent_id, status, deadline, updated_at
       FROM goal_approvals WHERE original_intent_id = ?",
    on: connection.connection(store),
    with: [sqlight.blob(original_intent_id)],
    expecting: gate_decoder(),
  ))
  case rows {
    [] -> Ok(None)
    [gate] -> Ok(Some(gate))
    _ ->
      Error(sqlight.SqlightError(
        code: sqlight.GenericError,
        message: "original Intent returned multiple approval rows",
        offset: -1,
      ))
  }
}

/// Summary: lists all approval-bearing goal identifiers in stable order.
/// 以稳定顺序列出所有带人工闸门的 goal 标识。
pub fn list_goal_ids(store: Store) -> Result(List(String), sqlight.Error) {
  sqlight.query(
    "SELECT goal_id FROM goal_approvals ORDER BY goal_id",
    on: connection.connection(store),
    with: [],
    expecting: decode.at([0], decode.string),
  )
}

/// Summary: expires every still-unapproved gate whose deadline has arrived.
/// 将所有已到 deadline 且仍未批准的闸门迁移为 failed-unresolved。
/// Params: occurred_at is injected by the infrastructure caller; now is Unix milliseconds.
/// occurred_at 由基础设施调用方注入；now 为 Unix 毫秒。
/// Invariants: approved and completed goals never expire into unresolved; each actual
/// expiry also completes its goal and appends lifecycle evidence atomically.
/// 已批准与已完成 goal 绝不会因超时变成 unresolved；每次实际过期还会原子完结 Goal 并追加生命周期证据。
pub fn expire(
  store: Store,
  now: Int,
  occurred_at: String,
) -> Result(Nil, ApprovalError) {
  let conn = connection.connection(store)
  use _ <- result.try(exec(conn, "BEGIN IMMEDIATE"))
  let outcome = {
    use goal_ids <- result.try(expiring_goal_ids(store, now))
    list.try_fold(goal_ids, Nil, fn(_, goal_id) {
      expire_goal(store, goal_id, "hub-reaper", occurred_at, now)
    })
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

fn expiring_goal_ids(
  store: Store,
  now: Int,
) -> Result(List(String), ApprovalError) {
  sqlight.query(
    "SELECT goal_id FROM goal_approvals WHERE status = 'awaiting-approval' AND deadline <= ? ORDER BY goal_id",
    on: connection.connection(store),
    with: [sqlight.int(now)],
    expecting: decode.at([0], decode.string),
  )
  |> result.map_error(SqlError)
}

/// Summary: closes any live approval gate after a budget intervention.
/// 预算干预后关闭仍存活的人工闸门。
/// Returns: True only for an awaiting or approved to failed-unresolved transition.
/// 仅 awaiting 或 approved 实际迁移为 failed-unresolved 时返回 True。
/// Concurrency: caller must hold BEGIN IMMEDIATE. 调用方必须持有 BEGIN IMMEDIATE。
pub fn fail_unresolved_in_transaction(
  store: Store,
  goal_id: String,
  updated_at: Int,
) -> Result(Bool, sqlight.Error) {
  sqlight.query(
    "UPDATE goal_approvals SET status = 'failed-unresolved', updated_at = ? WHERE goal_id = ? AND status IN ('awaiting-approval', 'approved') RETURNING goal_id",
    on: connection.connection(store),
    with: [sqlight.int(updated_at), sqlight.text(goal_id)],
    expecting: decode.at([0], decode.string),
  )
  |> result.map(fn(rows) { !list.is_empty(rows) })
}

/// Summary: marks an approved continuation complete after its successful terminal response.
/// 批准续作成功终态到达后将闸门标记为完成。
/// Returns: True only for an actual approved-to-completed transition.
/// 仅实际发生 approved 到 completed 迁移时返回 True。
/// Side effects: one conditional UPDATE inside the caller's response transaction.
/// 副作用：在调用方响应事务内执行一次条件 UPDATE。
pub fn complete(
  store: Store,
  continuation_intent_id: BitArray,
  received_at: Int,
) -> Result(Bool, sqlight.Error) {
  sqlight.query(
    "UPDATE goal_approvals SET status = 'completed', updated_at = ?
     WHERE continuation_intent_id = ? AND status = 'approved'
     RETURNING goal_id",
    on: connection.connection(store),
    with: [sqlight.int(received_at), sqlight.blob(continuation_intent_id)],
    expecting: decode.at([0], decode.string),
  )
  |> result.map(fn(rows) { !list.is_empty(rows) })
}

/// Summary: loads the durable Intent referenced by either gate role.
/// 加载闸门原始或续作角色引用的持久 Intent。
pub fn load_intent(
  store: Store,
  intent_id: BitArray,
) -> Result(intent.Intent, ApprovalError) {
  use rows <- result.try(
    sqlight.query(
      "SELECT intent FROM twrite_journal WHERE intent_id = ?",
      on: connection.connection(store),
      with: [sqlight.blob(intent_id)],
      expecting: decode.at([0], decode.bit_array),
    )
    |> result.map_error(SqlError),
  )
  case rows {
    [encoded] -> intent.decode(encoded) |> result.map_error(IntentError)
    _ -> Error(InvalidContinuation)
  }
}

/// Summary: atomically approves one awaiting goal and journals exactly one continuation.
/// 原子批准一个等待中的 goal，并恰好记录一个续作。
/// Params: actor is the authenticated public certificate fingerprint; all time values are injected.
/// expected_original, when present, must equal the gate re-read inside this transaction.
/// actor 为已认证公开证书指纹；所有时间值均由调用方注入。
/// expected_original 若存在，必须等于本事务内重读的闸门 original。
/// Invariants: BEGIN IMMEDIATE serializes goal transitions; expired approval commits failed-unresolved;
/// an approved retry returns the original continuation without another token, journal or audit row.
/// Token allocation and continuation construction run only for a live awaiting gate.
/// BEGIN IMMEDIATE 串行化 goal 迁移；到期批准提交 failed-unresolved；
/// 已批准重试返回原续作，不新增 token、journal 或审计行。
/// 仅有效等待中的闸门分配 token 并构造续作。
/// Side effects: one transaction containing token, state, continuation journal, QID and audit mutations.
/// 副作用：一个事务包含 token、状态、续作 journal、QID 与审计修改。
pub fn approve(
  store: Store,
  goal_id: String,
  expected_original: Option(BitArray),
  continuation: fn(Int) -> intent.Intent,
  fencing_token: node_identity.TokenSource,
  node_name: String,
  actor: String,
  occurred_at: String,
  severity: audit.Severity,
  now: Int,
) -> Result(intent.Intent, ApprovalError) {
  let conn = connection.connection(store)
  use _ <- result.try(exec(conn, "BEGIN IMMEDIATE"))
  let outcome =
    approve_in_transaction(
      store,
      goal_id,
      expected_original,
      continuation,
      fencing_token,
      node_name,
      actor,
      occurred_at,
      severity,
      now,
    )
  case outcome {
    Error(DeadlineExceeded) ->
      case exec(conn, "COMMIT") {
        Ok(Nil) -> Error(DeadlineExceeded)
        Error(error) -> Error(error)
      }
    Ok(approved) ->
      case exec(conn, "COMMIT") {
        Ok(Nil) -> Ok(approved)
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

fn approve_in_transaction(
  store: Store,
  goal_id: String,
  expected_original: Option(BitArray),
  continuation: fn(Int) -> intent.Intent,
  fencing_token: node_identity.TokenSource,
  node_name: String,
  actor: String,
  occurred_at: String,
  severity: audit.Severity,
  now: Int,
) -> Result(intent.Intent, ApprovalError) {
  use gate <- result.try(
    get(store, goal_id)
    |> result.map_error(SqlError)
    |> result.try(fn(gate) {
      case gate {
        Some(gate) -> Ok(gate)
        None -> Error(NotAwaiting)
      }
    }),
  )
  use _ <- result.try(require_expected_original(gate, expected_original))
  case gate.status {
    Approved -> {
      use continuation_id <- result.try(option.to_result(
        gate.continuation_intent_id,
        NotAwaiting,
      ))
      load_intent(store, continuation_id)
    }
    Completed | FailedUnresolved -> Error(NotAwaiting)
    AwaitingApproval if now >= gate.deadline -> {
      use _ <- result.try(expire_goal(store, goal_id, actor, occurred_at, now))
      Error(DeadlineExceeded)
    }
    AwaitingApproval -> {
      use _ <- result.try(require_automation_allowed(store, gate.goal_id))
      use original <- result.try(load_intent(store, gate.original_intent_id))
      use token <- result.try(
        fencing_token(store, node_name, now) |> result.map_error(FencingFailed),
      )
      let continuation = continuation(token)
      use _ <- result.try(validate_continuation(original, continuation, gate))
      let path = control_path(goal_id)
      let entry =
        journal.Entry(
          actor:,
          actor_fingerprint: actor,
          path:,
          before_image: <<0xa0>>,
          intent: continuation,
          accepted_at: now,
          occurred_at:,
        )
      use version <- result.try(
        journal.append_compensation_in_transaction(store, entry)
        |> result.map_error(JournalError),
      )
      use _ <- result.try(
        orchestration_store.continue_in_transaction(
          store,
          original.intent_id,
          continuation.intent_id,
          now,
        )
        |> result.map_error(SqlError),
      )
      use _ <- result.try(mark_approved(
        store,
        goal_id,
        continuation.intent_id,
        now,
      ))
      use _ <- result.try(
        goal_store.transition_in_transaction(
          store:,
          goal_id:,
          status: "approved",
          actor:,
          occurred_at:,
          changed_at: now,
        )
        |> result.map_error(GoalFailed),
      )
      use approval_qid <- result.try(
        qid.from_path(path:, qid_type: qid.File, version:)
        |> result.map_error(InvalidQid),
      )
      let detail =
        approval_detail(gate, continuation.intent_id, actor, approval_qid)
      let approval_args = case expected_original {
        None -> <<0xa0>>
        Some(identifier) ->
          cbor.encode(
            cbor.Map([
              #(cbor.Text("expected_intent_id"), cbor.Bytes(identifier)),
            ]),
          )
      }
      use _ <- result.try(
        audit.insert_for_goal(
          store:,
          entry: audit.Entry(
            occurred_at:,
            actor:,
            action: "goal.rollback_approved",
            path:,
            qid_path: qid.path_hash_to_signed(qid.path(approval_qid)),
            qid_type: qid.File,
            qid_version: version,
            verb: Some("approve-rollback"),
            args_hash: Some(audit.hash_cbor(approval_args)),
            result_hash: None,
            detail:,
          ),
          goal_id:,
          severity:,
        )
        |> result.map_error(AuditFailed),
      )
      Ok(continuation)
    }
  }
}

fn require_expected_original(
  gate: Gate,
  expected: Option(BitArray),
) -> Result(Nil, ApprovalError) {
  case expected {
    Some(identifier) if identifier != gate.original_intent_id ->
      Error(OriginalChanged)
    _ -> Ok(Nil)
  }
}

fn validate_continuation(
  original: intent.Intent,
  continuation: intent.Intent,
  gate: Gate,
) -> Result(Nil, ApprovalError) {
  let is_data_rollback =
    original.verb == "snapshot-replace" || original.verb == "quarantine-restore"
  let valid =
    is_data_rollback
    && continuation.verb == original.verb
    && continuation.goal_id == gate.goal_id
    && continuation.target == original.target
    && continuation.deadline == original.deadline
    && continuation.intent_id != original.intent_id
    && continuation.idempotency_key != original.idempotency_key
    && continuation.idempotent == original.idempotent
    && continuation.touches_data == original.touches_data
    && continuation.saga == original.saga
  case valid {
    True -> Ok(Nil)
    False -> Error(InvalidContinuation)
  }
}

fn require_automation_allowed(
  store: Store,
  goal_id: String,
) -> Result(Nil, ApprovalError) {
  use rows <- result.try(
    sqlight.query(
      "SELECT COUNT(*) FROM intent_responses WHERE goal_id = ? AND status = 'uncertain'",
      on: connection.connection(store),
      with: [sqlight.text(goal_id)],
      expecting: decode.at([0], decode.int),
    )
    |> result.map_error(SqlError),
  )
  case rows {
    [0] -> Ok(Nil)
    [_] -> Error(AutomationBlocked)
    _ -> Error(SqlError(invalid_data("uncertainty guard returned no row")))
  }
}

fn mark_approved(
  store: Store,
  goal_id: String,
  continuation_intent_id: BitArray,
  now: Int,
) -> Result(Nil, ApprovalError) {
  sqlight.query(
    "UPDATE goal_approvals
     SET status = 'approved', continuation_intent_id = ?, updated_at = ?
     WHERE goal_id = ? AND status = 'awaiting-approval'",
    on: connection.connection(store),
    with: [
      sqlight.blob(continuation_intent_id),
      sqlight.int(now),
      sqlight.text(goal_id),
    ],
    expecting: decode.success(Nil),
  )
  |> result.map_error(SqlError)
  |> result.replace(Nil)
}

fn expire_goal(
  store: Store,
  goal_id: String,
  actor: String,
  occurred_at: String,
  now: Int,
) -> Result(Nil, ApprovalError) {
  use _ <- result.try(
    sqlight.query(
      "UPDATE goal_approvals SET status = 'failed-unresolved', updated_at = ?
       WHERE goal_id = ? AND status = 'awaiting-approval'",
      on: connection.connection(store),
      with: [sqlight.int(now), sqlight.text(goal_id)],
      expecting: decode.success(Nil),
    )
    |> result.map_error(SqlError),
  )
  goal_store.complete_in_transaction(
    store:,
    goal_id:,
    status: "failed-unresolved",
    result_bytes: cbor.encode(
      cbor.Map([#(cbor.Text("state"), cbor.Text("failed-unresolved"))]),
    ),
    actor:,
    occurred_at:,
    finished_at: now,
  )
  |> result.map_error(GoalFailed)
}

fn approval_detail(
  gate: Gate,
  continuation_intent_id: BitArray,
  fingerprint: String,
  approval_qid: qid.Qid,
) -> BitArray {
  let qid_type = case qid.qid_type(approval_qid) {
    qid.File -> 0
    qid.Directory -> 0x80
  }
  cbor.encode(
    cbor.Map([
      #(cbor.Text("continuation_intent_id"), cbor.Bytes(continuation_intent_id)),
      #(cbor.Text("goal_id"), cbor.Text(gate.goal_id)),
      #(cbor.Text("key_fingerprint"), cbor.Text(fingerprint)),
      #(cbor.Text("original_intent_id"), cbor.Bytes(gate.original_intent_id)),
      #(
        cbor.Text("qid"),
        cbor.Map([
          #(cbor.Text("path"), cbor.Uint(qid.path(approval_qid))),
          #(cbor.Text("type"), cbor.Uint(qid_type)),
          #(cbor.Text("version"), cbor.Uint(qid.version(approval_qid))),
        ]),
      ),
    ]),
  )
}

fn gate_decoder() -> decode.Decoder(Gate) {
  use goal_id <- decode.subfield([0], decode.string)
  use original_intent_id <- decode.subfield([1], decode.bit_array)
  use continuation_intent_id <- decode.subfield(
    [2],
    decode.optional(decode.bit_array),
  )
  use status <- decode.subfield([3], decode.string)
  use deadline <- decode.subfield([4], decode.int)
  use updated_at <- decode.subfield([5], decode.int)
  case status {
    "awaiting-approval" ->
      decode.success(Gate(
        goal_id:,
        original_intent_id:,
        continuation_intent_id:,
        status: AwaitingApproval,
        deadline:,
        updated_at:,
      ))
    "approved" ->
      decode.success(Gate(
        goal_id:,
        original_intent_id:,
        continuation_intent_id:,
        status: Approved,
        deadline:,
        updated_at:,
      ))
    "failed-unresolved" ->
      decode.success(Gate(
        goal_id:,
        original_intent_id:,
        continuation_intent_id:,
        status: FailedUnresolved,
        deadline:,
        updated_at:,
      ))
    "completed" ->
      decode.success(Gate(
        goal_id:,
        original_intent_id:,
        continuation_intent_id:,
        status: Completed,
        deadline:,
        updated_at:,
      ))
    _ ->
      decode.failure(
        Gate(
          goal_id:,
          original_intent_id:,
          continuation_intent_id:,
          status: FailedUnresolved,
          deadline:,
          updated_at:,
        ),
        "approval status",
      )
  }
}

fn invalid_data(message: String) -> sqlight.Error {
  sqlight.SqlightError(code: sqlight.GenericError, message:, offset: -1)
}

fn exec(conn: Connection, sql: String) -> Result(Nil, ApprovalError) {
  sqlight.exec(sql, on: conn) |> result.map_error(SqlError)
}
