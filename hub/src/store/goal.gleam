//// Durable goal rows, lifecycle transitions, append-only events and audit records.
//// 持久 Goal 行、生命周期迁移、只增事件与审计记录。

import cbor_gleam as cbor
import gleam/dynamic/decode
import gleam/option.{type Option, None, Some}
import gleam/result
import manifest/types.{type BudgetLimits}
import qid
import sqlight.{type Connection}
import store/audit
import store/budget as budget_store
import store/connection.{type Store}
import store/qid_versions
import store/target_lock

const hot_window_ms: Int = 604_800_000

/// Summary: one accepted goal ready for atomic insertion.
/// 可原子插入的一条已接受 Goal。
/// Invariants: id is a canonical uppercase ULID, manifest_cbor is deterministic,
/// manifest_hash is lowercase SHA-256 hex of those exact bytes, and status starts as accepted.
/// 不变量：id 为规范大写 ULID；manifest_cbor 为确定性编码；manifest_hash 是这些字节的小写
/// SHA-256 十六进制；初始 status 为 accepted。
pub type Goal {
  Goal(
    id: String,
    actor: String,
    goal_kind: String,
    target_service: String,
    target_node: String,
    manifest_cbor: BitArray,
    manifest_hash: String,
    budget: BudgetLimits,
    status: String,
    created_at: Int,
  )
}

/// Summary: current authoritative goal state used by namespace projections.
/// 命名空间投影使用的当前 Goal 事实状态。
pub type GoalState {
  GoalState(
    id: String,
    actor: String,
    goal_kind: String,
    target_service: String,
    target_node: String,
    manifest_cbor: BitArray,
    manifest_hash: String,
    status: String,
    created_at: Int,
    finished_at: Option(Int),
    result: Option(BitArray),
  )
}

/// Summary: one immutable event with its original deterministic CBOR bytes.
/// 一条不可变事件及其原始确定性 CBOR 字节。
pub type Event {
  Event(sequence: Int, occurred_at: String, encoded: BitArray)
}

/// Summary: goal persistence, transition and audit failures.
/// Goal 持久化、状态迁移与审计失败类别。
pub type GoalError {
  InvalidPath(reason: qid.PathError)
  VersionError(error: qid_versions.VersionError)
  SqlError(error: sqlight.Error)
  BudgetFailed(error: budget_store.BudgetError)
  /// Another live goal already locks an intersecting target. 另一存活 Goal 已锁定相交目标。
  TargetLocked(target: String)
  NotFound(goal_id: String)
  AlreadyFinished(goal_id: String)
}

/// Summary: inserts one goal, its target lock, first event, acceptance audit and
/// QID increments atomically. 原子插入一个 Goal、其目标锁、首条事件、接受审计与 QID 增量。
/// Errors: TargetLocked when the target intersects another live goal's lock; the
/// whole acceptance rolls back and no goal row survives. 目标与其他存活 Goal 的锁
/// 相交时返回 TargetLocked；整个接受回滚，不留任何 Goal 行。
/// Side effects: one BEGIN IMMEDIATE transaction; any failure rolls back every write.
/// 副作用：一个 BEGIN IMMEDIATE 事务；任何失败都会回滚全部写入。
pub fn record_accepted(
  store store: Store,
  goal goal: Goal,
  occurred_at occurred_at: String,
  detail detail: BitArray,
) -> Result(Nil, GoalError) {
  let path = "/goal/" <> goal.id
  use hash <- result.try(
    qid.hash_path(path) |> result.map_error(fn(reason) { InvalidPath(reason:) }),
  )
  let conn = connection.connection(store)
  use _ <- result.try(exec(conn, "BEGIN IMMEDIATE"))
  let outcome = {
    use _ <- result.try(
      qid_versions.bump_on_write_in_transaction(store:, path: "/goal/new")
      |> result.map_error(VersionError),
    )
    use _ <- result.try(insert_goal(conn, goal) |> result.map_error(SqlError))
    use _ <- result.try(
      target_lock.acquire_in_transaction(
        store:,
        goal_id: goal.id,
        service: goal.target_service,
        node: goal.target_node,
      )
      |> result.map_error(map_lock_error),
    )
    use _ <- result.try(
      budget_store.initialize_in_transaction(
        store,
        goal.id,
        goal.budget,
        goal.created_at,
      )
      |> result.map_error(BudgetFailed),
    )
    use _ <- result.try(bump(store, "/goal"))
    use path_version <- result.try(bump(store, path))
    use _ <- result.try(append_event(
      store,
      goal.id,
      "goal.accepted",
      goal.status,
      occurred_at,
      detail,
    ))
    audit.insert_for_goal(
      store:,
      entry: audit.Entry(
        occurred_at:,
        actor: goal.actor,
        action: "goal.accepted",
        path:,
        qid_path: qid.path_hash_to_signed(hash),
        qid_type: qid.Directory,
        qid_version: path_version,
        verb: None,
        args_hash: Some(audit.hash_cbor(goal.manifest_cbor)),
        result_hash: None,
        detail:,
      ),
      goal_id: goal.id,
      severity: audit.Info,
    )
    |> result.map_error(map_audit_error)
  }
  finish_transaction(conn, outcome)
}

