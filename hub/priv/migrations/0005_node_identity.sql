-- NOTE: certificate fingerprints are public node identifiers, never private keys.
-- Each node has one durable epoch and at most one current lease.
-- 证书指纹是公开节点标识，绝不保存私钥。每个节点有一个持久 epoch 和至多一个当前租约。
CREATE TABLE nodes (
  name                    TEXT PRIMARY KEY CHECK(length(name) > 0),
  certificate_fingerprint TEXT NOT NULL UNIQUE CHECK(length(certificate_fingerprint) = 64),
  node_class              TEXT NOT NULL CHECK(length(node_class) > 0),
  fencing_epoch           INTEGER NOT NULL DEFAULT 1 CHECK(fencing_epoch >= 1)
) STRICT;

CREATE TABLE leases (
  node_name  TEXT PRIMARY KEY REFERENCES nodes(name) ON DELETE CASCADE,
  expires_at INTEGER NOT NULL CHECK(expires_at >= 0),
  ttl_ms     INTEGER NOT NULL CHECK(ttl_ms > 0)
) STRICT;

CREATE INDEX leases_expires_at ON leases(expires_at);
