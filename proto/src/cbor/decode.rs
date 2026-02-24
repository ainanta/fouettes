//! Strict decoder: rejects anything outside the deterministic form (R4).
//! 严格解码器：拒绝确定性形式之外的一切输入（R4）。

use crate::cbor::encode::{f16_bits_to_f64, f64_to_f16_bits};
use crate::Value;

/// NOTE: bounds recursion so hostile length-prefixed input cannot overflow the stack.
/// 限制递归深度，防止恶意构造的嵌套输入溢出栈。
const MAX_DEPTH: usize = 128;

/// Summary: rejection categories of the deterministic decoder.
/// 确定性解码器的拒绝类别。
///
/// Errors: every variant aborts decoding; nothing is recovered or normalized.
/// 所有变体都终止解码；不做任何恢复或规范化。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CborError {
    /// Input ended before a complete item. 输入在一个完整数据项之前结束。
    UnexpectedEof,
    /// Two keys in one map share the same encoded bytes (R4). map 内两个键编码相同（R4）。
    DuplicateKey,
    /// An argument, length, or float used more bytes than the shortest form (R4).
    /// 参数、长度或浮点未用最短形式（R4）。
    NonShortestForm,
    /// Indefinite-length item or stray break byte (R1/R4). indefinite-length 项或游离 break（R1/R4）。
    IndefiniteLength,
    /// Structurally ill-formed input (reserved ai, bad UTF-8, NaN/Infinity, misordered keys).
    /// 结构性非法输入（保留 ai、非法 UTF-8、NaN/Infinity、键序错误）。
    Malformed(&'static str),
    /// Nesting exceeded `MAX_DEPTH`. 嵌套超过 `MAX_DEPTH`。
    DepthLimitExceeded,
    /// Trailing bytes after a complete item. 完整数据项之后有多余字节。
    TrailingData,
}

impl CborError {
    /// Summary: maps the error onto the shared-vector `reject_rule` vocabulary.
    /// 将错误映射到共享向量的 `reject_rule` 词表。
    ///
    /// Returns: one of `duplicate-key` / `non-shortest-form` / `indefinite-length` / `malformed`.
    /// 返回 `duplicate-key` / `non-shortest-form` / `indefinite-length` / `malformed` 之一。
    pub fn reject_rule(&self) -> &'static str {
        match self {
            CborError::DuplicateKey => "duplicate-key",
            CborError::NonShortestForm => "non-shortest-form",
            CborError::IndefiniteLength => "indefinite-length",
            CborError::UnexpectedEof
            | CborError::Malformed(_)
            | CborError::DepthLimitExceeded
            | CborError::TrailingData => "malformed",
        }
    }
}

impl std::fmt::Display for CborError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            CborError::UnexpectedEof => write!(f, "unexpected end of input"),
            CborError::DuplicateKey => write!(f, "duplicate map key"),
            CborError::NonShortestForm => write!(f, "non-shortest form"),
            CborError::IndefiniteLength => write!(f, "indefinite-length item rejected"),
            CborError::Malformed(what) => write!(f, "malformed input: {what}"),
            CborError::DepthLimitExceeded => write!(f, "nesting depth limit exceeded"),
            CborError::TrailingData => write!(f, "trailing bytes after item"),
        }
    }
}

impl std::error::Error for CborError {}

/// Summary: decodes exactly one deterministic CBOR item from `input`.
/// 从 `input` 解码恰好一个确定性 CBOR 数据项。
///
/// Params: `input` is the complete byte stream; trailing bytes are an error.
/// 参数 `input` 为完整字节流；尾部多余字节视为错误。
/// Returns: the decoded value with map keys in canonical (length-first) order.
/// 返回解码值，map 键保持规范（length-first）顺序。
/// Errors: `CborError` for any non-canonical, ill-formed, or non-finite input (R4/R5/R6).
/// 任何非规范、非法或非有限输入返回 `CborError`（R4/R5/R6）。
pub fn decode(input: &[u8]) -> Result<Value, CborError> {
    let mut decoder = Decoder { input, pos: 0 };
    let value = decoder.value(0)?;
    if decoder.pos != input.len() {
        return Err(CborError::TrailingData);
    }
    Ok(value)
}

struct Decoder<'a> {
    input: &'a [u8],
    pos: usize,
}

