-- NOTE: first migration: framework bookkeeping + append-only audit only;
-- business tables (registry/goal/lease/...) land with their own tasks.
-- 首个迁移：只建迁移台账与只增审计表；业务表（registry/goal/lease 等）随各自任务落地。

CREATE TABLE schema_migrations (
  version INTEGER PRIMARY KEY,
  name TEXT NOT NULL,
  checksum TEXT NOT NULL,
  applied_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
) STRICT;

-- NOTE: audit columns follow docs/fouettes-spec.md §8: path and qid stored side
-- by side, append-only, prev_hash reserved for the hash chain (write logic lands
-- with the audit task, not here). detail holds the CBOR payload.
-- audit 列遵循 docs/fouettes-spec.md §8：path 与 qid 并排、追加式、prev_hash 为哈希链预留
-- （写入逻辑属审计任务，不在此实现）。detail 存 CBOR 载荷。
-- NOTE: qid_path stores FNV-1a 64 reinterpreted as signed INTEGER.
-- qid_path 以有符号 INTEGER 存储 FNV-1a 64 的位模式。
CREATE TABLE audit (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  occurred_at TEXT NOT NULL,
  actor TEXT NOT NULL,
  action TEXT NOT NULL,
  path TEXT NOT NULL,
  qid_path INTEGER NOT NULL,
  detail BLOB NOT NULL,
  prev_hash BLOB
) STRICT;

-- NOTE: append-only guard: UPDATE/DELETE on audit are hard-rejected at the
-- database layer, independent of application discipline.
-- append-only 护栏：数据库层硬拒绝 UPDATE/DELETE，不依赖应用层自觉。
CREATE TRIGGER audit_reject_update BEFORE UPDATE ON audit
BEGIN
  SELECT RAISE(ABORT, 'audit is append-only');
END;

CREATE TRIGGER audit_reject_delete BEFORE DELETE ON audit
BEGIN
  SELECT RAISE(ABORT, 'audit is append-only');
END;
