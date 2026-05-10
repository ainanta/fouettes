//// Target-lock interface used by the write pipeline; real locking lands later.
//// 写入管道使用的目标锁接口；真实锁在后续模块实现。

/// Summary: target-lock rejection categories.
/// 目标锁拒绝类别。
pub type LockError {
  TargetBusy(target: String)
}

/// Summary: lock check for one target within an optional goal correlation.
/// 在一个可选 goal 关联上下文中检查目标锁。
/// Concurrency: implementations must perform any future conflict check and state
/// mutation atomically; this callback itself does not provide that guarantee.
/// 并发：未来实现必须原子完成冲突检查与状态变更，本回调本身不提供该保证。
pub type Check =
  fn(String, String) -> Result(Nil, LockError)

/// Summary: M0 stub that permits every target without creating lock state.
/// 放行所有目标且不创建锁状态的 M0 桩。
pub fn allow(_target: String, _goal_id: String) -> Result(Nil, LockError) {
  Ok(Nil)
}
