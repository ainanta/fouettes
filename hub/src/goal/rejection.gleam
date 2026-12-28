//// Structured, non-secret goal submission rejection diagnostics.
//// 结构化、非机密的 Goal 提交拒绝诊断。

import cbor_gleam as cbor
import gleam/option.{type Option, None, Some}

/// Summary: stable machine code and human-readable reason for one rejected submission.
/// 一次被拒提交使用的稳定机器码与人类可读原因。
/// Invariants: reserved_until is Some only for fields whose syntax is retained for M1.
/// 不变量：仅为格式保留到 M1 的字段设置 reserved_until。
pub type Rejection {
  Rejection(
    code: String,
    field: String,
    reason: String,
    reserved_until: Option(String),
  )
}

/// Summary: encodes a rejection as one deterministic CBOR map for audit details.
/// 将拒绝编码为审计详情中的一个确定性 CBOR map。
pub fn to_value(rejection: Rejection) -> cbor.Value {
  cbor.Map([
    #(cbor.Text("code"), cbor.Text(rejection.code)),
    #(cbor.Text("field"), cbor.Text(rejection.field)),
    #(cbor.Text("reason"), cbor.Text(rejection.reason)),
    #(cbor.Text("reserved_until"), case rejection.reserved_until {
      Some(version) -> cbor.Text(version)
      None -> cbor.Null
    }),
  ])
}
