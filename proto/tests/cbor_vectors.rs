//! Shared-vector harness: every case in `proto/test-vectors/cbor/*.json` must pass.
//! 共享向量 harness：`proto/test-vectors/cbor/*.json` 全部用例必须通过。

use std::fs;
use std::path::{Path, PathBuf};

use fouettes_proto::{decode, encode, CborError, Value};
use serde_json::Value as Json;

/// Summary: loads one vector file into (decoded JSON, hex bytes, valid, reject_rule).
/// 读取一个向量文件，返回（JSON 表示、字节、是否正例、拒绝规则）。
struct Vector {
    name: String,
    decoded: Option<Json>,
    bytes: Vec<u8>,
    valid: bool,
    reject_rule: Option<String>,
}

fn load_vectors(dir: &Path) -> Vec<Vector> {
    let mut paths: Vec<PathBuf> = fs::read_dir(dir)
        .unwrap_or_else(|e| panic!("read vector dir {}: {e}", dir.display()))
        .map(|entry| entry.expect("read dir entry").path())
        .filter(|path| path.extension().is_some_and(|ext| ext == "json"))
        .collect();
    paths.sort();
    paths.iter().map(|path| load_vector(path)).collect()
}

fn load_vector(path: &Path) -> Vector {
    let text = fs::read_to_string(path).unwrap_or_else(|e| panic!("read {}: {e}", path.display()));
    let root: Json =
        serde_json::from_str(&text).unwrap_or_else(|e| panic!("parse {}: {e}", path.display()));
    Vector {
        name: path
            .file_name()
            .expect("vector file name")
            .to_string_lossy()
            .into_owned(),
        decoded: root.get("decoded").cloned(),
        bytes: hex_decode(
            root.get("hex")
                .and_then(Json::as_str)
                .expect("vector has hex"),
        ),
        valid: root
            .get("valid")
            .and_then(Json::as_bool)
            .expect("vector has valid"),
        reject_rule: root
            .get("reject_rule")
            .and_then(Json::as_str)
            .map(str::to_owned),
    }
}

fn hex_decode(hex: &str) -> Vec<u8> {
    assert!(hex.len().is_multiple_of(2), "odd-length hex: {hex}");
    (0..hex.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).expect("hex pair"))
        .collect()
}

fn hex_encode(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// Summary: converts the vector's JSON representation into the CBOR data model.
/// 将向量中的 JSON 表示转换为 CBOR 数据模型。
///
/// NOTE: `$bytes` holds a hex byte string; `$map` holds key/value pairs in logical order.
/// `$bytes` 为十六进制字节串约定；`$map` 为按逻辑顺序给出的键值对约定。
fn value_from_json(json: &Json) -> Value {
    match json {
        Json::Null => Value::Null,
        Json::Bool(b) => Value::Bool(*b),
        Json::Number(n) => {
            if let Some(u) = n.as_u64() {
                Value::Uint(u)
            } else if let Some(i) = n.as_i64() {
                Value::Nint((-1 - i) as u64)
            } else {
                Value::Float(n.as_f64().expect("json number as f64"))
            }
        }
        Json::String(s) => Value::Text(s.clone()),
        Json::Array(items) => Value::Array(items.iter().map(value_from_json).collect()),
        Json::Object(map) => {
            if map.len() == 1 {
                if let Some(hex) = map.get("$bytes") {
                    return Value::Bytes(hex_decode(hex.as_str().expect("$bytes is a string")));
                }
                if let Some(pairs) = map.get("$map") {
                    return Value::Map(
                        pairs
                            .as_array()
                            .expect("$map is an array")
                            .iter()
                            .map(|pair| {
                                let kv = pair.as_array().expect("$map pair is an array");
                                assert_eq!(kv.len(), 2, "$map pair has key and value");
                                (value_from_json(&kv[0]), value_from_json(&kv[1]))
                            })
                            .collect(),
                    );
                }
            }
            Value::Map(
                map.iter()
                    .map(|(k, v)| (Value::Text(k.clone()), value_from_json(v)))
                    .collect(),
            )
        }
    }
}

#[test]
fn positive_vectors_encode_and_decode_to_canonical_bytes() {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("test-vectors/cbor");
    let vectors = load_vectors(&dir);
    assert!(
        vectors.iter().any(|v| v.valid),
        "vector dir holds positive cases"
    );
    for vector in vectors.iter().filter(|v| v.valid) {
        let value = value_from_json(
            vector
                .decoded
                .as_ref()
                .unwrap_or_else(|| panic!("{}: positive vector has decoded", vector.name)),
        );
        let encoded = encode(&value);
        assert_eq!(
            encoded,
            vector.bytes,
            "{}: encode mismatch (got {})",
            vector.name,
            hex_encode(&encoded),
        );
        let decoded = decode(&vector.bytes)
            .unwrap_or_else(|e| panic!("{}: decode rejected valid input: {e:?}", vector.name));
        assert_eq!(
            encode(&decoded),
            vector.bytes,
            "{}: decode(encode) round-trip drifted",
            vector.name,
        );
    }
}

#[test]
fn negative_vectors_are_rejected_with_their_rule() {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("test-vectors/cbor");
    let vectors = load_vectors(&dir);
    assert!(
        vectors.iter().any(|v| !v.valid),
        "vector dir holds negative cases"
    );
    for vector in vectors.iter().filter(|v| !v.valid) {
        let err: CborError = match decode(&vector.bytes) {
            Ok(value) => panic!(
                "{}: expected rejection, decoded to {:?}",
                vector.name, value
            ),
            Err(err) => err,
        };
        assert_eq!(
            err.reject_rule(),
            vector
                .reject_rule
                .as_deref()
                .unwrap_or_else(|| panic!("{}: negative vector has reject_rule", vector.name)),
            "{}: rejected under the wrong rule ({err:?})",
            vector.name,
        );
    }
}
