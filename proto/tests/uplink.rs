//! Shared uplink vectors and strict direction/shape rejection.
//! 共享 uplink 向量以及严格的方向与结构拒绝。

use std::fs;
use std::path::Path;

use fouettes_proto::{
    decode, encode, AgentUplink, ExecutorEvent, ExecutorEventKind, HubDownlink, Intent,
    IntentResponse, UplinkError, Value,
};
use serde_json::Value as Json;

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

fn load_vector(name: &str) -> Json {
    let path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("test-vectors/uplink")
        .join(name);
    let text = fs::read_to_string(&path).expect("read uplink vector");
    serde_json::from_str(&text).expect("parse uplink vector")
}

#[test]
fn uplink_shared_vectors_when_encoded_match_hex_and_round_trip() {
    let request = load_vector("lease-request.json");
    let request_message = AgentUplink::LeaseRequest {
        ttl_ms: request["decoded"]["ttl_ms"].as_u64().expect("request TTL"),
    };
    let request_hex = request["hex"].as_str().expect("request hex");
    assert_eq!(
        request_message.encode().expect("encode request"),
        decode_hex(request_hex)
    );
    assert_eq!(
        AgentUplink::decode(&decode_hex(request_hex)),
        Ok(request_message)
    );

    let grant = load_vector("lease-grant.json");
    let grant_message = HubDownlink::LeaseGrant {
        fencing_token: grant["decoded"]["fencing_token"]
            .as_u64()
            .expect("grant token"),
        expires_at: grant["decoded"]["expires_at"]
            .as_u64()
            .expect("grant expiry"),
    };
    let grant_hex = grant["hex"].as_str().expect("grant hex");
    assert_eq!(
        grant_message.encode().expect("encode grant"),
        decode_hex(grant_hex)
    );
    assert_eq!(
        HubDownlink::decode(&decode_hex(grant_hex)),
        Ok(grant_message)
    );

    let intent = load_vector("intent.json");
    let nested_intent = decode_hex(intent["nested_hex"].as_str().expect("nested Intent"));
    let intent_message = HubDownlink::Intent(Intent::decode(&nested_intent).expect("valid Intent"));
    let intent_hex = intent["hex"].as_str().expect("Intent envelope hex");
    assert_eq!(
        intent_message.encode().expect("encode Intent"),
        decode_hex(intent_hex)
    );
    assert_eq!(
        HubDownlink::decode(&decode_hex(intent_hex)),
        Ok(intent_message)
    );

    let response = load_vector("intent-response.json");
    let nested_response = decode_hex(response["nested_hex"].as_str().expect("nested response"));
    let response_message = AgentUplink::IntentResponse(
        IntentResponse::decode(&nested_response).expect("valid response"),
    );
    let response_hex = response["hex"].as_str().expect("response envelope hex");
    assert_eq!(
        response_message.encode().expect("encode response"),
        decode_hex(response_hex)
    );
    assert_eq!(
        AgentUplink::decode(&decode_hex(response_hex)),
        Ok(response_message)
    );

    let event = load_vector("executor-event.json");
    let event_message = AgentUplink::ExecutorEvent(ExecutorEvent {
        executor: event["decoded"]["executor"]
            .as_str()
            .expect("executor")
            .to_owned(),
        event: ExecutorEventKind::RegistrationRejected,
        reason: event["decoded"]["reason"]
            .as_str()
            .expect("event reason")
            .to_owned(),
    });
    let event_hex = event["hex"].as_str().expect("event hex");
    assert_eq!(
        event_message.encode().expect("encode executor event"),
        decode_hex(event_hex)
    );
    assert_eq!(
        AgentUplink::decode(&decode_hex(event_hex)),
        Ok(event_message)
    );

    let oom = load_vector("executor-event-oom.json");
    let oom_message = AgentUplink::ExecutorEvent(ExecutorEvent {
        executor: oom["decoded"]["executor"]
            .as_str()
            .expect("executor")
            .to_owned(),
        event: ExecutorEventKind::OomKilled,
        reason: oom["decoded"]["reason"]
            .as_str()
            .expect("event reason")
            .to_owned(),
    });
    let oom_hex = decode_hex(oom["hex"].as_str().expect("OOM event hex"));
    assert_eq!(oom_message.encode().expect("encode OOM event"), oom_hex);
    assert_eq!(AgentUplink::decode(&oom_hex), Ok(oom_message));
}

#[test]
fn uplink_decode_when_direction_is_reversed_rejects() {
    let request = AgentUplink::LeaseRequest { ttl_ms: 5000 }
        .encode()
        .expect("encode request");
    let response = AgentUplink::IntentResponse(IntentResponse::Ack {
        intent_id: fouettes_proto::Ulid::from_bytes([0; 16]),
    })
    .encode()
    .expect("encode response");
    assert_eq!(
        HubDownlink::decode(&request),
        Err(UplinkError::InvalidField("hub message direction"))
    );
    assert_eq!(
        HubDownlink::decode(&response),
        Err(UplinkError::InvalidField("hub message direction"))
    );
}

#[test]
fn uplink_decode_when_closed_shape_has_extra_fields_rejects() {
    let request = AgentUplink::LeaseRequest { ttl_ms: 5000 }
        .encode()
        .expect("encode request");
    let Value::Map(mut entries) = decode(&request).expect("decode request") else {
        panic!("request must be a map");
    };
    entries.push((Value::Text("intent".to_owned()), Value::Bytes(Vec::new())));
    let modified = encode(&Value::Map(entries));
    assert_eq!(
        AgentUplink::decode(&modified),
        Err(UplinkError::InvalidField("message shape"))
    );
}

#[test]
fn uplink_decode_when_type_is_unknown_rejects() {
    let encoded = encode(&Value::Map(vec![(
        Value::Text("type".to_owned()),
        Value::Text("internal".to_owned()),
    )]));
    assert_eq!(
        AgentUplink::decode(&encoded),
        Err(UplinkError::InvalidField("type"))
    );
}
