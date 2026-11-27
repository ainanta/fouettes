//// TLS transport, lease lifecycle and delivery wiring for Agent connections.
//// Agent 连接的 TLS 传输、租约生命周期与投递接线。

import gleam/option.{Some}
import gleam/result
import goal/approval_notifier
import goal/engine
import goal/orchestration
import goal/planner
import intent
import namespace/projection
import security/tls
import store/approval as approval_store
import store/connection as store_connection
import store/node_identity
import store/response as response_store
import uplink
import verb/agent_channel

const lease_reaper_interval_ms = 100

/// Summary: accepted TLS socket owned by one Agent connection process.
/// 由单个 Agent 连接进程持有的已接受 TLS socket。
pub type Socket

/// Summary: listener process identifier. 监听进程标识。
pub type Listener

/// Summary: running Intent listener and its bound port. 运行中的 Intent 监听器及绑定端口。
pub opaque type Server {
  Server(listener: Listener, port: Int)
}

/// Summary: opaque registry process awaiting a socket-acceptance reply.
/// 等待 socket 接受回复的不透明注册表进程。
pub type ReplyTarget

/// Summary: unique correlation token for one registry delivery request.
/// 单次注册表投递请求的唯一关联令牌。
pub type ReplyReference

/// Summary: socket, registry or shutdown events owned by one connection process.
/// 单个连接进程持有的 socket、注册表或关闭事件。
pub type ConnectionEvent {
  AgentFrame(BitArray)
  Deliver(ReplyTarget, ReplyReference, BitArray)
  Replaced
  Closed
  TransportFailed(String)
}

type ConnectionState {
  ConnectionState(
    socket: Socket,
    store: store_connection.Store,
    manager: agent_channel.Manager,
    node_name: String,
    node_class: String,
    fingerprint: String,
    is_registered: Bool,
  )
}

