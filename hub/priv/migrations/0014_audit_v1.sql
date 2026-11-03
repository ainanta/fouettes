-- NOTE: Audit V1 records the complete QID at event time and hashes only the exact
-- deterministic CBOR bytes. Nullable verb/hash fields represent events where no such
-- value exists; prev_hash remains reserved and no chain is constructed.
-- Audit V1 记录事件时的完整 QID，并只对原始确定性 CBOR 字节求哈希。
-- 可空 verb/hash 字段表示该事件不存在对应值；prev_hash 仍为预留列，不构造哈希链。
ALTER TABLE audit
ADD COLUMN qid_type INTEGER NOT NULL DEFAULT 0
CHECK(qid_type IN (0, 128));

ALTER TABLE audit
ADD COLUMN qid_version INTEGER NOT NULL DEFAULT 0
CHECK(qid_version >= 0 AND qid_version <= 4294967295);

ALTER TABLE audit
ADD COLUMN verb TEXT;

ALTER TABLE audit
ADD COLUMN args_hash BLOB
CHECK(args_hash IS NULL OR length(args_hash) = 32);

ALTER TABLE audit
ADD COLUMN result_hash BLOB
CHECK(result_hash IS NULL OR length(result_hash) = 32);
