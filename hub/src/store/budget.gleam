//// Durable goal budget ledgers and per-Intent reserve/settle records.
//// 持久 Goal 预算账本与逐 Intent 预扣、结算记录。

import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import goal/budget
import intent
import manifest/types.{BudgetLimits, Duration}
import sqlight.{type Connection}
import store/connection.{type Store}

/// Summary: one budget ledger joined with its authoritative goal completion state.
/// 一个预算账本及其权威 Goal 完结状态。
pub type Entry {
  Entry(ledger: budget.Ledger, finished_at: Option(Int))
}

/// Summary: one durable Intent reservation and its idempotent settlement state.
/// 一条持久 Intent 预扣及其幂等结算状态。
pub type Reservation {
  Reservation(
    intent_id: BitArray,
    goal_id: String,
    kind: budget.ReservationKind,
    settlement: Option(budget.Settlement),
    settled_at: Option(Int),
  )
}

/// Summary: budget persistence and admission failures.
/// 预算持久化与准入失败类别。
pub type BudgetError {
  SqlError(error: sqlight.Error)
  NotFound(goal_id: String)
  AlreadyFinished(goal_id: String)
  LimitExceeded(dimension: budget.Dimension)
  ReservationNotFound(intent_id: BitArray)
}

/// Summary: initializes one goal's narrowed limits inside the acceptance transaction.
/// 在 Goal 接受事务内初始化收窄后的限额。
/// Concurrency: caller must hold BEGIN IMMEDIATE. 调用方必须持有 BEGIN IMMEDIATE。
pub fn initialize_in_transaction(
  store: Store,
  goal_id: String,
  limits: types.BudgetLimits,
  created_at: Int,
) -> Result(Nil, BudgetError) {
  let types.Duration(milliseconds: deadline_ms) = limits.deadline
  sqlight.query(
    "INSERT INTO goal_budgets (goal_id, max_actions, max_replans, deadline_ms, deadline_at, replan_cooldown, plan_commit_window) VALUES (?, ?, ?, ?, ?, ?, ?)",
    on: connection.connection(store),
    with: [
      sqlight.text(goal_id),
      sqlight.int(limits.max_actions),
      sqlight.int(limits.max_replans),
      sqlight.int(deadline_ms),
      sqlight.int(created_at + deadline_ms),
      sqlight.int(limits.replan_cooldown),
      sqlight.int(limits.plan_commit_window),
    ],
    expecting: decode.success(Nil),
  )
  |> result.map_error(SqlError)
  |> result.replace(Nil)
}

/// Summary: records the bounded compensation-only deadline inside the intervention transaction.
/// 在干预事务内记录有界补偿专用 deadline。
/// Invariants: the original Goal deadline and deadline_ms remain unchanged.
/// 原 Goal deadline 与 deadline_ms 保持不变。
pub fn set_compensation_deadline_in_transaction(
  store: Store,
  goal_id: String,
  deadline_at: Int,
) -> Result(Nil, BudgetError) {
  sqlight.query(
    "UPDATE goal_budgets SET compensation_deadline_at = ? WHERE goal_id = ? AND compensation_deadline_at IS NULL",
    on: connection.connection(store),
    with: [sqlight.int(deadline_at), sqlight.text(goal_id)],
    expecting: decode.success(Nil),
  )
  |> result.map_error(SqlError)
  |> result.replace(Nil)
}

/// Summary: loads one ledger without retaining a cached copy.
/// 读取一个账本，不保留缓存副本。
pub fn get(store: Store, goal_id: String) -> Result(Entry, BudgetError) {
  use rows <- result.try(
    sqlight.query(
      "SELECT b.goal_id, b.max_actions, b.max_replans, b.deadline_ms, COALESCE(b.compensation_deadline_at, b.deadline_at), b.replan_cooldown, b.plan_commit_window, b.actions_reserved, b.actions_settled, b.compensation_reserved, b.compensation_settled, b.replans_used, b.last_replan_step, b.plan_started_step, g.finished_at FROM goal_budgets b JOIN goals g ON g.id = b.goal_id WHERE b.goal_id = ?",
      on: connection.connection(store),
      with: [sqlight.text(goal_id)],
      expecting: entry_decoder(),
    )
    |> result.map_error(SqlError),
  )
  case rows {
    [entry] -> Ok(entry)
    [] -> Error(NotFound(goal_id:))
    _ -> Error(SqlError(multiple_rows("goal budget primary key")))
  }
}

