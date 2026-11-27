-- NOTE: server-side M0 plans are copied to durable rows before the first dispatch;
-- later configuration changes cannot rewrite an accepted goal's remaining work.
-- 服务端 M0 计划在首次派发前复制为持久行；后续配置变化不得改写已接受 Goal 的剩余工作。
CREATE TABLE goal_plan_actions (
  goal_id     TEXT NOT NULL,
  sequence    INTEGER NOT NULL CHECK(sequence >= 0),
  verb        TEXT NOT NULL CHECK(length(verb) > 0),
  args        BLOB NOT NULL,
  inverse_args BLOB NOT NULL,
  PRIMARY KEY(goal_id, sequence),
  FOREIGN KEY(goal_id) REFERENCES goals(id)
) STRICT;

-- NOTE: a successful data response may name exactly one canonical Agent snapshot;
-- the immutable result bytes remain unchanged and continue to use the result column.
-- 成功数据响应可命名一个规范 Agent 快照；不可变结果字节保持原样并继续使用 result 列。
ALTER TABLE intent_responses
ADD COLUMN snapshot_id TEXT CHECK(snapshot_id IS NULL OR length(snapshot_id) = 26);

-- NOTE: deadline-triggered compensation needs a fresh bounded window; the original
-- Goal deadline remains immutable and the effective deadline uses this column only when set.
-- deadline 触发的补偿需要有界新窗口；原 Goal deadline 保持不变，仅在此列有值时使用它。
ALTER TABLE goal_budgets
ADD COLUMN compensation_deadline_at INTEGER CHECK(compensation_deadline_at IS NULL OR compensation_deadline_at >= 0);
