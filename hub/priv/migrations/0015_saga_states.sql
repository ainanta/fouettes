-- NOTE: this empty table reserves durable saga state only; no orchestration API or writer exists.
-- Status remains opaque until the multi-node saga contract defines its closed state machine.
-- 此空表仅预留持久 saga 状态；不存在任何编排 API 或写入方。
-- 多节点 saga 契约定义封闭状态机前，status 保持不透明。
CREATE TABLE saga_states (
  goal_id    TEXT PRIMARY KEY,
  step       INTEGER NOT NULL CHECK(step >= 0),
  status     TEXT NOT NULL CHECK(length(status) > 0),
  updated_at INTEGER NOT NULL CHECK(updated_at >= 0),
  FOREIGN KEY(goal_id) REFERENCES goals(id)
) STRICT;