/// Summary: starts a separate loopback mTLS Intent listener and lease reaper.
/// 启动独立的回环 mTLS Intent 监听器与租约 reaper。
/// Params: port 0 requests an ephemeral port; store must already be migrated.
/// port 为 0 时请求临时端口；store 必须已完成迁移。
/// Invariants: no SQLite handle is shared with accepted owners or the reaper.
/// 不变量：SQLite 句柄不与已接受连接属主或 reaper 共享。
pub fn start(
  port: Int,
  store: store_connection.Store,
  manager: agent_channel.Manager,
  tls_config: tls.Config,
  plans: planner.Plans,
) -> Result(Server, String) {
  case
    start_listener(
      port,
      store_connection.path(store),
      manager,
      tls_config.ca_certificate_file,
      tls_config.server_certificate_file,
      tls_config.server_private_key_file,
      tls_config.revocation_file,
      plans,
    )
  {
    Ok(#(listener, bound_port)) -> Ok(Server(listener:, port: bound_port))
    Error(message) -> Error(message)
  }
}

/// Summary: returns the actual bound Intent port. 返回实际绑定的 Intent 端口。
pub fn port(server: Server) -> Int {
  server.port
}

/// Summary: stops the listener and its linked lease reaper.
/// 停止监听器及与其链接的租约 reaper。
/// Side effects: accepted connections remain independent and are not terminated.
/// 副作用：已接受连接保持独立，不会被一并终止。
pub fn stop(server: Server) -> Nil {
  stop_listener(server.listener)
}

/// Summary: serves one certificate-authenticated Agent until close or replacement.
/// 为一个证书已认证 Agent 提供服务，直至关闭或被替换。
/// Invariants: responses precede lease establishment are rejected; only the current
/// registered owner receives pipeline Intents. 租约建立前的响应会被拒绝；只有当前注册属主接收管道 Intent。
pub fn serve_connection(
  socket: Socket,
  database_path: String,
  manager: agent_channel.Manager,
  node_name: String,
  node_class: String,
  fingerprint: String,
) -> Nil {
  case store_connection.open(database_path) {
    Error(_) -> {
      log_transport("could not open Agent connection store")
      close_socket(socket)
    }
    Ok(store) ->
      case activate_socket(socket) {
        Error(message) -> {
          log_transport(message)
          close_socket(socket)
          let _ = store_connection.close(store)
          Nil
        }
        Ok(Nil) ->
          connection_loop(ConnectionState(
            socket:,
            store:,
            manager:,
            node_name:,
            node_class:,
            fingerprint:,
            is_registered: False,
          ))
      }
  }
}

fn connection_loop(state: ConnectionState) -> Nil {
  case next_event() {
    AgentFrame(bytes) ->
      case uplink.decode_agent(bytes) {
        Error(_) -> close_with_transport(state, "invalid Agent uplink message")
        Ok(uplink.LeaseRequest(ttl_ms:)) -> handle_lease(state, ttl_ms)
        Ok(uplink.AgentResponse(response)) -> handle_response(state, response)
        Ok(uplink.AgentExecutorEvent(event)) ->
          handle_executor_event(state, event)
      }
    Deliver(target, reference, encoded) ->
      handle_delivery(state, target, reference, encoded)
    Replaced -> close_connection(state)
    Closed -> close_connection(state)
    TransportFailed(message) -> close_with_transport(state, message)
  }
}

fn handle_lease(state: ConnectionState, ttl_ms: Int) -> Nil {
  let now = unix_time_ms()
  case
    node_identity.establish_lease(
      store: state.store,
      name: state.node_name,
      certificate_fingerprint: state.fingerprint,
      node_class: state.node_class,
      now:,
      ttl_ms:,
    )
  {
    Error(_) ->
      close_with_transport(state, "Agent identity or lease was rejected")
    Ok(node_identity.Lease(fencing_token:, expires_at:)) -> {
      let registration = case state.is_registered {
        True -> Ok(Nil)
        False -> agent_channel.register_current(state.manager, state.node_name)
      }
      case registration {
        Error(message) -> close_with_transport(state, message)
        Ok(Nil) -> {
          let next = ConnectionState(..state, is_registered: True)
          case
            uplink.encode_hub(uplink.LeaseGrant(fencing_token:, expires_at:))
            |> result.map_error(fn(_) { "could not encode lease grant" })
            |> result.try(fn(frame) { send_frame(state.socket, frame) })
          {
            Ok(Nil) -> connection_loop(next)
            Error(message) -> close_with_transport(next, message)
          }
        }
      }
    }
  }
}

fn handle_executor_event(
  state: ConnectionState,
  event: uplink.ExecutorEvent,
) -> Nil {
  case state.is_registered {
    False ->
      close_with_transport(state, "Executor event arrived before a lease")
    True -> {
      let category = case event.event {
        uplink.RegistrationRejected -> "registration_rejected"
        uplink.RestartExhausted -> "restart_exhausted"
        uplink.OomKilled -> "oom_killed"
      }
      log_executor_event(event.executor, category, event.reason)
      connection_loop(state)
    }
  }
}

fn handle_response(
  state: ConnectionState,
  response: intent.IntentResponse,
) -> Nil {
  case state.is_registered {
    False ->
      close_with_transport(state, "Agent response arrived before a lease")
    True -> {
      let status = case response {
        intent.ResponseAck(_) -> "ack"
        intent.ResponseResult(_, _) | intent.ResponseDataResult(_, _, _) ->
          "result"
        intent.ResponseFailure(_, _) -> "failure"
        intent.ResponseUncertain(_, _) -> "uncertain"
        intent.ResponseRejected(_, _) -> "rejected"
      }
      case
        response_store.record(
          store: state.store,
          response:,
          node_name: state.node_name,
          actor: state.fingerprint,
          received_at: unix_time_ms(),
          occurred_at: rfc3339_now(),
        )
      {
        Error(_) ->
          close_with_transport(state, "Agent response persistence was rejected")
        Ok(Nil) -> {
          notify_approval(state.store, response)
          log_response(status)
          connection_loop(state)
        }
      }
    }
  }
}

fn notify_approval(
  store: store_connection.Store,
  response: intent.IntentResponse,
) -> Nil {
  case response {
    intent.ResponseFailure(intent_id, intent.ExecutionError(code:, ..))
      if code == "human_approval_required"
    ->
      case approval_store.get_by_original(store, intent_id) {
        Ok(Some(gate)) ->
          case gate.status {
            approval_store.AwaitingApproval ->
              approval_notifier.default(approval_notifier.ApprovalNotice(
                goal_id: gate.goal_id,
                intent_id:,
                deadline: gate.deadline,
              ))
            _ -> Nil
          }
        _ -> Nil
      }
    _ -> Nil
  }
}

fn handle_delivery(
  state: ConnectionState,
  target: ReplyTarget,
  reference: ReplyReference,
  encoded: BitArray,
) -> Nil {
  let outcome = case intent.decode(encoded) {
    Error(_) -> Error("pipeline supplied an invalid Intent")
    Ok(work_order) ->
      uplink.encode_hub(uplink.HubIntent(work_order))
      |> result.map_error(fn(_) { "could not encode Intent envelope" })
      |> result.try(fn(frame) { send_frame(state.socket, frame) })
  }
  reply(target, reference, outcome)
  case outcome {
    Ok(Nil) -> connection_loop(state)
    Error(message) -> close_with_transport(state, message)
  }
}

fn close_with_transport(state: ConnectionState, message: String) -> Nil {
  log_transport(message)
  close_connection(state)
}

fn close_connection(state: ConnectionState) -> Nil {
  case state.is_registered {
    True -> agent_channel.unregister_current(state.manager, state.node_name)
    False -> Nil
  }
  close_socket(state.socket)
  let _ = store_connection.close(state.store)
  Nil
}

/// Summary: expires leases and gates, then advances durable probe and compensation schedules.
/// 过期租约与闸门，并推进持久 probe 与补偿日程。
/// Params: manager supplies authenticated asynchronous delivery; no Agent result is awaited.
/// manager 提供经鉴权的异步投递；不等待 Agent 执行结果。
/// Invariants: disconnect is not an input; lease and approval expiry depend only on deadline <= now.
/// 不变量：断连不是输入；租约与批准过期仅取决于 deadline <= now。
pub fn run_reaper(
  database_path: String,
  manager: agent_channel.Manager,
  plans: planner.Plans,
) -> Nil {
  case store_connection.open(database_path) {
    Error(_) -> log_transport("could not open lease reaper store")
    Ok(store) -> reaper_loop(store, manager, plans)
  }
}

fn reaper_loop(
  store: store_connection.Store,
  manager: agent_channel.Manager,
  plans: planner.Plans,
) -> Nil {
  sleep(lease_reaper_interval_ms)
  let now = unix_time_ms()
  let occurred_at = rfc3339_now()
  case node_identity.expire_leases(store:, now:) {
    Ok(_) -> Nil
    Error(_) -> log_transport("lease expiry pass failed")
  }
  case approval_store.expire(store, now, occurred_at) {
    Ok(Nil) -> Nil
    Error(_) -> log_transport("approval expiry pass failed")
  }
  case engine.expire(store, now, occurred_at) {
    Ok(_) -> Nil
    Error(_) -> log_transport("goal budget expiry pass failed")
  }
  case
    orchestration.advance_all(
      store,
      projection.list_services,
      now,
      occurred_at,
      orchestration.dependencies(agent_channel.sender(manager), plans),
    )
  {
    Ok(Nil) -> Nil
    Error(_) -> log_transport("goal orchestration pass failed")
  }
  reaper_loop(store, manager, plans)
}

@external(erlang, "intent_server_ffi", "start_listener")
fn start_listener(
  port: Int,
  database_path: String,
  manager: agent_channel.Manager,
  ca_certificate: String,
  server_certificate: String,
  server_private_key: String,
  revocations: String,
  plans: planner.Plans,
) -> Result(#(Listener, Int), String)

@external(erlang, "intent_server_ffi", "stop_listener")
fn stop_listener(listener: Listener) -> Nil

@external(erlang, "intent_server_ffi", "activate_socket")
fn activate_socket(socket: Socket) -> Result(Nil, String)

@external(erlang, "intent_server_ffi", "next_event")
fn next_event() -> ConnectionEvent

@external(erlang, "intent_server_ffi", "send_frame")
fn send_frame(socket: Socket, frame: BitArray) -> Result(Nil, String)

@external(erlang, "intent_server_ffi", "reply")
fn reply(
  target: ReplyTarget,
  reference: ReplyReference,
  outcome: Result(Nil, String),
) -> Nil

@external(erlang, "intent_server_ffi", "close_socket")
fn close_socket(socket: Socket) -> Nil

@external(erlang, "intent_server_ffi", "unix_time_ms")
fn unix_time_ms() -> Int

@external(erlang, "intent_server_ffi", "rfc3339_now")
fn rfc3339_now() -> String

@external(erlang, "intent_server_ffi", "sleep")
fn sleep(milliseconds: Int) -> Nil

@external(erlang, "intent_server_ffi", "log_transport")
fn log_transport(message: String) -> Nil

@external(erlang, "intent_server_ffi", "log_response")
fn log_response(status: String) -> Nil

@external(erlang, "intent_server_ffi", "log_executor_event")
fn log_executor_event(executor: String, category: String, reason: String) -> Nil

@external(erlang, "intent_server_ffi", "print_listener")
fn print_listener(port: Int) -> Nil

/// Summary: emits the actual bound port for process-level startup diagnostics.
/// 输出实际绑定端口，供进程级启动诊断。
pub fn announce(server: Server) -> Nil {
  print_listener(port(server))
}
