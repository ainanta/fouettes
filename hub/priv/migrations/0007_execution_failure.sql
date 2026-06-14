-- NOTE: definitive execution failure is a terminal response distinct from success
-- and uncertainty; existing result and uncertain rows are copied without modification.
-- 确定的执行失败是独立于成功与不确定态的终态响应；既有 result 与 uncertain 行原样迁移。
DROP TRIGGER IF EXISTS intent_responses_reject_update;
DROP TRIGGER IF EXISTS intent_responses_reject_delete;
DROP INDEX IF EXISTS intent_responses_goal_uncertain;
ALTER TABLE intent_responses RENAME TO intent_responses_v6;

CREATE TABLE intent_responses (
  intent_id        BLOB PRIMARY KEY CHECK(length(intent_id) = 16),
  goal_id          TEXT NOT NULL,
  status           TEXT NOT NULL CHECK(status IN ('result', 'failure', 'uncertain')),
  result           BLOB,
  uncertain_reason TEXT,
  received_at      INTEGER NOT NULL,
  FOREIGN KEY(intent_id) REFERENCES twrite_journal(intent_id),
  CHECK(
    (status = 'result' AND result IS NOT NULL AND uncertain_reason IS NULL)
    OR (status IN ('failure', 'uncertain') AND result IS NULL
        AND uncertain_reason IS NOT NULL AND length(uncertain_reason) > 0)
  )
) STRICT;

INSERT INTO intent_responses
  (intent_id, goal_id, status, result, uncertain_reason, received_at)
SELECT intent_id, goal_id, status, result, uncertain_reason, received_at
FROM intent_responses_v6;
DROP TABLE intent_responses_v6;

CREATE INDEX intent_responses_goal_uncertain
ON intent_responses(goal_id, status, intent_id);

CREATE TRIGGER intent_responses_reject_update BEFORE UPDATE ON intent_responses
BEGIN
  SELECT RAISE(ABORT, 'intent responses are immutable');
END;

CREATE TRIGGER intent_responses_reject_delete BEFORE DELETE ON intent_responses
BEGIN
  SELECT RAISE(ABORT, 'intent responses are immutable');
END;
