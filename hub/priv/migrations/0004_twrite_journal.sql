-- NOTE: accepted hub intents are durable before the agent channel is called;
-- before_image captures the hub-visible pre-write QID snapshot, not remote data.
-- 已受理的 Hub intent 必须先于 agent 通道调用持久化；before_image 保存 Hub 可见的
-- 写入前 QID 快照，不代表远端数据快照。
CREATE TABLE twrite_journal (
  intent_id       BLOB PRIMARY KEY CHECK(length(intent_id) = 16),
  idempotency_key TEXT NOT NULL UNIQUE,
  actor           TEXT NOT NULL,
  path            TEXT NOT NULL,
  before_image    BLOB NOT NULL,
  intent          BLOB NOT NULL,
  accepted_at     INTEGER NOT NULL
) STRICT;
