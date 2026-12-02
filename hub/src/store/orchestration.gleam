//// Durable probe and compensation orchestration over the Hub Intent journal.
//// Hub Intent journal 之上的持久 probe 与补偿编排。

import gleam/dynamic/decode
import gleam/option.{type Option, None, Some}
import gleam/result
import goal/compensation
import intent
import sqlight.{type Connection}
import store/connection.{type Store}
import store/journal
import store/target_lock

/// Summary: durable orchestration phases; finished mirrors goal completion.
/// 持久编排阶段；finished 与 Goal 完结一致。
pub type Phase {
  Actions
  Verifying
  Compensating
  Finished
}

/// Summary: current probe cursor for one internally orchestrated goal.
/// 一个内部编排 Goal 的当前 probe 游标。
pub type State {
  State(
    goal_id: String,
    phase: Phase,
    probe_index: Int,
    window_started_at: Option(Int),
    next_probe_at: Option(Int),
  )
}

/// Summary: role assigned by the Hub-internal dispatch boundary.
/// Hub 内部派发边界分配的角色。
pub type Role {
  Action
  Probe
  Compensation
}

/// Summary: channel handoff state, independent from Agent execution responses.
/// 通道交接状态，与 Agent 执行响应相互独立。
pub type DispatchStatus {
  Pending
  Sent
  Failed
}

/// Summary: durable linkage between an Intent and its orchestration role.
/// Intent 与其编排角色之间的持久关联。
pub type Work {
  Work(
    goal_id: String,
    intent_id: BitArray,
    encoded_intent: BitArray,
    role: Role,
    sequence: Int,
    criterion_index: Option(Int),
    source_intent_id: Option(BitArray),
    inverse_args: Option(BitArray),
    dispatch_status: DispatchStatus,
  )
}

/// Summary: immutable terminal response facts used by the pure orchestration decisions.
/// 纯编排决策使用的不可变终态响应事实。
pub type Terminal {
  Terminal(status: String, reason: Option(String))
}

/// Summary: appends one ordinary goal action and its inverse arguments atomically.
/// 原子追加一个普通 Goal 动作及其逆操作参数。
/// Concurrency: the phase check, target lock, budget reservation and work linkage share
/// one BEGIN IMMEDIATE transaction. 阶段检查、目标锁、预算预扣与工作关联共享一个事务。
pub fn append_action(
  store: Store,
  entry: journal.Entry,
  inverse_args: BitArray,
) -> Result(Nil, journal.JournalError) {
  run(store, fn() {
    use _ <- result.try(require_actions_phase(
      store,
      entry.intent.goal_id,
      entry.accepted_at,
    ))
    append_work(store, entry, Action, None, None, Some(inverse_args))
  })
}

/// Summary: appends the next due probe and advances its durable schedule atomically.
/// 原子追加下一个到期 probe 并推进其持久日程。
/// Errors: a stale criterion or timestamp rejects before a new Intent is journalled.
/// 过期 criterion 或时间戳会在新 Intent 落 journal 前拒绝。
pub fn append_probe(
  store: Store,
  entry: journal.Entry,
  criterion_index: Int,
  next_probe_at: Int,
) -> Result(Nil, journal.JournalError) {
  run(store, fn() {
    use _ <- result.try(require_due_probe(
      store,
      entry.intent.goal_id,
      criterion_index,
      entry.accepted_at,
      next_probe_at,
    ))
    append_work(store, entry, Probe, Some(criterion_index), None, None)
  })
}

/// Summary: appends the first inverse for one successful source action.
/// 为一个成功源动作追加首个逆操作。
/// Invariants: one source has at most one initial inverse; approved continuations use
/// continue_in_transaction instead. 一个源动作至多有一个初始逆操作；批准续作使用专用接口。
pub fn append_compensation(
  store: Store,
  entry: journal.Entry,
  source_intent_id: BitArray,
) -> Result(Nil, journal.JournalError) {
  run(store, fn() {
    use _ <- result.try(require_compensating_phase(store, entry.intent.goal_id))
    use existing <- result.try(
      list_compensation(store, source_intent_id)
      |> result.map_error(journal.SqlError),
    )
    case existing {
      [] ->
        append_work(
          store,
          entry,
          Compensation,
          None,
          Some(source_intent_id),
          None,
        )
      _ -> Error(journal.SqlError(invalid_data("compensation already exists")))
    }
  })
}

