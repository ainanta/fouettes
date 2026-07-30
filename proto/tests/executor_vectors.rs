//! Shared executor vectors and strict closed-message validation.
//! 共享 executor 向量及严格封闭消息校验。

use std::collections::BTreeSet;
use std::fs;
use std::path::{Path, PathBuf};

use fouettes_proto::{
    decode, encode, validate_registration, DataWriteProof, ExecutionError, ExecutorError,
    ExecutorMessage, Frame, HealthMessage, HealthStatus, InvokeMessage, ProgressMessage,
    RegisterMessage, ResultMessage, ResultOutcome, Ulid, Value, EXECUTOR_PROTOCOL_VERSION,
};
use serde_json::Value as Json;

fn vector_documents() -> Vec<(PathBuf, Json)> {
    let directory = Path::new(env!("CARGO_MANIFEST_DIR")).join("test-vectors/executor");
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

fn identifier_from_json(value: &Json) -> Ulid {
    Ulid::parse(value["intent_id"].as_str().expect("intent id")).expect("valid vector ULID")
}

fn message_from_json(document: &Json) -> ExecutorMessage {
    let decoded = &document["decoded"];
    let protocol_version = decoded["protocol_version"]
        .as_u64()
        .expect("protocol version");
    match decoded["type"].as_str().expect("message type") {
        "register" => ExecutorMessage::Register(RegisterMessage {
            protocol_version,
            executor: decoded["executor"].as_str().expect("executor").to_owned(),
            executor_version: decoded["executor_version"]
                .as_str()
                .expect("executor version")
                .to_owned(),
            verbs: decoded["verbs"]
                .as_array()
                .expect("verb list")
                .iter()
                .map(|verb| verb.as_str().expect("verb").to_owned())
                .collect(),
        }),
        "invoke" => ExecutorMessage::Invoke(InvokeMessage {
            protocol_version,
            intent_id: identifier_from_json(decoded),
            verb: decoded["verb"].as_str().expect("verb").to_owned(),
            target: decoded["target"].as_str().expect("target").to_owned(),
            args: bytes_from_json(&decoded["args"]),
            deadline: decoded["deadline"].as_u64().expect("deadline"),
        }),
        "progress" => ExecutorMessage::Progress(ProgressMessage {
            protocol_version,
            intent_id: identifier_from_json(decoded),
            percent: u8::try_from(decoded["percent"].as_u64().expect("percent"))
                .expect("percent fits u8"),
            message: decoded["message"].as_str().expect("message").to_owned(),
        }),
        "result" => {
            let outcome = match decoded["status"].as_str().expect("result status") {
                "success" => ResultOutcome::Success {
                    output: bytes_from_json(&decoded["output"]),
                    data_write_proof: decoded.get("data_write_proof").map(|proof| DataWriteProof {
                        before_size: proof["before_size"].as_u64().expect("before size"),
                        before_wal_frames: proof["before_wal_frames"]
                            .as_u64()
                            .expect("before WAL frames"),
                        before_data_version: proof["before_data_version"]
                            .as_u64()
                            .expect("before data version"),
                        after_size: proof["after_size"].as_u64().expect("after size"),
                        after_wal_frames: proof["after_wal_frames"]
                            .as_u64()
                            .expect("after WAL frames"),
                        after_data_version: proof["after_data_version"]
                            .as_u64()
                            .expect("after data version"),
                    }),
                },
                "failure" => ResultOutcome::Failure {
                    error: ExecutionError {
                        code: decoded["error"]["code"]
                            .as_str()
                            .expect("error code")
                            .to_owned(),
                        message: decoded["error"]["message"]
                            .as_str()
                            .expect("error message")
                            .to_owned(),
                    },
                },
                status => panic!("unexpected result status {status}"),
            };
            ExecutorMessage::Result(ResultMessage {
                protocol_version,
                intent_id: identifier_from_json(decoded),
                outcome,
            })
        }
        "health" => ExecutorMessage::Health(HealthMessage {
            protocol_version,
            status: match decoded["status"].as_str().expect("health status") {
                "ok" => HealthStatus::Ok,
                "unhealthy" => HealthStatus::Unhealthy,
                status => panic!("unexpected health status {status}"),
            },
            message: decoded["message"].as_str().expect("message").to_owned(),
        }),
        message_type => panic!("unexpected message type {message_type}"),
    }
}

fn sample_register() -> RegisterMessage {
    RegisterMessage {
        protocol_version: EXECUTOR_PROTOCOL_VERSION,
        executor: "gleam-ref".to_owned(),
        executor_version: "0.1.0".to_owned(),
        verbs: vec!["demo.echo".to_owned()],
    }
}

fn sample_success() -> ExecutorMessage {
    ExecutorMessage::Result(ResultMessage {
        protocol_version: EXECUTOR_PROTOCOL_VERSION,
        intent_id: Ulid::from_bytes([7; 16]),
        outcome: ResultOutcome::Success {
            output: vec![0xa0],
            data_write_proof: None,
        },
    })
}

fn encoded_value(message: &ExecutorMessage) -> Value {
    decode(&message.encode().expect("valid message")).expect("canonical CBOR")
}

#[test]
fn executor_shared_vectors_when_encoded_match_hex_and_round_trip() {
    let documents = vector_documents();
    let mut message_types = BTreeSet::new();
    for (path, document) in &documents {
        let message = message_from_json(document);
        let expected = decode_hex(document["hex"].as_str().expect("vector hex"));
        let encoded = message
            .encode()
            .unwrap_or_else(|error| panic!("encode {}: {error}", path.display()));
        assert_eq!(encoded, expected, "encoding mismatch in {}", path.display());
        assert_eq!(
            ExecutorMessage::decode(&expected).as_ref(),
            Ok(&message),
            "decoding mismatch in {}",
            path.display()
        );
        let frame = Frame::new(expected.clone()).expect("vector fits frame limit");
        let framed = frame.encode();
        assert_eq!(
            &framed[..4],
            &u32::try_from(expected.len())
                .expect("vector length fits u32")
                .to_be_bytes()
        );
        assert_eq!(Frame::decode(&framed).expect("valid frame"), frame);
        message_types.insert(document["message"].as_str().expect("message name"));
    }
    assert_eq!(
        documents.len(),
        7,
        "five messages, both result branches and a data-write proof"
    );
    assert_eq!(
        message_types,
        BTreeSet::from(["health", "invoke", "progress", "register", "result"])
    );
}

#[test]
fn register_validate_when_contract_is_met_accepts() {
    let message = ExecutorMessage::Register(sample_register());
    assert_eq!(validate_registration(&message), Ok(&sample_register()));
}

#[test]
fn register_validate_when_version_or_verbs_are_invalid_rejects() {
    let mut unsupported = sample_register();
    unsupported.protocol_version = 2;
    let unsupported = ExecutorMessage::Register(unsupported);
    assert_eq!(
        validate_registration(&unsupported),
        Err(ExecutorError::UnsupportedProtocolVersion(2))
    );
    let not_register = ExecutorMessage::Health(HealthMessage {
        protocol_version: EXECUTOR_PROTOCOL_VERSION,
        status: HealthStatus::Ok,
        message: String::new(),
    });
    assert_eq!(
        validate_registration(&not_register),
        Err(ExecutorError::ExpectedRegister)
    );
    let mut empty = sample_register();
    empty.verbs.clear();
    assert_eq!(empty.validate(), Err(ExecutorError::InvalidField("verbs")));
    let mut duplicate = sample_register();
    duplicate.verbs.push("demo.echo".to_owned());
    assert_eq!(
        duplicate.validate(),
        Err(ExecutorError::InvalidField("verbs"))
    );
}

#[test]
fn message_decode_when_type_is_unknown_rejects() {
    let body = encode(&Value::Map(vec![
        (
            Value::Text("protocol_version".to_owned()),
            Value::Uint(EXECUTOR_PROTOCOL_VERSION),
        ),
        (
            Value::Text("type".to_owned()),
            Value::Text("cancel".to_owned()),
        ),
    ]));
    assert_eq!(
        ExecutorMessage::decode(&body),
        Err(ExecutorError::UnknownMessageType)
    );
}

#[test]
fn message_decode_when_version_is_unsupported_rejects() {
    let body = encode(&Value::Map(vec![
        (Value::Text("protocol_version".to_owned()), Value::Uint(2)),
        (
            Value::Text("type".to_owned()),
            Value::Text("health".to_owned()),
        ),
        (
            Value::Text("status".to_owned()),
            Value::Text("ok".to_owned()),
        ),
        (
            Value::Text("message".to_owned()),
            Value::Text(String::new()),
        ),
    ]));
    assert_eq!(
        ExecutorMessage::decode(&body),
        Err(ExecutorError::UnsupportedProtocolVersion(2))
    );
}

#[test]
fn message_decode_when_field_is_unknown_rejects() {
    let Value::Map(mut entries) = encoded_value(&sample_success()) else {
        panic!("message must encode as a map");
    };
    entries.push((Value::Text("internal".to_owned()), Value::Null));
    let body = encode(&Value::Map(entries));
    assert_eq!(
        ExecutorMessage::decode(&body),
        Err(ExecutorError::InvalidField("unknown field"))
    );
}

#[test]
fn result_with_data_write_proof_when_contract_is_valid_round_trips() {
    let proof = DataWriteProof {
        before_size: 4096,
        before_wal_frames: 0,
        before_data_version: 7,
        after_size: 8192,
        after_wal_frames: 0,
        after_data_version: 7,
    };
    let message = ExecutorMessage::Result(ResultMessage {
        protocol_version: EXECUTOR_PROTOCOL_VERSION,
        intent_id: Ulid::from_bytes([7; 16]),
        outcome: ResultOutcome::Success {
            output: vec![0xa0],
            data_write_proof: Some(proof),
        },
    });
    let encoded = message.encode().expect("encode data proof");
    assert_eq!(ExecutorMessage::decode(&encoded), Ok(message));

    let mut invalid = proof;
    invalid.after_wal_frames = 1;
    let message = ExecutorMessage::Result(ResultMessage {
        protocol_version: EXECUTOR_PROTOCOL_VERSION,
        intent_id: Ulid::from_bytes([7; 16]),
        outcome: ResultOutcome::Success {
            output: vec![0xa0],
            data_write_proof: Some(invalid),
        },
    });
    assert_eq!(
        message.encode(),
        Err(ExecutorError::InvalidField("data_write_proof.wal_frames"))
    );
}

#[test]
fn result_decode_when_success_and_failure_payloads_are_mixed_rejects() {
    let Value::Map(mut entries) = encoded_value(&sample_success()) else {
        panic!("message must encode as a map");
    };
    entries.push((
        Value::Text("error".to_owned()),
        Value::Map(vec![
            (
                Value::Text("code".to_owned()),
                Value::Text("failed".to_owned()),
            ),
            (
                Value::Text("message".to_owned()),
                Value::Text(String::new()),
            ),
        ]),
    ));
    let body = encode(&Value::Map(entries));
    assert_eq!(
        ExecutorMessage::decode(&body),
        Err(ExecutorError::InvalidField("success payload"))
    );
}

#[test]
fn progress_encode_when_percent_exceeds_one_hundred_rejects() {
    let message = ExecutorMessage::Progress(ProgressMessage {
        protocol_version: EXECUTOR_PROTOCOL_VERSION,
        intent_id: Ulid::from_bytes([0; 16]),
        percent: 101,
        message: String::new(),
    });
    assert_eq!(
        message.encode(),
        Err(ExecutorError::InvalidField("percent"))
    );
}

#[test]
fn message_decode_when_identifier_has_wrong_length_rejects() {
    let Value::Map(mut entries) = encoded_value(&sample_success()) else {
        panic!("message must encode as a map");
    };
    for (key, value) in &mut entries {
        if key == &Value::Text("intent_id".to_owned()) {
            *value = Value::Bytes(vec![0; 15]);
        }
    }
    let body = encode(&Value::Map(entries));
    assert_eq!(
        ExecutorMessage::decode(&body),
        Err(ExecutorError::InvalidField("intent_id"))
    );
}
