-- NOTE: one goal holds at most one lock row per (service, node) target, and the
-- unique index enforces a single live holder per target at the database layer.
-- Acquisition, conflict checking and release always run inside the caller's
-- BEGIN IMMEDIATE transaction together with the goal state change; there is no
-- check-then-act outside that transaction. Locks are per target, never global.
-- 每个 Goal 对每个 (service, node) 目标至多持有一行锁，唯一索引在库层强制目标单持有者。
-- 获取、冲突检查与释放始终在调用方 BEGIN IMMEDIATE 事务内与 Goal 状态变更一同提交；
-- 不存在事务外的先查后改。锁按目标粒度持有，绝不使用全局大锁。
CREATE TABLE target_locks (
  goal_id  TEXT NOT NULL REFERENCES goals(id),
  service  TEXT NOT NULL CHECK(length(service) > 0),
  node     TEXT NOT NULL CHECK(length(node) > 0),
  PRIMARY KEY(goal_id, service, node)
) STRICT;

CREATE UNIQUE INDEX target_locks_single_holder ON target_locks(service, node);
