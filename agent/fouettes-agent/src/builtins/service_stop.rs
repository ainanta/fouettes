//! Direct systemd stop support with a constrained privileged helper.
//! 通过受约束的特权 helper 直接支持 systemd 停止操作。

use std::ffi::OsString;
use std::path::PathBuf;
use std::process::Stdio;
use std::time::{Duration, Instant};

use async_trait::async_trait;
use fouettes_proto::{Intent, ResultOutcome, Value};
use tokio::process::Command;
use tokio::time::timeout;

use super::{decode_args, failure, success};

const SYSTEMCTL_PATH: &str = "/usr/bin/systemctl";
const HELPER_POLL_INTERVAL: Duration = Duration::from_millis(10);

/// Summary: service state transition interface used by rollback orchestration.
/// 回滚编排使用的服务状态迁移接口。
#[async_trait(?Send)]
pub(crate) trait ServiceRunner {
    /// Summary: completes one systemd transition or returns a stable failure.
    /// 完成一次 systemd 状态迁移，或返回稳定失败。
    async fn run(
        &self,
        action: &'static str,
        unit: &str,
    ) -> Result<(), fouettes_proto::ExecutionError>;
}

/// Summary: production service runner using non-interactive sudo and the fixed helper.
/// 使用非交互 sudo 与固定 helper 的生产服务执行器。
pub(crate) struct SystemdRunner {
    sudo_path: PathBuf,
    helper_path: PathBuf,
    timeout: Duration,
}

impl SystemdRunner {
    /// Summary: constructs a runner whose only privileged operation is service control.
    /// 构造仅以服务控制为特权操作的执行器。
    pub(crate) fn new(sudo_path: PathBuf, helper_path: PathBuf, timeout: Duration) -> Self {
        Self {
            sudo_path,
            helper_path,
            timeout,
        }
    }
}

#[async_trait(?Send)]
impl ServiceRunner for SystemdRunner {
    async fn run(
        &self,
        action: &'static str,
        unit: &str,
    ) -> Result<(), fouettes_proto::ExecutionError> {
        validate_unit(unit)?;
        let timeout_ms = u64::try_from(self.timeout.as_millis()).map_err(|_| {
            failure(
                "invalid_service_timeout",
                "service timeout exceeds u64 milliseconds",
            )
        })?;
        let mut command = Command::new(&self.sudo_path);
        command
            .arg("-n")
            .arg("--")
            .arg(&self.helper_path)
            .arg("--service-control")
            .arg(action)
            .arg(unit)
            .arg(timeout_ms.to_string())
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .kill_on_drop(true);
        let result = timeout(
            self.timeout.saturating_add(Duration::from_secs(1)),
            command.output(),
        )
        .await;
        let status = match result {
            Ok(Ok(output)) => output.status,
            Ok(Err(_)) => {
                return Err(failure(
                    "service_control_unavailable",
                    "privileged service helper could not be started",
                ));
            }
            Err(_) => {
                return Err(failure(
                    "service_control_timeout",
                    "systemd service control exceeded its deadline",
                ));
            }
        };
        match status.code() {
            Some(0) => Ok(()),
            Some(4) => Err(failure(
                "service_not_found",
                "systemd service does not exist",
            )),
            Some(124) => Err(failure(
                "service_control_timeout",
                "systemd service control exceeded its deadline",
            )),
            _ => Err(failure(
                "service_control_failed",
                "systemd rejected the service transition",
            )),
        }
    }
}

/// Summary: executes the fixed `service-stop` contract without an executor channel.
/// 不经过 executor 通道执行固定 `service-stop` 契约。
pub(crate) async fn execute<R: ServiceRunner + ?Sized>(
    runner: &R,
    intent: &Intent,
) -> ResultOutcome {
    match execute_transition(runner, "stop", intent).await {
        Ok(()) => success(Value::Map(vec![(
            Value::Text("state".to_owned()),
            Value::Text("stopped".to_owned()),
        )])),
        Err(error) => ResultOutcome::Failure { error },
    }
}

pub(crate) async fn execute_transition<R: ServiceRunner + ?Sized>(
    runner: &R,
    action: &'static str,
    intent: &Intent,
) -> Result<(), fouettes_proto::ExecutionError> {
    decode_args(&intent.args, &[])?;
    validate_unit(&intent.target)?;
    runner.run(action, &intent.target).await
}

pub(crate) fn validate_unit(unit: &str) -> Result<(), fouettes_proto::ExecutionError> {
    let valid_length = !unit.is_empty() && unit.len() <= 255;
    let valid_stem = unit
        .strip_suffix(".service")
        .is_some_and(|stem| !stem.is_empty());
    let valid_characters = unit
        .bytes()
        .all(|byte| byte.is_ascii_alphanumeric() || b":_.@-".contains(&byte));
    if valid_length && valid_stem && valid_characters && !unit.starts_with('-') {
        Ok(())
    } else {
        Err(failure(
            "invalid_service",
            "target must be a valid systemd service unit",
        ))
    }
}

/// Summary: runs the root-only fixed service helper and preserves systemctl exit codes.
/// 运行仅限 root 的固定服务 helper，并保留 systemctl 退出码。
/// Params: exactly action, unit and timeout milliseconds; no executable path is accepted.
/// 参数恰好为动作、单元和超时毫秒数；不接受可执行文件路径。
pub(crate) fn run_service_helper(arguments: Vec<OsString>) -> Result<u8, String> {
    if arguments.len() != 3 {
        return Err("service helper requires action, unit and timeout".to_owned());
    }
    let action = arguments[0].to_str().ok_or("service action is not UTF-8")?;
    if action != "stop" && action != "start" {
        return Err("service action must be stop or start".to_owned());
    }
    let unit = arguments[1].to_str().ok_or("service unit is not UTF-8")?;
    validate_unit(unit).map_err(|error| error.message)?;
    let timeout_ms = arguments[2]
        .to_str()
        .ok_or("service timeout is not UTF-8")?
        .parse::<u64>()
        .map_err(|_| "service timeout is invalid")?;
    if timeout_ms == 0 {
        return Err("service timeout must be positive".to_owned());
    }
    let mut child = std::process::Command::new(SYSTEMCTL_PATH)
        .arg(action)
        .arg(unit)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| "systemctl could not be started".to_owned())?;
    let started = Instant::now();
    loop {
        if let Some(status) = child
            .try_wait()
            .map_err(|_| "systemctl wait failed".to_owned())?
        {
            return Ok(status
                .code()
                .and_then(|code| u8::try_from(code).ok())
                .unwrap_or(1));
        }
        if started.elapsed() >= Duration::from_millis(timeout_ms) {
            let _ = child.kill();
            let _ = child.wait();
            return Ok(124);
        }
        std::thread::sleep(HELPER_POLL_INTERVAL);
    }
}
