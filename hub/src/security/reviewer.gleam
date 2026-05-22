//// CA-backed reviewer trust and registration-signature verification.
//// CA 支撑的 reviewer 信任与注册签名验证。

/// Summary: file locations for reviewer certificates and their enrollment trust policy.
/// reviewer 证书及其 enrollment 信任策略的文件位置。
/// Invariants: all paths refer to server-only files; no private key is needed for verification.
/// 不变量：所有路径均为服务端文件；验签不需要私钥。
pub type Config {
  Config(
    reviewer_certificate_directory: String,
    ca_certificate_file: String,
    revocation_file: String,
  )
}

/// Summary: verifies one deterministic registration payload against an allowed reviewer.
/// 使用一名获准的 reviewer 验证确定性注册载荷。
/// Params: reviewers is a comma-separated certificate identity set; one valid signature suffices.
/// reviewers 是逗号分隔的证书身份集合；任一有效签名即可通过。
/// Errors: unknown, untrusted, revoked, malformed, or non-matching reviewers all return Error(Nil).
/// 未知、不受信、已吊销、畸形或签名不匹配的 reviewer 均返回 Error(Nil)。
/// Side effects: reads only public certificates and the static revocation list.
/// 副作用：仅读取公开证书与静态吊销列表。
pub fn verify(
  config: Config,
  reviewers: String,
  payload: BitArray,
  signature: BitArray,
) -> Result(Nil, Nil) {
  verify_signature(
    config.reviewer_certificate_directory,
    config.ca_certificate_file,
    config.revocation_file,
    reviewers,
    payload,
    signature,
  )
}

@external(erlang, "certificate_ffi", "verify_reviewer_signature")
fn verify_signature(
  reviewer_directory: String,
  ca_certificate: String,
  revocations: String,
  reviewers: String,
  payload: BitArray,
  signature: BitArray,
) -> Result(Nil, Nil)
