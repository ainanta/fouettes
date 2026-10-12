//// Approval notification ports; durable 9P status remains the always-available channel.
//// 人工批准通知端口；持久 9P status 始终是常态可达通道。

/// Summary: one durable approval request suitable for notification transports.
/// 适合通知传输的一份持久批准请求。
pub type ApprovalNotice {
  ApprovalNotice(goal_id: String, intent_id: BitArray, deadline: Int)
}

/// Summary: notification behavior invoked after the gate transaction commits.
/// 闸门事务提交后调用的通知行为。
/// Invariants: implementations must not change gate state or authorize rollback.
/// 实现不得改变闸门状态或授权回滚。
pub type ApprovalNotifier =
  fn(ApprovalNotice) -> Nil

/// Summary: CLI/9P notification relies on the live status projection, not a second store.
/// CLI/9P 通知依赖实时 status 投影，而不是第二份存储。
pub fn cli_9p(_notice: ApprovalNotice) -> Nil {
  Nil
}

/// Summary: MRTR delivery is derived by the client bridge from this same durable status.
/// MRTR 投递由客户端桥从同一份持久 status 派生。
/// Invariants: Hub never owns an MCP session or a second notification store.
/// 不变量：Hub 绝不持有 MCP 会话或第二份通知存储。
pub fn default(notice: ApprovalNotice) -> Nil {
  cli_9p(notice)
}