/// Summary: appends a rejection audit without creating or modifying any goal row.
/// 追加拒绝审计，不创建或修改任何 Goal 行。
/// Side effects: one audit INSERT; the /goal/new QID is not advanced on rejection.
/// 副作用：一次审计 INSERT；拒绝时不递增 /goal/new QID。
pub fn record_rejected(
  store store: Store,
  actor actor: String,
  occurred_at occurred_at: String,
  detail detail: BitArray,
) -> Result(Nil, GoalError) {
  let path = "/goal/new"
  use hash <- result.try(
    qid.hash_path(path) |> result.map_error(fn(reason) { InvalidPath(reason:) }),
  )
  use qid_version <- result.try(
    qid_versions.current_version(store:, path:)
    |> result.map_error(VersionError),
  )
  audit.insert(
    store:,
    entry: audit.Entry(
      occurred_at:,
      actor:,
      action: "goal.rejected",
      path:,
      qid_path: qid.path_hash_to_signed(hash),
      qid_type: qid.File,
      qid_version:,
      verb: None,
      args_hash: None,
      result_hash: None,
      detail:,
    ),
  )
  |> result.map_error(SqlError)
}

/// Summary: applies one nonterminal status transition in its own transaction.
/// 在独立事务内应用一次非终态状态迁移。
/// Invariants: identical current states are idempotent; finished goals reject later transitions.
/// 不变量：相同当前状态幂等；已完结 Goal 拒绝后续迁移。
pub fn transition(
  store store: Store,
  goal_id goal_id: String,
  status status: String,
  actor actor: String,
  occurred_at occurred_at: String,
  changed_at changed_at: Int,
) -> Result(Nil, GoalError) {
  run_transaction(store, fn() {
    transition_in_transaction(
      store:,
      goal_id:,
      status:,
      actor:,
      occurred_at:,
      changed_at:,
    )
  })
}

/// Summary: applies one nonterminal status transition inside the caller's transaction.
/// 在调用方事务内应用一次非终态状态迁移。
/// Concurrency: caller must hold BEGIN IMMEDIATE. 调用方必须持有 BEGIN IMMEDIATE。
/// Side effects: an actual transition updates status, event, audit and related QIDs atomically.
/// 副作用：实际迁移原子更新状态、事件、审计及相关 QID。
pub fn transition_in_transaction(
  store store: Store,
  goal_id goal_id: String,
  status status: String,
  actor actor: String,
  occurred_at occurred_at: String,
  changed_at changed_at: Int,
) -> Result(Nil, GoalError) {
  apply_transition(store, goal_id, status, actor, occurred_at, changed_at, None)
}

/// Summary: completes one goal with its original result bytes in its own transaction.
/// 在独立事务内使用原始结果字节完结一个 Goal。
/// Invariants: an identical completion replay is idempotent; any later or conflicting
/// completion is rejected. 相同完结重放幂等；任何后续或冲突完结均被拒绝。
pub fn complete(
  store store: Store,
  goal_id goal_id: String,
  status status: String,
  result_bytes result_bytes: BitArray,
  actor actor: String,
  occurred_at occurred_at: String,
  finished_at finished_at: Int,
) -> Result(Nil, GoalError) {
  run_transaction(store, fn() {
    complete_in_transaction(
      store:,
      goal_id:,
      status:,
      result_bytes:,
      actor:,
      occurred_at:,
      finished_at:,
    )
  })
}

/// Summary: completes one goal with result bytes inside the caller's transaction.
/// 在调用方事务内使用结果字节完结一个 Goal。
/// Side effects: status, finished_at, result, event, audit and QIDs change atomically.
/// 副作用：状态、finished_at、结果、事件、审计与 QID 原子变化。
pub fn complete_in_transaction(
  store store: Store,
  goal_id goal_id: String,
  status status: String,
  result_bytes result_bytes: BitArray,
  actor actor: String,
  occurred_at occurred_at: String,
  finished_at finished_at: Int,
) -> Result(Nil, GoalError) {
  apply_transition(
    store,
    goal_id,
    status,
    actor,
    occurred_at,
    finished_at,
    Some(result_bytes),
  )
}

