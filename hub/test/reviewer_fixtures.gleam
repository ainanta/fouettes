//// TEST ONLY: shared CA-backed registration signing helpers.
//// 仅测试：共享的 CA 注册签名辅助函数。

import security/reviewer
import store/registry

const fixture_directory = "../pki/testdata"

pub fn config() -> reviewer.Config {
  reviewer.Config(
    reviewer_certificate_directory: fixture_directory,
    ca_certificate_file: fixture_directory <> "/ca-cert.pem",
    revocation_file: fixture_directory <> "/revoked.txt",
  )
}

pub fn verifier() -> registry.Verifier {
  registry.ca_verifier(config())
}

pub fn signed(verb: registry.Verb) -> registry.Verb {
  signed_with(verb, "operations-key")
}

pub fn signed_with(verb: registry.Verb, identity: String) -> registry.Verb {
  let payload = registry.signing_payload(verb)
  let assert Ok(signature) =
    sign(fixture_directory <> "/" <> identity <> "-key.pem", payload)
  registry.Verb(..verb, signature:)
}

@external(erlang, "reviewer_test_ffi", "sign")
fn sign(private_key: String, payload: BitArray) -> Result(BitArray, Nil)
