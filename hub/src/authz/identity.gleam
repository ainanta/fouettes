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
  Identity(name: String, key_class: KeyClass)
}

/// Summary: identity assignment failures.
/// 身份分配失败类别。
pub type AssignmentError {
  KeyClassUnavailable(key_class: KeyClass)
}

/// Summary: assigns an identity only to key classes enabled in M0.
/// 仅为 M0 启用的密钥类别分配身份。
/// Errors: Audit and Emergency return KeyClassUnavailable.
/// 审计与紧急类别返回 KeyClassUnavailable。
pub fn assign(
  name: String,
  key_class: KeyClass,
) -> Result(Identity, AssignmentError) {
  case key_class {
    Operations | Development -> Ok(Identity(name:, key_class:))
    Audit | Emergency -> Error(KeyClassUnavailable(key_class:))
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

/// Summary: returns the built-in operations identity for the loopback skeleton.
/// 返回回环骨架使用的内置运维身份。
/// Invariants: this placeholder contains no credential and is replaced by the
/// authenticated connection identity when transport authentication is wired.
/// 不变量：该占位身份不含凭据；传输认证接线后由已认证连接身份替代。
pub fn stub_operations() -> Identity {
  Identity(name: "loopback-operations", key_class: Operations)
}
