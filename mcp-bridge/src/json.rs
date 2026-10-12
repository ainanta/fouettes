use std::collections::HashSet;
use std::fmt;

use serde::de::{Deserialize, Deserializer, Error as DeError, MapAccess, SeqAccess, Visitor};
use serde_json::Value;

/// Summary: parses one JSON value while rejecting duplicate object keys at every depth.
/// 解析一个 JSON 值，并在每个嵌套层级拒绝重复 object 键。
/// Errors: duplicate decoded keys, malformed JSON and trailing input are rejected.
/// 解码后重复的键、畸形 JSON 及尾随输入均被拒绝。
pub fn parse_strict(input: &str) -> Result<Value, String> {
    let mut deserializer = serde_json::Deserializer::from_str(input);
    UniqueKeys::deserialize(&mut deserializer).map_err(|error| error.to_string())?;
    deserializer.end().map_err(|error| error.to_string())?;
    serde_json::from_str(input).map_err(|error| error.to_string())
}

struct UniqueKeys;

impl<'de> Deserialize<'de> for UniqueKeys {
    fn deserialize<D>(deserializer: D) -> Result<Self, D::Error>
    where
        D: Deserializer<'de>,
    {
        deserializer.deserialize_any(UniqueKeysVisitor)
    }
}

struct UniqueKeysVisitor;

impl<'de> Visitor<'de> for UniqueKeysVisitor {
    type Value = UniqueKeys;

    fn expecting(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str("a JSON value with unique object keys")
    }

    fn visit_bool<E>(self, _value: bool) -> Result<Self::Value, E> {
        Ok(UniqueKeys)
    }

    fn visit_i64<E>(self, _value: i64) -> Result<Self::Value, E> {
        Ok(UniqueKeys)
    }

    fn visit_u64<E>(self, _value: u64) -> Result<Self::Value, E> {
        Ok(UniqueKeys)
    }

    fn visit_i128<E>(self, _value: i128) -> Result<Self::Value, E> {
        Ok(UniqueKeys)
    }

    fn visit_u128<E>(self, _value: u128) -> Result<Self::Value, E> {
        Ok(UniqueKeys)
    }

    fn visit_f64<E>(self, _value: f64) -> Result<Self::Value, E> {
        Ok(UniqueKeys)
    }

    fn visit_str<E>(self, _value: &str) -> Result<Self::Value, E> {
        Ok(UniqueKeys)
    }

    fn visit_string<E>(self, _value: String) -> Result<Self::Value, E> {
        Ok(UniqueKeys)
    }

    fn visit_bytes<E>(self, _value: &[u8]) -> Result<Self::Value, E> {
        Ok(UniqueKeys)
    }

    fn visit_byte_buf<E>(self, _value: Vec<u8>) -> Result<Self::Value, E> {
        Ok(UniqueKeys)
    }

    fn visit_none<E>(self) -> Result<Self::Value, E> {
        Ok(UniqueKeys)
    }

    fn visit_unit<E>(self) -> Result<Self::Value, E> {
        Ok(UniqueKeys)
    }

    fn visit_some<D>(self, deserializer: D) -> Result<Self::Value, D::Error>
    where
        D: Deserializer<'de>,
    {
        UniqueKeys::deserialize(deserializer)
    }

    fn visit_seq<A>(self, mut sequence: A) -> Result<Self::Value, A::Error>
    where
        A: SeqAccess<'de>,
    {
        while sequence.next_element::<UniqueKeys>()?.is_some() {}
        Ok(UniqueKeys)
    }

    fn visit_map<A>(self, mut map: A) -> Result<Self::Value, A::Error>
    where
        A: MapAccess<'de>,
    {
        let mut keys = HashSet::new();
        while let Some(key) = map.next_key::<String>()? {
            if !keys.insert(key) {
                return Err(A::Error::custom("duplicate JSON object key"));
            }
            map.next_value::<UniqueKeys>()?;
        }
        Ok(UniqueKeys)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_strict_when_nested_keys_are_duplicate_rejects() {
        assert!(parse_strict(r#"{"outer":{"a":1,"a":2}}"#).is_err());
    }

    #[test]
    fn parse_strict_when_keys_differ_only_by_escape_rejects() {
        let input = "{\"a\":1,\"\\u0061\":2}";
        assert!(parse_strict(input).is_err());
    }

    #[test]
    fn parse_strict_when_integer_exceeds_u64_preserves_token() {
        let value = parse_strict(r#"{"value":18446744073709551616}"#).expect("parse large integer");
        assert_eq!(value["value"].to_string(), "18446744073709551616");
    }

    #[test]
    fn parse_strict_when_input_is_valid_returns_value() {
        let value = parse_strict(r#"{"value":[1.0,true,null]}"#).expect("parse valid input");
        assert_eq!(value["value"][0].to_string(), "1.0");
    }
}
