//! Property tests: decode(encode(v)) == v for every representable value.
//! 属性测试：任意可表示的值均满足 decode(encode(v)) == v。

use fouettes_proto::{decode, encode, Value};
use proptest::prelude::*;
use proptest::test_runner::Config as ProptestConfig;

/// Summary: number of generated cases; `CBOR_PROTEST_CASES` overrides the 100k default.
/// 生成用例数；`CBOR_PROTEST_CASES` 环境变量可覆盖默认的 10 万。
fn case_count() -> u32 {
    std::env::var("CBOR_PROTEST_CASES")
        .ok()
        .and_then(|s| s.parse().ok())
        .unwrap_or(100_000)
}

/// Summary: canonical map from arbitrary pairs: sorted length-first by encoded key, deduped.
/// 由任意键值对构造规范 map：按键编码 length-first 排序并去重。
fn canonical_map(pairs: Vec<(Value, Value)>) -> Value {
    let mut entries: Vec<(Vec<u8>, Value, Value)> =
        pairs.into_iter().map(|(k, v)| (encode(&k), k, v)).collect();
    entries.sort_by(|a, b| a.0.len().cmp(&b.0.len()).then_with(|| a.0.cmp(&b.0)));
    entries.dedup_by(|a, b| a.0 == b.0);
    Value::Map(entries.into_iter().map(|(_, k, v)| (k, v)).collect())
}

fn arb_value() -> impl Strategy<Value = Value> {
    let leaf = prop_oneof![
        any::<u64>().prop_map(Value::Uint),
        any::<u64>().prop_map(Value::Nint),
        prop::collection::vec(any::<u8>(), 0..16).prop_map(Value::Bytes),
        prop::collection::vec(any::<char>(), 0..12)
            .prop_map(|chars| chars.into_iter().collect::<String>())
            .prop_map(Value::Text),
        any::<f64>()
            .prop_filter("no NaN or Infinity in the ledger model", |f| f.is_finite())
            .prop_map(Value::Float),
        any::<bool>().prop_map(Value::Bool),
        Just(Value::Null),
        Just(Value::Undefined),
        prop_oneof![
            (0u8..=19).prop_map(Value::Simple),
            (32u8..=255).prop_map(Value::Simple),
        ],
    ];
    leaf.prop_recursive(4, 64, 8, |inner| {
        prop_oneof![
            prop::collection::vec(inner.clone(), 0..8).prop_map(Value::Array),
            prop::collection::vec((inner.clone(), inner.clone()), 0..8).prop_map(canonical_map),
            (any::<u64>(), inner).prop_map(|(tag, v)| Value::Tag(tag, Box::new(v))),
        ]
    })
}

proptest! {
    #![proptest_config(ProptestConfig {
        cases: case_count(),
        ..ProptestConfig::default()
    })]

    #[test]
    fn decode_encode_roundtrips_any_value(value in arb_value()) {
        let bytes = encode(&value);
        let decoded = decode(&bytes).expect("own encoding must decode");
        prop_assert_eq!(decoded, value);
    }

    #[test]
    fn encode_is_deterministic(value in arb_value()) {
        prop_assert_eq!(encode(&value), encode(&value));
    }
}
