-- NOTE: action reservations are durable per Intent and settle idempotently; the
-- in-flight count plus settled count is the cumulative reserved total. Replan steps
-- use settled actions, with the initial plan anchored at step zero.
-- 每个 Intent 的预扣持久且幂等结算；在途数加已结算数等于累计预扣。
-- 重规划步数使用已结算动作，初始计划锚定第零步。
CREATE TABLE goal_budgets (
  goal_id             TEXT PRIMARY KEY REFERENCES goals(id),
  max_actions         INTEGER NOT NULL CHECK(max_actions > 0),
  max_replans         INTEGER NOT NULL CHECK(max_replans >= 0),
  deadline_ms         INTEGER NOT NULL CHECK(deadline_ms > 0),
  deadline_at         INTEGER NOT NULL CHECK(deadline_at >= 0),
  replan_cooldown     INTEGER NOT NULL CHECK(replan_cooldown >= 0),
  plan_commit_window  INTEGER NOT NULL CHECK(plan_commit_window >= 0),
  actions_reserved    INTEGER NOT NULL DEFAULT 0 CHECK(actions_reserved >= 0),
  actions_settled     INTEGER NOT NULL DEFAULT 0 CHECK(actions_settled >= 0),
  replans_used        INTEGER NOT NULL DEFAULT 0 CHECK(replans_used >= 0),
  last_replan_step    INTEGER NOT NULL DEFAULT 0 CHECK(last_replan_step >= 0),
  plan_started_step   INTEGER NOT NULL DEFAULT 0 CHECK(plan_started_step >= 0),
  CHECK(actions_reserved + actions_settled <= max_actions),
  CHECK(replans_used <= max_replans)
) STRICT;

CREATE TABLE goal_budget_reservations (
  intent_id   BLOB PRIMARY KEY REFERENCES twrite_journal(intent_id),
  goal_id     TEXT NOT NULL REFERENCES goals(id),
  settlement  TEXT NOT NULL DEFAULT 'in_flight' CHECK(settlement IN (
    'in_flight', 'result', 'failure', 'uncertain', 'rejected',
    'dispatch_failed', 'intervened'
  )),
  settled_at  INTEGER CHECK(settled_at >= 0),
  CHECK(
    (settlement = 'in_flight' AND settled_at IS NULL)
    OR (settlement <> 'in_flight' AND settled_at IS NOT NULL)
  )
) STRICT;

CREATE INDEX goal_budget_in_flight
ON goal_budget_reservations(goal_id, settlement, intent_id);
