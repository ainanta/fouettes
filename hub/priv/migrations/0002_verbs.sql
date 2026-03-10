-- NOTE: verb registry DDL follows docs/fouettes-spec.md §3.2 verbatim (column
-- names and NOT NULL constraints unchanged); reversibility is enforced ONLY by
-- inverse TEXT NOT NULL — the application layer never adds a fallback for it.
-- 动词注册表 DDL 逐字遵循 docs/fouettes-spec.md §3.2（列名与 NOT NULL 约束不变）；
-- 可逆性仅由 inverse TEXT NOT NULL 强制，应用层不做任何兜底放行。
CREATE TABLE verbs (
  name           TEXT PRIMARY KEY,
  node_classes   TEXT NOT NULL,
  applies_to     TEXT NOT NULL,
  request_schema BLOB NOT NULL,           -- CBOR schema (CDDL 编译物)
  preconditions  TEXT NOT NULL,
  inverse        TEXT NOT NULL,           -- 逆操作动词名；可逆性约束 = 本列无 NULL
  touches_data   INTEGER NOT NULL,
  snapshot_hook  TEXT,                    -- 碰数据必填，否则注册被拒
  timeout_ms     INTEGER NOT NULL,
  policy_default TEXT NOT NULL,
  idempotent     INTEGER NOT NULL,
  signature      BLOB NOT NULL,
  reviewers      TEXT NOT NULL,
  registered_at  INTEGER NOT NULL
);
