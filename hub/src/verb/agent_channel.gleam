//// Agent delivery behavior; transport implementation is replaceable.
//// Agent 投递行为；传输实现可替换。

/// Summary: synchronous enqueue/send rejection, never an execution result.
/// 同步入队或发送拒绝，绝不表示执行结果。
pub type SendError {
  ChannelUnavailable(reason: String)
}

/// Summary: accepts one encoded Intent without waiting for agent completion.
/// 接收一个已编码 Intent，不等待 agent 执行完成。
/// Concurrency: returning Ok means the channel accepted bytes only.
/// 并发：返回 Ok 仅表示通道接收了字节。
pub type Sender =
  fn(BitArray) -> Result(Nil, SendError)

/// Summary: in-process M0 stub that accepts and discards one encoded Intent.
/// 接收并丢弃一个已编码 Intent 的进程内 M0 桩。
/// Side effects: none; real TCP delivery replaces this stub in the transport module.
/// 副作用：无；真实 TCP 投递由后续传输模块替换本桩。
pub fn in_process_stub(_encoded: BitArray) -> Result(Nil, SendError) {
  Ok(Nil)
}
