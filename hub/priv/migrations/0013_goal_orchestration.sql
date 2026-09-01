-- NOTE: orchestration state is mutable goal bookkeeping; Intent journals and responses stay append-only.
-- Probe and compensation cursors recover from durable rows instead of wall-clock callbacks.
-- 编排状态是可变 Goal 台账；Intent journal 与响应仍保持只增。
-- probe 与补偿游标从持久行恢复，不依赖墙钟回调。
CREATE TABLE goal_orchestrations (
  goal_id          TEXT PRIMARY KEY,
  phase            TEXT NOT NULL CHECK(phase IN ('actions', 'verifying', 'compensating', 'finished')),
  probe_index      INTEGER NOT NULL DEFAULT 0 CHECK(probe_index >= 0),
  window_started_at INTEGER CHECK(window_started_at >= 0),
  next_probe_at    INTEGER CHECK(next_probe_at >= 0),
  updated_at       INTEGER NOT NULL CHECK(updated_at >= 0),
  FOREIGN KEY(goal_id) REFERENCES goals(id),
  CHECK(
    (phase = 'verifying' AND window_started_at IS NOT NULL AND next_probe_at IS NOT NULL)
    OR (phase <> 'verifying' AND window_started_at IS NULL AND next_probe_at IS NULL)
  )
) STRICT;

-- NOTE: sequence orders every internally dispatched work item within one goal.
-- inverse_args is accepted only from the Hub-internal action boundary; data rollback
-- still requires the compiled reconciliation and approval path on the node.
-- sequence 为一个 Goal 内所有内部派发工作提供顺序。
-- inverse_args 只由 Hub 内部动作边界受理；数据回滚仍须经过节点内置对账与批准路径。
CREATE TABLE goal_work (
  goal_id          TEXT NOT NULL,
  intent_id        BLOB PRIMARY KEY CHECK(length(intent_id) = 16),
  role             TEXT NOT NULL CHECK(role IN ('action', 'probe', 'compensation')),
  sequence         INTEGER NOT NULL CHECK(sequence >= 0),
  criterion_index  INTEGER CHECK(criterion_index >= 0),
  source_intent_id BLOB CHECK(length(source_intent_id) = 16),
  inverse_args     BLOB,
  dispatch_status  TEXT NOT NULL DEFAULT 'pending' CHECK(dispatch_status IN ('pending', 'sent', 'failed')),
  dispatched_at    INTEGER CHECK(dispatched_at >= 0),
  FOREIGN KEY(goal_id) REFERENCES goals(id),
  FOREIGN KEY(intent_id) REFERENCES twrite_journal(intent_id),
  FOREIGN KEY(source_intent_id) REFERENCES twrite_journal(intent_id),
  UNIQUE(goal_id, sequence),
  CHECK(
    (role = 'probe' AND criterion_index IS NOT NULL AND source_intent_id IS NULL AND inverse_args IS NULL)
    OR (role = 'action' AND criterion_index IS NULL AND source_intent_id IS NULL AND inverse_args IS NOT NULL)
    OR (role = 'compensation' AND criterion_index IS NULL AND source_intent_id IS NOT NULL AND inverse_args IS NULL)
  ),
  CHECK(
    (dispatch_status = 'pending' AND dispatched_at IS NULL)
    OR (dispatch_status <> 'pending' AND dispatched_at IS NOT NULL)
  )
) STRICT;

CREATE INDEX goal_work_role_sequence
ON goal_work(goal_id, role, sequence);

CREATE INDEX goal_work_probe_criterion
ON goal_work(goal_id, criterion_index, sequence);

CREATE INDEX goal_work_compensation_source
ON goal_work(source_intent_id, sequence);
