//! Stable human and machine-readable command failures.
//! 稳定的人类与机读命令错误。

use serde::Serialize;

/// Summary: one command failure with a stable code and process exit status.
/// 具有稳定错误码与进程退出状态的单个命令失败。
#[derive(Clone, Debug)]
pub struct CommandError {
    code: &'static str,
    message: String,
    exit_code: i32,
}

impl CommandError {
    /// Summary: creates an argument or local input failure with exit status 2.
    /// 创建退出状态为 2 的参数或本地输入失败。
    pub fn usage(code: &'static str, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
            exit_code: 2,
        }
    }

    /// Summary: creates an operational failure with exit status 1.
    /// 创建退出状态为 1 的运行失败。
    pub fn failure(code: &'static str, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
            exit_code: 1,
        }
    }

    /// Summary: returns the process exit status for this failure.
    /// 返回此失败对应的进程退出状态。
    pub fn exit_code(&self) -> i32 {
        self.exit_code
    }

    /// Summary: renders one human line or one self-describing JSON error document.
    /// 渲染单行人类错误或一份自描述 JSON 错误文档。
    pub fn render(&self, json: bool) -> String {
        if !json {
            return format!("error[{}]: {}", self.code, self.message);
        }
        let body = ErrorDocument {
            error: ErrorBody {
                code: self.code,
                message: &self.message,
            },
        };
        serde_json::to_string(&body).unwrap_or_else(|_| {
            "{\"error\":{\"code\":\"serialization_error\",\"message\":\"could not render error\"}}"
                .to_owned()
        })
    }
}

#[derive(Serialize)]
struct ErrorDocument<'a> {
    error: ErrorBody<'a>,
}

#[derive(Serialize)]
struct ErrorBody<'a> {
    code: &'static str,
    message: &'a str,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn render_when_json_is_requested_returns_stable_error_envelope() {
        let error = CommandError::failure("hub_rejected", "operation rejected");
        let value: serde_json::Value =
            serde_json::from_str(&error.render(true)).expect("valid JSON error");
        assert_eq!(value["error"]["code"], "hub_rejected");
        assert_eq!(value["error"]["message"], "operation rejected");
        assert_eq!(error.exit_code(), 1);
    }

    #[test]
    fn render_when_human_output_is_requested_includes_stable_code() {
        assert_eq!(
            CommandError::usage("invalid_arguments", "bad input").render(false),
            "error[invalid_arguments]: bad input"
        );
    }
}
