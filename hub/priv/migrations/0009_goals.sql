-- NOTE: accepted goals persist canonical Manifest CBOR and its SHA-256; rejected
-- submissions exist only in audit and never create a row here. Namespace files are
-- projections of this table, not a second store. finished_at remains NULL initially.
-- 已接受 Goal 持久化规范 Manifest CBOR 及其 SHA-256；被拒提交只存在于审计，绝不在此建行。
-- 命名空间文件是本表投影而非第二份存储；finished_at 初始为 NULL。
CREATE TABLE goals (
  id              TEXT PRIMARY KEY CHECK(
    length(id) = 26 AND id NOT GLOB '*[^0-9A-HJKMNP-TV-Z]*'
  ),
  actor           TEXT NOT NULL CHECK(length(actor) > 0),
  goal_kind       TEXT NOT NULL CHECK(goal_kind IN ('deploy', 'heal', 'organize')),
  target_service  TEXT NOT NULL CHECK(length(target_service) > 0),
  target_node     TEXT NOT NULL CHECK(length(target_node) > 0),
  manifest_cbor   BLOB NOT NULL,
  manifest_hash   TEXT NOT NULL CHECK(
    length(manifest_hash) = 64 AND manifest_hash NOT GLOB '*[^0-9a-f]*'
  ),
  status          TEXT NOT NULL CHECK(length(status) > 0),
  created_at      INTEGER NOT NULL CHECK(created_at >= 0),
  finished_at     INTEGER CHECK(finished_at >= 0)
) STRICT;

CREATE INDEX goals_hot_projection ON goals(finished_at, created_at, id);