/// Summary: checks capacity and reserves exactly one action inside the journal transaction.
/// 在 journal 事务内检查容量并恰好预扣一步。
/// Invariants: standalone Intents with an empty goal_id are unchanged; goal-bearing
/// Intents require a live ledger and leave no reservation when any write fails.
/// 不变量：goal_id 为空的独立 Intent 保持原语义；携带 Goal 的 Intent 必须有未完结账本，
/// 任一写入失败都不留下预扣。
pub fn reserve_in_transaction(
  store: Store,
  work_order: intent.Intent,
  accepted_at: Int,
) -> Result(Nil, BudgetError) {
  reserve_kind_in_transaction(store, work_order, accepted_at, budget.Action)
}

/// Summary: reserves one bounded compensation independently of ordinary actions.
/// 独立于普通动作，为有界补偿预扣一步。
/// Concurrency: caller must hold BEGIN IMMEDIATE. 调用方必须持有 BEGIN IMMEDIATE。
pub fn reserve_compensation_in_transaction(
  store: Store,
  work_order: intent.Intent,
  accepted_at: Int,
) -> Result(Nil, BudgetError) {
  reserve_kind_in_transaction(
    store,
    work_order,
    accepted_at,
    budget.Compensation,
  )
}

fn reserve_kind_in_transaction(
  store: Store,
  work_order: intent.Intent,
  accepted_at: Int,
  kind: budget.ReservationKind,
) -> Result(Nil, BudgetError) {
  case work_order.goal_id {
    "" -> Ok(Nil)
    goal_id -> {
      use entry <- result.try(get(store, goal_id))
      use _ <- result.try(case entry.finished_at {
        Some(_) -> Error(AlreadyFinished(goal_id:))
        None -> Ok(Nil)
      })
      use _ <- result.try(case budget.is_expired(entry.ledger, accepted_at) {
        True -> Error(LimitExceeded(budget.Deadline))
        False -> Ok(Nil)
      })
      use _ <- result.try(case kind {
        budget.Action ->
          budget.admit_action(entry.ledger)
          |> result.map_error(LimitExceeded)
        budget.Compensation ->
          budget.admit_compensation(entry.ledger)
          |> result.map_error(LimitExceeded)
      })
      use _ <- result.try(reserve_count(store, goal_id, kind))
      sqlight.query(
        "INSERT INTO goal_budget_reservations (intent_id, goal_id, kind) VALUES (?, ?, ?)",
        on: connection.connection(store),
        with: [
          sqlight.blob(work_order.intent_id),
          sqlight.text(goal_id),
          sqlight.text(reservation_kind_name(kind)),
        ],
        expecting: decode.success(Nil),
      )
      |> result.map_error(SqlError)
      |> result.replace(Nil)
    }
  }
}

fn reserve_count(
  store: Store,
  goal_id: String,
  kind: budget.ReservationKind,
) -> Result(Nil, BudgetError) {
  let sql = case kind {
    budget.Action ->
      "UPDATE goal_budgets SET actions_reserved = actions_reserved + 1 WHERE goal_id = ?"
    budget.Compensation ->
      "UPDATE goal_budgets SET compensation_reserved = compensation_reserved + 1 WHERE goal_id = ?"
  }
  sqlight.query(
    sql,
    on: connection.connection(store),
    with: [sqlight.text(goal_id)],
    expecting: decode.success(Nil),
  )
  |> result.map_error(SqlError)
  |> result.replace(Nil)
}

/// Summary: settles one reservation idempotently in its own transaction.
/// 在独立事务内幂等结算一条预扣。
/// Returns: True only for an in-flight to terminal accounting transition.
/// 仅实际发生在途到终态的记账迁移时返回 True。
pub fn settle(
  store: Store,
  intent_id: BitArray,
  goal_id: String,
  settlement: budget.Settlement,
  settled_at: Int,
) -> Result(Bool, BudgetError) {
  run(store, fn() {
    settle_in_transaction(store, intent_id, goal_id, settlement, settled_at)
  })
}