/// Summary: links an approved continuation to the original compensation in the approval transaction.
/// 在批准事务内把批准续作关联到原补偿步骤。
/// Invariants: standalone gates remain unchanged; orchestrated continuations inherit the source action.
/// 不变量：独立闸门保持不变；编排续作继承原源动作。
pub fn continue_in_transaction(
  store: Store,
  original_intent_id: BitArray,
  continuation_intent_id: BitArray,
  _now: Int,
) -> Result(Nil, sqlight.Error) {
  use original <- result.try(get_work(store, original_intent_id))
  case original {
    Some(Work(role: Compensation, source_intent_id: Some(source), goal_id:, ..)) -> {
      use sequence <- result.try(next_sequence(store, goal_id))
      insert_work(
        store,
        goal_id,
        continuation_intent_id,
        Compensation,
        sequence,
        None,
        Some(source),
        None,
      )
    }
    _ -> Ok(Nil)
  }
}

/// Summary: completes one data action's inverse with its Agent-generated snapshot reference.
/// 使用 Agent 生成的快照引用补全一个数据动作的逆操作。
/// Invariants: only an ordinary action with an unbound template can be updated; the
/// terminal response and this update commit in the caller's transaction. 只有带未绑定模板的
/// 普通动作可以更新；终态响应与此更新在调用方事务内提交。
pub fn bind_snapshot(
  store: Store,
  work_order: intent.Intent,
  snapshot_id: String,
) -> Result(Nil, sqlight.Error) {
  use work <- result.try(get_work(store, work_order.intent_id))
  case work {
    Some(Work(role: Action, inverse_args: Some(template), ..)) -> {
      use completed <- result.try(
        compensation.bind_snapshot(work_order, template, snapshot_id)
        |> result.replace_error(invalid_data("invalid data snapshot reference")),
      )
      use rows <- result.try(sqlight.query(
        "UPDATE goal_work SET inverse_args = ? WHERE intent_id = ? AND inverse_args = ? RETURNING intent_id",
        on: connection.connection(store),
        with: [
          sqlight.blob(completed),
          sqlight.blob(work_order.intent_id),
          sqlight.blob(template),
        ],
        expecting: decode.at([0], decode.bit_array),
      ))
      case rows {
        [_] -> Ok(Nil)
        _ ->
          Error(invalid_data("data snapshot binding did not update one action"))
      }
    }
    _ -> Error(invalid_data("snapshot reference has no matching data action"))
  }
}

/// Summary: records the channel handoff outcome without changing the terminal response ledger.
/// 记录通道交接结果，不修改终态响应账本。
pub fn mark_dispatch(
  store: Store,
  intent_id: BitArray,
  status: DispatchStatus,
  now: Int,
) -> Result(Nil, sqlight.Error) {
  sqlight.query(
    "UPDATE goal_work SET dispatch_status = ?, dispatched_at = ? WHERE intent_id = ? AND dispatch_status = 'pending'",
    on: connection.connection(store),
    with: [
      sqlight.text(dispatch_status_name(status)),
      sqlight.int(now),
      sqlight.blob(intent_id),
    ],
    expecting: decode.success(Nil),
  )
  |> result.replace(Nil)
}

/// Summary: records pre-execution admission rejection without creating a terminal response row.
/// 记录执行前准入拒收，不创建终态响应行。
/// Invariants: rejected work is no longer in flight for orchestration, while the shared
/// terminal-response table remains unchanged. 拒收工作在编排中不再处于在途，共享终态表保持不变。
pub fn mark_rejected(
  store: Store,
  intent_id: BitArray,
  received_at: Int,
) -> Result(Nil, sqlight.Error) {
  sqlight.query(
    "UPDATE goal_work SET dispatch_status = 'failed', dispatched_at = ? WHERE intent_id = ? AND dispatch_status <> 'failed'",
    on: connection.connection(store),
    with: [sqlight.int(received_at), sqlight.blob(intent_id)],
    expecting: decode.success(Nil),
  )
  |> result.replace(Nil)
}

/// Summary: loads one orchestration cursor without retaining a cached copy.
/// 读取一个编排游标，不保留缓存副本。
pub fn get_state(
  store: Store,
  goal_id: String,
) -> Result(Option(State), sqlight.Error) {
  use rows <- result.try(sqlight.query(
    "SELECT goal_id, phase, probe_index, window_started_at, next_probe_at FROM goal_orchestrations WHERE goal_id = ?",
    on: connection.connection(store),
    with: [sqlight.text(goal_id)],
    expecting: state_decoder(),
  ))
  case rows {
    [] -> Ok(None)
    [state] -> Ok(Some(state))
    _ ->
      Error(invalid_data(
        "goal orchestration primary key returned multiple rows",
      ))
  }
}

