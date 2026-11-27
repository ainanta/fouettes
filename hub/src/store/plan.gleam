//// Durable server-side Goal plan copied before the first ordinary action dispatch.
//// 首次普通动作派发前复制的持久服务端 Goal 计划。

import gleam/dynamic/decode
import gleam/result
import goal/planner
import sqlight.{type Connection}
import store/connection.{type Store}

/// Summary: persists one immutable plan and its actions-phase cursor atomically.
/// 原子持久化一个不可变计划及其动作阶段游标。
/// Side effects: one BEGIN IMMEDIATE transaction; all actions roll back together.
/// 一个 BEGIN IMMEDIATE 事务；全部动作共同回滚。
pub fn initialize(
  store: Store,
  goal_id: String,
  actions: List(planner.Action),
  now: Int,
) -> Result(Nil, sqlight.Error) {
  let conn = connection.connection(store)
  use _ <- result.try(exec(conn, "BEGIN IMMEDIATE"))
  let outcome = {
    use _ <- result.try(
      sqlight.query(
        "INSERT INTO goal_orchestrations (goal_id, phase, probe_index, updated_at) VALUES (?, 'actions', 0, ?)",
        on: conn,
        with: [sqlight.text(goal_id), sqlight.int(now)],
        expecting: decode.success(Nil),
      )
      |> result.replace(Nil),
    )
    insert_actions(conn, goal_id, actions, 0)
  }
  case outcome {
    Ok(Nil) -> exec(conn, "COMMIT")
    Error(error) -> {
      let _ = sqlight.exec("ROLLBACK", on: conn)
      Error(error)
    }
  }
}

/// Summary: loads the remaining immutable action source in stable sequence order.
/// 按稳定序号加载不可变剩余动作来源。
pub fn list_actions(
  store: Store,
  goal_id: String,
) -> Result(List(planner.Action), sqlight.Error) {
  sqlight.query(
    "SELECT verb, args, inverse_args FROM goal_plan_actions WHERE goal_id = ? ORDER BY sequence",
    on: connection.connection(store),
    with: [sqlight.text(goal_id)],
    expecting: action_decoder(),
  )
}

fn insert_actions(
  conn: Connection,
  goal_id: String,
  actions: List(planner.Action),
  sequence: Int,
) -> Result(Nil, sqlight.Error) {
  case actions {
    [] -> Ok(Nil)
    [planner.Action(verb:, args:, inverse_args:), ..rest] -> {
      use _ <- result.try(
        sqlight.query(
          "INSERT INTO goal_plan_actions (goal_id, sequence, verb, args, inverse_args) VALUES (?, ?, ?, ?, ?)",
          on: conn,
          with: [
            sqlight.text(goal_id),
            sqlight.int(sequence),
            sqlight.text(verb),
            sqlight.blob(args),
            sqlight.blob(inverse_args),
          ],
          expecting: decode.success(Nil),
        )
        |> result.replace(Nil),
      )
      insert_actions(conn, goal_id, rest, sequence + 1)
    }
  }
}

fn action_decoder() -> decode.Decoder(planner.Action) {
  use verb <- decode.subfield([0], decode.string)
  use args <- decode.subfield([1], decode.bit_array)
  use inverse_args <- decode.subfield([2], decode.bit_array)
  decode.success(planner.Action(verb:, args:, inverse_args:))
}

fn exec(conn: Connection, sql: String) -> Result(Nil, sqlight.Error) {
  sqlight.exec(sql, on: conn)
}
