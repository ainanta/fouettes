//! Agent-to-executor stdio framing and the five closed message contracts.
//! Agent 与 executor 之间的 stdio 帧层及五种封闭消息契约。

mod frame;
mod message;

#[cfg(feature = "executor-io")]
pub use frame::{read_frame, write_frame};
pub use frame::{Frame, FrameError, MAX_FRAME_BODY_LEN};
pub use message::{
    validate_registration, DataWriteProof, ExecutionError, ExecutorError, ExecutorMessage,
    HealthMessage, HealthStatus, InvokeMessage, ProgressMessage, RegisterMessage, ResultMessage,
    ResultOutcome, PROTOCOL_VERSION,
};
