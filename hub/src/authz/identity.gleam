//// Connection identity and key-class assignment rules.
//// 连接身份与密钥类别分配规则。

/// Summary: key classes recognized by the namespace policy.
/// 命名空间策略识别的密钥类别。
pub type KeyClass {
  Audit
  Operations
  Development
  Emergency
}

/// Summary: authenticated connection identity without key material.
/// 不含密钥材料的已认证连接身份。
pub opaque type Identity {
  Identity(
    name: String,
    key_class: KeyClass,
    node_class: String,
    fingerprint: String,
  )
}

/// Summary: identity assignment failures.
/// 身份分配失败类别。
pub type AssignmentError {
  KeyClassUnavailable(key_class: KeyClass)
}

/// Summary: assigns an authenticated identity and its public certificate fingerprint.
/// 分配已认证身份及其公开证书指纹。
/// Errors: Audit returns KeyClassUnavailable; Emergency remains a reserved approval path,
/// but normal enrollment does not issue it. Audit 返回 KeyClassUnavailable；
/// Emergency 保留批准路径，但正常 enrollment 不签发。
pub fn assign(
  name: String,
  key_class: KeyClass,
  node_class: String,
  fingerprint: String,
) -> Result(Identity, AssignmentError) {
  case key_class {
    Operations | Development | Emergency ->
      Ok(Identity(name:, key_class:, node_class:, fingerprint:))
    Audit -> Error(KeyClassUnavailable(key_class:))
  }
}

/// Summary: returns the identity's key class. 返回身份的密钥类别。
pub fn key_class(identity: Identity) -> KeyClass {
  identity.key_class
}

/// Summary: returns the non-secret identity name used for journal attribution.
/// 返回用于 journal 归因的非机密身份名称。
pub fn name(identity: Identity) -> String {
  identity.name
}

/// Summary: returns the authenticated certificate's node class.
/// 返回已认证证书中的节点类别。
pub fn node_class(identity: Identity) -> String {
  identity.node_class
}

/// Summary: returns the authenticated certificate's public SHA-256 fingerprint.
/// 返回已认证证书的公开 SHA-256 指纹。
pub fn fingerprint(identity: Identity) -> String {
  identity.fingerprint
}
