//! Pure snapshot-retention and disk-watermark decisions.
//! 纯快照保留与磁盘低水位决策。

use std::collections::{BTreeMap, BTreeSet};

/// Summary: identifies one snapshot without exposing its host filesystem path.
/// 标识一份快照，不暴露其宿主机文件系统路径。
#[derive(Clone, Debug, Eq, Ord, PartialEq, PartialOrd)]
pub struct SnapshotReference {
    /// Validated single-segment service name. 经过校验的单路径段服务名。
    pub service: String,
    /// Canonical uppercase snapshot ULID. 规范大写快照 ULID。
    pub snapshot_id: String,
}

/// Summary: filesystem-independent snapshot metadata used by retention planning.
/// 供保留规划使用、与文件系统无关的快照元数据。
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct SnapshotMetadata {
    /// Stable service and snapshot identity. 稳定的服务与快照标识。
    pub reference: SnapshotReference,
    /// Unix milliseconds encoded by the snapshot ULID. 快照 ULID 编码的 Unix 毫秒时间戳。
    pub timestamp_ms: u64,
}

/// Summary: explains which independent retention limits require deletion.
/// 说明哪些相互独立的保留限制要求删除。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RetentionCause {
    /// The snapshot is outside the newest per-service prefix. 快照不在每服务最新前缀内。
    Count,
    /// The snapshot is strictly older than the configured TTL. 快照严格早于配置的 TTL。
    Ttl,
    /// Both limits independently require deletion. 两项限制均独立要求删除。
    CountAndTtl,
}

impl RetentionCause {
    /// Summary: returns the stable structured-log representation.
    /// 返回稳定的结构化日志表示。
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Count => "count",
            Self::Ttl => "ttl",
            Self::CountAndTtl => "count+ttl",
        }
    }
}

/// Summary: one planned deletion and its non-secret audit category.
/// 一项计划删除及其非机密审计类别。
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct SnapshotDeletion {
    /// Snapshot selected for deletion. 被选中删除的快照。
    pub reference: SnapshotReference,
    /// Retention limit or limits that selected it. 选中它的保留限制。
    pub cause: RetentionCause,
}

/// Summary: immutable retention limits with all time values expressed in milliseconds.
/// 不可变保留限制，全部时间值以毫秒表示。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct RetentionPolicy {
    /// Number of newest snapshots retained per service before exemptions. 豁免前每服务保留的最新快照数。
    pub keep_latest: usize,
    /// Maximum snapshot age; exact equality remains retained. 最大快照年龄；恰好等于该值仍保留。
    pub ttl_ms: u64,
    /// Minimum free bytes required before snapshot capture. 快照捕获前要求的最小可用字节数。
    pub min_free_bytes: u64,
}

impl RetentionPolicy {
    /// Summary: reports whether capture may start at the observed free-space level.
    /// 判断观测到的可用空间是否允许开始捕获。
    /// Invariants: equality with the watermark is permitted; probe failures are handled by the caller.
    /// 等于低水位时允许；probe 失败由调用方处理。
    pub const fn has_sufficient_space(self, available_bytes: u64) -> bool {
        available_bytes >= self.min_free_bytes
    }

