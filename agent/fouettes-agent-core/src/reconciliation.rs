//! Pure snapshot attribution and human-write reconciliation decisions.
//! 纯快照归因与人工写入对账决策。
//!
//! NOTE: size and WAL-frame equality is not byte equality: SQLite free-page layouts and same-size
//! content changes are outside this basic detector's proof; complete hashing remains an M1 extension.
//! size 与 WAL 帧数相等不代表字节相等：SQLite 空闲页布局及等长内容变化超出基础检测器的证明范围；
//! 完整哈希仍是 M1 扩展。

use std::error::Error;
use std::fmt;

use fouettes_proto::{decode, encode, Ulid, Value};

/// Summary: observable SQLite main-file size and WAL-frame count after a complete checkpoint.
/// 完整 checkpoint 后可观测的 SQLite 主文件大小与 WAL 帧数。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct DataState {
    /// Main database length in bytes. 主数据库字节长度。
    pub size: u64,
    /// Frames remaining after a successful TRUNCATE checkpoint. 成功 TRUNCATE checkpoint 后剩余的帧数。
    pub wal_frames: u64,
}

/// Summary: one snapshot baseline bound to its local service and canonical snapshot identifier.
/// 绑定本地服务与规范快照标识的一份快照基线。
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct SnapshotBaseline {
    /// Canonical uppercase snapshot ULID. 规范大写快照 ULID。
    pub snapshot_id: String,
    /// Locally configured service name; no host path crosses this boundary.
    /// 本地配置的服务名；宿主机路径不跨越此边界。
    pub service: String,
    /// Observable state captured after snapshot checkpointing. 快照 checkpoint 后捕获的可观测状态。
    pub state: DataState,
}

/// Summary: one successful data verb's durable post-write state.
/// 一个成功数据动词持久化的写后状态。
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct AttributedWrite {
    /// Unique journal work key that produced this state. 产生此状态的唯一 journal 工作键。
    pub idempotency_key: String,
    /// Observable state captured after successful execution. 成功执行后捕获的可观测状态。
    pub state: DataState,
}

/// Summary: stable reconciliation verdict consumed by the later approval gate.
/// 供后续人工闸门消费的稳定对账判定。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ReconciliationStatus {
    /// Current observable state matches the last attributed state or the snapshot baseline.
    /// 当前可观测状态与最后归因状态或快照基线一致。
    Clean,
    /// Current observable state differs and rollback requires human review.
    /// 当前可观测状态不一致，回滚需要人工审查。
    SuspectedHumanWrite,
}

impl ReconciliationStatus {
    /// Summary: returns the stable structured-output spelling.
    /// 返回稳定的结构化输出拼写。
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Clean => "clean",
            Self::SuspectedHumanWrite => "suspected-human-write",
        }
    }
}

/// Summary: expected and observed values plus the attribution evidence used for the verdict.
/// 判定使用的预期值、观测值及归因证据。
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct ReconciliationEvidence {
    /// Last successful post-write state, or the snapshot state when no later write is attributed.
    /// 最后一次成功写后状态；没有后续归因写时为快照状态。
    pub expected: DataState,
    /// State measured at reconciliation time. 对账时实测的状态。
    pub actual: DataState,
    /// Number of successful writes attributed after the selected snapshot.
    /// 指定快照之后归因的成功写入数量。
    pub attributed_writes: usize,
    /// Last write in the durable chain, absent when the baseline itself is expected.
    /// 持久链中的最后一笔写入；预期值直接来自基线时为空。
    pub last_idempotency_key: Option<String>,
}

/// Summary: structured verdict and its complete basic-reconciliation evidence.
/// 结构化判定及完整基础对账证据。
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Reconciliation {
    /// Fail-closed decision category. 失败关闭的判定类别。
    pub status: ReconciliationStatus,
    /// Values and attribution supporting the category. 支持该类别的数值与归因。
    pub evidence: ReconciliationEvidence,
}

/// Summary: a reconciliation algorithm cannot produce a trustworthy verdict.
/// 对账算法无法产生可信判定。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum ReconcileError {
    /// The named algorithm is declared but has no implementation. 指定算法只有声明，尚无实现。
    Unimplemented(&'static str),
}

impl fmt::Display for ReconcileError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Unimplemented(algorithm) => {
                write!(formatter, "{algorithm} reconciliation is unimplemented")
            }
        }
    }
}

impl Error for ReconcileError {}

/// Summary: derives a rollback verdict from a baseline, subsequent attributed writes and current state.
/// 根据基线、后续归因写和当前状态推导回滚判定。
/// Invariants: implementations must not expose a suspected-but-allowed outcome.
/// 实现不得暴露“疑似但放行”结果。
/// Errors: unavailable algorithms return an error instead of clean or suspected evidence.
/// 不可用算法返回错误，绝不伪造 clean 或 suspected 证据。
pub trait Reconciler {
    /// Summary: compares the latest attributable expectation with the measured state.
    /// 比较最新可归因预期与实测状态。
    fn reconcile(
        &self,
        baseline: &SnapshotBaseline,
        attributed_writes: &[AttributedWrite],
        actual: DataState,
    ) -> Result<Reconciliation, ReconcileError>;
}

