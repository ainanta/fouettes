use fouettes_proto::Value;
use serde_json::{Map, Number, Value as JsonValue};

/// Summary: converts one or a concatenated stream of deterministic CBOR items to JSON values.
/// 将一个或拼接的确定性 CBOR 项流转换为 JSON 值。
/// Errors: non-canonical input, non-finite numbers and incomplete items are rejected.
/// 非规范输入、非有限数值及不完整项均被拒绝。
pub fn decode_stream(input: &[u8]) -> Result<Vec<JsonValue>, String> {
    let mut values = Vec::new();
    let mut remaining = input;
    while !remaining.is_empty() {
        let length = item_length(remaining)?;
        let (item, rest) = remaining.split_at(length);
        let decoded = fouettes_proto::decode(item).map_err(|error| error.to_string())?;
        values.push(to_json(decoded)?);
        remaining = rest;
    }
    Ok(values)
}

/// Summary: converts a CBOR data model to a closed JSON representation without dropping bytes.
/// 将 CBOR 数据模型转换为不丢失字节的封闭 JSON 表示。
pub fn to_json(value: Value) -> Result<JsonValue, String> {
    match value {
        Value::Uint(value) => Ok(JsonValue::Number(Number::from(value))),
        Value::Nint(value) => {
            let represented = -1_i128 - i128::from(value);
            let number = represented
                .to_string()
                .parse::<Number>()
                .map_err(|_| "negative CBOR integer cannot be represented in JSON".to_owned())?;
            Ok(JsonValue::Number(number))
        }
        Value::Bytes(value) => Ok(JsonValue::Object(Map::from_iter([(
            "$bytes".to_owned(),
            JsonValue::String(hex(&value)),
        )]))),
        Value::Text(value) => Ok(JsonValue::String(value)),
        Value::Array(values) => values
            .into_iter()
            .map(to_json)
            .collect::<Result<Vec<_>, _>>()
            .map(JsonValue::Array),
        Value::Map(entries) => {
            let text_keys = entries.iter().all(|(key, _)| matches!(key, Value::Text(_)));
            if text_keys {
                let mut object = Map::new();
                for (key, value) in entries {
                    let Value::Text(key) = key else {
                        return Err("CBOR map key classification changed".to_owned());
                    };
                    object.insert(key, to_json(value)?);
                }
                Ok(JsonValue::Object(object))
            } else {
                let pairs = entries
                    .into_iter()
                    .map(|(key, value)| Ok(JsonValue::Array(vec![to_json(key)?, to_json(value)?])))
                    .collect::<Result<Vec<_>, String>>()?;
                Ok(JsonValue::Object(Map::from_iter([(
                    "$map".to_owned(),
                    JsonValue::Array(pairs),
                )])))
            }
        }
        Value::Tag(tag, value) => Ok(JsonValue::Object(Map::from_iter([
            ("$tag".to_owned(), JsonValue::Number(Number::from(tag))),
            ("value".to_owned(), to_json(*value)?),
        ]))),
        Value::Float(value) => Number::from_f64(value)
            .map(JsonValue::Number)
            .ok_or_else(|| "non-finite CBOR float cannot be represented in JSON".to_owned()),
        Value::Bool(value) => Ok(JsonValue::Bool(value)),
        Value::Null => Ok(JsonValue::Null),
        Value::Undefined => Ok(JsonValue::Object(Map::from_iter([(
            "$undefined".to_owned(),
            JsonValue::Bool(true),
        )]))),
        Value::Simple(value) => Ok(JsonValue::Object(Map::from_iter([(
            "$simple".to_owned(),
            JsonValue::Number(Number::from(value)),
        )]))),
    }
}

const MAX_DEPTH: usize = 128;

fn item_length(input: &[u8]) -> Result<usize, String> {
    item_length_at_depth(input, 0)
}

