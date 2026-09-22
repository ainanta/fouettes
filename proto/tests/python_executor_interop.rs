//! Decodes shared and deterministic-random frames emitted by the Python SDK.
//! 解码 Python SDK 输出的共享向量与固定种子随机帧。

use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use fouettes_proto::{ExecutorMessage, Frame};
use serde_json::Value as Json;

const RANDOM_CASE_COUNT: usize = 128;

fn repository_root() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .expect("proto has a repository parent")
        .to_path_buf()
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

fn shared_bodies() -> Vec<Vec<u8>> {
    let directory = Path::new(env!("CARGO_MANIFEST_DIR")).join("test-vectors/executor");
    let mut paths: Vec<PathBuf> = fs::read_dir(directory)
        .expect("read executor vectors")
        .map(|entry| entry.expect("executor vector entry").path())
        .filter(|path| {
            path.extension()
                .is_some_and(|extension| extension == "json")
        })
        .collect();
    paths.sort();
    paths
        .into_iter()
        .map(|path| {
            let text = fs::read_to_string(path).expect("read executor vector");
            let document: Json = serde_json::from_str(&text).expect("parse executor vector");
            decode_hex(document["hex"].as_str().expect("executor vector hex"))
        })
        .collect()
}

fn python_frames() -> Vec<u8> {
    let repository = repository_root();
    let sdk = repository.join("sdks/python-executor");
    let import_paths = std::env::join_paths([sdk.join("src"), sdk.join("tests")])
        .expect("Python import paths are valid");
    let output = Command::new("python3")
        .arg(sdk.join("tests/rust_interop.py"))
        .env("PYTHONPATH", import_paths)
        .current_dir(repository)
        .output()
        .expect("run Python SDK interop generator");
    assert!(
        output.status.success(),
        "Python SDK interop generator failed: {}",
        String::from_utf8_lossy(&output.stderr)
    );
    output.stdout
}

#[test]
fn python_frames_when_decoded_by_rust_match_shared_vectors_and_random_round_trips() {
    let bytes = python_frames();
    let mut remaining = bytes.as_slice();
    let mut decoded = Vec::new();
    while !remaining.is_empty() {
        assert!(remaining.len() >= 4, "truncated Python frame prefix");
        let body_length =
            u32::from_be_bytes(remaining[..4].try_into().expect("four-byte prefix")) as usize;
        let frame_length = 4 + body_length;
        assert!(
            remaining.len() >= frame_length,
            "truncated Python frame body"
        );
        let frame = Frame::decode(&remaining[..frame_length]).expect("valid Python frame");
        let body = frame.into_body();
        let message = ExecutorMessage::decode(&body).expect("Rust rejects Python message");
        assert_eq!(
            message.encode().expect("re-encode Python message"),
            body,
            "Rust and Python produced different canonical bytes"
        );
        decoded.push((body, message));
        remaining = &remaining[frame_length..];
    }

    let shared = shared_bodies();
    assert_eq!(decoded.len(), shared.len() + RANDOM_CASE_COUNT);
    for ((actual, _), expected) in decoded.iter().zip(&shared) {
        assert_eq!(actual, expected, "Python changed a shared executor vector");
    }
    let random = &decoded[shared.len()..];
    assert_eq!(
        random
            .iter()
            .filter(|(_, message)| matches!(message, ExecutorMessage::Register(_)))
            .count(),
        RANDOM_CASE_COUNT / 4
    );
    assert_eq!(
        random
            .iter()
            .filter(|(_, message)| matches!(message, ExecutorMessage::Result(_)))
            .count(),
        RANDOM_CASE_COUNT * 3 / 4
    );
}
