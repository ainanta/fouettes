//// TLS transport and BEAM process wiring for the 9P server.
//// 9P 服务端的 TLS 传输与 BEAM 进程接线。

import authz/identity
import gleam/int
import gleam/io
import gleam/result
import namespace/projection
import ninep/connection
import ninep/wire
import security/tls
import store/connection as store_connection
import verb/agent_channel
import verb/pipeline

/// Summary: accepted TLS socket owned by one connection process.
/// 由单个连接进程持有的已接受 TLS socket。
pub type Socket

/// Summary: listener process identifier. 监听进程标识。
pub type Listener

/// Summary: running listener and its bound port. 运行中的监听器及绑定端口。
pub opaque type Server {
  Server(listener: Listener, port: Int)
}

type ReadFailure {
  Closed
  FrameTooLarge(size: Int, limit: Int)
  InvalidFrameSize(size: Int)
  Transport(message: String)
}

/// Summary: starts a loopback mTLS listener with one BEAM process per connection.
/// 启动回环 mTLS 监听器，每个连接使用一个 BEAM 进程。
/// Params: port 0 requests an ephemeral port; store must already be migrated.
/// port 为 0 时请求临时端口；store 必须已完成迁移。
/// Invariants: accepted connections open independent stores at the same path;
/// no SQLite handle is shared across owner processes.
/// 不变量：已接受连接在同一路径打开独立存储句柄；SQLite 句柄不跨属主进程共享。
/// Errors: returns listener setup failures without terminating the caller.
/// 监听建立失败时返回错误，不终止调用方。
pub fn start(
  port: Int,
  store: store_connection.Store,
  sender: agent_channel.Sender,
  tls_config: tls.Config,
) -> Result(Server, String) {
  case
    start_listener(
      port,
      store_connection.path(store),
      sender,
      tls_config.ca_certificate_file,
      tls_config.server_certificate_file,
      tls_config.server_private_key_file,
      tls_config.revocation_file,
    )
  {
    Ok(#(listener, bound_port)) -> Ok(Server(listener:, port: bound_port))
    Error(message) -> Error(message)
  }
}

/// Summary: returns the actual bound port. 返回实际绑定端口。
pub fn port(server: Server) -> Int {
  server.port
}

/// Summary: stops the listener and closes its listening socket.
/// 停止监听器并关闭监听 socket。
/// Side effects: accepted connections are independent and are not terminated.
/// 已接受连接相互独立，不会被一并终止。
pub fn stop(server: Server) -> Nil {
  stop_listener(server.listener)
}

/// Summary: starts a listener and blocks the calling process indefinitely.
/// 启动监听器并无限期阻塞调用进程。
pub fn run(
  requested_port: Int,
  store: store_connection.Store,
  sender: agent_channel.Sender,
  tls_config: tls.Config,
) -> Result(Nil, String) {
  case start(requested_port, store, sender, tls_config) {
    Error(message) -> Error(message)
    Ok(server) -> {
      io.println(
        "9P2000.L listening on 127.0.0.1:" <> int.to_string(port(server)),
      )
      await_forever()
      Ok(Nil)
    }
  }
}

/// Summary: binds a certificate-authenticated identity to one accepted TLS socket.
/// 将证书认证身份绑定到一个已接受的 TLS socket。
/// Concurrency: exactly one handshake-owner process calls this for each accepted socket.
/// 每个已接受 socket 恰好由其握手属主进程调用一次。
/// Invariants: unauthenticated sockets never reach the 9P connection loop.
/// 不变量：未认证 socket 绝不进入 9P 连接循环。
pub fn serve_connection(
  socket: Socket,
  database_path: String,
  sender: agent_channel.Sender,
  name: String,
  encoded_key_class: String,
  node_class: String,
  fingerprint: String,
) -> Nil {
  case
    authenticated_identity(name, encoded_key_class, node_class, fingerprint)
  {
    Error(Nil) -> close_socket(socket)
    Ok(connection_identity) ->
      case store_connection.open(database_path) {
        Error(_) -> {
          log_transport("could not open connection store")
          close_socket(socket)
        }
        Ok(store) ->
          connection_loop(
            socket,
            connection.new_state_with_dependencies(
              store,
              projection.list_services,
              connection_identity,
              pipeline.dependencies_with_sender(sender),
            ),
          )
      }
  }
}

fn authenticated_identity(
  name: String,
  encoded_key_class: String,
  node_class: String,
  fingerprint: String,
) -> Result(identity.Identity, Nil) {
  let key_class = case encoded_key_class {
    "operations" -> Ok(identity.Operations)
    "development" -> Ok(identity.Development)
    "emergency" -> Ok(identity.Emergency)
    _ -> Error(Nil)
  }
  case key_class {
    Error(Nil) -> Error(Nil)
    Ok(class) ->
      identity.assign(name, class, node_class, fingerprint)
      |> result.replace_error(Nil)
  }
}

fn connection_loop(socket: Socket, state: connection.State) -> Nil {
  case read_frame(socket, connection.msize(state)) {
    Ok(frame) -> {
      let outcome = connection.handle_frame(state, frame)
      case send_frame(socket, wire.encode_response(outcome.response)) {
        Error(message) -> {
          log_transport(message)
          close_connection(socket, outcome.state)
        }
        Ok(Nil) ->
          case outcome.close {
            True -> close_connection(socket, outcome.state)
            False -> connection_loop(socket, outcome.state)
          }
      }
    }
    Error(Closed) -> close_connection(socket, state)
    Error(FrameTooLarge(size:, limit:)) -> {
      log_frame_too_large(size, limit)
      close_connection(socket, state)
    }
    Error(InvalidFrameSize(size:)) -> {
      log_invalid_frame_size(size)
      close_connection(socket, state)
    }
    Error(Transport(message:)) -> {
      log_transport(message)
      close_connection(socket, state)
    }
  }
}

fn close_connection(socket: Socket, state: connection.State) -> Nil {
  connection.close_state(state)
  close_socket(socket)
}

@external(erlang, "ninep_server_ffi", "start_listener")
fn start_listener(
  port: Int,
  database_path: String,
  sender: agent_channel.Sender,
  ca_certificate: String,
  server_certificate: String,
  server_private_key: String,
  revocations: String,
) -> Result(#(Listener, Int), String)

@external(erlang, "ninep_server_ffi", "stop_listener")
fn stop_listener(listener: Listener) -> Nil

@external(erlang, "ninep_server_ffi", "read_frame")
fn read_frame(socket: Socket, limit: Int) -> Result(BitArray, ReadFailure)

@external(erlang, "ninep_server_ffi", "send_frame")
fn send_frame(socket: Socket, frame: BitArray) -> Result(Nil, String)

@external(erlang, "ninep_server_ffi", "close_socket")
fn close_socket(socket: Socket) -> Nil

@external(erlang, "ninep_server_ffi", "log_frame_too_large")
fn log_frame_too_large(size: Int, limit: Int) -> Nil

@external(erlang, "ninep_server_ffi", "log_invalid_frame_size")
fn log_invalid_frame_size(size: Int) -> Nil

@external(erlang, "ninep_server_ffi", "log_transport")
fn log_transport(message: String) -> Nil

@external(erlang, "ninep_server_ffi", "await_forever")
fn await_forever() -> Nil