/// Summary: updates phase and probe cursor inside the caller's Goal transaction.
/// 在调用方 Goal 事务内更新阶段与 probe 游标。
pub fn set_state_in_transaction(
  store: Store,
  state: State,
  updated_at: Int,
) -> Result(Nil, sqlight.Error) {
  sqlight.query(
    "INSERT INTO goal_orchestrations (goal_id, phase, probe_index, window_started_at, next_probe_at, updated_at) VALUES (?, ?, ?, ?, ?, ?) ON CONFLICT(goal_id) DO UPDATE SET phase = excluded.phase, probe_index = excluded.probe_index, window_started_at = excluded.window_started_at, next_probe_at = excluded.next_probe_at, updated_at = excluded.updated_at",
    on: connection.connection(store),
    with: [
      sqlight.text(state.goal_id),
      sqlight.text(phase_name(state.phase)),
      sqlight.int(state.probe_index),
      optional_int(state.window_started_at),
      optional_int(state.next_probe_at),
      sqlight.int(updated_at),
    ],
    expecting: decode.success(Nil),
  )
  |> result.replace(Nil)
}

/// Summary: loads one role linkage by Intent identifier.
/// 按 Intent 标识读取一个角色关联。
pub fn get_work(
  store: Store,
  intent_id: BitArray,
) -> Result(Option(Work), sqlight.Error) {
  use rows <- result.try(sqlight.query(
    work_select() <> " AND w.intent_id = ?",
    on: connection.connection(store),
    with: [sqlight.blob(intent_id)],
    expecting: work_decoder(),
  ))
  case rows {
    [] -> Ok(None)
    [work] -> Ok(Some(work))
    _ -> Error(invalid_data("goal work primary key returned multiple rows"))
  }
}

/// Summary: lists work in deterministic execution order for one role.
/// 按确定执行顺序列出一个角色的工作。
pub fn list_work(
  store: Store,
  goal_id: String,
  role: Role,
) -> Result(List(Work), sqlight.Error) {
  sqlight.query(
    work_select() <> " AND w.goal_id = ? AND w.role = ? ORDER BY w.sequence",
    on: connection.connection(store),
    with: [sqlight.text(goal_id), sqlight.text(role_name(role))],
    expecting: work_decoder(),
  )
}

/// Summary: lists every attempt for one success criterion in execution order.
/// 按执行顺序列出一个成功 criterion 的全部尝试。
pub fn list_probes(
  store: Store,
  goal_id: String,
  criterion_index: Int,
) -> Result(List(Work), sqlight.Error) {
  sqlight.query(
    work_select()
      <> " AND w.goal_id = ? AND w.role = 'probe' AND w.criterion_index = ? ORDER BY w.sequence",
    on: connection.connection(store),
    with: [sqlight.text(goal_id), sqlight.int(criterion_index)],
    expecting: work_decoder(),
  )
}

/// Summary: lists initial and approved inverse attempts for one source action.
/// 列出一个源动作的初始与批准逆操作尝试。
pub fn list_compensation(
  store: Store,
  source_intent_id: BitArray,
) -> Result(List(Work), sqlight.Error) {
  sqlight.query(
    work_select()
      <> " AND w.source_intent_id = ? AND w.role = 'compensation' ORDER BY w.sequence",
    on: connection.connection(store),
    with: [sqlight.blob(source_intent_id)],
    expecting: work_decoder(),
  )
}

/// Summary: reads the immutable terminal status for one work item when present.
/// 读取一个工作项的不可变终态（如存在）。
pub fn terminal(
  store: Store,
  intent_id: BitArray,
) -> Result(Option(Terminal), sqlight.Error) {
  use rows <- result.try(sqlight.query(
    "SELECT status, uncertain_reason FROM intent_responses WHERE intent_id = ?",
    on: connection.connection(store),
    with: [sqlight.blob(intent_id)],
    expecting: terminal_decoder(),
  ))
  case rows {
    [] -> Ok(None)
    [terminal] -> Ok(Some(terminal))
    _ ->
      Error(invalid_data("Intent response primary key returned multiple rows"))
  }
}

