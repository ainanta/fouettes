//! Cross-language fixture: the fixed-seed generator (documented in
//! docs/cbor-determinism.md, section 跨语言随机互验) produces 1000 values whose
//! canonical hex is committed in `test-vectors/cbor/cross-lang-1000.hex`.
//! The Gleam hub test re-derives the same values and asserts equality.
//! 跨语言 fixture：固定种子生成器（规则见 docs/cbor-determinism.md
//! 「跨语言随机互验」）产出 1000 个值，其规范 hex 提交于
//! `test-vectors/cbor/cross-lang-1000.hex`；Gleam hub 测试按同一文档重生成并比对。
//!
//! NOTE: regenerate after an intentional generator change with
//! `CBOR_CROSS_LANG_FIXTURE_WRITE=1 cargo test -p fouettes-proto --test cbor_cross_lang`.
//! 有意变更生成器后用
//! `CBOR_CROSS_LANG_FIXTURE_WRITE=1 cargo test -p fouettes-proto --test cbor_cross_lang` 重新生成。

use std::collections::HashSet;
use std::fmt::Write as _;
use std::fs;
use std::path::Path;

use fouettes_proto::{decode, encode, Value};

const SEED: u64 = 0xC0B0_5EED;
const CASE_COUNT: usize = 1000;
const MAX_DEPTH: u32 = 4;

/// Summary: SplitMix64 generator; all arithmetic wraps at 2^64.
/// SplitMix64 生成器；全部运算按 mod 2^64 回绕。
struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    }
}

/// Summary: generates one random Value; `depth` starts at 0.
/// 生成一个随机 Value；`depth` 从 0 开始。
///
/// Invariants: kind = next() % 12 while depth < MAX_DEPTH, next() % 9 at the
/// depth cap (leaf kinds 0..=8 only); children are generated at depth + 1,
/// map keys before their values, tag numbers before tagged content.
/// 不变量：depth < MAX_DEPTH 时 kind = next() % 12，到达深度上限时 next() % 9
///（仅叶类 0..=8）；子值在 depth + 1 生成；map 先键后值；tag 先编号后内容。
fn gen_value(rng: &mut Rng, depth: u32) -> Value {
    let kinds = if depth < MAX_DEPTH { 12 } else { 9 };
    match rng.next() % kinds {
        0 => Value::Uint(rng.next()),
        1 => Value::Nint(rng.next()),
        2 => gen_bytes(rng),
        3 => gen_text(rng),
        4 => gen_float(rng),
        5 => Value::Bool(rng.next().is_multiple_of(2)),
        6 => Value::Null,
        7 => Value::Undefined,
        8 => {
            let n = (rng.next() % 256) as u8;
            // NOTE: 20..=31 is reserved in the data model; remap to 0.
            // 20..=31 在数据模型中为保留区间；重映射为 0。
            Value::Simple(if (20..=31).contains(&n) { 0 } else { n })
        }
        9 => gen_array(rng, depth),
        10 => gen_map(rng, depth),
        _ => {
            let tag = rng.next();
            Value::Tag(tag, Box::new(gen_value(rng, depth + 1)))
        }
    }
}

/// length = next() % 17; each byte = next() % 256.
/// 长度 = next() % 17；每字节 = next() % 256。
fn gen_bytes(rng: &mut Rng) -> Value {
    let len = rng.next() % 17;
    Value::Bytes((0..len).map(|_| (rng.next() % 256) as u8).collect())
}

/// length = next() % 13; each char = ALPHABET[next() % 12].
/// 长度 = next() % 13；每字符 = ALPHABET[next() % 12]。
fn gen_text(rng: &mut Rng) -> Value {
    const ALPHABET: [u32; 12] = [
        0x61, 0x7A, 0x41, 0x5A, 0x30, 0x39, 0x20, 0x4E2D, 0x6587, 0x1F600, 0xE9, 0x0A,
    ];
    let len = rng.next() % 13;
    Value::Text(
        (0..len)
            .map(|_| {
                let cp = ALPHABET[(rng.next() % 12) as usize];
                char::from_u32(cp).expect("alphabet holds valid codepoints")
            })
            .collect(),
    )
}

/// bits = next(); if the f64 exponent field is all ones (NaN/Infinity) bits are
/// replaced with 0 (positive zero), since non-finite floats have no ledger encoding (R5).
/// bits = next()；若 f64 指数段全 1（NaN/Infinity），bits 替换为 0（正零），
/// 因非有限浮点无账本编码（R5）。
fn gen_float(rng: &mut Rng) -> Value {
    let bits = rng.next();
    let bits = if (bits >> 52) & 0x7FF == 0x7FF {
        0
    } else {
        bits
    };
    Value::Float(f64::from_bits(bits))
}

/// length = next() % 9; children generated left to right at depth + 1.
/// 长度 = next() % 9；子值按从左到右顺序在 depth + 1 生成。
fn gen_array(rng: &mut Rng, depth: u32) -> Value {
    let len = rng.next() % 9;
    Value::Array((0..len).map(|_| gen_value(rng, depth + 1)).collect())
}

/// length = next() % 9; each entry draws its key before its value, both at depth + 1.
/// Entries whose deterministically encoded key already appeared are discarded.
/// 长度 = next() % 9；每个键值对先取键后取值，均在 depth + 1 生成。
/// 确定性编码键已出现的条目会被丢弃。
fn gen_map(rng: &mut Rng, depth: u32) -> Value {
    let len = rng.next() % 9;
    let mut seen = HashSet::new();
    let mut entries = Vec::new();
    for _ in 0..len {
        let key = gen_value(rng, depth + 1);
        let value = gen_value(rng, depth + 1);
        if seen.insert(encode(&key)) {
            entries.push((key, value));
        }
    }
    Value::Map(entries)
}

fn hex_encode(bytes: &[u8]) -> String {
    bytes.iter().fold(String::new(), |mut acc, b| {
        let _ = write!(acc, "{b:02x}");
        acc
    })
}

fn fixture_path() -> std::path::PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("test-vectors/cbor/cross-lang-1000.hex")
}

#[test]
fn cross_lang_random_values_match_committed_fixture() {
    let mut rng = Rng(SEED);
    let values: Vec<Value> = (0..CASE_COUNT).map(|_| gen_value(&mut rng, 0)).collect();
    let lines: Vec<String> = values
        .iter()
        .map(|value| hex_encode(&encode(value)))
        .collect();
    let path = fixture_path();
    if std::env::var_os("CBOR_CROSS_LANG_FIXTURE_WRITE").is_some() {
        fs::write(&path, lines.join("\n") + "\n")
            .unwrap_or_else(|e| panic!("write {}: {e}", path.display()));
        return;
    }
    let committed =
        fs::read_to_string(&path).unwrap_or_else(|e| panic!("read {}: {e}", path.display()));
    let committed_lines: Vec<&str> = committed.lines().filter(|line| !line.is_empty()).collect();
    assert_eq!(
        committed_lines.len(),
        CASE_COUNT,
        "fixture must hold {CASE_COUNT} cases",
    );
    for (i, (value, want)) in values.iter().zip(&committed_lines).enumerate() {
        let encoded = encode(value);
        assert_eq!(
            hex_encode(&encoded),
            *want,
            "cross-lang fixture drifted at case {i}"
        );
        decode(&encoded).unwrap_or_else(|e| panic!("fixture case {i} is not decodable: {e}"));
    }
}