    /// Summary: selects the union of count-expired and TTL-expired unprotected snapshots.
    /// 选择数量超限与 TTL 过期两类未受保护快照的并集。
    /// Params: `active` contains journal or unfinished-goal references that override both limits.
    /// 参数 `active` 包含可覆盖两项限制的 journal 或未完结 goal 引用。
    /// Invariants: newest rank is computed before exemptions, so protected snapshots are extra retained files.
    /// 最新排名先于豁免计算，因此受保护快照是额外保留的文件。
    pub fn select_deletions(
        self,
        snapshots: &[SnapshotMetadata],
        active: &BTreeSet<SnapshotReference>,
        now_ms: u64,
    ) -> Vec<SnapshotDeletion> {
        let mut services: BTreeMap<&str, Vec<&SnapshotMetadata>> = BTreeMap::new();
        for snapshot in snapshots {
            services
                .entry(&snapshot.reference.service)
                .or_default()
                .push(snapshot);
        }
        let mut deletions = Vec::new();
        for snapshots in services.values_mut() {
            snapshots.sort_by(|left, right| {
                right.reference.snapshot_id.cmp(&left.reference.snapshot_id)
            });
            for (index, snapshot) in snapshots.iter().enumerate() {
                if active.contains(&snapshot.reference) {
                    continue;
                }
                let beyond_count = index >= self.keep_latest;
                let expired = now_ms.saturating_sub(snapshot.timestamp_ms) > self.ttl_ms;
                let cause = match (beyond_count, expired) {
                    (false, false) => continue,
                    (true, false) => RetentionCause::Count,
                    (false, true) => RetentionCause::Ttl,
                    (true, true) => RetentionCause::CountAndTtl,
                };
                deletions.push(SnapshotDeletion {
                    reference: snapshot.reference.clone(),
                    cause,
                });
            }
        }
        deletions
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const DAY_MS: u64 = 24 * 60 * 60 * 1000;

    fn snapshot(service: &str, byte: u8, timestamp_ms: u64) -> SnapshotMetadata {
        SnapshotMetadata {
            reference: SnapshotReference {
                service: service.to_owned(),
                snapshot_id: fouettes_proto::Ulid::from_bytes([byte; 16]).to_string(),
            },
            timestamp_ms,
        }
    }

    fn reference(snapshot: &SnapshotMetadata) -> SnapshotReference {
        snapshot.reference.clone()
    }

    #[test]
    fn retention_when_service_has_more_than_three_keeps_only_newest_unprotected_prefix() {
        let policy = RetentionPolicy {
            keep_latest: 3,
            ttl_ms: 7 * DAY_MS,
            min_free_bytes: 1,
        };
        let snapshots = vec![
            snapshot("db", 1, 100),
            snapshot("db", 4, 400),
            snapshot("db", 2, 200),
            snapshot("db", 3, 300),
            snapshot("other", 0, 100),
        ];
        let deletions = policy.select_deletions(&snapshots, &BTreeSet::new(), 500);
        assert_eq!(deletions.len(), 1);
        assert_eq!(deletions[0].reference, reference(&snapshots[0]));
        assert_eq!(deletions[0].cause, RetentionCause::Count);
    }

    #[test]
    fn retention_when_ttl_expires_deletes_union_and_preserves_exact_boundary() {
        let policy = RetentionPolicy {
            keep_latest: 3,
            ttl_ms: 7 * DAY_MS,
            min_free_bytes: 1,
        };
        let now = 20 * DAY_MS;
        let snapshots = vec![
            snapshot("db", 1, now - 8 * DAY_MS),
            snapshot("db", 2, now - 7 * DAY_MS),
            snapshot("db", 3, now - DAY_MS),
            snapshot("db", 4, now),
        ];
        let deletions = policy.select_deletions(&snapshots, &BTreeSet::new(), now);
        assert_eq!(deletions.len(), 1);
        assert_eq!(deletions[0].reference, reference(&snapshots[0]));
        assert_eq!(deletions[0].cause, RetentionCause::CountAndTtl);
    }

    #[test]
    fn retention_when_reference_is_active_exempts_it_from_both_limits() {
        let policy = RetentionPolicy {
            keep_latest: 3,
            ttl_ms: 7 * DAY_MS,
            min_free_bytes: 1,
        };
        let now = 20 * DAY_MS;
        let snapshots = vec![
            snapshot("db", 1, 0),
            snapshot("db", 2, now - 3 * DAY_MS),
            snapshot("db", 3, now - 2 * DAY_MS),
            snapshot("db", 4, now - DAY_MS),
            snapshot("db", 5, now),
        ];
        let active = BTreeSet::from([reference(&snapshots[0])]);
        let deletions = policy.select_deletions(&snapshots, &active, now);
        assert_eq!(deletions.len(), 1);
        assert_eq!(deletions[0].reference, reference(&snapshots[1]));
        assert_eq!(deletions[0].cause, RetentionCause::Count);
    }

    #[test]
    fn retention_when_limits_both_apply_reports_combined_cause() {
        let policy = RetentionPolicy {
            keep_latest: 0,
            ttl_ms: 0,
            min_free_bytes: 1,
        };
        let snapshots = vec![snapshot("db", 1, 0)];
        let deletions = policy.select_deletions(&snapshots, &BTreeSet::new(), 1);
        assert_eq!(deletions[0].cause, RetentionCause::CountAndTtl);
        assert_eq!(deletions[0].cause.as_str(), "count+ttl");
    }

    #[test]
    fn disk_watermark_when_available_equals_limit_allows_capture() {
        let policy = RetentionPolicy {
            keep_latest: 3,
            ttl_ms: 7 * DAY_MS,
            min_free_bytes: 1024,
        };
        assert!(!policy.has_sufficient_space(1023));
        assert!(policy.has_sufficient_space(1024));
        assert!(policy.has_sufficient_space(1025));
    }
}
