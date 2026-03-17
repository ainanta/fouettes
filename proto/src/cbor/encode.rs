//! Canonical encoder: always emits the deterministic form (R1-R6).
//! 规范编码器：永远输出确定性形式（R1-R6）。

use crate::Value;

/// Summary: encodes `value` into deterministic CBOR bytes (project R1-R6).
/// 将 `value` 编码为确定性 CBOR 字节（项目 R1-R6）。
///
/// Params: `value` upholds the `Value` invariants (unique map keys, no NaN/Infinity).
/// 参数 `value` 须满足 `Value` 不变量（map 键唯一、无 NaN/Infinity）。
/// Returns: canonical bytes; decoding them reproduces the value.
/// 返回规范字节；解码可还原该值。
/// Invariants: shortest arguments only (R2), definite lengths only (R1), map keys sorted
/// length-first by encoded key bytes (R3), floats in the shortest exact round-trip width (R5).
/// 不变量：参数最短（R2）、仅定长（R1）、map 键按编码字节 length-first 排序（R3）、
/// 浮点取可精确往返的最短宽度（R5）。
pub fn encode(value: &Value) -> Vec<u8> {
    let mut out = Vec::new();
    encode_value(value, &mut out);
    out
}

fn encode_value(value: &Value, out: &mut Vec<u8>) {
    match value {
        Value::Uint(n) => write_head(out, 0, *n),
        Value::Nint(n) => write_head(out, 1, *n),
        Value::Bytes(bytes) => {
            write_head(out, 2, bytes.len() as u64);
            out.extend_from_slice(bytes);
        }
        Value::Text(text) => {
            write_head(out, 3, text.len() as u64);
            out.extend_from_slice(text.as_bytes());
        }
        Value::Array(items) => {
            write_head(out, 4, items.len() as u64);
            for item in items {
                encode_value(item, out);
            }
        }
        Value::Map(entries) => encode_map(entries, out),
        Value::Tag(tag, inner) => {
            write_head(out, 6, *tag);
            encode_value(inner, out);
        }
        Value::Float(f) => encode_float(*f, out),
        Value::Bool(b) => out.push(if *b { 0xf5 } else { 0xf4 }),
        Value::Null => out.push(0xf6),
        Value::Undefined => out.push(0xf7),
        Value::Simple(n) => encode_simple(*n, out),
    }
}

/// Summary: writes an initial byte plus the shortest-form argument (R2).
/// 写入初始字节与最短形式参数（R2）。
fn write_head(out: &mut Vec<u8>, major: u8, arg: u64) {
    let tag = major << 5;
    if arg < 24 {
        out.push(tag | arg as u8);
    } else if arg <= u8::MAX as u64 {
        out.push(tag | 24);
        out.push(arg as u8);
    } else if arg <= u16::MAX as u64 {
        out.push(tag | 25);
        out.extend_from_slice(&(arg as u16).to_be_bytes());
    } else if arg <= u32::MAX as u64 {
        out.push(tag | 26);
        out.extend_from_slice(&(arg as u32).to_be_bytes());
    } else {
        out.push(tag | 27);
        out.extend_from_slice(&arg.to_be_bytes());
    }
}

/// Summary: encodes a map with keys sorted length-first by their encoded bytes (R3).
/// 按键编码字节 length-first 排序后编码 map（R3）。
fn encode_map(entries: &[(Value, Value)], out: &mut Vec<u8>) {
    let mut encoded: Vec<(Vec<u8>, Vec<u8>)> = entries
        .iter()
        .map(|(key, value)| (encode(key), encode(value)))
        .collect();
    encoded.sort_by(|a, b| a.0.len().cmp(&b.0.len()).then_with(|| a.0.cmp(&b.0)));
    assert!(
        !encoded.windows(2).any(|pair| pair[0].0 == pair[1].0),
        "cbor: duplicate map key"
    );
    write_head(out, 5, encoded.len() as u64);
    for (key, value) in encoded {
        out.extend_from_slice(&key);
        out.extend_from_slice(&value);
    }
}

/// Summary: encodes a float in the shortest width that round-trips exactly (R5).
/// 以可精确往返的最短宽度编码浮点（R5）。
///
/// NOTE: 0.0 encodes as half `f90000`; -0.0 as `f98000`; non-finite inputs
/// panic at this boundary because they have no ledger encoding (R5).
/// 0.0 编码为半精度 `f90000`，-0.0 为 `f98000`；非有限输入在此边界 panic，
/// 因为它们不存在账本编码（R5）。
fn encode_float(f: f64, out: &mut Vec<u8>) {
    assert!(
        f.is_finite(),
        "cbor: NaN or Infinity has no ledger encoding"
    );
    let half = f64_to_f16_bits(f);
    if f16_bits_to_f64(half).to_bits() == f.to_bits() {
        out.push(0xf9);
        out.extend_from_slice(&half.to_be_bytes());
        return;
    }
    let single = f as f32;
    if (single as f64).to_bits() == f.to_bits() {
        out.push(0xfa);
        out.extend_from_slice(&single.to_be_bytes());
        return;
    }
    out.push(0xfb);
    out.extend_from_slice(&f.to_be_bytes());
}