fn apply_transition(
  store: Store,
  goal_id: String,
  status: String,
  actor: String,
  occurred_at: String,
  changed_at: Int,
  completion: Option(BitArray),
) -> Result(Nil, GoalError) {
  use current <- result.try(load(store, goal_id))
  case current.finished_at, completion {
    Some(finished_at), Some(result_bytes)
      if current.status == status
      && current.result == Some(result_bytes)
      && finished_at == changed_at
    -> Ok(Nil)
    Some(_), _ -> Error(AlreadyFinished(goal_id:))
    None, None if current.status == status -> Ok(Nil)
    None, _ -> {
      use _ <- result.try(update_state(
        store,
        goal_id,
        status,
        changed_at,
        completion,
      ))
      // NOTE: terminal transitions release the goal's target locks in the same
      // transaction; compensation-aware release deferral belongs to the P32
      // compensation boundary. 终态迁移在同一事务内释放 Goal 目标锁；
      // 感知补偿的释放延后由 P32 补偿边界负责。
      use _ <- result.try(case completion {
        Some(_) ->
          target_lock.release_in_transaction(store:, goal_id:)
          |> result.map_error(map_lock_error)
        None -> Ok(Nil)
      })
      let path = "/goal/" <> goal_id
      use path_version <- result.try(bump(store, path))
      use _ <- result.try(bump(store, path <> "/status"))
      use _ <- result.try(case completion {
        Some(_) -> bump(store, path <> "/result")
        None -> Ok(0)
      })
      let action = case completion {
        Some(_) -> "goal.finished"
        None -> "goal.status_changed"
      }
      let detail = transition_detail(goal_id, status, changed_at, completion)
      use _ <- result.try(append_event(
        store,
        goal_id,
        action,
        status,
        occurred_at,
        detail,
      ))
      use hash <- result.try(
        qid.hash_path(path)
        |> result.map_error(fn(reason) { InvalidPath(reason:) }),
      )
      audit.insert_for_goal(
        store:,
        entry: audit.Entry(
          occurred_at:,
          actor:,
          action:,
          path:,
          qid_path: qid.path_hash_to_signed(hash),
          qid_type: qid.Directory,
          qid_version: path_version,
          verb: None,
          args_hash: None,
          result_hash: option.map(completion, audit.hash_cbor),
          detail:,
        ),
        goal_id:,
        severity: audit.Info,
      )
      |> result.map_error(map_audit_error)
    }
  }
}

/// Summary: advances QIDs when the rollback approval control becomes visible.
/// 回滚批准控制变为可见时递增其 QID。
/// Concurrency: caller must hold BEGIN IMMEDIATE. 调用方必须持有 BEGIN IMMEDIATE。
pub fn open_control_in_transaction(
  store store: Store,
  goal_id goal_id: String,
) -> Result(Nil, GoalError) {
  let path = "/goal/" <> goal_id <> "/ctl"
  use _ <- result.try(bump(store, path))
  use _ <- result.try(bump(store, path <> "/approve-rollback"))
  Ok(Nil)
}

/// Summary: returns one goal only while it belongs to the hot namespace view.
/// 仅在 Goal 属于热命名空间视图时返回它。
/// Params: now is Unix milliseconds; exactly seven days old is already cold.
/// now 为 Unix 毫秒；恰好满七天的 Goal 已转冷。
pub fn get_hot(
  store store: Store,
  goal_id goal_id: String,
  now now: Int,
) -> Result(Option(GoalState), sqlight.Error) {
  use rows <- result.try(sqlight.query(
    "SELECT id, actor, goal_kind, target_service, target_node, manifest_cbor, manifest_hash, status, created_at, finished_at, result FROM goals WHERE id = ? AND (finished_at IS NULL OR finished_at > ?)",
    on: connection.connection(store),
    with: [sqlight.text(goal_id), sqlight.int(now - hot_window_ms)],
    expecting: state_decoder(),
  ))
  case rows {
    [] -> Ok(None)
    [goal] -> Ok(Some(goal))
    _ -> Error(multiple_rows("goal primary key"))
  }
}