/// Summary: M0 reconciler using only checkpointed main-file size and WAL-frame count.
/// 仅使用 checkpoint 后主文件大小与 WAL 帧数的 M0 对账器。
#[derive(Clone, Copy, Debug, Default)]
pub struct SizeWalReconciler;

impl Reconciler for SizeWalReconciler {
    fn reconcile(
        &self,
        baseline: &SnapshotBaseline,
        attributed_writes: &[AttributedWrite],
        actual: DataState,
    ) -> Result<Reconciliation, ReconcileError> {
        let last = attributed_writes.last();
        let expected = last.map_or(baseline.state, |write| write.state);
        let status = if expected == actual {
            ReconciliationStatus::Clean
        } else {
            ReconciliationStatus::SuspectedHumanWrite
        };
        Ok(Reconciliation {
            status,
            evidence: ReconciliationEvidence {
                expected,
                actual,
                attributed_writes: attributed_writes.len(),
                last_idempotency_key: last.map(|write| write.idempotency_key.clone()),
            },
        })
    }
}

/// Summary: declared xxhash64 extension that always rejects invocation before reading evidence.
/// 已声明的 xxhash64 扩展；调用时在读取证据前直接拒绝。
/// Errors: always returns `ReconcileError::Unimplemented("xxhash64")` in every feature configuration.
/// 在所有 feature 配置下始终返回 `ReconcileError::Unimplemented("xxhash64")`。
#[derive(Clone, Copy, Debug, Default)]
pub struct Xxhash64Reconciler;

impl Reconciler for Xxhash64Reconciler {
    fn reconcile(
        &self,
        _baseline: &SnapshotBaseline,
        _attributed_writes: &[AttributedWrite],
        _actual: DataState,
    ) -> Result<Reconciliation, ReconcileError> {
        Err(ReconcileError::Unimplemented("xxhash64"))
    }
}

/// Summary: encodes the closed deterministic before-image map without adding service paths.
/// 编码封闭确定性 before-image map，不加入服务路径。
pub fn encode_snapshot_baseline(baseline: &SnapshotBaseline) -> Vec<u8> {
    encode(&Value::Map(vec![
        (
            Value::Text("snapshot_id".to_owned()),
            Value::Text(baseline.snapshot_id.clone()),
        ),
        (
            Value::Text("size".to_owned()),
            Value::Uint(baseline.state.size),
        ),
        (
            Value::Text("wal_frames".to_owned()),
            Value::Uint(baseline.state.wal_frames),
        ),
    ]))
}

/// Summary: decodes one data before-image, or returns `None` for the non-data empty map.
/// 解码一个数据 before-image；非数据空 map 返回 `None`。
/// Errors: rejects unknown, missing, duplicate or wrongly typed fields and non-canonical identifiers.
/// 拒绝未知、缺失、重复或类型错误字段以及非规范标识。
pub fn decode_snapshot_baseline(
    bytes: &[u8],
    service: &str,
) -> Result<Option<SnapshotBaseline>, SnapshotBaselineError> {
    let Value::Map(entries) = decode(bytes).map_err(|_| SnapshotBaselineError)? else {
        return Err(SnapshotBaselineError);
    };
    if entries.is_empty() {
        return Ok(None);
    }
    if entries.len() != 3 || service.is_empty() {
        return Err(SnapshotBaselineError);
    }
    let mut snapshot_id = None;
    let mut size = None;
    let mut wal_frames = None;
    for (key, value) in entries {
        let Value::Text(name) = key else {
            return Err(SnapshotBaselineError);
        };
        let slot = match name.as_str() {
            "snapshot_id" => &mut snapshot_id,
            "size" => &mut size,
            "wal_frames" => &mut wal_frames,
            _ => return Err(SnapshotBaselineError),
        };
        if slot.is_some() {
            return Err(SnapshotBaselineError);
        }
        *slot = Some(value);
    }
    let Some(Value::Text(snapshot_id)) = snapshot_id else {
        return Err(SnapshotBaselineError);
    };
    let Some(Value::Uint(size)) = size else {
        return Err(SnapshotBaselineError);
    };
    let Some(Value::Uint(wal_frames)) = wal_frames else {
        return Err(SnapshotBaselineError);
    };
    let canonical =
        Ulid::parse(&snapshot_id).is_ok_and(|identifier| identifier.to_string() == snapshot_id);
    if !canonical {
        return Err(SnapshotBaselineError);
    }
    Ok(Some(SnapshotBaseline {
        snapshot_id,
        service: service.to_owned(),
        state: DataState { size, wal_frames },
    }))
}

