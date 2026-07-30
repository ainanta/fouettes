//! Shared protocol types for the three boundaries (intent, executor frames, 9P).
//! 三条协议边界（intent、executor 帧、9P）的共享协议类型。

mod cbor;
pub mod executor;
mod intent;
mod qid;
mod uplink;
mod value;
pub mod visible_fields;

pub use cbor::{decode, encode, CborError};
#[cfg(feature = "executor-io")]
pub use executor::{read_frame, write_frame};
pub use executor::{
    validate_registration, DataWriteProof, ExecutionError, ExecutorError, ExecutorMessage, Frame,
    FrameError, HealthMessage, HealthStatus, InvokeMessage, ProgressMessage, RegisterMessage,
    ResultMessage, ResultOutcome, MAX_FRAME_BODY_LEN,
    PROTOCOL_VERSION as EXECUTOR_PROTOCOL_VERSION,
};
pub use intent::{Intent, IntentError, IntentResponse, Saga, Ulid, UlidError};
pub use qid::{
    decode_qid, encode_qid, fnv1a64, hash_path, validate_canonical_path, PathError, Qid, QidError,
    QidType,
};
pub use uplink::{AgentUplink, ExecutorEvent, ExecutorEventKind, HubDownlink, UplinkError};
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
