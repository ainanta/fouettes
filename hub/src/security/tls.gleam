//// Server-only TLS file configuration and environment loading.
//// 服务端 TLS 文件配置与环境变量加载。

/// Summary: mandatory certificate, key, trust, and revocation files for the 9P listener.
/// 9P 监听器必需的证书、私钥、信任库与吊销文件。
/// Invariants: there is no plaintext or verification-disabled alternative.
/// 不变量：不存在明文或关闭证书校验的替代配置。
pub type Config {
  Config(
    ca_certificate_file: String,
    server_certificate_file: String,
    server_private_key_file: String,
    revocation_file: String,
  )
}

/// Summary: loads all mandatory TLS paths from server environment variables.
/// 从服务端环境变量加载全部必需 TLS 路径。
/// Errors: any absent or empty path is rejected; no certificate material is logged.
/// 任一路径缺失或为空均被拒绝；不记录证书材料内容。
pub fn from_env() -> Result(Config, String) {
  case read_tls_paths() {
    Ok(#(ca_certificate, server_certificate, server_key, revocations)) ->
      Ok(Config(
        ca_certificate_file: ca_certificate,
        server_certificate_file: server_certificate,
        server_private_key_file: server_key,
        revocation_file: revocations,
      ))
    Error(message) -> Error(message)
  }
}

@external(erlang, "ninep_server_ffi", "tls_paths_from_env")
fn read_tls_paths() -> Result(#(String, String, String, String), String)
