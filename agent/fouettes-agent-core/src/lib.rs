//! Pure agent logic; IO, clock, and randomness are injected at the binary edge.
//! 纯 agent 逻辑；IO、时钟与随机数在二进制边界注入。

// NOTE: layering: agent-core depends on proto; the reverse direction is forbidden. 分层：agent-core 依赖 proto，禁止反向依赖。
pub use fouettes_proto as proto;

/// Summary: returns the agent banner line printed at startup.
/// 返回 agent 启动时打印的横幅行。
pub fn banner() -> String {
    format!("fouettes-agent {}", env!("CARGO_PKG_VERSION"))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn banner_contains_binary_name_and_version() {
        let line = banner();
        assert!(line.starts_with("fouettes-agent "));
        assert!(line.contains(env!("CARGO_PKG_VERSION")));
    }
}
