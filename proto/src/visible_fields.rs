//! Default-deny allowlist for fields sent across protocol boundaries.
//! 跨协议边界下发字段的默认拒绝白名单。

/// Summary: QID fields visible in namespace responses and serialized audit data.
/// 命名空间响应与序列化审计数据中可见的 QID 字段。
pub const QID_VISIBLE_FIELDS: [&str; 3] = ["path", "type", "version"];

/// Summary: reports whether a field is visible for the named protocol object.
/// 判断指定协议对象的字段是否可见。
/// Invariants: unknown objects and fields are denied by default.
/// 未知对象与字段一律默认拒绝。
pub fn is_field_visible(object: &str, field: &str) -> bool {
    match object {
        "qid" => QID_VISIBLE_FIELDS.contains(&field),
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
}
