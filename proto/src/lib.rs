//! Shared protocol types for the three boundaries (intent, executor frames, 9P).
//! 三条协议边界（intent、executor 帧、9P）的共享协议类型。

mod cbor;
mod intent;
mod qid;
mod value;
pub mod visible_fields;

pub use cbor::{decode, encode, CborError};
pub use intent::{Intent, IntentError, IntentResponse, Saga, Ulid, UlidError};
pub use qid::{
    decode_qid, encode_qid, fnv1a64, hash_path, validate_canonical_path, PathError, Qid, QidError,
    QidType,
};
pub use value::Value;

/// Summary: lists the protocol boundary names this crate will define types for.
/// 列出本 crate 将定义类型的协议边界名称。
pub fn boundary_names() -> [&'static str; 3] {
    ["intent", "executor-frame", "9p"]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn boundary_names_lists_exactly_three_boundaries() {
        assert_eq!(boundary_names().len(), 3);
    }
}