/// Summary: lists unfinished orchestrated goals for deterministic reaper advancement.
/// 列出未完结的编排 Goal，供 reaper 确定性推进。
pub fn list_active_goal_ids(
  store: Store,
) -> Result(List(String), sqlight.Error) {
  sqlight.query(
    "SELECT g.id FROM goals g LEFT JOIN goal_orchestrations o ON o.goal_id = g.id WHERE g.finished_at IS NULL AND (o.goal_id IS NOT NULL OR g.status IN ('accepted', 'compensation-required')) ORDER BY g.id",
    on: connection.connection(store),
    with: [],
    expecting: decode.at([0], decode.string),
  )
}

fn append_work(
  store: Store,
  entry: journal.Entry,
  role: Role,
  criterion_index: Option(Int),
  source_intent_id: Option(BitArray),
  inverse_args: Option(BitArray),
) -> Result(Nil, journal.JournalError) {
  use _ <- result.try(require_automation_allowed(store, entry.intent.goal_id))
  use _ <- result.try(
    target_lock.check_ctl_in_transaction(
      store,
      entry.intent.target,
      entry.intent.goal_id,
    )
    |> result.map_error(journal.TargetLocked),
  )
  use _version <- result.try(case role {
    Compensation -> journal.append_compensation_in_transaction(store, entry)
    Action | Probe -> journal.append_in_transaction(store, entry)
  })
  use sequence <- result.try(
    next_sequence(store, entry.intent.goal_id)
    |> result.map_error(journal.SqlError),
  )
  insert_work(
    store,
    entry.intent.goal_id,
    entry.intent.intent_id,
    role,
    sequence,
    criterion_index,
    source_intent_id,
    inverse_args,
  )
  |> result.map_error(journal.SqlError)
}

fn require_automation_allowed(
  store: Store,
  goal_id: String,
) -> Result(Nil, journal.JournalError) {
  use rows <- result.try(
    sqlight.query(
      "SELECT COUNT(*) FROM intent_responses WHERE goal_id = ? AND status = 'uncertain'",
      on: connection.connection(store),
      with: [sqlight.text(goal_id)],
      expecting: decode.at([0], decode.int),
    )
    |> result.map_error(journal.SqlError),
  )
  case rows {
    [0] -> Ok(Nil)
    [_] ->
      Error(journal.SqlError(invalid_data("uncertain blocks automatic work")))
    _ ->
      Error(journal.SqlError(invalid_data("uncertainty guard returned no row")))
  }
}

fn require_actions_phase(
  store: Store,
  goal_id: String,
  now: Int,
) -> Result(Nil, journal.JournalError) {
  use _ <- result.try(
    sqlight.query(
      "INSERT INTO goal_orchestrations (goal_id, phase, probe_index, updated_at) VALUES (?, 'actions', 0, ?) ON CONFLICT(goal_id) DO NOTHING",
      on: connection.connection(store),
      with: [sqlight.text(goal_id), sqlight.int(now)],
      expecting: decode.success(Nil),
    )
    |> result.map_error(journal.SqlError),
  )
  use state <- result.try(
    get_state(store, goal_id) |> result.map_error(journal.SqlError),
  )
  case state {
    Some(State(phase: Actions, ..)) -> Ok(Nil)
    _ -> Error(journal.SqlError(invalid_data("goal no longer accepts actions")))
  }
}

fn require_due_probe(
  store: Store,
  goal_id: String,
  criterion_index: Int,
  accepted_at: Int,
  next_probe_at: Int,
) -> Result(Nil, journal.JournalError) {
  use state <- result.try(
    get_state(store, goal_id) |> result.map_error(journal.SqlError),
  )
  case state {
    Some(State(
      phase: Verifying,
      probe_index: current,
      next_probe_at: Some(due_at),
      ..,
    ))
      if current == criterion_index && accepted_at >= due_at
    -> {
      sqlight.query(
        "UPDATE goal_orchestrations SET next_probe_at = ?, updated_at = ? WHERE goal_id = ? AND phase = 'verifying' AND probe_index = ?",
        on: connection.connection(store),
        with: [
          sqlight.int(next_probe_at),
          sqlight.int(accepted_at),
          sqlight.text(goal_id),
          sqlight.int(criterion_index),
        ],
        expecting: decode.success(Nil),
      )
      |> result.map_error(journal.SqlError)
      |> result.replace(Nil)
    }
    _ -> Error(journal.SqlError(invalid_data("probe schedule is stale")))
  }
}

