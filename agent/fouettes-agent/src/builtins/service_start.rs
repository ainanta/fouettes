//! Direct systemd start support sharing the constrained stop/start boundary.
//! 共享受约束停止/启动边界的直接 systemd 启动支持。

use fouettes_proto::{Intent, ResultOutcome, Value};

use super::service_stop::{execute_transition, ServiceRunner};
use super::success;

/// Summary: executes the fixed `service-start` contract without an executor channel.
/// 不经过 executor 通道执行固定 `service-start` 契约。
pub(crate) async fn execute<R: ServiceRunner + ?Sized>(
    runner: &R,
    intent: &Intent,
) -> ResultOutcome {
    match execute_transition(runner, "start", intent).await {
        Ok(()) => success(Value::Map(vec![(
            Value::Text("state".to_owned()),
            Value::Text("started".to_owned()),
        )])),
        Err(error) => ResultOutcome::Failure { error },
    }
}
