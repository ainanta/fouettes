//// Shared fixtures that keep goal-bearing protocol tests backed by durable goals.
//// 为携带 Goal 的协议测试提供持久 Goal 支撑夹具。

import gleam/option
import store/connection
import store/goal

/// Summary: inserts one canonical unfinished test goal unless it already exists.
/// 若规范测试 Goal 尚不存在，则插入一条未完结记录。
pub fn ensure(store: connection.Store, goal_id: String) -> Nil {
  let assert Ok(existing) = goal.get_hot(store:, goal_id:, now: 0)
  case existing {
    option.Some(_) -> Nil
    option.None -> {
      let assert Ok(Nil) =
        goal.record_accepted(
          store:,
          goal: goal.Goal(
            id: goal_id,
            actor: "operations-key",
            goal_kind: "deploy",
            target_service: "web",
            target_node: "web",
            manifest_cbor: <<0xa0>>,
            manifest_hash: "0000000000000000000000000000000000000000000000000000000000000000",
            status: "accepted",
            created_at: 0,
          ),
          occurred_at: "2026-11-19T00:00:00.000Z",
          detail: <<0xa0>>,
        )
      Nil
    }
  }
}
