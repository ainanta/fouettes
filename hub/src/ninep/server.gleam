//// TCP transport and BEAM process wiring for the 9P server.
//// 9P 服务端的 TCP 传输与 BEAM 进程接线。

import gleam/int
import gleam/io
import ninep/connection
import ninep/wire

/// Summary: accepted TCP socket owned by one connection process.
/// 由单个连接进程持有的已接受 TCP socket。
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

/// Summary: starts a loopback TCP listener with one BEAM process per connection.
/// 启动回环 TCP 监听器，每个连接使用一个 BEAM 进程。
/// Params: port 0 requests an ephemeral port; other values must be valid TCP ports.
/// port 为 0 时请求临时端口；其他值必须是合法 TCP 端口。
/// Errors: returns listener setup failures without terminating the caller.
/// 监听建立失败时返回错误，不终止调用方。
pub fn start(port: Int) -> Result(Server, String) {
  case start_listener(port) {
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
pub fn run(requested_port: Int) -> Result(Nil, String) {
  case start(requested_port) {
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

/// Summary: runs the accepted socket loop after ownership transfer.
/// 在 socket 属主转移后运行已接受连接的处理循环。
/// Concurrency: exactly one process calls this for each accepted socket.
/// 每个已接受 socket 恰好由一个进程调用。
pub fn serve_connection(socket: Socket) -> Nil {
  case await_start() {
    Ok(Nil) -> connection_loop(socket, connection.new_state())
    Error(Nil) -> close_socket(socket)
  }
}

fn connection_loop(socket: Socket, state: connection.State) -> Nil {
  case read_frame(socket, connection.msize(state)) {
    Ok(frame) -> {
      let outcome = connection.handle_frame(state, frame)
      case send_frame(socket, wire.encode_response(outcome.response)) {
        Error(message) -> {
          log_transport(message)
          close_socket(socket)
        }
        Ok(Nil) ->
          case outcome.close {
            True -> close_socket(socket)
            False -> connection_loop(socket, outcome.state)
          }
      }
    }
    Error(Closed) -> close_socket(socket)
    Error(FrameTooLarge(size:, limit:)) -> {
      log_frame_too_large(size, limit)
      close_socket(socket)
    }
    Error(InvalidFrameSize(size:)) -> {
      log_invalid_frame_size(size)
      close_socket(socket)
    }
    Error(Transport(message:)) -> {
      log_transport(message)
      close_socket(socket)
    }
  }
}

@external(erlang, "ninep_server_ffi", "start_listener")
fn start_listener(port: Int) -> Result(#(Listener, Int), String)

@external(erlang, "ninep_server_ffi", "stop_listener")
fn stop_listener(listener: Listener) -> Nil

@external(erlang, "ninep_server_ffi", "await_start")
fn await_start() -> Result(Nil, Nil)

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
