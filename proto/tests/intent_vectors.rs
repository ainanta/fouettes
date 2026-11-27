//! Shared Intent and response vectors, ULID boundaries, and strict message decoding.
//! 共享 Intent 与响应向量、ULID 边界及严格消息解码。

use std::fs;
use std::path::{Path, PathBuf};

use fouettes_proto::{
    decode, encode, ExecutionError, Intent, IntentError, IntentResponse, Saga, Ulid, UlidError,
    Value,
};
use serde_json::Value as Json;

fn vector_documents() -> Vec<(PathBuf, Json)> {
    let directory = Path::new(env!("CARGO_MANIFEST_DIR")).join("test-vectors/intent");
    let mut paths: Vec<PathBuf> = fs::read_dir(&directory)
        .unwrap_or_else(|error| panic!("read {}: {error}", directory.display()))
        .map(|entry| entry.expect("vector directory entry").path())
        .filter(|path| {
            path.extension()
                .is_some_and(|extension| extension == "json")
        })
        .collect();
    paths.sort();
    paths
        .into_iter()
        .map(|path| {
            let text = fs::read_to_string(&path)
                .unwrap_or_else(|error| panic!("read {}: {error}", path.display()));
            let document = serde_json::from_str(&text)
                .unwrap_or_else(|error| panic!("parse {}: {error}", path.display()));
            (path, document)
        })
        .collect()
}

fn decode_hex(text: &str) -> Vec<u8> {
    assert!(text.len().is_multiple_of(2), "hex must contain whole bytes");
    text.as_bytes()
        .as_chunks::<2>()
        .0
        .iter()
        .map(|pair| {
            let pair = std::str::from_utf8(pair).expect("hex pair is ASCII");
            u8::from_str_radix(pair, 16).expect("valid hex byte")
        })
        .collect()
}

fn bytes_from_json(value: &Json) -> Vec<u8> {
    decode_hex(value["$bytes"].as_str().expect("byte-string hex"))
}

fn intent_from_json(document: &Json) -> Intent {
    let decoded = &document["decoded"];
    let saga = &decoded["saga"];
    Intent {
        intent_id: Ulid::parse(decoded["intent_id"].as_str().expect("intent id"))
            .expect("valid vector ULID"),
        goal_id: decoded["goal_id"].as_str().expect("goal id").to_owned(),
        fencing_token: decoded["fencing_token"].as_u64().expect("fencing token"),
        idempotency_key: decoded["idempotency_key"]
            .as_str()
            .expect("idempotency key")
            .to_owned(),
        idempotent: decoded["idempotent"].as_bool().unwrap_or(false),
        touches_data: decoded["touches_data"].as_bool().unwrap_or(false),
        verb: decoded["verb"].as_str().expect("verb").to_owned(),
        target: decoded["target"].as_str().expect("target").to_owned(),
        args: bytes_from_json(&decoded["args"]),
        deadline: decoded["deadline"].as_u64().expect("deadline"),
        saga: Saga {
            step: saga["step"].as_u64().expect("saga step"),
            compensation: saga["compensation"]
                .as_array()
                .expect("compensation list")
                .iter()
                .map(|item| item.as_str().expect("compensation verb").to_owned())
                .collect(),
        },
    }
}

fn response_from_json(document: &Json) -> IntentResponse {
    let decoded = &document["decoded"];
    let intent_id =
        Ulid::parse(decoded["intent_id"].as_str().expect("intent id")).expect("valid vector ULID");
    match decoded["status"].as_str().expect("response status") {
        "ack" => IntentResponse::Ack { intent_id },
        "result" => IntentResponse::Result {
            intent_id,
            result: bytes_from_json(&decoded["result"]),
        },
        "failure" => IntentResponse::Failure {
            intent_id,
            error: ExecutionError {
                code: decoded["error"]["code"]
                    .as_str()
                    .expect("failure code")
                    .to_owned(),
                message: decoded["error"]["message"]
                    .as_str()
                    .expect("failure message")
                    .to_owned(),
            },
        },
        "uncertain" => IntentResponse::Uncertain {
            intent_id,
            reason: decoded["reason"]
                .as_str()
                .expect("uncertain reason")
                .to_owned(),
        },
        "rejected" => IntentResponse::Rejected {
            intent_id,
            reason: decoded["reason"]
                .as_str()
                .expect("rejection reason")
                .to_owned(),
        },
        status => panic!("unexpected response status {status}"),
    }
}