/// Summary: lists hot goal identifiers in stable order directly from goals.
/// 直接从 goals 表以稳定顺序列出热 Goal 标识。
pub fn list_hot_ids(
  store store: Store,
  now now: Int,
) -> Result(List(String), sqlight.Error) {
  sqlight.query(
    "SELECT id FROM goals WHERE finished_at IS NULL OR finished_at > ? ORDER BY id",
    on: connection.connection(store),
    with: [sqlight.int(now - hot_window_ms)],
    expecting: decode.at([0], decode.string),
  )
}

/// Summary: reads immutable event bytes in sequence order.
/// 按序号读取不可变事件字节。
pub fn list_events(
  store store: Store,
  goal_id goal_id: String,
) -> Result(List(Event), sqlight.Error) {
  sqlight.query(
    "SELECT sequence, occurred_at, event_cbor FROM goal_events WHERE goal_id = ? ORDER BY sequence",
    on: connection.connection(store),
    with: [sqlight.text(goal_id)],
    expecting: event_decoder(),
  )
}

fn load(store: Store, goal_id: String) -> Result(GoalState, GoalError) {
  use rows <- result.try(
    sqlight.query(
      "SELECT id, actor, goal_kind, target_service, target_node, manifest_cbor, manifest_hash, status, created_at, finished_at, result FROM goals WHERE id = ?",
      on: connection.connection(store),
      with: [sqlight.text(goal_id)],
      expecting: state_decoder(),
    )
    |> result.map_error(SqlError),
  )
  case rows {
    [goal] -> Ok(goal)
    [] -> Error(NotFound(goal_id:))
    _ -> Error(SqlError(multiple_rows("goal primary key")))
  }
}

/// Summary: reports whether one goal has reached any terminal state.
/// 报告一个 Goal 是否已进入任一终态。
/// Errors: NotFound when the authoritative goal row is absent.
/// 权威 Goal 行不存在时返回 NotFound。
pub fn is_finished(store: Store, goal_id: String) -> Result(Bool, GoalError) {
  use current <- result.try(load(store, goal_id))
  Ok(current.finished_at != None)
}

fn update_state(
  store: Store,
  goal_id: String,
  status: String,
  changed_at: Int,
  completion: Option(BitArray),
) -> Result(Nil, GoalError) {
  let conn = connection.connection(store)
  case completion {
    Some(result_bytes) ->
      sqlight.query(
        "UPDATE goals SET status = ?, finished_at = ?, result = ? WHERE id = ? AND finished_at IS NULL",
        on: conn,
        with: [
          sqlight.text(status),
          sqlight.int(changed_at),
          sqlight.blob(result_bytes),
          sqlight.text(goal_id),
        ],
        expecting: decode.success(Nil),
      )
    None ->
      sqlight.query(
        "UPDATE goals SET status = ? WHERE id = ? AND finished_at IS NULL",
        on: conn,
        with: [sqlight.text(status), sqlight.text(goal_id)],
        expecting: decode.success(Nil),
      )
  }
  |> result.map_error(SqlError)
  |> result.replace(Nil)
}

fn append_event(
  store: Store,
  goal_id: String,
  action: String,
  status: String,
  occurred_at: String,
  detail: BitArray,
) -> Result(Int, GoalError) {
  use sequence <- result.try(next_sequence(store, goal_id))
  let encoded =
    cbor.encode(
      cbor.Map([
        #(cbor.Text("action"), cbor.Text(action)),
        #(cbor.Text("detail"), cbor.Bytes(detail)),
        #(cbor.Text("goal_id"), cbor.Text(goal_id)),
        #(cbor.Text("occurred_at"), cbor.Text(occurred_at)),
        #(cbor.Text("sequence"), cbor.Uint(sequence)),
        #(cbor.Text("status"), cbor.Text(status)),
      ]),
    )
  use _ <- result.try(
    sqlight.query(
      "INSERT INTO goal_events (goal_id, sequence, occurred_at, event_cbor) VALUES (?, ?, ?, ?)",
      on: connection.connection(store),
      with: [
        sqlight.text(goal_id),
        sqlight.int(sequence),
        sqlight.text(occurred_at),
        sqlight.blob(encoded),
      ],
      expecting: decode.success(Nil),
    )
    |> result.map_error(SqlError),
  )
  use _ <- result.try(bump(store, "/goal/" <> goal_id <> "/events"))
  Ok(sequence)
}

