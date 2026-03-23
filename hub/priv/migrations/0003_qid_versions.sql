-- NOTE: QID versions are keyed by canonical path and bounded to the 9P u32 wire
-- field. Only store/qid_versions.gleam may mutate this table, through one atomic
-- upsert; no arbitrary version setter is exposed.
-- QID 版本以规范路径为主键，并限制在 9P u32 线上字段范围内。仅
-- store/qid_versions.gleam 可通过单条原子 upsert 修改本表，不开放任意版本写入。
CREATE TABLE qid_versions (
  path TEXT PRIMARY KEY NOT NULL,
  version INTEGER NOT NULL CHECK (version >= 0 AND version <= 4294967295)
) STRICT;
