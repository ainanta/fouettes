//! Feature-gated crash points used only by process-level recovery tests.
//! 仅由进程级恢复测试使用的 feature 门控崩溃点。

use fouettes_agent_core::journal::JournalState;
use fouettes_proto::Ulid;

/// Summary: terminates after the selected durable commit in an instrumented test build.
/// 在插桩测试构建中，于指定持久提交点后终止进程。
/// Invariants: production builds contain no environment lookup or termination path.
/// 生产构建不包含环境查询或终止路径。
pub fn after_commit(state: JournalState, intent_id: Ulid) {
    #[cfg(feature = "crash-injection")]
    {
        let Ok(expected) = std::env::var("FOUETTES_AGENT_TEST_CRASH_AFTER") else {
            return;
        };
        if expected != state.as_str() {
            return;
        }
        tracing::info!(event = "agent.test.crash_after_commit", state = state.as_str(), %intent_id);
        // NOTE: safety: getpid and SIGKILL are valid for this process; no pointers cross the FFI boundary. 安全性：getpid 与 SIGKILL 对当前进程有效，FFI 边界不传递指针。
        let _ = unsafe { libc::kill(libc::getpid(), libc::SIGKILL) };
    }
    #[cfg(not(feature = "crash-injection"))]
    let _ = (state, intent_id);
}