fn next_sequence(store: Store, goal_id: String) -> Result(Int, GoalError) {
  use rows <- result.try(
    sqlight.query(
      "SELECT COALESCE(MAX(sequence), 0) + 1 FROM goal_events WHERE goal_id = ?",
      on: connection.connection(store),
      with: [sqlight.text(goal_id)],
      expecting: decode.at([0], decode.int),
    )
    |> result.map_error(SqlError),
  )
  case rows {
    [sequence] -> Ok(sequence)
    _ -> Error(SqlError(multiple_rows("event sequence")))
  }
}

fn transition_detail(
  goal_id: String,
  status: String,
  changed_at: Int,
  completion: Option(BitArray),
) -> BitArray {
  cbor.encode(
    cbor.Map([
      #(cbor.Text("finished_at"), case completion {
        Some(_) -> cbor.Uint(changed_at)
        None -> cbor.Null
      }),
      #(cbor.Text("goal_id"), cbor.Text(goal_id)),
      #(cbor.Text("status"), cbor.Text(status)),
    ]),
  )
}

fn insert_goal(conn: Connection, goal: Goal) -> Result(Nil, sqlight.Error) {
  sqlight.query(
    "INSERT INTO goals (id, actor, goal_kind, target_service, target_node, manifest_cbor, manifest_hash, status, created_at, finished_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, NULL)",
    on: conn,
    with: [
      sqlight.text(goal.id),
      sqlight.text(goal.actor),
      sqlight.text(goal.goal_kind),
      sqlight.text(goal.target_service),
      sqlight.text(goal.target_node),
      sqlight.blob(goal.manifest_cbor),
      sqlight.text(goal.manifest_hash),
      sqlight.text(goal.status),
      sqlight.int(goal.created_at),
    ],
    expecting: decode.success(Nil),
  )
  |> result.replace(Nil)
}

fn bump(store: Store, path: String) -> Result(Int, GoalError) {
  qid_versions.bump_on_write_in_transaction(store:, path:)
  |> result.map_error(VersionError)
}

fn map_lock_error(error: target_lock.LockError) -> GoalError {
  case error {
    target_lock.TargetBusy(target) -> TargetLocked(target)
    target_lock.InvalidPath(reason) -> InvalidPath(reason:)
    target_lock.AuditFailed(error) -> map_audit_error(error)
    target_lock.SqlError(error) -> SqlError(error)
  }
}

fn map_audit_error(error: audit.AuditError) -> GoalError {
  case error {
    audit.SqlError(error) -> SqlError(error)
    audit.VersionError(error) -> VersionError(error)
  }
}

fn run_transaction(
  store: Store,
  operation: fn() -> Result(Nil, GoalError),
) -> Result(Nil, GoalError) {
  let conn = connection.connection(store)
  use _ <- result.try(exec(conn, "BEGIN IMMEDIATE"))
  finish_transaction(conn, operation())
}

fn finish_transaction(
  conn: Connection,
  outcome: Result(Nil, GoalError),
) -> Result(Nil, GoalError) {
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

fn exec(conn: Connection, sql: String) -> Result(Nil, GoalError) {
  sqlight.exec(sql, on: conn) |> result.map_error(SqlError)
}

fn state_decoder() -> decode.Decoder(GoalState) {
  use id <- decode.subfield([0], decode.string)
  use actor <- decode.subfield([1], decode.string)
  use goal_kind <- decode.subfield([2], decode.string)
  use target_service <- decode.subfield([3], decode.string)
  use target_node <- decode.subfield([4], decode.string)
  use manifest_cbor <- decode.subfield([5], decode.bit_array)
  use manifest_hash <- decode.subfield([6], decode.string)
  use status <- decode.subfield([7], decode.string)
  use created_at <- decode.subfield([8], decode.int)
  use finished_at <- decode.subfield([9], decode.optional(decode.int))
  use result_bytes <- decode.subfield([10], decode.optional(decode.bit_array))
  decode.success(GoalState(
    id:,
    actor:,
    goal_kind:,
    target_service:,
    target_node:,
    manifest_cbor:,
    manifest_hash:,
    status:,
    created_at:,
    finished_at:,
    result: result_bytes,
  ))
}

fn event_decoder() -> decode.Decoder(Event) {
  use sequence <- decode.subfield([0], decode.int)
  use occurred_at <- decode.subfield([1], decode.string)
  use encoded <- decode.subfield([2], decode.bit_array)
  decode.success(Event(sequence:, occurred_at:, encoded:))
}

fn multiple_rows(source: String) -> sqlight.Error {
  sqlight.SqlightError(
    code: sqlight.GenericError,
    message: source <> " returned multiple rows",
    offset: -1,
  )
}