#[test]
fn intent_shared_vectors_when_encoded_match_hex_and_round_trip() {
    let mut count = 0;
    for (path, document) in vector_documents()
        .into_iter()
        .filter(|(_, document)| document["message"] == "intent")
    {
        let intent = intent_from_json(&document);
        let expected = decode_hex(document["hex"].as_str().expect("vector hex"));
        let encoded = intent
            .encode()
            .unwrap_or_else(|error| panic!("encode {}: {error}", path.display()));
        assert_eq!(encoded, expected, "encoding mismatch in {}", path.display());
        assert_eq!(
            Intent::decode(&expected).as_ref(),
            Ok(&intent),
            "decoding mismatch in {}",
            path.display()
        );
        count += 1;
    }
    assert!(count >= 10, "at least ten Intent vectors are required");
}

#[test]
fn response_shared_vectors_when_encoded_match_hex_and_round_trip() {
    let mut count = 0;
    for (path, document) in vector_documents()
        .into_iter()
        .filter(|(_, document)| document["message"] == "response")
    {
        let response = response_from_json(&document);
        let expected = decode_hex(document["hex"].as_str().expect("vector hex"));
        let encoded = response
            .encode()
            .unwrap_or_else(|error| panic!("encode {}: {error}", path.display()));
        assert_eq!(encoded, expected, "encoding mismatch in {}", path.display());
        assert_eq!(
            IntentResponse::decode(&expected).as_ref(),
            Ok(&response),
            "decoding mismatch in {}",
            path.display()
        );
        count += 1;
    }
    assert_eq!(
        count, 5,
        "ACK, result, failure, uncertain, and rejected each need a vector"
    );
}

#[test]
fn ulid_generate_when_given_standard_parts_returns_canonical_text() {
    let random = [0xd6, 0x76, 0x4c, 0x61, 0xef, 0xb9, 0x93, 0x02, 0xbd, 0x5b];
    let id = Ulid::generate(0x0156_3e3a_b5d3, random).expect("valid timestamp");
    assert_eq!(id.to_string(), "01ARZ3NDEKTSV4RRFFQ69G5FAV");
    assert_eq!(id.timestamp_ms(), 0x0156_3e3a_b5d3);
    assert_eq!(&id.as_bytes()[6..], &random);
}

#[test]
fn ulid_parse_when_lowercase_returns_same_identifier() {
    let upper = Ulid::parse("01ARZ3NDEKTSV4RRFFQ69G5FAV").expect("uppercase ULID");
    let lower = Ulid::parse("01arz3ndektsv4rrffq69g5fav").expect("lowercase ULID");
    assert_eq!(lower, upper);
    assert_eq!(lower.to_string(), "01ARZ3NDEKTSV4RRFFQ69G5FAV");
    assert_eq!(Ulid::parse(&upper.to_string()), Ok(upper));
}

#[test]
fn ulid_parse_when_input_is_invalid_rejects_without_normalizing() {
    assert_eq!(Ulid::parse("short"), Err(UlidError::InvalidLength));
    assert_eq!(
        Ulid::parse("01ARZ3NDEKTSV4RRFFQ69G5FAI"),
        Err(UlidError::InvalidCharacter(25))
    );
    assert_eq!(
        Ulid::parse("81ARZ3NDEKTSV4RRFFQ69G5FAV"),
        Err(UlidError::Overflow)
    );
    assert_eq!(
        Ulid::generate(0x0001_0000_0000_0000, [0; 10]),
        Err(UlidError::TimestampOutOfRange)
    );
}

fn minimal_intent() -> Intent {
    Intent {
        intent_id: Ulid::generate(1, [0; 10]).expect("valid timestamp"),
        goal_id: "goal".to_owned(),
        fencing_token: 1,
        idempotency_key: "key".to_owned(),
        idempotent: true,
        touches_data: false,
        verb: "deploy".to_owned(),
        target: "/svc/web".to_owned(),
        args: Vec::new(),
        deadline: 10,
        saga: Saga {
            step: 0,
            compensation: vec!["rollback".to_owned()],
        },
    }
}

#[test]
fn intent_encode_when_compensation_is_empty_rejects() {
    let mut intent = minimal_intent();
    intent.saga.compensation.clear();
    assert_eq!(intent.encode(), Err(IntentError::EmptyCompensation));
}

