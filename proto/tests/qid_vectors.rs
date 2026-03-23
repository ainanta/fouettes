//! Shared QID vectors and strict serialization boundaries.
//! 共享 QID 向量与严格序列化边界。

use std::fs;
use std::path::Path;

use fouettes_proto::{
    decode_qid, encode, encode_qid, fnv1a64, hash_path, validate_canonical_path, Qid, QidError,
    QidType, Value,
};
use serde_json::Value as Json;

fn vectors() -> Json {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("test-vectors/qid/paths.json");
    let text = fs::read_to_string(&path).unwrap_or_else(|e| panic!("read {}: {e}", path.display()));
    serde_json::from_str(&text).expect("parse QID vectors")
}

fn hex_u64(value: &Json) -> u64 {
    u64::from_str_radix(value.as_str().expect("hex u64 string"), 16).expect("valid hex u64")
}

#[test]
fn fnv1a64_shared_vectors_match_reference_values() {
    let root = vectors();
    for vector in root["hash_vectors"].as_array().expect("hash vectors") {
        let input = vector["input"].as_str().expect("hash input");
        assert_eq!(
            fnv1a64(input.as_bytes()),
            hex_u64(&vector["hash"]),
            "{input}"
        );
    }
}

#[test]
fn canonical_path_shared_vectors_have_expected_acceptance() {
    let root = vectors();
    for path in root["canonical_paths"]
        .as_array()
        .expect("canonical paths")
        .iter()
        .map(|path| path.as_str().expect("canonical path string"))
    {
        assert_eq!(validate_canonical_path(path), Ok(path));
        assert!(hash_path(path).is_ok(), "{path}");
    }
    for path in root["invalid_paths"]
        .as_array()
        .expect("invalid paths")
        .iter()
        .map(|path| path.as_str().expect("invalid path string"))
    {
        assert!(validate_canonical_path(path).is_err(), "{path}");
        assert!(hash_path(path).is_err(), "{path}");
    }
}

#[test]
fn qid_shared_vector_serializes_to_identical_cbor() {
    let root = vectors();
    let vector = &root["qid_vector"];
    let qid_type = match vector["type"].as_u64().expect("QID type") {
        0 => QidType::File,
        0x80 => QidType::Directory,
        other => panic!("unexpected vector type {other}"),
    };
    let qid = Qid::new(
        hex_u64(&vector["path"]),
        qid_type,
        vector["version"].as_u64().expect("QID version") as u32,
    );
    let encoded = encode_qid(&qid);
    let expected: Vec<u8> = vector["hex"]
        .as_str()
        .expect("QID hex")
        .as_bytes()
        .chunks(2)
        .map(|pair| {
            u8::from_str_radix(std::str::from_utf8(pair).expect("hex pair"), 16).expect("hex byte")
        })
        .collect();
    assert_eq!(encoded, expected);
    assert_eq!(decode_qid(&expected), Ok(qid));
}

#[test]
fn decode_qid_when_fields_are_invalid_rejects() {
    let unknown_type = encode(&Value::Map(vec![
        (Value::Text("path".to_owned()), Value::Uint(1)),
        (Value::Text("type".to_owned()), Value::Uint(1)),
        (Value::Text("version".to_owned()), Value::Uint(0)),
    ]));
    assert_eq!(decode_qid(&unknown_type), Err(QidError::UnknownType(1)));

    let overflow = encode(&Value::Map(vec![
        (Value::Text("path".to_owned()), Value::Uint(1)),
        (Value::Text("type".to_owned()), Value::Uint(0)),
        (
            Value::Text("version".to_owned()),
            Value::Uint(u64::from(u32::MAX) + 1),
        ),
    ]));
    assert_eq!(
        decode_qid(&overflow),
        Err(QidError::InvalidField("version"))
    );

    let missing = encode(&Value::Map(vec![(
        Value::Text("path".to_owned()),
        Value::Uint(1),
    )]));
    assert_eq!(decode_qid(&missing), Err(QidError::MissingField("type")));
}
