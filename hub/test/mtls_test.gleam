//// Real TLS 1.3 mutual-authentication and certificate-derived view tests.
//// 真实 TLS 1.3 双向认证与证书派生视图测试。

import ninep/runtime as server
import security/tls
import store/connection as store_connection
import store/migrate
import verb/agent_channel

pub type Socket

const fixtures = "../pki/testdata"

@external(erlang, "mtls_test_ffi", "attach")
fn attach(
  port: Int,
  ca_certificate: String,
  certificate: String,
  private_key: String,
) -> Result(Socket, Nil)

@external(erlang, "mtls_test_ffi", "attach_without_certificate")
fn attach_without_certificate(
  port: Int,
  ca_certificate: String,
) -> Result(Socket, Nil)

@external(erlang, "mtls_test_ffi", "attach_tls12")
fn attach_tls12(
  port: Int,
  ca_certificate: String,
  certificate: String,
  private_key: String,
) -> Result(Socket, Nil)

@external(erlang, "mtls_test_ffi", "walk_node")
fn walk_node(socket: Socket) -> Result(String, Nil)

@external(erlang, "mtls_test_ffi", "close")
fn close(socket: Socket) -> Nil

@external(erlang, "store_ffi", "make_temp_dir")
fn make_temp_dir(prefix: String) -> String

@external(erlang, "store_ffi", "remove_recursive")
fn remove_recursive(path: String) -> Nil

@external(erlang, "store_ffi", "priv_dir")
fn priv_dir(app: String) -> Result(String, String)

pub fn mtls_when_operations_and_development_attach_derives_distinct_views_test() {
  with_server(fn(port) {
    let assert Ok(operations) =
      attach(
        port,
        fixtures <> "/ca-cert.pem",
        fixtures <> "/operations-key-cert.pem",
        fixtures <> "/operations-key-key.pem",
      )
    assert walk_node(operations) == Ok("allowed")
    close(operations)

    let assert Ok(development) =
      attach(
        port,
        fixtures <> "/ca-cert.pem",
        fixtures <> "/development-key-cert.pem",
        fixtures <> "/development-key-key.pem",
      )
    assert walk_node(development) == Ok("enoent")
    close(development)
  })
}

pub fn mtls_when_emergency_test_certificate_attaches_retains_goal_channel_test() {
  with_server(fn(port) {
    let assert Ok(emergency) =
      attach(
        port,
        fixtures <> "/ca-cert.pem",
        fixtures <> "/emergency-key-cert.pem",
        fixtures <> "/emergency-key-key.pem",
      )
    assert walk_node(emergency) == Ok("enoent")
    close(emergency)
  })
}

pub fn mtls_when_peer_is_unauthenticated_or_untrusted_rejects_connection_test() {
  with_server(fn(port) {
    let assert Error(Nil) =
      attach_without_certificate(port, fixtures <> "/ca-cert.pem")
    let assert Error(Nil) =
      attach(
        port,
        fixtures <> "/ca-cert.pem",
        fixtures <> "/wrong-key-cert.pem",
        fixtures <> "/wrong-key-key.pem",
      )
    let assert Error(Nil) =
      attach(
        port,
        fixtures <> "/ca-cert.pem",
        fixtures <> "/revoked-key-cert.pem",
        fixtures <> "/revoked-key-key.pem",
      )
    Nil
  })
}

pub fn mtls_when_client_only_supports_tls12_rejects_connection_test() {
  with_server(fn(port) {
    let assert Error(Nil) =
      attach_tls12(
        port,
        fixtures <> "/ca-cert.pem",
        fixtures <> "/operations-key-cert.pem",
        fixtures <> "/operations-key-key.pem",
      )
    Nil
  })
}

fn with_server(run: fn(Int) -> Nil) -> Nil {
  let dir = make_temp_dir("hub-mtls-test")
  let assert Ok(store) = store_connection.open(dir <> "/hub.db")
  let assert Ok(priv) = priv_dir("hub")
  let assert Ok(_) =
    migrate.migrate(store:, migrations_dir: priv <> "/migrations")
  let config =
    tls.Config(
      ca_certificate_file: fixtures <> "/ca-cert.pem",
      server_certificate_file: fixtures <> "/localhost-cert.pem",
      server_private_key_file: fixtures <> "/localhost-key.pem",
      revocation_file: fixtures <> "/revoked.txt",
    )
  let assert Ok(running) =
    server.start(0, store, agent_channel.in_process_stub, config)
  run(server.port(running))
  server.stop(running)
  let assert Ok(_) = store_connection.close(store)
  remove_recursive(dir)
}