/// Summary: settles one reservation idempotently inside the caller's transaction.
/// 在调用方事务内幂等结算一条预扣。
/// Invariants: failures consume the reserved action; duplicate or late terminal
/// responses never change either counter twice.
/// 不变量：失败也消耗预扣动作；重复或迟到终态响应绝不重复改变计数。
pub fn settle_in_transaction(
  store: Store,
  intent_id: BitArray,
  goal_id: String,
  settlement: budget.Settlement,
  settled_at: Int,
) -> Result(Bool, BudgetError) {
  case goal_id {
    "" -> Ok(False)
    _ -> {
      use reservation <- result.try(get_reservation(store, intent_id))
      case reservation.goal_id == goal_id, reservation.settled_at {
        False, _ -> Error(ReservationNotFound(intent_id:))
        True, Some(_) -> Ok(False)
        True, None -> {
          let conn = connection.connection(store)
          use _ <- result.try(
            sqlight.query(
              "UPDATE goal_budget_reservations SET settlement = ?, settled_at = ? WHERE intent_id = ? AND settlement = 'in_flight'",
              on: conn,
              with: [
                sqlight.text(budget.settlement_name(settlement)),
                sqlight.int(settled_at),
                sqlight.blob(intent_id),
              ],
              expecting: decode.success(Nil),
            )
            |> result.map_error(SqlError),
          )
          settle_count(store, goal_id, reservation.kind)
        }
      }
    }
  }
}

fn settle_count(
  store: Store,
  goal_id: String,
  kind: budget.ReservationKind,
) -> Result(Bool, BudgetError) {
  let sql = case kind {
    budget.Action ->
      "UPDATE goal_budgets SET actions_reserved = actions_reserved - 1, actions_settled = actions_settled + 1 WHERE goal_id = ? AND actions_reserved > 0"
    budget.Compensation ->
      "UPDATE goal_budgets SET compensation_reserved = compensation_reserved - 1, compensation_settled = compensation_settled + 1 WHERE goal_id = ? AND compensation_reserved > 0"
  }
  sqlight.query(
    sql,
    on: connection.connection(store),
    with: [sqlight.text(goal_id)],
    expecting: decode.success(Nil),
  )
  |> result.map_error(SqlError)
  |> result.replace(True)
}

/// Summary: returns one reservation for accounting verification.
/// 返回一条预扣供账务核验。
pub fn get_reservation(
  store: Store,
  intent_id: BitArray,
) -> Result(Reservation, BudgetError) {
  use rows <- result.try(
    sqlight.query(
      "SELECT intent_id, goal_id, kind, settlement, settled_at FROM goal_budget_reservations WHERE intent_id = ?",
      on: connection.connection(store),
      with: [sqlight.blob(intent_id)],
      expecting: raw_reservation_decoder(),
    )
    |> result.map_error(SqlError),
  )
  case rows {
    [raw] -> decode_reservation(raw)
    [] -> Error(ReservationNotFound(intent_id:))
    _ -> Error(SqlError(multiple_rows("reservation primary key")))
  }
}

/// Summary: records an accepted replan at the settled-action step inside a transaction.
/// 在事务内按已结算动作步记录一次已接受重规划。
pub fn record_replan_in_transaction(
  store: Store,
  goal_id: String,
  step: Int,
) -> Result(Nil, BudgetError) {
  sqlight.query(
    "UPDATE goal_budgets SET replans_used = replans_used + 1, last_replan_step = ?, plan_started_step = ? WHERE goal_id = ?",
    on: connection.connection(store),
    with: [sqlight.int(step), sqlight.int(step), sqlight.text(goal_id)],
    expecting: decode.success(Nil),
  )
  |> result.map_error(SqlError)
  |> result.replace(Nil)
}

/// Summary: lists unfinished goals whose deadline has arrived in stable order.
/// 以稳定顺序列出 deadline 已到的未完结 Goal。
pub fn list_expired(
  store: Store,
  now: Int,
) -> Result(List(String), BudgetError) {
  sqlight.query(
    "SELECT b.goal_id FROM goal_budgets b JOIN goals g ON g.id = b.goal_id WHERE g.finished_at IS NULL AND COALESCE(b.compensation_deadline_at, b.deadline_at) <= ? ORDER BY b.goal_id",
    on: connection.connection(store),
    with: [sqlight.int(now)],
    expecting: decode.at([0], decode.string),
  )
  |> result.map_error(SqlError)
}

/// Summary: settles every outstanding reservation as intervened and returns its count.
/// 将所有在途预扣按干预结算并返回数量。
/// Concurrency: caller must hold BEGIN IMMEDIATE. 调用方必须持有 BEGIN IMMEDIATE。
pub fn settle_all_in_transaction(
  store: Store,
  goal_id: String,
  settled_at: Int,
) -> Result(Int, BudgetError) {
  use intent_ids <- result.try(
    sqlight.query(
      "SELECT intent_id FROM goal_budget_reservations WHERE goal_id = ? AND settlement = 'in_flight' ORDER BY intent_id",
      on: connection.connection(store),
      with: [sqlight.text(goal_id)],
      expecting: decode.at([0], decode.bit_array),
    )
    |> result.map_error(SqlError),
  )
  list.try_fold(intent_ids, 0, fn(count, intent_id) {
    use _ <- result.try(settle_in_transaction(
      store,
      intent_id,
      goal_id,
      budget.Intervened,
      settled_at,
    ))
    Ok(count + 1)
  })
}

