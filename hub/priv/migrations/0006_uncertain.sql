-- NOTE: response terminal rows are immutable; ACK remains transient so a later
-- result or uncertain response can complete the same Intent. goal_id is copied
-- from the durable Intent for status queries, never from agent-supplied payload.
-- 响应终态行不可变；ACK 保持瞬态，使同一 Intent 后续可完成 result 或 uncertain。
-- goal_id 从持久 Intent 复制用于 status 查询，绝不取自 agent 上报载荷。
CREATE TABLE intent_responses (
  intent_id        BLOB PRIMARY KEY CHECK(length(intent_id) = 16),
  goal_id          TEXT NOT NULL,
  status           TEXT NOT NULL CHECK(status IN ('result', 'uncertain')),
  result           BLOB,
  uncertain_reason TEXT,
  received_at      INTEGER NOT NULL,
  FOREIGN KEY(intent_id) REFERENCES twrite_journal(intent_id),
  CHECK(
    (status = 'result' AND result IS NOT NULL AND uncertain_reason IS NULL)
    OR (status = 'uncertain' AND result IS NULL AND uncertain_reason IS NOT NULL
        AND length(uncertain_reason) > 0)
  )
) STRICT;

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

-- NOTE: severity follows BEAM logger ordering; emergency is the highest level.
-- Existing audit rows and ordinary inserts default to info.
-- severity 采用 BEAM logger 级别顺序，emergency 为最高级。
-- 既有审计行与普通插入默认使用 info。
ALTER TABLE audit
ADD COLUMN severity TEXT NOT NULL DEFAULT 'info'
CHECK(severity IN ('debug', 'info', 'notice', 'warning', 'error', 'critical', 'alert', 'emergency'));