impl<'a> Decoder<'a> {
    fn byte(&mut self) -> Result<u8, CborError> {
        let b = *self.input.get(self.pos).ok_or(CborError::UnexpectedEof)?;
        self.pos += 1;
        Ok(b)
    }

    fn take(&mut self, len: usize) -> Result<&'a [u8], CborError> {
        let end = self.pos.checked_add(len).ok_or(CborError::UnexpectedEof)?;
        let slice = self
            .input
            .get(self.pos..end)
            .ok_or(CborError::UnexpectedEof)?;
        self.pos = end;
        Ok(slice)
    }

    /// Summary: reads an argument in shortest form, rejecting R2 violations.
    /// 读取最短形式参数，拒绝违反 R2 的编码。
    fn argument(&mut self, ai: u8) -> Result<u64, CborError> {
        match ai {
            0..=23 => Ok(u64::from(ai)),
            24 => {
                let v = u64::from(self.byte()?);
                if v < 24 {
                    return Err(CborError::NonShortestForm);
                }
                Ok(v)
            }
            25 => self.wide_argument(2, 0xff),
            26 => self.wide_argument(4, 0xffff),
            27 => self.wide_argument(8, 0xffff_ffff),
            28..=30 => Err(CborError::Malformed("reserved additional information")),
            _ => Err(CborError::IndefiniteLength),
        }
    }

    fn wide_argument(&mut self, width: usize, min: u64) -> Result<u64, CborError> {
        let bytes = self.take(width)?;
        let mut v = 0u64;
        for &b in bytes {
            v = (v << 8) | u64::from(b);
        }
        if v <= min {
            return Err(CborError::NonShortestForm);
        }
        Ok(v)
    }

    /// Summary: guards that `count` items can still fit in the remaining bytes.
    /// 校验剩余字节是否还可能容纳 `count` 个数据项。
    fn guard_count(&self, count: u64) -> Result<(), CborError> {
        if count > (self.input.len() - self.pos) as u64 {
            return Err(CborError::UnexpectedEof);
        }
        Ok(())
    }

    fn value(&mut self, depth: usize) -> Result<Value, CborError> {
        if depth >= MAX_DEPTH {
            return Err(CborError::DepthLimitExceeded);
        }
        let initial = self.byte()?;
        let major = initial >> 5;
        let ai = initial & 0x1f;
        match major {
            // NOTE: ai=31 means indefinite-length only for major 2..=5; elsewhere it is
            // reserved (major 0/1/6) or a bare break (major 7), both malformed.
            // ai=31 仅对 major 2..=5 表示 indefinite-length；对 major 0/1/6 是保留值、
            // 对 major 7 是裸 break，两者均属 malformed。
            0 | 1 | 6 if ai == 31 => Err(CborError::Malformed(
                "additional information 31 not allowed for this major type",
            )),
            0 => Ok(Value::Uint(self.argument(ai)?)),
            1 => Ok(Value::Nint(self.argument(ai)?)),
            2 => {
                let len = self.argument(ai)?;
                self.guard_count(len)?;
                Ok(Value::Bytes(self.take(len as usize)?.to_vec()))
            }
            3 => {
                let len = self.argument(ai)?;
                self.guard_count(len)?;
                let bytes = self.take(len as usize)?;
                let text = std::str::from_utf8(bytes)
                    .map_err(|_| CborError::Malformed("invalid utf-8"))?;
                Ok(Value::Text(text.to_owned()))
            }
            4 => {
                let len = self.argument(ai)?;
                self.guard_count(len)?;
                let mut items = Vec::with_capacity(len.min(1024) as usize);
                for _ in 0..len {
                    items.push(self.value(depth + 1)?);
                }
                Ok(Value::Array(items))
            }
            5 => {
                let len = self.argument(ai)?;
                self.guard_count(len)?;
                let mut entries = Vec::with_capacity(len.min(1024) as usize);
                let mut prev_key: Option<&'a [u8]> = None;
                for _ in 0..len {
                    let key_start = self.pos;
                    let key = self.value(depth + 1)?;
                    let key_bytes = &self.input[key_start..self.pos];
                    if let Some(prev) = prev_key {
                        let ord = prev
                            .len()
                            .cmp(&key_bytes.len())
                            .then_with(|| prev.cmp(key_bytes));
                        match ord {
                            std::cmp::Ordering::Equal => return Err(CborError::DuplicateKey),
                            std::cmp::Ordering::Greater => {
                                return Err(CborError::Malformed(
                                    "map keys not in length-first order",
                                ))
                            }
                            std::cmp::Ordering::Less => {}
                        }
                    }
                    prev_key = Some(key_bytes);
                    entries.push((key, self.value(depth + 1)?));
                }
                Ok(Value::Map(entries))
            }
            6 => {
                let tag = self.argument(ai)?;
                Ok(Value::Tag(tag, Box::new(self.value(depth + 1)?)))
            }
            7 => self.simple_or_float(ai),
            _ => unreachable!("major type is 3 bits"),
        }
    }

    fn simple_or_float(&mut self, ai: u8) -> Result<Value, CborError> {
        match ai {
            0..=19 => Ok(Value::Simple(ai)),
            20 => Ok(Value::Bool(false)),
            21 => Ok(Value::Bool(true)),
            22 => Ok(Value::Null),
            23 => Ok(Value::Undefined),
            24 => {
                let n = self.byte()?;
                if n < 32 {
                    return Err(CborError::Malformed("reserved simple value"));
                }
                Ok(Value::Simple(n))
            }
            25 => {
                let bytes = self.take(2)?;
                let f = f16_bits_to_f64(u16::from_be_bytes([bytes[0], bytes[1]]));
                self.check_finite(f)
            }
            26 => {
                let bytes = self.take(4)?;
                let f = f32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]) as f64;
                if f.is_finite() && f16_bits_to_f64(f64_to_f16_bits(f)).to_bits() == f.to_bits() {
                    return Err(CborError::NonShortestForm);
                }
                self.check_finite(f)
            }
            27 => {
                let bytes = self.take(8)?;
                let f = f64::from_be_bytes([
                    bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                ]);
                if f.is_finite()
                    && (f16_bits_to_f64(f64_to_f16_bits(f)).to_bits() == f.to_bits()
                        || ((f as f32) as f64).to_bits() == f.to_bits())
                {
                    return Err(CborError::NonShortestForm);
                }
                self.check_finite(f)
            }
            28..=30 => Err(CborError::Malformed("reserved additional information")),
            _ => Err(CborError::Malformed("bare break byte")),
        }
    }

    /// Summary: admits a finite float, rejects NaN/Infinity per R5 (no ledger encoding).
    /// 接受有限浮点；按 R5 拒绝 NaN/Infinity（账本中无合法编码）。
    fn check_finite(&self, f: f64) -> Result<Value, CborError> {
        if f.is_finite() {
            Ok(Value::Float(f))
        } else {
            Err(CborError::Malformed(
                "NaN or Infinity has no ledger encoding",
            ))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn decode_rejects_trailing_bytes() {
        assert_eq!(decode(&[0x00, 0x00]), Err(CborError::TrailingData));
    }

    #[test]
    fn decode_rejects_deep_nesting() {
        let mut input = vec![0x81; MAX_DEPTH + 1];
        input.push(0x00);
        assert_eq!(decode(&input), Err(CborError::DepthLimitExceeded));
    }

    #[test]
    fn decode_rejects_misordered_map_keys() {
        // NOTE: {"aa": 1, "z": 2} puts a 3-byte key before a 2-byte key.
        // {"aa": 1, "z": 2} 把 3 字节键排在 2 字节键之前。
        let input = [0xa2, 0x62, 0x61, 0x61, 0x01, 0x61, 0x7a, 0x02];
        assert_eq!(
            decode(&input),
            Err(CborError::Malformed("map keys not in length-first order"))
        );
    }

    #[test]
    fn decode_rejects_non_shortest_float() {
        // NOTE: 1.5 as a double; the half form f93e00 is shorter and round-trips.
        // 1.5 的双精度形式；半精度 f93e00 更短且可往返。
        let input = [0xfb, 0x3f, 0xf8, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00];
        assert_eq!(decode(&input), Err(CborError::NonShortestForm));
    }

    #[test]
    fn decode_rejects_nan_and_infinity() {
        assert!(matches!(
            decode(&[0xf9, 0x7c, 0x00]),
            Err(CborError::Malformed(_))
        ));
        assert!(matches!(
            decode(&[0xfb, 0x7f, 0xf0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]),
            Err(CborError::Malformed(_))
        ));
    }
}
