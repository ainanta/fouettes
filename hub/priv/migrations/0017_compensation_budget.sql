-- NOTE: compensation has a separate bounded ledger; existing rows are classified
-- through their durable work role before counters are split. 补偿使用独立有界账本；
-- 既有行先按持久工作角色分类，再拆分计数。
ALTER TABLE goal_budgets
  ADD COLUMN compensation_reserved INTEGER NOT NULL DEFAULT 0
  CHECK(compensation_reserved >= 0);
ALTER TABLE goal_budgets
  ADD COLUMN compensation_settled INTEGER NOT NULL DEFAULT 0
  CHECK(compensation_settled >= 0);
ALTER TABLE goal_budget_reservations
  ADD COLUMN kind TEXT NOT NULL DEFAULT 'action'
  CHECK(kind IN ('action', 'compensation'));

UPDATE goal_budget_reservations
SET kind = 'compensation'
WHERE intent_id IN (SELECT intent_id FROM goal_work WHERE role = 'compensation')
   OR intent_id IN (
     SELECT continuation_intent_id FROM goal_approvals
     WHERE continuation_intent_id IS NOT NULL
   );

UPDATE goal_budgets
SET compensation_reserved = (
      SELECT COUNT(*) FROM goal_budget_reservations r
      WHERE r.goal_id = goal_budgets.goal_id
        AND r.kind = 'compensation' AND r.settlement = 'in_flight'
    ),
    compensation_settled = (
      SELECT COUNT(*) FROM goal_budget_reservations r
      WHERE r.goal_id = goal_budgets.goal_id
        AND r.kind = 'compensation' AND r.settlement <> 'in_flight'
    );

UPDATE goal_budgets
SET actions_reserved = actions_reserved - compensation_reserved,
    actions_settled = actions_settled - compensation_settled;

CREATE INDEX goal_budget_reservation_kind
ON goal_budget_reservations(goal_id, kind, settlement, intent_id);
