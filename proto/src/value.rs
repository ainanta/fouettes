//! CBOR data model shared by encoder and decoder.
//! 编解码器共用的 CBOR 数据模型。

/// Summary: one CBOR data item; the canonical model every protocol boundary serializes from.
/// 一个 CBOR 数据项；所有协议边界序列化前共用的规范数据模型。
///
/// Invariants:
/// - `Map` entries hold pairwise distinct keys; the encoder sorts but never dedupes.
///   `Map` 各键互不相同；编码器只排序不去重。
/// - `Float` never holds NaN or Infinity (R5: no legal ledger encoding exists).
///   `Float` 不持有 NaN 或 Infinity（R5：账本中不存在合法编码）。
#[derive(Clone, Debug, PartialEq)]
pub enum Value {
    /// Unsigned integer, major type 0. 无符号整数，major type 0。
    Uint(u64),
    /// Negative integer, major type 1.
    /// NOTE: stores the encoded argument `n`; the represented integer is `-1 - n`.
    /// 负整数，major type 1。存储编码参数 `n`，表示的整数为 `-1 - n`。
    Nint(u64),
    /// Byte string, major type 2. 字节串，major type 2。
    Bytes(Vec<u8>),
    /// UTF-8 text string, major type 3. UTF-8 文本串，major type 3。
    Text(String),
    /// Array, major type 4. 数组，major type 4。
    Array(Vec<Value>),
    /// Map as an ordered pair list, major type 5.
    /// NOTE: insertion order here is logical; encoding always re-sorts keys length-first (R3).
    /// map，保序键值对列表，major type 5。此处顺序为逻辑顺序；编码时一律按 length-first 重排（R3）。
    Map(Vec<(Value, Value)>),
    /// Tag, major type 6. 标签，major type 6。
    Tag(u64, Box<Value>),
    /// Floating point, major type 7. Encoded with the shortest width that round-trips exactly (R5).
    /// 浮点数，major type 7。按可精确往返的最短宽度编码（R5）。
    Float(f64),
    /// Boolean, simple values 20/21. 布尔值，simple 20/21。
    Bool(bool),
    /// Null, simple value 22. null，simple 22。
    Null,
    /// Undefined, simple value 23. undefined，simple 23。
    Undefined,
    /// Unassigned simple value.
    /// WARN: only values 0..=19 and 32..=255 are representable; 20..=31 collide with
    /// bool/null/undefined or the reserved range and produce bytes decode rejects.
    /// 未分配的 simple 值。仅 0..=19 与 32..=255 可表示；20..=31 与 bool/null/undefined
    /// 或保留区间冲突，编码产物会被解码端拒绝。
    Simple(u8),
}
