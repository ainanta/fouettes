//! Deterministic CBOR to JSON projection for local read-only reports.
//! 用于本地只读报告的确定性 CBOR 到 JSON 投影。

use fouettes_proto::Value as CborValue;
use serde_json::{Map as JsonMap, Number as JsonNumber, Value as JsonValue};

/// Summary: converts the shared CBOR model without discarding non-JSON values.
/// 转换共享 CBOR 模型，不丢弃无法直接表示为 JSON 的值。
/// Errors: failed nested conversion and non-finite floats are rejected.
/// 递归转换失败与非有限浮点数会被拒绝。
pub(crate) fn to_json(value: CborValue, field: &str) -> Result<JsonValue, String> {
    match value {
        CborValue::Uint(value) => Ok(JsonValue::Number(value.into())),
        CborValue::Nint(value) if value <= i64::MAX as u64 => {
            Ok(JsonValue::Number((-1 - value as i64).into()))
        }
        CborValue::Nint(value) => Ok(JsonValue::String((-1 - i128::from(value)).to_string())),
        CborValue::Bytes(bytes) => {
            let mut object = JsonMap::new();
            object.insert("$hex".to_owned(), JsonValue::String(hex_bytes(&bytes)));
            Ok(JsonValue::Object(object))
        }
        CborValue::Text(value) => Ok(JsonValue::String(value)),
        CborValue::Array(values) => values
            .into_iter()
            .map(|value| to_json(value, field))
            .collect::<Result<Vec<_>, _>>()
            .map(JsonValue::Array),
        CborValue::Map(entries)
            if entries
                .iter()
                .all(|(key, _)| matches!(key, CborValue::Text(_))) =>
        {
            let mut object = JsonMap::new();
            for (key, value) in entries {
                match key {
                    CborValue::Text(key) => {
                        object.insert(key, to_json(value, field)?);
                    }
                    _ => {
                        return Err(format!("non-text map key in {field}"));
                    }
                }
            }
            Ok(JsonValue::Object(object))
        }
        CborValue::Map(entries) => entries
            .into_iter()
            .map(|(key, value)| {
                let mut pair = JsonMap::new();
                pair.insert("key".to_owned(), to_json(key, field)?);
                pair.insert("value".to_owned(), to_json(value, field)?);
                Ok(JsonValue::Object(pair))
            })
            .collect::<Result<Vec<_>, _>>()
            .map(JsonValue::Array),
        CborValue::Tag(tag, value) => {
            let mut object = JsonMap::new();
            object.insert("tag".to_owned(), JsonValue::Number(tag.into()));
            object.insert("value".to_owned(), to_json(*value, field)?);
            Ok(JsonValue::Object(object))
        }
        CborValue::Float(value) => JsonNumber::from_f64(value)
            .map(JsonValue::Number)
            .ok_or_else(|| format!("non-finite float in {field}")),
        CborValue::Bool(value) => Ok(JsonValue::Bool(value)),
        CborValue::Null => Ok(JsonValue::Null),
        CborValue::Undefined => {
            let mut object = JsonMap::new();
            object.insert("$undefined".to_owned(), JsonValue::Bool(true));
            Ok(JsonValue::Object(object))
        }
        CborValue::Simple(value) => {
            let mut object = JsonMap::new();
            object.insert("$simple".to_owned(), JsonValue::Number(value.into()));
            Ok(JsonValue::Object(object))
        }
    }
}

/// Summary: encodes bytes as lowercase hexadecimal without separators.
/// 将字节编码为无分隔符的小写十六进制。
pub(crate) fn hex_bytes(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut encoded = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        encoded.push(char::from(HEX[usize::from(byte >> 4)]));
        encoded.push(char::from(HEX[usize::from(byte & 0x0f)]));
    }
    encoded
}
