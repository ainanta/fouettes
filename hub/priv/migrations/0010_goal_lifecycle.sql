-- NOTE: goal results and event bytes live in their respective authoritative tables;
-- audit gains only a nullable association for live per-goal SQL projection. Existing
-- audit rows remain valid and are matched by their canonical goal path as a fallback.
-- Goal 结果与事件字节分别保存在各自事实表；audit 仅增加可空关联以支持实时 Goal SQL 投影。
-- 既有审计行保持有效，并回退到规范 Goal 路径匹配。
ALTER TABLE goals
ADD COLUMN result BLOB CHECK(
  (finished_at IS NULL AND result IS NULL)
  OR (finished_at IS NOT NULL AND result IS NOT NULL)
);

CREATE TABLE goal_events (
  goal_id      TEXT NOT NULL REFERENCES goals(id),
  sequence     INTEGER NOT NULL CHECK(sequence > 0),
  occurred_at  TEXT NOT NULL,
  event_cbor   BLOB NOT NULL,
  PRIMARY KEY(goal_id, sequence)
) STRICT;

CREATE TRIGGER goal_events_reject_update BEFORE UPDATE ON goal_events
BEGIN
  SELECT RAISE(ABORT, 'goal events are append-only');
END;

CREATE TRIGGER goal_events_reject_delete BEFORE DELETE ON goal_events
BEGIN
  SELECT RAISE(ABORT, 'goal events are append-only');
END;

ALTER TABLE audit
ADD COLUMN goal_id TEXT REFERENCES goals(id);

CREATE INDEX audit_goal_projection ON audit(goal_id, id);