type RawReservation {
  RawReservation(
    intent_id: BitArray,
    goal_id: String,
    kind: String,
    settlement: String,
    settled_at: Option(Int),
  )
}

fn decode_reservation(raw: RawReservation) -> Result(Reservation, BudgetError) {
  use settlement <- result.try(case raw.settlement {
    "in_flight" -> Ok(None)
    "result" -> Ok(Some(budget.Result))
    "failure" -> Ok(Some(budget.Failure))
    "uncertain" -> Ok(Some(budget.Uncertain))
    "rejected" -> Ok(Some(budget.Rejected))
    "dispatch_failed" -> Ok(Some(budget.DispatchFailed))
    "intervened" -> Ok(Some(budget.Intervened))
    _ -> Error(SqlError(invalid_data("unknown reservation settlement")))
  })
  use kind <- result.try(case raw.kind {
    "action" -> Ok(budget.Action)
    "compensation" -> Ok(budget.Compensation)
    _ -> Error(SqlError(invalid_data("unknown reservation kind")))
  })
  Ok(Reservation(
    intent_id: raw.intent_id,
    goal_id: raw.goal_id,
    kind:,
    settlement:,
    settled_at: raw.settled_at,
  ))
}

fn entry_decoder() -> decode.Decoder(Entry) {
  use goal_id <- decode.subfield([0], decode.string)
  use max_actions <- decode.subfield([1], decode.int)
  use max_replans <- decode.subfield([2], decode.int)
  use deadline_ms <- decode.subfield([3], decode.int)
  use deadline_at <- decode.subfield([4], decode.int)
  use replan_cooldown <- decode.subfield([5], decode.int)
  use plan_commit_window <- decode.subfield([6], decode.int)
  use actions_reserved <- decode.subfield([7], decode.int)
  use actions_settled <- decode.subfield([8], decode.int)
  use compensation_reserved <- decode.subfield([9], decode.int)
  use compensation_settled <- decode.subfield([10], decode.int)
  use replans_used <- decode.subfield([11], decode.int)
  use last_replan_step <- decode.subfield([12], decode.int)
  use plan_started_step <- decode.subfield([13], decode.int)
  use finished_at <- decode.subfield([14], decode.optional(decode.int))
  decode.success(Entry(
    ledger: budget.Ledger(
      goal_id:,
      limits: BudgetLimits(
        max_actions:,
        max_replans:,
        deadline: Duration(milliseconds: deadline_ms),
        replan_cooldown:,
        plan_commit_window:,
      ),
      deadline_at:,
      actions_reserved:,
      actions_settled:,
      compensation_reserved:,
      compensation_settled:,
      replans_used:,
      last_replan_step:,
      plan_started_step:,
    ),
    finished_at:,
  ))
}

fn raw_reservation_decoder() -> decode.Decoder(RawReservation) {
  use intent_id <- decode.subfield([0], decode.bit_array)
  use goal_id <- decode.subfield([1], decode.string)
  use kind <- decode.subfield([2], decode.string)
  use settlement <- decode.subfield([3], decode.string)
  use settled_at <- decode.subfield([4], decode.optional(decode.int))
  decode.success(RawReservation(
    intent_id:,
    goal_id:,
    kind:,
    settlement:,
    settled_at:,
  ))
}

fn reservation_kind_name(kind: budget.ReservationKind) -> String {
  case kind {
    budget.Action -> "action"
    budget.Compensation -> "compensation"
  }
}

fn run(
  store: Store,
  operation: fn() -> Result(a, BudgetError),
) -> Result(a, BudgetError) {
  let conn = connection.connection(store)
  use _ <- result.try(exec(conn, "BEGIN IMMEDIATE"))
  case operation() {
    Ok(value) ->
      case exec(conn, "COMMIT") {
        Ok(Nil) -> Ok(value)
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

fn exec(conn: Connection, sql: String) -> Result(Nil, BudgetError) {
  sqlight.exec(sql, on: conn) |> result.map_error(SqlError)
}

fn multiple_rows(source: String) -> sqlight.Error {
  sqlight.SqlightError(
    code: sqlight.GenericError,
    message: source <> " returned multiple rows",
    offset: -1,
  )
}

fn invalid_data(message: String) -> sqlight.Error {
  sqlight.SqlightError(code: sqlight.GenericError, message:, offset: -1)
}
