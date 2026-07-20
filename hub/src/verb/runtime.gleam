//// Infrastructure-supplied identifiers and clock values for standalone writes.
//// 独立写入使用的标识符与时钟值，由基础设施层提供。

import intent
import store/registry

/// Summary: hub-assigned metadata required to construct one Intent.
/// 构造一个 Intent 所需的 Hub 分配元数据。
/// Invariants: accepted_at and deadline are Unix milliseconds; intent_id is a
/// 16-byte binary ULID. accepted_at 与 deadline 使用 Unix 毫秒；intent_id 为 16 字节二进制 ULID。
pub type IntentContext {
  IntentContext(
    intent_id: BitArray,
    goal_id: String,
    idempotency_key: String,
    accepted_at: Int,
    deadline: Int,
    saga: intent.Saga,
  )
}

/// Summary: context source injected into the otherwise deterministic pipeline.
/// 注入管道的上下文来源，使管道其余逻辑保持确定性。
pub type Source =
  fn(registry.Verb, String) -> IntentContext

/// Summary: builds standalone-write metadata from the infrastructure clock and
/// random source. 使用基础设施时钟与随机源构造独立写入元数据。
/// Invariants: goal remains a placeholder until its owning module supplies it;
/// fencing is read separately from the identity layer at dispatch time.
/// Compensation contains exactly the registered inverse.
/// 不变量：goal 在所属模块提供真实值前保持占位；fencing 在调度时单独从身份层读取。
/// 补偿列表恰好包含注册的逆动词。
pub fn standalone(verb: registry.Verb, _target: String) -> IntentContext {
  let #(intent_id, idempotency_key, accepted_at, deadline) =
    execution_metadata(verb.timeout_ms)
  IntentContext(
    intent_id:,
    goal_id: "",
    idempotency_key:,
    accepted_at:,
    deadline:,
    saga: intent.Saga(step: 0, compensation: [verb.inverse]),
  )
}

/// Summary: infrastructure metadata for one authorized rollback continuation.
/// 一个已授权回滚续作的基础设施元数据。
pub type ApprovalMetadata {
  ApprovalMetadata(
    intent_id: BitArray,
    idempotency_key: String,
    accepted_at: Int,
    occurred_at: String,
  )
}

/// Summary: fresh identifier and clock source for approval continuations.
/// 批准续作使用的新标识与时钟来源。
pub type ApprovalSource =
  fn() -> ApprovalMetadata

/// Summary: generates fresh continuation metadata without extending the original goal deadline.
/// 生成新的续作元数据，但不延长原 goal deadline。
pub fn approval_metadata() -> ApprovalMetadata {
  let #(intent_id, idempotency_key, accepted_at, occurred_at) =
    approval_metadata_io()
  ApprovalMetadata(intent_id:, idempotency_key:, accepted_at:, occurred_at:)
}

@external(erlang, "verb_runtime_ffi", "approval_metadata")
fn approval_metadata_io() -> #(BitArray, String, Int, String)

@external(erlang, "verb_runtime_ffi", "execution_metadata")
fn execution_metadata(timeout_ms: Int) -> #(BitArray, String, Int, Int)