fn require_compensating_phase(
  store: Store,
  goal_id: String,
) -> Result(Nil, journal.JournalError) {
  use state <- result.try(
    get_state(store, goal_id) |> result.map_error(journal.SqlError),
  )
  case state {
    Some(State(phase: Compensating, ..)) -> Ok(Nil)
    _ -> Error(journal.SqlError(invalid_data("goal is not compensating")))
  }
}

fn insert_work(
  store: Store,
  goal_id: String,
  intent_id: BitArray,
  role: Role,
  sequence: Int,
  criterion_index: Option(Int),
  source_intent_id: Option(BitArray),
  inverse_args: Option(BitArray),
) -> Result(Nil, sqlight.Error) {
  sqlight.query(
    "INSERT INTO goal_work (goal_id, intent_id, role, sequence, criterion_index, source_intent_id, inverse_args) VALUES (?, ?, ?, ?, ?, ?, ?)",
    on: connection.connection(store),
    with: [
      sqlight.text(goal_id),
      sqlight.blob(intent_id),
      sqlight.text(role_name(role)),
      sqlight.int(sequence),
      optional_int(criterion_index),
      optional_blob(source_intent_id),
      optional_blob(inverse_args),
    ],
    expecting: decode.success(Nil),
  )
  |> result.replace(Nil)
}

fn next_sequence(store: Store, goal_id: String) -> Result(Int, sqlight.Error) {
  use rows <- result.try(sqlight.query(
    "SELECT COALESCE(MAX(sequence), -1) + 1 FROM goal_work WHERE goal_id = ?",
    on: connection.connection(store),
    with: [sqlight.text(goal_id)],
    expecting: decode.at([0], decode.int),
  ))
  case rows {
    [sequence] -> Ok(sequence)
    _ -> Error(invalid_data("goal work sequence returned no row"))
  }
}

fn work_select() -> String {
  "SELECT w.goal_id, w.intent_id, j.intent, w.role, w.sequence, w.criterion_index, w.source_intent_id, w.inverse_args, w.dispatch_status FROM goal_work w JOIN twrite_journal j ON j.intent_id = w.intent_id WHERE 1 = 1"
}

fn state_decoder() -> decode.Decoder(State) {
  use goal_id <- decode.subfield([0], decode.string)
  use phase <- decode.subfield([1], decode.string)
  use probe_index <- decode.subfield([2], decode.int)
  use window_started_at <- decode.subfield([3], decode.optional(decode.int))
  use next_probe_at <- decode.subfield([4], decode.optional(decode.int))
  case phase {
    "actions" ->
      decode.success(State(
        goal_id:,
        phase: Actions,
        probe_index:,
        window_started_at:,
        next_probe_at:,
      ))
    "verifying" ->
      decode.success(State(
        goal_id:,
        phase: Verifying,
        probe_index:,
        window_started_at:,
        next_probe_at:,
      ))
    "compensating" ->
      decode.success(State(
        goal_id:,
        phase: Compensating,
        probe_index:,
        window_started_at:,
        next_probe_at:,
      ))
    "finished" ->
      decode.success(State(
        goal_id:,
        phase: Finished,
        probe_index:,
        window_started_at:,
        next_probe_at:,
      ))
    _ ->
      decode.failure(
        State(
          goal_id:,
          phase: Finished,
          probe_index:,
          window_started_at:,
          next_probe_at:,
        ),
        "orchestration phase",
      )
  }
}

