//// Goal planner admission, budget intervention and deadline expiry.
//// Goal planner 准入、预算干预与 deadline 到期处理。

import cbor
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import goal/budget
import qid
import sqlight.{type Connection}
import store/approval as approval_store
import store/audit
import store/budget as budget_store
import store/connection.{type Store}
import store/goal as goal_store

/// Summary: outcome of the Hub-internal replan admission interface.
/// Hub 内部 replan 准入接口的结果。
pub type ReplanDecision {
  ReplanAccepted(step: Int)
  ReplanRejected(reason: budget.ReplanRejection)
}

/// Summary: durable failure intervention handed to the P32 compensation boundary.
/// 交给 P32 补偿边界的持久失败干预。
pub type Intervention {
  Intervention(
    goal_id: String,
    dimension: budget.Dimension,
    compensation_required: Bool,
  )
}

/// Summary: planner, persistence, lifecycle and audit failures.
/// planner、持久化、生命周期与审计失败类别。
pub type EngineError {
  BudgetFailed(error: budget_store.BudgetError)
  GoalFailed(error: goal_store.GoalError)
  AuditFailed(error: audit.AuditError)
  InvalidPath(reason: qid.PathError)
  SqlError(error: sqlight.Error)
}

/// Summary: admits and records one internal replan using settled actions as steps.
/// 使用已结算动作作为步数，准入并记录一次内部重规划。
/// Invariants: cooldown and commit-window violations only reject the request; exhausting
/// max-replans also fails the goal and emits a compensation-required intervention.
/// 不变量：cooldown 与 commit-window 违反仅拒绝请求；max-replans 耗尽还会使 Goal 失败，
/// 并发出需要补偿的干预。
pub fn request_replan(
  store: Store,
  goal_id: String,
  actor: String,
  occurred_at: String,
  changed_at: Int,
) -> Result(ReplanDecision, EngineError) {
  run(store, fn() {
    use entry <- result.try(
      budget_store.get(store, goal_id) |> result.map_error(BudgetFailed),
    )
    use _ <- result.try(case entry.finished_at {
      Some(_) -> Error(GoalFailed(goal_store.AlreadyFinished(goal_id:)))
      None -> Ok(Nil)
    })
    case budget.is_expired(entry.ledger, changed_at) {
      True -> {
        use _ <- result.try(intervene_in_transaction(
          store,
          goal_id,
          budget.Deadline,
          actor,
          occurred_at,
          changed_at,
        ))
        Ok(ReplanRejected(reason: budget.BudgetExceeded(budget.Deadline)))
      }
      False ->
        case budget.admit_replan(entry.ledger) {
          Ok(step) -> {
            use _ <- result.try(
              budget_store.record_replan_in_transaction(store, goal_id, step)
              |> result.map_error(BudgetFailed),
            )
            Ok(ReplanAccepted(step:))
          }
          Error(reason) -> {
            use _ <- result.try(case reason {
              budget.BudgetExceeded(dimension) ->
                intervene_in_transaction(
                  store,
                  goal_id,
                  dimension,
                  actor,
                  occurred_at,
                  changed_at,
                )
              _ -> Ok(None)
            })
            Ok(ReplanRejected(reason:))
          }
        }
    }
  })
}

/// Summary: fails one live goal, closes all in-flight accounting and appends audit.
/// 完结一个存活 Goal 为失败，结算全部在途账务并追加审计。
/// Returns: None when the goal was already finished; otherwise a P32 compensation signal.
/// Goal 已完结时返回 None；否则返回 P32 补偿信号。
pub fn intervene(
  store: Store,
  goal_id: String,
  dimension: budget.Dimension,
  actor: String,
  occurred_at: String,
  changed_at: Int,
) -> Result(option.Option(Intervention), EngineError) {
  run(store, fn() {
    intervene_in_transaction(
      store,
      goal_id,
      dimension,
      actor,
      occurred_at,
      changed_at,
    )
  })
}

/// Summary: expires every due goal atomically and returns only actual interventions.
/// 原子处理所有到期 Goal，仅返回实际发生的干预。
pub fn expire(
  store: Store,
  now: Int,
  occurred_at: String,
) -> Result(List(Intervention), EngineError) {
  run(store, fn() {
    use goal_ids <- result.try(
      budget_store.list_expired(store, now) |> result.map_error(BudgetFailed),
    )
    use interventions <- result.try(
      list.try_fold(goal_ids, [], fn(acc, goal_id) {
        use intervention <- result.try(intervene_in_transaction(
          store,
          goal_id,
          budget.Deadline,
          "hub-reaper",
          occurred_at,
          now,
        ))
        Ok(case intervention {
          Some(value) -> [value, ..acc]
          None -> acc
        })
      }),
    )
    Ok(list.reverse(interventions))
  })
}

fn intervene_in_transaction(
  store: Store,
  goal_id: String,
  dimension: budget.Dimension,
  actor: String,
  occurred_at: String,
  changed_at: Int,
) -> Result(option.Option(Intervention), EngineError) {
  use entry <- result.try(
    budget_store.get(store, goal_id) |> result.map_error(BudgetFailed),
  )
  case entry.finished_at {
    Some(_) -> Ok(None)
    None -> {
      use _ <- result.try(
        budget_store.settle_all_in_transaction(store, goal_id, changed_at)
        |> result.map_error(BudgetFailed),
      )
      use _ <- result.try(
        approval_store.fail_unresolved_in_transaction(
          store,
          goal_id,
          changed_at,
        )
        |> result.map_error(SqlError),
      )
      let result_bytes =
        cbor.encode(
          cbor.Map([
            #(
              cbor.Text("dimension"),
              cbor.Text(budget.dimension_name(dimension)),
            ),
            #(cbor.Text("reason"), cbor.Text("budget_exceeded")),
          ]),
        )
      use _ <- result.try(
        goal_store.complete_in_transaction(
          store:,
          goal_id:,
          status: "failed",
          result_bytes:,
          actor:,
          occurred_at:,
          finished_at: changed_at,
        )
        |> result.map_error(GoalFailed),
      )
      use hash <- result.try(
        qid.hash_path("/goal/" <> goal_id)
        |> result.map_error(fn(reason) { InvalidPath(reason:) }),
      )
      let detail =
        cbor.encode(
          cbor.Map([
            #(cbor.Text("compensation_required"), cbor.Bool(True)),
            #(
              cbor.Text("dimension"),
              cbor.Text(budget.dimension_name(dimension)),
            ),
            #(cbor.Text("goal_id"), cbor.Text(goal_id)),
          ]),
        )
      use _ <- result.try(
        audit.insert_for_goal(
          store:,
          entry: audit.Entry(
            occurred_at:,
            actor:,
            action: "goal.budget_exceeded",
            path: "/goal/" <> goal_id,
            qid_path: qid.path_hash_to_signed(hash),
            detail:,
          ),
          goal_id:,
          severity: audit.Error,
        )
        |> result.map_error(AuditFailed),
      )
      Ok(Some(Intervention(goal_id:, dimension:, compensation_required: True)))
    }
  }
}

fn run(
  store: Store,
  operation: fn() -> Result(a, EngineError),
) -> Result(a, EngineError) {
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

fn exec(conn: Connection, sql: String) -> Result(Nil, EngineError) {
  sqlight.exec(sql, on: conn) |> result.map_error(SqlError)
}