/// Summary: encodes an unassigned simple value; see the `Value::Simple` contract.
/// 编码未分配 simple 值；契约见 `Value::Simple`。
fn encode_simple(n: u8, out: &mut Vec<u8>) {
    if n < 20 {
        out.push(0xe0 | n);
    } else {
        // WARN: n in 20..=31 is reserved; the model forbids it, bytes would be malformed.
        // n 落在 20..=31 为保留区间；模型禁止该取值，产物字节非法。
        out.push(0xf8);
        out.push(n);
    }
}

/// Summary: rounds an f64 to the nearest half-precision bit pattern (round-to-nearest-even).
/// 将 f64 舍入为最近半精度位模式（round-to-nearest-even）。
///
/// Returns: the f16 bit pattern; may be inf for overflow, quiet NaN for NaN input.
/// 返回 f16 位模式；溢出时为 inf，NaN 输入得 quiet NaN。
pub(crate) fn f64_to_f16_bits(f: f64) -> u16 {
    let bits = (f as f32).to_bits();
    let sign = ((bits >> 16) & 0x8000) as u16;
    let exp = ((bits >> 23) & 0xff) as i32;
    let mant = bits & 0x007f_ffff;
    if exp == 0xff {
        // inf, or NaN collapsed to quiet NaN. inf；NaN 归并为 quiet NaN。
        return sign | 0x7c00 | if mant != 0 { 0x0200 } else { 0 };
    }
    let e = exp - 127 + 15;
    if e >= 31 {
        return sign | 0x7c00;
    }
    if e <= 0 {
        if e < -10 {
            return sign;
        }
        let full = mant | 0x0080_0000;
        let shift = (14 - e) as u32;
        let base = full >> shift;
        let rem = full & ((1 << shift) - 1);
        let halfway = 1 << (shift - 1);
        let rounded = base + u32::from(rem > halfway || (rem == halfway && base & 1 == 1));
        return sign | rounded as u16;
    }
    let base = ((e as u32) << 10) | (mant >> 13);
    let rem = mant & 0x1fff;
    let rounded = base + u32::from(rem > 0x1000 || (rem == 0x1000 && base & 1 == 1));
    sign | rounded as u16
}

/// Summary: widens a half-precision bit pattern to f64, exactly.
/// 将半精度位模式精确扩展为 f64。
pub(crate) fn f16_bits_to_f64(h: u16) -> f64 {
    let sign = u32::from(h & 0x8000) << 16;
    let exp = u32::from((h >> 10) & 0x1f);
    let mant = u32::from(h & 0x03ff);
    let bits = if exp == 0 {
        if mant == 0 {
            sign
        } else {
            // NOTE: subnormal half = mant * 2^-24; computed in f32, exact by construction.
            // 次正规半精度 = mant * 2^-24；以 f32 计算，构造上精确。
            let value = (mant as f32) * f32::from_bits(0x3380_0000);
            return if sign != 0 {
                -value as f64
            } else {
                value as f64
            };
        }
    } else if exp == 0x1f {
        sign | 0x7f80_0000 | (mant << 13)
    } else {
        sign | ((exp + 112) << 23) | (mant << 13)
    };
    f32::from_bits(bits) as f64
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn f16_roundtrip_hits_known_patterns() {
        assert_eq!(f64_to_f16_bits(1.5), 0x3e00);
        assert_eq!(f64_to_f16_bits(0.0), 0x0000);
        assert_eq!(f64_to_f16_bits(-0.0), 0x8000);
        assert_eq!(f64_to_f16_bits(65504.0), 0x7bff);
        assert_eq!(f64_to_f16_bits(6.103_515_625e-5), 0x0400);
        assert_eq!(f64_to_f16_bits(5.960_464_477_539_063e-8), 0x0001);
    }

    #[test]
    fn f16_widening_is_exact_for_boundaries() {
        assert_eq!(f16_bits_to_f64(0x3e00), 1.5);
        assert_eq!(f16_bits_to_f64(0x0001), 5.960_464_477_539_063e-8);
        assert_eq!(f16_bits_to_f64(0x7bff), 65504.0);
        assert!(f16_bits_to_f64(0x7c00).is_infinite());
    }

    #[test]
    #[should_panic(expected = "cbor: NaN or Infinity has no ledger encoding")]
    fn encode_when_float_is_infinite_panics() {
        let _ = encode(&Value::Float(f64::INFINITY));
    }

    #[test]
    #[should_panic(expected = "cbor: NaN or Infinity has no ledger encoding")]
    fn encode_when_float_is_nan_panics() {
        let _ = encode(&Value::Float(f64::NAN));
    }

    #[test]
    #[should_panic(expected = "cbor: duplicate map key")]
    fn encode_when_map_has_duplicate_keys_panics() {
        let _ = encode(&Value::Map(vec![
            (Value::Text("a".to_owned()), Value::Uint(1)),
            (Value::Text("a".to_owned()), Value::Uint(2)),
        ]));
    }
}