/// Summary: persisted before-image does not satisfy the closed snapshot baseline contract.
/// 持久化 before-image 不满足封闭快照基线契约。
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct SnapshotBaselineError;

impl fmt::Display for SnapshotBaselineError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("snapshot before-image violates its baseline contract")
    }
}

impl Error for SnapshotBaselineError {}

#[cfg(test)]
mod tests {
    use super::*;

    fn baseline() -> SnapshotBaseline {
        SnapshotBaseline {
            snapshot_id: "01ARZ3NDEKTSV4RRFFQ69G5FAV".to_owned(),
            service: "db".to_owned(),
            state: DataState {
                size: 4096,
                wal_frames: 0,
            },
        }
    }

    fn write(key: &str, size: u64) -> AttributedWrite {
        AttributedWrite {
            idempotency_key: key.to_owned(),
            state: DataState {
                size,
                wal_frames: 0,
            },
        }
    }

    #[test]
    fn reconcile_when_no_unattributed_write_exists_returns_clean_with_baseline_evidence() {
        let result = SizeWalReconciler
            .reconcile(&baseline(), &[], baseline().state)
            .expect("M0 size/WAL reconciliation is infallible");
        assert_eq!(result.status, ReconciliationStatus::Clean);
        assert_eq!(result.status.as_str(), "clean");
        assert_eq!(result.evidence.expected, baseline().state);
        assert_eq!(result.evidence.actual, baseline().state);
        assert_eq!(result.evidence.attributed_writes, 0);
        assert_eq!(result.evidence.last_idempotency_key, None);
    }

    #[test]
    fn reconcile_when_adapter_writes_match_returns_clean_with_last_write_evidence() {
        let writes = [write("first", 8192), write("second", 12288)];
        let result = SizeWalReconciler
            .reconcile(&baseline(), &writes, writes[1].state)
            .expect("M0 size/WAL reconciliation is infallible");
        assert_eq!(result.status, ReconciliationStatus::Clean);
        assert_eq!(result.evidence.expected, writes[1].state);
        assert_eq!(result.evidence.attributed_writes, 2);
        assert_eq!(
            result.evidence.last_idempotency_key.as_deref(),
            Some("second")
        );
    }

    #[test]
    fn reconcile_when_size_or_wal_frames_differ_returns_suspected_without_allowance() {
        for actual in [
            DataState {
                size: 8192,
                wal_frames: 0,
            },
            DataState {
                size: 4096,
                wal_frames: 3,
            },
        ] {
            let result = SizeWalReconciler
                .reconcile(&baseline(), &[], actual)
                .expect("M0 size/WAL reconciliation is infallible");
            assert_eq!(result.status, ReconciliationStatus::SuspectedHumanWrite);
            assert_eq!(result.status.as_str(), "suspected-human-write");
            assert_eq!(result.evidence.expected, baseline().state);
            assert_eq!(result.evidence.actual, actual);
        }
    }

    #[test]
    fn xxhash64_reconciler_when_called_returns_unimplemented_without_a_verdict() {
        let result = Xxhash64Reconciler.reconcile(&baseline(), &[], baseline().state);
        assert_eq!(result, Err(ReconcileError::Unimplemented("xxhash64")));
        assert_eq!(
            ReconcileError::Unimplemented("xxhash64").to_string(),
            "xxhash64 reconciliation is unimplemented"
        );
    }

    #[test]
    fn size_wal_reconciler_when_hash_scaffold_exists_preserves_m0_verdict() {
        let result = SizeWalReconciler
            .reconcile(&baseline(), &[], baseline().state)
            .expect("M0 size/WAL reconciliation is infallible");
        assert_eq!(result.status, ReconciliationStatus::Clean);
        assert_eq!(
            result.evidence,
            ReconciliationEvidence {
                expected: baseline().state,
                actual: baseline().state,
                attributed_writes: 0,
                last_idempotency_key: None,
            }
        );
    }

    #[test]
    fn snapshot_baseline_when_encoded_round_trips_and_keeps_empty_non_data_map() {
        let expected = baseline();
        let bytes = encode_snapshot_baseline(&expected);
        assert_eq!(
            decode_snapshot_baseline(&bytes, "db").expect("valid baseline"),
            Some(expected)
        );
        assert_eq!(
            decode_snapshot_baseline(&[0xa0], "db").expect("non-data image"),
            None
        );
    }

    #[test]
    fn snapshot_baseline_when_contract_is_invalid_rejects_instead_of_guessing() {
        let valid = encode_snapshot_baseline(&baseline());
        for (bytes, service) in [
            (valid.clone(), ""),
            (vec![0xa1, 0x61, 0x78, 0x01], "db"),
            (vec![0xff], "db"),
        ] {
            assert_eq!(
                decode_snapshot_baseline(&bytes, service),
                Err(SnapshotBaselineError)
            );
        }
    }
}
