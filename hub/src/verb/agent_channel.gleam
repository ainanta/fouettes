//// Agent delivery behavior and authenticated connection registry.
//// Agent 投递行为与已认证连接注册表。

import gleam/result

/// Summary: synchronous socket-acceptance rejection, never an execution result.
/// 同步 socket 接受失败，绝不表示执行结果。
pub type SendError {
  ChannelUnavailable(reason: String)
}

/// Summary: accepts one encoded Intent for a named node without waiting for completion.
/// 接收发往指定节点的一份已编码 Intent，不等待执行完成。
/// Concurrency: returning Ok means the current socket accepted bytes only.
/// 并发：返回 Ok 仅表示当前 socket 接受了字节。
pub type Sender =
  fn(String, BitArray) -> Result(Nil, SendError)

/// Summary: registry of currently authenticated node connection processes.
/// 当前已认证节点连接进程的注册表。
pub type Manager

/// Summary: starts an empty connection registry.
/// 启动空连接注册表。
/// Concurrency: the registry serializes registration, replacement and delivery lookups.
/// 并发：注册表串行化注册、替换与投递查询。
pub fn start() -> Manager {
  start_manager()
}

/// Summary: builds the production sender backed by authenticated TCP connection owners.
/// 构造由已认证 TCP 连接属主支撑的生产 sender。
/// Errors: missing or closed connections return ChannelUnavailable without queueing work.
/// 缺失或已关闭连接返回 ChannelUnavailable；不会排队工作。
pub fn sender(manager: Manager) -> Sender {
  fn(node_name, encoded) {
    send_to_node(manager, node_name, encoded)
    |> result.map_error(ChannelUnavailable)
  }
}

/// Summary: registers the calling connection owner as the node's current delivery target.
/// 将调用方连接属主注册为节点当前投递目标。
/// Side effects: an older connection is replaced and asked to close; monitors clean up exits.
/// 副作用：旧连接被替换并要求关闭；monitor 负责清理退出状态。
pub fn register_current(
  manager: Manager,
  node_name: String,
) -> Result(Nil, String) {
  register_connection(manager, node_name)
}

/// Summary: removes the calling owner only if it is still the node's current target.
/// 仅当调用属主仍是节点当前目标时将其移除。
pub fn unregister_current(manager: Manager, node_name: String) -> Nil {
  unregister_connection(manager, node_name)
}

/// Summary: in-process test stub that accepts and discards one encoded Intent.
/// 接收并丢弃一份已编码 Intent 的进程内测试桩。
pub fn in_process_stub(
  _node_name: String,
  _encoded: BitArray,
) -> Result(Nil, SendError) {
  Ok(Nil)
}

@external(erlang, "agent_channel_ffi", "start_manager")
fn start_manager() -> Manager

@external(erlang, "agent_channel_ffi", "register_connection")
fn register_connection(
  manager: Manager,
  node_name: String,
) -> Result(Nil, String)

@external(erlang, "agent_channel_ffi", "unregister_connection")
fn unregister_connection(manager: Manager, node_name: String) -> Nil

@external(erlang, "agent_channel_ffi", "send_to_node")
fn send_to_node(
  manager: Manager,
  node_name: String,
  encoded: BitArray,
) -> Result(Nil, String)
