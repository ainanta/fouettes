-- NOTE: approval state is mutable goal bookkeeping; audit and Intent journals remain append-only.
-- One goal has at most one automatic gate; only its latest approved continuation may reopen it.
-- 批准状态是可变 goal 台账；审计与 Intent journal 仍保持只增。
-- 一个 goal 至多有一个自动闸门；仅最新已批准 continuation 可因新写入重开它。
CREATE TABLE goal_approvals (
  goal_id                TEXT PRIMARY KEY,
  original_intent_id     BLOB NOT NULL UNIQUE CHECK(length(original_intent_id) = 16),
  continuation_intent_id BLOB UNIQUE CHECK(length(continuation_intent_id) = 16),
  status                 TEXT NOT NULL CHECK(status IN ('awaiting-approval', 'approved', 'failed-unresolved', 'completed')),
  deadline               INTEGER NOT NULL CHECK(deadline >= 0),
  updated_at             INTEGER NOT NULL CHECK(updated_at >= 0),
  FOREIGN KEY(original_intent_id) REFERENCES twrite_journal(intent_id),
  FOREIGN KEY(continuation_intent_id) REFERENCES twrite_journal(intent_id),
  CHECK(
    (status = 'awaiting-approval' AND continuation_intent_id IS NULL)
    OR (status IN ('approved', 'completed') AND continuation_intent_id IS NOT NULL)
    OR status = 'failed-unresolved'
  )
) STRICT;

CREATE INDEX goal_approvals_deadline
ON goal_approvals(status, deadline);
