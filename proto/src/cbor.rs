//! Deterministic CBOR codec per docs/cbor-determinism.md (R1-R6).
//! 确定性 CBOR 编解码，遵循 docs/cbor-determinism.md（R1-R6）。

mod decode;
mod encode;

pub use decode::{decode, CborError};
pub use encode::encode;