fn item_length_at_depth(input: &[u8], depth: usize) -> Result<usize, String> {
    if depth >= MAX_DEPTH {
        return Err("CBOR nesting depth limit exceeded".to_owned());
    }
    let (argument, header) = argument(input, 0)?;
    match input[0] >> 5 {
        0 | 1 => Ok(header),
        2 | 3 => {
            let length =
                usize::try_from(argument).map_err(|_| "CBOR string is too large".to_owned())?;
            header
                .checked_add(length)
                .filter(|end| *end <= input.len())
                .ok_or_else(|| "truncated CBOR string".to_owned())
        }
        4 => {
            let mut offset = header;
            for _ in 0..argument {
                offset = offset
                    .checked_add(item_length_at_depth(&input[offset..], depth + 1)?)
                    .ok_or_else(|| "CBOR array length overflow".to_owned())?;
            }
            Ok(offset)
        }
        5 => {
            let mut offset = header;
            for _ in 0..argument {
                for _ in 0..2 {
                    offset = offset
                        .checked_add(item_length_at_depth(&input[offset..], depth + 1)?)
                        .ok_or_else(|| "CBOR map length overflow".to_owned())?;
                }
            }
            Ok(offset)
        }
        6 => {
            let value_length = item_length_at_depth(&input[header..], depth + 1)?;
            header
                .checked_add(value_length)
                .ok_or_else(|| "CBOR tag length overflow".to_owned())
        }
        7 => Ok(header),
        _ => Err("unknown CBOR major type".to_owned()),
    }
}

fn argument(input: &[u8], offset: usize) -> Result<(u64, usize), String> {
    let first = *input
        .get(offset)
        .ok_or_else(|| "truncated CBOR header".to_owned())?;
    let additional = first & 0x1F;
    let header_size = match additional {
        0..=23 => return Ok((u64::from(additional), offset + 1)),
        24 => 1,
        25 => 2,
        26 => 4,
        27 => 8,
        _ => return Err("indefinite or reserved CBOR argument".to_owned()),
    };
    let start = offset + 1;
    let end = start
        .checked_add(header_size)
        .ok_or_else(|| "CBOR header length overflow".to_owned())?;
    let bytes = input
        .get(start..end)
        .ok_or_else(|| "truncated CBOR argument".to_owned())?;
    let value = bytes
        .iter()
        .fold(0_u64, |value, byte| (value << 8) | u64::from(*byte));
    Ok((value, end))
}

fn hex(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut output = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        output.push(char::from(DIGITS[(byte >> 4) as usize]));
        output.push(char::from(DIGITS[(byte & 0x0F) as usize]));
    }
    output
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn decode_stream_when_items_are_concatenated_returns_each_value() {
        let first = fouettes_proto::encode(&Value::Map(vec![(
            Value::Text("state".to_owned()),
            Value::Text("working".to_owned()),
        )]));
        let second = fouettes_proto::encode(&Value::Uint(2));
        let values = decode_stream(&[first, second].concat()).expect("decode stream");
        assert_eq!(values, vec![json!({"state": "working"}), json!(2)]);
    }

    #[test]
    fn decode_stream_when_nesting_is_excessive_returns_error_without_recursing_deeply() {
        let mut input = vec![0x81; 100_000];
        input.push(0xF6);
        let error = decode_stream(&input).expect_err("depth limit");
        assert!(error.contains("depth limit"));
    }

    #[test]
    fn to_json_when_integer_is_below_i64_preserves_exact_value() {
        let value = to_json(Value::Nint(u64::MAX)).expect("convert minimum integer");
        assert_eq!(value.to_string(), "-18446744073709551616");
    }

    #[test]
    fn to_json_when_map_key_is_not_text_uses_lossless_pairs() {
        let value = to_json(Value::Map(vec![(Value::Uint(1), Value::Bytes(vec![0xAB]))]))
            .expect("convert map");
        assert_eq!(value, json!({"$map": [[1, {"$bytes": "ab"}]]}));
    }
}
