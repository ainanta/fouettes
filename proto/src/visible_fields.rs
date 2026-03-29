//! Default-deny allowlist for fields sent across protocol boundaries.
//! 跨协议边界下发字段的默认拒绝白名单。

/// Summary: QID fields visible in namespace responses and serialized audit data.
/// 命名空间响应与序列化审计数据中可见的 QID 字段。
pub const QID_VISIBLE_FIELDS: [&str; 3] = ["path", "type", "version"];

/// Summary: Intent fields visible on the hub-to-agent protocol boundary.
/// hub→agent 协议边界可见的 Intent 字段。
pub const INTENT_VISIBLE_FIELDS: [&str; 9] = [
    "intent_id",
    "goal_id",
    "fencing_token",
    "idempotency_key",
    "verb",
    "target",
    "args",
    "deadline",
    "saga",
];

/// Summary: nested saga fields visible inside an Intent.
/// Intent 内可见的嵌套 saga 字段。
pub const SAGA_VISIBLE_FIELDS: [&str; 2] = ["step", "compensation"];

/// Summary: union of fields visible in ACK, result, and uncertain responses.
/// ACK、result 与 uncertain 响应中可见字段的并集。
pub const INTENT_RESPONSE_VISIBLE_FIELDS: [&str; 4] = ["intent_id", "status", "result", "reason"];

/// Summary: reports whether a field is visible for the named protocol object.
/// 判断指定协议对象的字段是否可见。
/// Invariants: unknown objects and fields are denied by default.
/// 未知对象与字段一律默认拒绝。
pub fn is_field_visible(object: &str, field: &str) -> bool {
    match object {
        "qid" => QID_VISIBLE_FIELDS.contains(&field),
        "intent" => INTENT_VISIBLE_FIELDS.contains(&field),
        "saga" => SAGA_VISIBLE_FIELDS.contains(&field),
        "intent_response" => INTENT_RESPONSE_VISIBLE_FIELDS.contains(&field),
        _ => false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn qid_fields_are_visible_but_unknown_fields_are_denied() {
        for field in QID_VISIBLE_FIELDS {
            assert!(is_field_visible("qid", field));
        }
        assert!(!is_field_visible("qid", "internal"));
        assert!(!is_field_visible("unknown", "path"));
    }

    #[test]
    fn intent_fields_are_visible_but_unregistered_fields_are_denied() {
        for (object, fields) in [
            ("intent", &INTENT_VISIBLE_FIELDS[..]),
            ("saga", &SAGA_VISIBLE_FIELDS[..]),
            ("intent_response", &INTENT_RESPONSE_VISIBLE_FIELDS[..]),
        ] {
            for field in fields {
                assert!(is_field_visible(object, field));
            }
            assert!(!is_field_visible(object, "internal"));
        }
        assert!(!is_field_visible("intent", "result"));
        assert!(!is_field_visible("intent_response", "goal_id"));
    }
}
