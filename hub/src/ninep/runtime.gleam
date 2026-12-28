//// Fouettes certificate policy and connection setup for the reusable 9P server.
//// 为可复用 9P 服务端接入 Fouettes 证书策略与连接建立逻辑。

import authz/identity
import gleam/result
import namespace/projection
import ninep/handler as connection
import ninep/server as protocol_server
import security/tls
import store/connection as store_connection
import verb/agent_channel
import verb/pipeline

/// Summary: accepted TLS socket owned by one connection process.
/// 由单个连接进程持有的已接受 TLS socket。
pub type Socket =
  protocol_server.Socket

/// Summary: running listener and its bound port.
/// 运行中的监听器及绑定端口。
pub type Server =
  protocol_server.Server

type Revocations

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
  use config <- result.try(listener_config(store, sender, tls_config))
  protocol_server.start(port, config)
}

/// Summary: returns the actual bound port. 返回实际绑定端口。
pub fn port(server: Server) -> Int {
  protocol_server.port(server)
}

/// Summary: stops the listener and closes its listening socket.
/// 停止监听器并关闭监听 socket。
/// Side effects: accepted connections are independent and are not terminated.
/// 已接受连接相互独立，不会被一并终止。
pub fn stop(server: Server) -> Nil {
  protocol_server.stop(server)
}

/// Summary: starts a listener and blocks the calling process indefinitely.
/// 启动监听器并无限期阻塞调用进程。
pub fn run(
  requested_port: Int,
  store: store_connection.Store,
  sender: agent_channel.Sender,
  tls_config: tls.Config,
) -> Result(Nil, String) {
  use config <- result.try(listener_config(store, sender, tls_config))
  protocol_server.run(requested_port, config)
}

fn listener_config(
  store: store_connection.Store,
  sender: agent_channel.Sender,
  tls_config: tls.Config,
) -> Result(protocol_server.Config, String) {
  use revocations <- result.try(load_revocations(tls_config.revocation_file))
  let database_path = store_connection.path(store)
  Ok(
    protocol_server.Config(
      ca_certificate_file: tls_config.ca_certificate_file,
      server_certificate_file: tls_config.server_certificate_file,
      server_private_key_file: tls_config.server_private_key_file,
      verify_certificate: fn(certificate, is_leaf) {
        verify_certificate(certificate, is_leaf, revocations)
      },
      on_connection: fn(socket, certificate) {
        serve_authenticated_connection(
          socket,
          database_path,
          sender,
          certificate,
        )
      },
    ),
  )
}

fn verify_certificate(
  certificate: BitArray,
  is_leaf: Bool,
  revocations: Revocations,
) -> Result(Nil, String) {
  case is_revoked(certificate, revocations) {
    True -> Error("certificate revoked")
    False ->
      case is_leaf {
        True ->
          approval_identity_from_der(certificate)
          |> result.map(fn(_) { Nil })
        False -> Ok(Nil)
      }
  }
}

fn serve_authenticated_connection(
  socket: Socket,
  database_path: String,
  sender: agent_channel.Sender,
  certificate: BitArray,
) -> Nil {
  case approval_identity_from_der(certificate) {
    Error(_) -> protocol_server.close(socket)
    Ok(#(name, encoded_key_class, node_class)) ->
      serve_connection(
        socket,
        database_path,
        sender,
        name,
        encoded_key_class,
        node_class,
        fingerprint_from_der(certificate),
      )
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
    Error(Nil) -> protocol_server.close(socket)
    Ok(connection_identity) ->
      case store_connection.open(database_path) {
        Error(_) -> protocol_server.close(socket)
        Ok(store) ->
          protocol_server.serve(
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

@external(erlang, "certificate_ffi", "load_revocations")
fn load_revocations(path: String) -> Result(Revocations, String)

@external(erlang, "certificate_ffi", "is_revoked")
fn is_revoked(certificate: BitArray, revocations: Revocations) -> Bool

@external(erlang, "certificate_ffi", "approval_identity_from_der")
fn approval_identity_from_der(
  certificate: BitArray,
) -> Result(#(String, String, String), String)

@external(erlang, "certificate_ffi", "fingerprint_from_der")
fn fingerprint_from_der(certificate: BitArray) -> String
