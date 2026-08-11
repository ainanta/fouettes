//// Infrastructure clock and entropy for goal submission bookkeeping.
//// Goal 提交记账使用的基础设施时钟与熵源。

/// Summary: metadata allocated only after every submission validation stage passes.
/// 仅在全部提交校验阶段通过后分配的元数据。
/// Invariants: goal_id is a canonical uppercase 26-character Crockford ULID;
/// created_at is Unix milliseconds and occurred_at is RFC 3339 UTC.
/// 不变量：goal_id 为 26 字符规范大写 Crockford ULID；created_at 为 Unix 毫秒，
/// occurred_at 为 RFC 3339 UTC。
pub type Metadata {
  Metadata(goal_id: String, occurred_at: String, created_at: Int)
}

/// Summary: generates a fresh goal ULID and consistent timestamps from infrastructure IO.
/// 通过基础设施 IO 生成新的 Goal ULID 与一致的时间戳。
/// Side effects: reads the system clock and cryptographic random source.
/// 副作用：读取系统时钟与加密随机源。
pub fn metadata() -> Metadata {
  let #(goal_id, occurred_at, created_at) = metadata_io()
  Metadata(goal_id:, occurred_at:, created_at:)
}

/// Summary: returns an RFC 3339 UTC timestamp for a rejection audit row.
/// 返回拒绝审计行使用的 RFC 3339 UTC 时间戳。
/// Side effects: reads the system clock. 副作用：读取系统时钟。
pub fn occurred_at() -> String {
  occurred_at_io()
}

/// Summary: returns the current Unix time in milliseconds for hot-view filtering.
/// 返回用于热视图过滤的当前 Unix 毫秒时间。
/// Side effects: reads the infrastructure clock. 副作用：读取基础设施时钟。
pub fn now() -> Int {
  now_io()
}

@external(erlang, "goal_runtime_ffi", "metadata")
fn metadata_io() -> #(String, String, Int)

@external(erlang, "goal_runtime_ffi", "occurred_at")
fn occurred_at_io() -> String

@external(erlang, "goal_runtime_ffi", "now")
fn now_io() -> Int