fn work_decoder() -> decode.Decoder(Work) {
  use goal_id <- decode.subfield([0], decode.string)
  use intent_id <- decode.subfield([1], decode.bit_array)
  use encoded_intent <- decode.subfield([2], decode.bit_array)
  use role <- decode.subfield([3], decode.string)
  use sequence <- decode.subfield([4], decode.int)
  use criterion_index <- decode.subfield([5], decode.optional(decode.int))
  use source_intent_id <- decode.subfield(
    [6],
    decode.optional(decode.bit_array),
  )
  use inverse_args <- decode.subfield([7], decode.optional(decode.bit_array))
  use dispatch_status <- decode.subfield([8], decode.string)
  case role, dispatch_status {
    "action", "pending" ->
      decode.success(Work(
        goal_id:,
        intent_id:,
        encoded_intent:,
        role: Action,
        sequence:,
        criterion_index:,
        source_intent_id:,
        inverse_args:,
        dispatch_status: Pending,
      ))
    "action", "sent" ->
      decode.success(Work(
        goal_id:,
        intent_id:,
        encoded_intent:,
        role: Action,
        sequence:,
        criterion_index:,
        source_intent_id:,
        inverse_args:,
        dispatch_status: Sent,
      ))
    "action", "failed" ->
      decode.success(Work(
        goal_id:,
        intent_id:,
        encoded_intent:,
        role: Action,
        sequence:,
        criterion_index:,
        source_intent_id:,
        inverse_args:,
        dispatch_status: Failed,
      ))
    "probe", "pending" ->
      decode.success(Work(
        goal_id:,
        intent_id:,
        encoded_intent:,
        role: Probe,
        sequence:,
        criterion_index:,
        source_intent_id:,
        inverse_args:,
        dispatch_status: Pending,
      ))
    "probe", "sent" ->
      decode.success(Work(
        goal_id:,
        intent_id:,
        encoded_intent:,
        role: Probe,
        sequence:,
        criterion_index:,
        source_intent_id:,
        inverse_args:,
        dispatch_status: Sent,
      ))
    "probe", "failed" ->
      decode.success(Work(
        goal_id:,
        intent_id:,
        encoded_intent:,
        role: Probe,
        sequence:,
        criterion_index:,
        source_intent_id:,
        inverse_args:,
        dispatch_status: Failed,
      ))
    "compensation", "pending" ->
      decode.success(Work(
        goal_id:,
        intent_id:,
        encoded_intent:,
        role: Compensation,
        sequence:,
        criterion_index:,
        source_intent_id:,
        inverse_args:,
        dispatch_status: Pending,
      ))
    "compensation", "sent" ->
      decode.success(Work(
        goal_id:,
        intent_id:,
        encoded_intent:,
        role: Compensation,
        sequence:,
        criterion_index:,
        source_intent_id:,
        inverse_args:,
        dispatch_status: Sent,
      ))
    "compensation", "failed" ->
      decode.success(Work(
        goal_id:,
        intent_id:,
        encoded_intent:,
        role: Compensation,
        sequence:,
        criterion_index:,
        source_intent_id:,
        inverse_args:,
        dispatch_status: Failed,
      ))
    _, _ ->
      decode.failure(
        Work(
          goal_id:,
          intent_id:,
          encoded_intent:,
          role: Action,
          sequence:,
          criterion_index:,
          source_intent_id:,
          inverse_args:,
          dispatch_status: Failed,
        ),
        "goal work role",
      )
  }
}

fn terminal_decoder() -> decode.Decoder(Terminal) {
  use status <- decode.subfield([0], decode.string)
  use reason <- decode.subfield([1], decode.optional(decode.string))
  decode.success(Terminal(status:, reason:))
}

fn phase_name(phase: Phase) -> String {
  case phase {
    Actions -> "actions"
    Verifying -> "verifying"
    Compensating -> "compensating"
    Finished -> "finished"
  }
}

fn role_name(role: Role) -> String {
  case role {
    Action -> "action"
    Probe -> "probe"
    Compensation -> "compensation"
  }
}

fn dispatch_status_name(status: DispatchStatus) -> String {
  case status {
    Pending -> "pending"
    Sent -> "sent"
    Failed -> "failed"
  }
}

fn optional_int(value: Option(Int)) -> sqlight.Value {
  case value {
    Some(value) -> sqlight.int(value)
    None -> sqlight.null()
  }
}

fn optional_blob(value: Option(BitArray)) -> sqlight.Value {
  case value {
    Some(value) -> sqlight.blob(value)
    None -> sqlight.null()
  }
}

fn run(
  store: Store,
  operation: fn() -> Result(Nil, journal.JournalError),
) -> Result(Nil, journal.JournalError) {
  let conn = connection.connection(store)
  use _ <- result.try(exec(conn, "BEGIN IMMEDIATE"))
  case operation() {
    Ok(Nil) -> exec(conn, "COMMIT")
    Error(error) -> {
      let _ = sqlight.exec("ROLLBACK", on: conn)
      Error(error)
    }
  }
}

fn exec(conn: Connection, sql: String) -> Result(Nil, journal.JournalError) {
  sqlight.exec(sql, on: conn) |> result.map_error(journal.SqlError)
}

fn invalid_data(message: String) -> sqlight.Error {
  sqlight.SqlightError(code: sqlight.GenericError, message:, offset: -1)
}
