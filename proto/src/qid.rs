//! QID addressing, canonical path validation and deterministic serialization.
//! QID 寻址、规范路径校验与确定性序列化。

use std::fmt;

use crate::{decode, encode, CborError, Value};

const FNV_OFFSET: u64 = 0xcbf2_9ce4_8422_2325;
const FNV_PRIME: u64 = 0x0000_0100_0000_01b3;

/// Summary: the 9P QID type values used by the namespace.
/// 命名空间使用的 9P QID 类型值。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum QidType {
    /// Regular file, numeric value 0. 普通文件，数值 0。
    File = 0,
    /// Directory, numeric value 0x80. 目录，数值 0x80。
    Directory = 0x80,
}

impl QidType {
    fn from_code(code: u64) -> Option<Self> {
        match code {
            0 => Some(Self::File),
            0x80 => Some(Self::Directory),
            _ => None,
        }
    }
}

/// Summary: one QID triple; path is the unsigned FNV-1a 64 bit pattern.
/// 一个 QID 三元组；path 为无符号 FNV-1a 64 位模式。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Qid {
    /// Unsigned FNV-1a path hash. 无符号 FNV-1a 路径哈希。
    pub path: u64,
    /// File or directory type supplied by the namespace. 命名空间提供的文件或目录类型。
    pub qid_type: QidType,
    /// Persisted 9P version counter. 持久化 9P 版本计数。
    pub version: u32,
}

impl Qid {
    /// Summary: constructs a triple from an already computed path hash.
    /// 由已计算的路径哈希构造三元组。
    pub const fn new(path: u64, qid_type: QidType, version: u32) -> Self {
        Self {
            path,
            qid_type,
            version,
        }
    }

    /// Summary: validates a canonical path and computes its QID triple.
    /// 校验规范路径并计算其 QID 三元组。
    /// Errors: returns PathError without silently rewriting the path.
    /// 路径非法时返回 PathError，不静默改写路径。
    pub fn from_path(path: &str, qid_type: QidType, version: u32) -> Result<Self, PathError> {
        Ok(Self::new(hash_path(path)?, qid_type, version))
    }
}

/// Summary: canonical path rejection categories.
/// 规范路径的拒绝类别。
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PathError {
    /// Empty input. 输入为空。
    Empty,
    /// Missing the leading slash. 缺少前导斜杠。
    MissingLeadingSlash,
    /// Empty segment or repeated slash. 存在空段或重复斜杠。
    RepeatedSlash,
    /// A segment is exactly `.` or `..`. 某个段恰好为 `.` 或 `..`。
    DotSegment,
    /// A non-root path ends with `/`. 非根路径以 `/` 结尾。
    TrailingSlash,
}

impl PathError {
    fn message(self) -> &'static str {
        match self {
            Self::Empty => "path is empty",
            Self::MissingLeadingSlash => "path must start with one slash",
            Self::RepeatedSlash => "path contains an empty segment or repeated slash",
            Self::DotSegment => "path contains a . or .. segment",
            Self::TrailingSlash => "only the root path may end with a slash",
        }
    }
}

impl fmt::Display for PathError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.message())
    }
}

impl std::error::Error for PathError {}

/// Summary: validates and returns the canonical path unchanged.
/// 校验并原样返回规范路径。
/// Invariants: root is `/`; all other paths have one leading slash, no empty,
/// `.` or `..` segment, and no trailing slash. UTF-8 bytes are not normalized.
/// 根路径为 `/`；其余路径仅有一个前导斜杠，无空段、`.`、`..` 段及末尾斜杠；
/// UTF-8 字节不做归一化。
pub fn validate_canonical_path(path: &str) -> Result<&str, PathError> {
    if path.is_empty() {
        return Err(PathError::Empty);
    }
    if !path.starts_with('/') {
        return Err(PathError::MissingLeadingSlash);
    }
    if path == "/" {
        return Ok(path);
    }
    if path.ends_with('/') {
        return Err(PathError::TrailingSlash);
    }
    for segment in path[1..].split('/') {
        match segment {
            "" => return Err(PathError::RepeatedSlash),
            "." | ".." => return Err(PathError::DotSegment),
            _ => {}
        }
    }
    Ok(path)
}

/// Summary: computes FNV-1a 64 over arbitrary bytes with wrapping multiplication.
/// 对任意字节计算 FNV-1a 64，乘法按 64 位回绕。
pub fn fnv1a64(bytes: &[u8]) -> u64 {
    bytes.iter().fold(FNV_OFFSET, |hash, byte| {
        (hash ^ u64::from(*byte)).wrapping_mul(FNV_PRIME)
    })
}

/// Summary: hashes a canonical path's UTF-8 bytes.
/// 对规范路径的 UTF-8 字节计算哈希。
pub fn hash_path(path: &str) -> Result<u64, PathError> {
    validate_canonical_path(path).map(|path| fnv1a64(path.as_bytes()))
}

/// Summary: QID serialization rejection categories.
/// QID 序列化的拒绝类别。
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum QidError {
    /// Deterministic CBOR decoding failed. 确定性 CBOR 解码失败。
    Cbor(CborError),
    /// Top-level value is not a map. 顶层值不是 map。
    ExpectedMap,
    /// Required field is absent. 必需字段缺失。
    MissingField(&'static str),
    /// Field name, type, range or key set is invalid. 字段名、类型、范围或键集合非法。
    InvalidField(&'static str),
    /// Type code is outside the supported 9P values. 类型码超出支持的 9P 值。
    UnknownType(u64),
}

/// Summary: encodes a QID as deterministic CBOR {"path": uint, "type": uint,
/// "version": uint}. 将 QID 编码为上述固定字段的确定性 CBOR map。
pub fn encode_qid(qid: &Qid) -> Vec<u8> {
    encode(&Value::Map(vec![
        (Value::Text("path".to_owned()), Value::Uint(qid.path)),
        (
            Value::Text("type".to_owned()),
            Value::Uint(qid.qid_type as u64),
        ),
        (
            Value::Text("version".to_owned()),
            Value::Uint(u64::from(qid.version)),
        ),
    ]))
}

/// Summary: decodes exactly one deterministic CBOR QID map.
/// 解码恰好一个确定性 CBOR QID map。
/// Errors: rejects missing, unknown, wrongly typed, out-of-range fields and
/// unknown QID type codes. 拒绝缺失、未知、类型错误、越界字段及未知 QID 类型码。
pub fn decode_qid(bytes: &[u8]) -> Result<Qid, QidError> {
    let value = decode(bytes).map_err(QidError::Cbor)?;
    let Value::Map(entries) = value else {
        return Err(QidError::ExpectedMap);
    };
    let mut path = None;
    let mut qid_type = None;
    let mut version = None;
    for (key, value) in entries {
        let Value::Text(name) = key else {
            return Err(QidError::InvalidField("field name must be text"));
        };
        let Value::Uint(value) = value else {
            return Err(QidError::InvalidField("field value must be uint"));
        };
        match name.as_str() {
            "path" => path = Some(value),
            "type" => qid_type = Some(value),
            "version" => {
                version = Some(u32::try_from(value).map_err(|_| QidError::InvalidField("version"))?)
            }
            _ => return Err(QidError::InvalidField("unknown field")),
        }
    }
    let path = path.ok_or(QidError::MissingField("path"))?;
    let qid_type = qid_type.ok_or(QidError::MissingField("type"))?;
    let version = version.ok_or(QidError::MissingField("version"))?;
    let qid_type = QidType::from_code(qid_type).ok_or(QidError::UnknownType(qid_type))?;
    Ok(Qid::new(path, qid_type, version))
}