#[test]
fn intent_decode_when_legacy_idempotent_is_absent_defaults_to_false() {
    let encoded = minimal_intent().encode().expect("valid Intent");
    let Value::Map(entries) = decode(&encoded).expect("decode valid map") else {
        panic!("Intent must encode as a map");
    };
    let entries = entries
        .into_iter()
        .filter(|(key, _)| key != &Value::Text("idempotent".to_owned()))
        .collect();
    let decoded = Intent::decode(&encode(&Value::Map(entries))).expect("legacy Intent");
    assert!(!decoded.idempotent);
}

#[test]
fn intent_decode_when_legacy_touches_data_is_absent_defaults_to_false() {
    let encoded = minimal_intent().encode().expect("valid Intent");
    let Value::Map(entries) = decode(&encoded).expect("decode valid map") else {
        panic!("Intent must encode as a map");
    };
    let entries = entries
        .into_iter()
        .filter(|(key, _)| key != &Value::Text("touches_data".to_owned()))
        .collect();
    let decoded = Intent::decode(&encode(&Value::Map(entries))).expect("legacy Intent");
    assert!(!decoded.touches_data);
}

#[test]
fn intent_decode_when_field_is_unknown_rejects() {
    let encoded = minimal_intent().encode().expect("valid Intent");
    let Value::Map(mut entries) = decode(&encoded).expect("decode valid map") else {
        panic!("Intent must encode as a map");
    };
    entries.push((Value::Text("internal".to_owned()), Value::Null));
    let modified = encode(&Value::Map(entries));
    assert_eq!(
        Intent::decode(&modified),
        Err(IntentError::InvalidField("unknown field"))
    );
}

#[test]
fn intent_decode_when_identifier_has_wrong_length_rejects() {
    let encoded = minimal_intent().encode().expect("valid Intent");
    let Value::Map(mut entries) = decode(&encoded).expect("decode valid map") else {
        panic!("Intent must encode as a map");
    };
    for (key, value) in &mut entries {
        if key == &Value::Text("intent_id".to_owned()) {
            *value = Value::Bytes(vec![0; 15]);
        }
    }
    let modified = encode(&Value::Map(entries));
    assert_eq!(
        Intent::decode(&modified),
        Err(IntentError::InvalidField("intent_id"))
    );
}

#[test]
fn response_decode_when_variant_payload_does_not_match_rejects() {
    let identifier = Value::Bytes(vec![0; 16]);
    let ack_with_result = encode(&Value::Map(vec![
        (Value::Text("intent_id".to_owned()), identifier.clone()),
        (
            Value::Text("status".to_owned()),
            Value::Text("ack".to_owned()),
        ),
        (Value::Text("result".to_owned()), Value::Bytes(Vec::new())),
    ]));
    assert_eq!(
        IntentResponse::decode(&ack_with_result),
        Err(IntentError::InvalidField("ack payload"))
    );

    let result_without_payload = encode(&Value::Map(vec![
        (Value::Text("intent_id".to_owned()), identifier),
        (
            Value::Text("status".to_owned()),
            Value::Text("result".to_owned()),
        ),
    ]));
    assert_eq!(
        IntentResponse::decode(&result_without_payload),
        Err(IntentError::MissingField("result"))
    );
}

#[test]
fn data_result_when_snapshot_is_canonical_round_trips_and_rejects_overflow() {
    let response = IntentResponse::DataResult {
        intent_id: Ulid::from_bytes([7; 16]),
        result: vec![0xa0],
        snapshot_id: "01ARZ3NDEKTSV4RRFFQ69G5FAV".to_owned(),
    };
    let encoded = response.encode().expect("valid data result");
    assert_eq!(IntentResponse::decode(&encoded), Ok(response));
    assert!(fouettes_proto::visible_fields::is_field_visible(
        "intent_response",
        "snapshot_id"
    ));

    let invalid = IntentResponse::DataResult {
        intent_id: Ulid::from_bytes([7; 16]),
        result: vec![0xa0],
        snapshot_id: "81ARZ3NDEKTSV4RRFFQ69G5FAV".to_owned(),
    };
    assert_eq!(
        invalid.encode(),
        Err(IntentError::InvalidField("snapshot_id"))
    );
}
