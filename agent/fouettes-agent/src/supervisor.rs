//! Asynchronous executor child supervision over the strict stdio frame protocol.
//! 基于严格 stdio 帧协议的异步 executor 子进程监管。

use std::collections::HashMap;
use std::process::Stdio;
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use fouettes_agent_core::supervisor::{RestartDecision, RestartPolicy};
use fouettes_config::{ExecutorConfig, ExecutorLaunch, SandboxConfig};
use fouettes_proto::{
    read_frame, validate_registration, write_frame, ExecutionError, ExecutorEvent,
    ExecutorEventKind, ExecutorMessage, Frame, HealthStatus, Intent, InvokeMessage,
    RegisterMessage, ResultOutcome, EXECUTOR_PROTOCOL_VERSION,
};
use tokio::process::{Child, ChildStdin, Command};
use tokio::sync::{mpsc, oneshot};
use tokio::task::JoinHandle;
use tokio::time::{sleep, timeout, Instant};
use tracing::{error, info, warn};

use crate::builtins::is_builtin;
use crate::sandbox::{CgroupObservation, M0Sandbox, Sandbox};
use crate::state_machine::{Clock, IntentExecutor, SystemClock};

type CommandFactory = Arc<
    dyn Fn(&ExecutorLaunch, &SandboxConfig) -> Result<(Command, Option<CgroupObservation>), String>
        + Send
        + Sync,
>;

/// Summary: owns one serial worker per executor kind and routes verbs between them.
/// 每种 executor 持有一个串行 worker，并在它们之间路由 verb。
/// Concurrency: invocations for one kind are queued serially; distinct kinds make progress independently.
/// 并发：同一种类的调用串行排队，不同种类独立推进。
pub struct ExecutorSupervisor {
    routes: HashMap<String, mpsc::Sender<Invocation>>,
    workers: Vec<JoinHandle<()>>,
}

impl ExecutorSupervisor {
    /// Summary: starts all configured workers with the production clock.
    /// 使用生产时钟启动全部已配置 worker。
    /// Side effects: spawns asynchronous tasks; each task launches and supervises its child.
    /// 副作用：启动异步任务；每个任务拉起并监管对应子进程。
    pub fn start(
        config: &ExecutorConfig,
        events: mpsc::UnboundedSender<ExecutorEvent>,
    ) -> Result<Self, String> {
        Self::start_with_clock(config, events, Arc::new(SystemClock))
    }

    /// Summary: starts workers with an injected clock for deterministic deadline ownership.
    /// 使用注入时钟启动 worker，以便确定性控制 deadline。
    /// Errors: rejects timing values that cannot be represented in protocol milliseconds.
    /// 拒绝无法由协议毫秒表示的定时值。
    pub fn start_with_clock(
        config: &ExecutorConfig,
        events: mpsc::UnboundedSender<ExecutorEvent>,
        clock: Arc<dyn Clock>,
    ) -> Result<Self, String> {
        Self::start_with_launcher(config, events, clock, Arc::new(sandbox_launch_command))
    }

    #[cfg(test)]
    fn start_test(
        config: &ExecutorConfig,
        events: mpsc::UnboundedSender<ExecutorEvent>,
    ) -> Result<Self, String> {
        Self::start_with_launcher(
            config,
            events,
            Arc::new(SystemClock),
            Arc::new(direct_launch_command),
        )
    }

    fn start_with_launcher(
        config: &ExecutorConfig,
        events: mpsc::UnboundedSender<ExecutorEvent>,
        clock: Arc<dyn Clock>,
        command_factory: CommandFactory,
    ) -> Result<Self, String> {
        for launch in &config.launches {
            for verb in &launch.verbs {
                if is_builtin(verb) {
                    return Err("built-in rollback verbs cannot be routed to executors".to_owned());
                }
            }
        }
        let initial_ms = duration_ms(config.restart_initial)?;
        let max_ms = duration_ms(config.restart_max)?;
        let mut routes = HashMap::new();
        let mut workers = Vec::with_capacity(config.launches.len());
        for launch in &config.launches {
            let policy = RestartPolicy::new(initial_ms, max_ms, config.max_restarts)
                .map_err(|error| error.to_string())?;
            let (commands, receiver) = mpsc::channel(32);
            for verb in &launch.verbs {
                if routes.insert(verb.clone(), commands.clone()).is_some() {
                    return Err("executor verbs must be unique across executors".to_owned());
                }
            }
            workers.push(tokio::spawn(run_worker(
                launch.clone(),
                config.clone(),
                receiver,
                events.clone(),
                clock.clone(),
                policy,
                command_factory.clone(),
            )));
        }
        Ok(Self { routes, workers })
    }

    /// Summary: closes all invocation channels and waits for every worker's cleanup path.
    /// 关闭全部调用通道并等待每个 worker 完成清理。
    /// Side effects: drains queued work, terminates children and removes their cgroups.
    /// 副作用：排空排队工作、终止子进程并移除其 cgroup。
    pub async fn shutdown(&mut self) {
        self.routes.clear();
        for worker in &mut self.workers {
            if let Err(error) = worker.await {
                error!(event = "agent.executor.worker.join_failed", %error);
            }
        }
    }

    /// Summary: queues one invocation on its configured executor kind.
    /// 将一次调用排入其配置的 executor 种类。
    /// Returns: exactly one definitive outcome; transport and supervision failures become failure outcomes.
    /// 返回恰好一个确定结果；传输与监管失败转换为失败结果。
    pub async fn invoke(&self, intent: &Intent) -> ResultOutcome {
        let Some(commands) = self.routes.get(&intent.verb) else {
            return failure(
                "verb_not_registered",
                "no configured executor accepted this verb",
            );
        };
        let (response, receiver) = oneshot::channel();
        let invocation = Invocation {
            intent: intent.clone(),
            response,
        };
        if commands.send(invocation).await.is_err() {
            return failure("executor_stopped", "executor worker is stopped");
        }
        receiver.await.unwrap_or_else(|_| {
            failure("executor_unavailable", "executor response was interrupted")
        })
    }
}

#[async_trait(?Send)]
impl IntentExecutor for ExecutorSupervisor {
    async fn execute(&self, intent: &Intent, _before_image: &[u8]) -> ResultOutcome {
        self.invoke(intent).await
    }
}

impl Drop for ExecutorSupervisor {
    fn drop(&mut self) {
        for worker in &self.workers {
            worker.abort();
        }
    }
}

#[cfg(test)]
impl ExecutorSupervisor {
    pub(crate) fn idle() -> Self {
        Self {
            routes: HashMap::new(),
            workers: Vec::new(),
        }
    }
}

struct Invocation {
    intent: Intent,
    response: oneshot::Sender<ResultOutcome>,
}

enum ChildMessage {
    Message(ExecutorMessage),
    ProtocolError(String),
    Closed,
}

struct ChildProcess {
    child: Child,
    stdin: ChildStdin,
    messages: mpsc::Receiver<ChildMessage>,
    reader: JoinHandle<()>,
    sandbox: Option<CgroupObservation>,
    sandbox_config: SandboxConfig,
}

impl Drop for ChildProcess {
    fn drop(&mut self) {
        if let Some(sandbox) = &self.sandbox {
            if let Err(reason) = sandbox.cleanup_blocking(&self.sandbox_config) {
                error!(event = "agent.executor.sandbox_cleanup_failed", %reason);
            }
        }
    }
}

struct SessionFailure {
    code: &'static str,
    reason: String,
    invocation: Option<Box<Invocation>>,
    is_registration_rejected: bool,
}

enum SessionEnd {
    Shutdown,
    Failure(SessionFailure),
}

async fn run_worker(
    launch: ExecutorLaunch,
    config: ExecutorConfig,
    mut commands: mpsc::Receiver<Invocation>,
    events: mpsc::UnboundedSender<ExecutorEvent>,
    clock: Arc<dyn Clock>,
    mut restart_policy: RestartPolicy,
    command_factory: CommandFactory,
) {
    let executor = launch.name.clone();
    loop {
        let failure = match run_session(
            &launch,
            &config,
            &mut commands,
            clock.clone(),
            &events,
            &command_factory,
        )
        .await
        {
            SessionEnd::Shutdown => {
                info!(event = "agent.executor.worker.stopped", executor = %executor);
                return;
            }
            SessionEnd::Failure(failure) => failure,
        };
        if let Some(invocation) = failure.invocation {
            send_failure(invocation, failure.code, &failure.reason);
        }
        warn!(
            event = "agent.executor.session.failed",
            executor = %executor,
            code = failure.code,
            reason = %failure.reason,
        );
        if failure.is_registration_rejected {
            report_event(
                &events,
                &executor,
                ExecutorEventKind::RegistrationRejected,
                "executor registration was rejected",
            );
        }
        match restart_policy.on_failure(rand::random::<f64>()) {
            Ok(RestartDecision::Restart { delay_ms, attempt }) => {
                info!(
                    event = "agent.executor.restart.wait",
                    executor = %executor,
                    attempt,
                    delay_ms,
                );
                sleep(Duration::from_millis(delay_ms)).await;
            }
            Ok(RestartDecision::Stop) => {
                error!(event = "agent.executor.restart.exhausted", executor = %executor);
                report_event(
                    &events,
                    &executor,
                    ExecutorEventKind::RestartExhausted,
                    "executor restart budget exhausted",
                );
                fail_pending(commands).await;
                return;
            }
            Err(error) => {
                error!(event = "agent.executor.restart.policy_failed", executor = %executor, error = %error);
                fail_pending(commands).await;
                return;
            }
        }
    }
}

async fn run_session(
    launch: &ExecutorLaunch,
    config: &ExecutorConfig,
    commands: &mut mpsc::Receiver<Invocation>,
    clock: Arc<dyn Clock>,
    events: &mpsc::UnboundedSender<ExecutorEvent>,
    command_factory: &CommandFactory,
) -> SessionEnd {
    let executor = launch.name.clone();
    let mut process = match spawn_child(launch, &config.sandbox, command_factory).await {
        Ok(process) => process,
        Err(reason) => {
            return SessionEnd::Failure(SessionFailure {
                code: "spawn_failed",
                reason,
                invocation: None,
                is_registration_rejected: false,
            });
        }
    };
    let registration = wait_for_registration(
        &mut process.child,
        &mut process.messages,
        config.handshake_timeout,
    )
    .await;
    let registration = match registration {
        Ok(registration) => registration,
        Err(reason) => {
            return finish_failure(
                &mut process,
                SessionFailure {
                    code: "registration_failed",
                    reason,
                    invocation: None,
                    is_registration_rejected: true,
                },
                events,
                &executor,
                config,
            )
            .await;
        }
    };
    if registration.executor != launch.name || registration.verbs != launch.verbs {
        return finish_failure(
            &mut process,
            SessionFailure {
                code: "registration_failed",
                reason: "registration does not match the configured executor identity and verbs"
                    .to_owned(),
                invocation: None,
                is_registration_rejected: true,
            },
            events,
            &executor,
            config,
        )
        .await;
    }
    info!(
        event = "agent.executor.registered",
        executor = %executor,
        executor_version = %registration.executor_version,
        verbs = registration.verbs.len(),
    );

    let mut current: Option<Box<Invocation>> = None;
    let mut health_deadline = Instant::now() + config.health_timeout;
    let session_failure = loop {
        let invoke_deadline = match &current {
            Some(invocation) => {
                match deadline_instant(clock.as_ref(), invocation.intent.deadline) {
                    Ok(deadline) => Some(deadline),
                    Err(reason) => {
                        break SessionFailure {
                            code: "clock_unavailable",
                            reason,
                            invocation: current.take(),
                            is_registration_rejected: false,
                        };
                    }
                }
            }
            None => None,
        };
        tokio::select! {
            message = process.messages.recv() => {
                match message {
                    Some(ChildMessage::Message(ExecutorMessage::Health(health))) => {
                        match health.status {
                            HealthStatus::Ok => {
                                health_deadline = Instant::now() + config.health_timeout;
                            }
                            HealthStatus::Unhealthy => {
                                break SessionFailure {
                                    code: "executor_unhealthy",
                                    reason: "executor reported unhealthy".to_owned(),
                                    invocation: current.take(),
                                    is_registration_rejected: false,
                                };
                            }
                        }
                    }
                    Some(ChildMessage::Message(ExecutorMessage::Progress(progress))) => {
                        if current.as_ref().is_some_and(|invocation| invocation.intent.intent_id == progress.intent_id) {
                            info!(event = "agent.executor.progress", executor = %executor, intent_id = %progress.intent_id, percent = progress.percent);
                        } else {
                            warn!(event = "agent.executor.progress.ignored", executor = %executor, intent_id = %progress.intent_id);
                        }
                    }
                    Some(ChildMessage::Message(ExecutorMessage::Result(result))) => {
                        if current.as_ref().is_some_and(|invocation| invocation.intent.intent_id == result.intent_id) {
                            if let Some(invocation) = current.take() {
                                let _ = invocation.response.send(result.outcome);
                                info!(event = "agent.executor.result", executor = %executor, intent_id = %result.intent_id);
                            }
                        } else {
                            warn!(event = "agent.executor.result.ignored", executor = %executor, intent_id = %result.intent_id);
                        }
                    }
                    Some(ChildMessage::Message(_)) => {
                        break SessionFailure {
                            code: "protocol_error",
                            reason: "executor sent a message outside the post-register contract".to_owned(),
                            invocation: current.take(),
                            is_registration_rejected: false,
                        };
                    }
                    Some(ChildMessage::ProtocolError(reason)) => {
                        break SessionFailure {
                            code: "protocol_error",
                            reason,
                            invocation: current.take(),
                            is_registration_rejected: false,
                        };
                    }
                    Some(ChildMessage::Closed) | None => {
                        break SessionFailure {
                            code: "executor_crashed",
                            reason: "executor output closed unexpectedly".to_owned(),
                            invocation: current.take(),
                            is_registration_rejected: false,
                        };
                    }
                }
            }
            status = process.child.wait() => {
                let reason = match status {
                    Ok(status) => format!("executor exited with status {status}"),
                    Err(error) => format!("executor wait failed: {error}"),
                };
                break SessionFailure {
                    code: "executor_crashed",
                    reason,
                    invocation: current.take(),
                    is_registration_rejected: false,
                };
            }
            command = commands.recv(), if current.is_none() => {
                match command {
                    Some(invocation) => {
                        let invoke = ExecutorMessage::Invoke(InvokeMessage {
                            protocol_version: EXECUTOR_PROTOCOL_VERSION,
                            intent_id: invocation.intent.intent_id,
                            verb: invocation.intent.verb.clone(),
                            target: invocation.intent.target.clone(),
                            args: invocation.intent.args.clone(),
                            deadline: invocation.intent.deadline,
                        });
                        let remaining = remaining(clock.as_ref(), invocation.intent.deadline);
                        current = Some(Box::new(invocation));
                        let write_result = match (invoke.encode(), remaining) {
                            (Ok(encoded), Ok(remaining)) if !remaining.is_zero() => {
                                match Frame::new(encoded) {
                                    Ok(frame) => timeout(remaining, write_frame(&mut process.stdin, &frame)).await
                                        .map_err(|_| "invoke write timed out".to_owned())
                                        .and_then(|result| result.map_err(|error| error.to_string())),
                                    Err(error) => Err(error.to_string()),
                                }
                            }
                            (Ok(_), Ok(_)) => Err("invoke deadline exceeded".to_owned()),
                            (Err(error), _) => Err(error.to_string()),
                            (_, Err(error)) => Err(error),
                        };
                        if let Err(reason) = write_result {
                            break SessionFailure {
                                code: "invoke_timeout",
                                reason,
                                invocation: current.take(),
                                is_registration_rejected: false,
                            };
                        }
                    }
                    None => {
                        return finish_shutdown(&mut process, config, &executor).await;
                    }
                }
            }
            _ = sleep_until(invoke_deadline.unwrap_or_else(Instant::now)), if current.is_some() => {
                break SessionFailure {
                    code: "invoke_timeout",
                    reason: "invoke deadline exceeded".to_owned(),
                    invocation: current.take(),
                    is_registration_rejected: false,
                };
            }
            _ = sleep_until(health_deadline) => {
                break SessionFailure {
                    code: "health_timeout",
                    reason: "executor health window expired".to_owned(),
                    invocation: current.take(),
                    is_registration_rejected: false,
                };
            }
        }
    };
    finish_failure(&mut process, session_failure, events, &executor, config).await
}

async fn finish_shutdown(
    process: &mut ChildProcess,
    config: &ExecutorConfig,
    executor: &str,
) -> SessionEnd {
    terminate(&mut process.child, config.termination_grace).await;
    process.reader.abort();
    match cleanup_process(process, config).await {
        Ok(()) => SessionEnd::Shutdown,
        Err(reason) => {
            error!(event = "agent.executor.sandbox_cleanup_failed", executor = %executor, error = %reason);
            SessionEnd::Failure(SessionFailure {
                code: "sandbox_cleanup_failed",
                reason,
                invocation: None,
                is_registration_rejected: false,
            })
        }
    }
}

async fn finish_failure(
    process: &mut ChildProcess,
    mut failure: SessionFailure,
    events: &mpsc::UnboundedSender<ExecutorEvent>,
    executor: &str,
    config: &ExecutorConfig,
) -> SessionEnd {
    let oom_killed = match &process.sandbox {
        Some(sandbox) => match sandbox.has_oom_killed() {
            Ok(value) => value,
            Err(error) => {
                warn!(event = "agent.executor.oom.unobservable", executor = %executor, error = %error);
                false
            }
        },
        None => false,
    };
    terminate(&mut process.child, config.termination_grace).await;
    process.reader.abort();
    let cleanup_failure = cleanup_process(process, config).await.err();
    if oom_killed {
        failure.code = "executor_oom_killed";
        failure.reason = "executor exceeded its cgroup memory limit".to_owned();
        error!(event = "agent.executor.oom_killed", executor = %executor);
        report_event(
            events,
            executor,
            ExecutorEventKind::OomKilled,
            "executor exceeded its cgroup memory limit",
        );
    }
    // NOTE: cleanup failure has terminal precedence; the OOM event remains visible, but a dirty cgroup must not use the normal OOM outcome. 清理失败优先作为终态；OOM 事件仍保留，但未清理的 cgroup 不得使用普通 OOM 结果。
    if let Some(reason) = cleanup_failure {
        error!(event = "agent.executor.sandbox_cleanup_failed", executor = %executor, error = %reason);
        failure.code = "sandbox_cleanup_failed";
        failure.reason = reason;
    }
    SessionEnd::Failure(failure)
}

async fn cleanup_process(
    process: &mut ChildProcess,
    config: &ExecutorConfig,
) -> Result<(), String> {
    if let Some(sandbox) = &process.sandbox {
        sandbox.cleanup(&config.sandbox).await?;
    }
    Ok(())
}

async fn spawn_child(
    launch: &ExecutorLaunch,
    sandbox_config: &SandboxConfig,
    command_factory: &CommandFactory,
) -> Result<ChildProcess, String> {
    let (mut command, sandbox) = command_factory(launch, sandbox_config)?;
    command
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    let mut child = command
        .spawn()
        .map_err(|error| format!("executor spawn failed: {error}"))?;
    let stdin = child
        .stdin
        .take()
        .ok_or_else(|| "executor stdin was not captured".to_owned())?;
    let mut stdout = child
        .stdout
        .take()
        .ok_or_else(|| "executor stdout was not captured".to_owned())?;
    let (sender, messages) = mpsc::channel(32);
    let reader = tokio::spawn(async move {
        loop {
            match read_frame(&mut stdout).await {
                Ok(frame) => match ExecutorMessage::decode(frame.body()) {
                    Ok(message) => {
                        if sender.send(ChildMessage::Message(message)).await.is_err() {
                            return;
                        }
                    }
                    Err(error) => {
                        let _ = sender
                            .send(ChildMessage::ProtocolError(error.to_string()))
                            .await;
                        return;
                    }
                },
                Err(_) => {
                    let _ = sender.send(ChildMessage::Closed).await;
                    return;
                }
            }
        }
    });
    info!(event = "agent.executor.spawned", executor = %launch.name);
    Ok(ChildProcess {
        child,
        stdin,
        messages,
        reader,
        sandbox,
        sandbox_config: sandbox_config.clone(),
    })
}

fn sandbox_launch_command(
    launch: &ExecutorLaunch,
    config: &SandboxConfig,
) -> Result<(Command, Option<CgroupObservation>), String> {
    let (command, observation) = M0Sandbox.prepare(launch, config)?;
    Ok((command.into(), Some(observation)))
}

#[cfg(test)]
fn direct_launch_command(
    launch: &ExecutorLaunch,
    _config: &SandboxConfig,
) -> Result<(Command, Option<CgroupObservation>), String> {
    let mut command = Command::new(&launch.program);
    command.args(&launch.args);
    Ok((command, None))
}

async fn wait_for_registration(
    child: &mut Child,
    messages: &mut mpsc::Receiver<ChildMessage>,
    handshake_timeout: Duration,
) -> Result<RegisterMessage, String> {
    let wait = async {
        tokio::select! {
            message = messages.recv() => {
                match message {
                    Some(ChildMessage::Message(message)) => {
                        validate_registration(&message).cloned().map_err(|error| error.to_string())
                    }
                    Some(ChildMessage::ProtocolError(reason)) => Err(reason),
                    Some(ChildMessage::Closed) | None => {
                        Err("executor closed output before registration".to_owned())
                    }
                }
            }
            status = child.wait() => {
                match status {
                    Ok(status) => Err(format!("executor exited before registration with status {status}")),
                    Err(error) => Err(format!("executor wait failed during registration: {error}")),
                }
            }
        }
    };
    timeout(handshake_timeout, wait)
        .await
        .map_err(|_| "executor registration timed out".to_owned())?
}

async fn terminate(child: &mut Child, grace: Duration) {
    match child.try_wait() {
        Ok(Some(_)) => return,
        Ok(None) => {}
        Err(error) => {
            warn!(event = "agent.executor.wait_failed", error = %error);
        }
    }
    #[cfg(unix)]
    if let Some(id) = child.id() {
        // NOTE: safety: the child identifier is valid for this async syscall and no pointers cross the FFI boundary. 安全性：子进程标识对该异步系统调用有效，FFI 边界不传递指针。
        let _ = unsafe { libc::kill(id as i32, libc::SIGTERM) };
    }
    if timeout(grace, child.wait()).await.is_err() {
        let _ = child.start_kill();
        let _ = child.wait().await;
    }
}

async fn fail_pending(commands: mpsc::Receiver<Invocation>) {
    let mut commands = commands;
    commands.close();
    while let Ok(invocation) = commands.try_recv() {
        send_failure(
            invocation,
            "executor_stopped",
            "executor restart budget exhausted",
        );
    }
}

fn send_failure(invocation: impl Into<Box<Invocation>>, code: &'static str, message: &str) {
    let invocation = invocation.into();
    let _ = invocation.response.send(failure(code, message));
}

fn failure(code: &str, message: &str) -> ResultOutcome {
    ResultOutcome::Failure {
        error: ExecutionError {
            code: code.to_owned(),
            message: message.to_owned(),
        },
    }
}

fn report_event(
    events: &mpsc::UnboundedSender<ExecutorEvent>,
    executor: &str,
    event: ExecutorEventKind,
    reason: &str,
) {
    let _ = events.send(ExecutorEvent {
        executor: executor.to_owned(),
        event,
        reason: reason.to_owned(),
    });
}

fn remaining(clock: &dyn Clock, deadline: u64) -> Result<Duration, String> {
    let now = clock.now_ms()?;
    Ok(Duration::from_millis(deadline.saturating_sub(now)))
}

fn deadline_instant(clock: &dyn Clock, deadline: u64) -> Result<Instant, String> {
    Ok(Instant::now() + remaining(clock, deadline)?)
}

fn duration_ms(duration: Duration) -> Result<u64, String> {
    u64::try_from(duration.as_millis()).map_err(|_| "duration exceeds u64 milliseconds".to_owned())
}

async fn sleep_until(deadline: Instant) {
    tokio::time::sleep_until(deadline).await;
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeMap;
    use std::fs;
    use std::io::{Read, Write};
    use std::net::TcpStream;
    use std::path::{Path, PathBuf};
    use std::sync::Mutex;

    use fouettes_agent_core::reconciliation::decode_snapshot_baseline;
    use fouettes_proto::{encode, IntentResponse, Saga, Ulid, Value};
    use tempfile::TempDir;

    use super::*;
    use crate::journal::Journal;
    use crate::snapshot::{test_retention_policy, SqliteBeforeImage};
    use crate::state_machine::StateMachine;

    static GLEAM_EXPORT: Mutex<()> = Mutex::new(());

    fn fixture(mode: &str, record: &str, name: &str, verbs: &str) -> ExecutorLaunch {
        let script =
            PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/fake_executor.py");
        ExecutorLaunch {
            name: name.to_owned(),
            program: PathBuf::from("python3"),
            args: vec![
                script.to_string_lossy().into_owned(),
                mode.to_owned(),
                record.to_owned(),
                name.to_owned(),
                verbs.to_owned(),
            ],
            verbs: verbs.split(',').map(str::to_owned).collect(),
        }
    }

    fn export_gleam(project: &Path) {
        let _guard = GLEAM_EXPORT.lock().expect("Gleam export lock");
        let status = std::process::Command::new("gleam")
            .args(["export", "escript"])
            .current_dir(project)
            .status()
            .expect("export Gleam reference executor");
        assert!(status.success(), "Gleam escript export failed: {status}");
    }

    fn sample_launch(root: &Path) -> ExecutorLaunch {
        let repository = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..");
        let project = repository.join("executors/gleam-ref");
        export_gleam(&project);
        let examples = repository.join("examples");
        let verbs = "svc.deploy,svc.rollback-deploy,svc.stop,svc.start,svc.healthy,db.write";
        ExecutorLaunch {
            name: "gleam-sample".to_owned(),
            program: project.join("fouettes_gleam_ref"),
            args: vec![
                "--executor".to_owned(),
                "gleam-sample".to_owned(),
                "--verbs".to_owned(),
                verbs.to_owned(),
                "--sample-root".to_owned(),
                root.to_string_lossy().into_owned(),
                "--sample-runtime".to_owned(),
                examples
                    .join("sample_runtime.py")
                    .to_string_lossy()
                    .into_owned(),
                "--sample-server".to_owned(),
                examples
                    .join("web_server.py")
                    .to_string_lossy()
                    .into_owned(),
                "--health-interval-ms".to_owned(),
                "50".to_owned(),
            ],
            verbs: verbs.split(',').map(str::to_owned).collect(),
        }
    }

    fn python_launch() -> ExecutorLaunch {
        let repository = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../..");
        let sdk = repository.join("sdks/python-executor");
        ExecutorLaunch {
            name: "python-example".to_owned(),
            program: PathBuf::from("env"),
            args: vec![
                format!("PYTHONPATH={}", sdk.join("src").to_string_lossy()),
                "python3".to_owned(),
                sdk.join("examples/echo_executor.py")
                    .to_string_lossy()
                    .into_owned(),
                "--health-interval-ms".to_owned(),
                "25".to_owned(),
            ],
            verbs: vec!["demo.echo".to_owned(), "demo.undo".to_owned()],
        }
    }

    fn deploy_args(version: &str, message: &str) -> Vec<u8> {
        encode(&Value::Map(vec![
            (
                Value::Text("message".to_owned()),
                Value::Text(message.to_owned()),
            ),
            (Value::Text("port".to_owned()), Value::Uint(0)),
            (
                Value::Text("version".to_owned()),
                Value::Text(version.to_owned()),
            ),
        ]))
    }

    fn state_port(root: &Path) -> u16 {
        let state = fs::read_to_string(root.join("runtime/web.json")).expect("runtime state");
        let start = state.find("\"port\":").expect("bound port") + 7;
        let end = state[start..]
            .find(|character: char| !character.is_ascii_digit())
            .map(|offset| start + offset)
            .expect("port terminator");
        state[start..end].parse().expect("numeric bound port")
    }

    fn http_get(port: u16, path: &str) -> String {
        let mut stream = TcpStream::connect(("127.0.0.1", port)).expect("connect sample listener");
        write!(stream, "GET {path} HTTP/1.0\r\nHost: localhost\r\n\r\n")
            .expect("write HTTP request");
        let mut response = String::new();
        stream
            .read_to_string(&mut response)
            .expect("read HTTP response");
        response
    }

    fn settings(launches: Vec<ExecutorLaunch>, max_restarts: u32) -> ExecutorConfig {
        ExecutorConfig {
            launches,
            handshake_timeout: Duration::from_millis(250),
            health_timeout: Duration::from_millis(180),
            termination_grace: Duration::from_millis(60),
            restart_initial: Duration::from_millis(10),
            restart_max: Duration::from_millis(20),
            max_restarts,
            sandbox: SandboxConfig::default(),
        }
    }

    fn intent(id: u8, verb: &str, args: Vec<u8>, budget_ms: u64) -> Intent {
        Intent {
            intent_id: Ulid::from_bytes([id; 16]),
            goal_id: String::new(),
            fencing_token: 1,
            idempotency_key: format!("key-{id}"),
            idempotent: true,
            touches_data: false,
            verb: verb.to_owned(),
            target: "/svc/web".to_owned(),
            args,
            deadline: SystemClock.now_ms().expect("clock") + budget_ms,
            saga: Saga {
                step: 0,
                compensation: vec!["svc.start".to_owned()],
            },
        }
    }

    async fn invoke(supervisor: &ExecutorSupervisor, work: Intent) -> ResultOutcome {
        timeout(Duration::from_secs(4), supervisor.invoke(&work))
            .await
            .expect("supervision scenario timed out")
    }

    fn error_code(outcome: ResultOutcome) -> String {
        match outcome {
            ResultOutcome::Failure { error } => error.code,
            ResultOutcome::Success { .. } => panic!("expected failure outcome"),
        }
    }

    #[tokio::test]
    async fn supervisor_when_invoke_succeeds_returns_original_output() {
        let directory = TempDir::new().expect("temporary directory");
        let record = directory.path().join("calls.log");
        let launch = fixture("normal", &record.to_string_lossy(), "fake", "svc.stop");
        let (events, _receiver) = mpsc::unbounded_channel();
        let mut supervisor = ExecutorSupervisor::start_test(&settings(vec![launch], 0), events)
            .expect("start supervisor");
        let output = vec![0xa1, 0x61, 0x78, 0x01];
        let outcome = invoke(&supervisor, intent(1, "svc.stop", output.clone(), 1_000)).await;
        assert!(matches!(
            outcome,
            ResultOutcome::Success { output: actual, .. } if actual == output
        ));
        assert_eq!(
            std::fs::read_to_string(&record)
                .expect("invocation record")
                .lines()
                .count(),
            1
        );
        supervisor.shutdown().await;
        let stopped = invoke(&supervisor, intent(100, "svc.stop", vec![0xa0], 1_000)).await;
        assert_eq!(error_code(stopped), "verb_not_registered");
    }

    #[tokio::test]
    async fn supervisor_when_gleam_executor_hot_reloads_preserves_protocol_and_new_verb() {
        let _ = tracing_subscriber::fmt().with_test_writer().try_init();
        let directory = TempDir::new().expect("temporary directory");
        let plugins = directory.path().join("plugins");
        std::fs::create_dir(&plugins).expect("plugin directory");
        let project = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../executors/gleam-ref");
        export_gleam(&project);
        let launch = ExecutorLaunch {
            name: "gleam-ref".to_owned(),
            program: project.join("fouettes_gleam_ref"),
            args: vec![
                "--executor".to_owned(),
                "gleam-ref".to_owned(),
                "--verbs".to_owned(),
                "demo.echo,demo.undo,demo.late".to_owned(),
                "--hot-reload-dir".to_owned(),
                plugins.to_string_lossy().into_owned(),
                "--health-interval-ms".to_owned(),
                "50".to_owned(),
                "--reload-interval-ms".to_owned(),
                "50".to_owned(),
            ],
            verbs: vec![
                "demo.echo".to_owned(),
                "demo.undo".to_owned(),
                "demo.late".to_owned(),
            ],
        };
        let mut config = settings(vec![launch], 0);
        config.handshake_timeout = Duration::from_secs(10);
        config.health_timeout = Duration::from_secs(2);
        let (events, _receiver) = mpsc::unbounded_channel();
        let mut supervisor = ExecutorSupervisor::start_test(&config, events)
            .expect("start Gleam reference executor");
        let output = vec![0xa1, 0x61, 0x78, 0x01];
        let echoed = invoke(&supervisor, intent(30, "demo.echo", output.clone(), 10_000)).await;
        assert!(
            matches!(
                &echoed,
                ResultOutcome::Success { output: actual, .. } if actual == &output
            ),
            "unexpected Gleam echo outcome: {echoed:?}"
        );
        let unloaded = invoke(&supervisor, intent(31, "demo.late", output.clone(), 10_000)).await;
        assert_eq!(error_code(unloaded), "verb_not_registered");
        let source = r#"pub fn verbs() -> List(#(String, String)) {
  [#("demo.late", "demo.undo")]
}

pub fn invoke(
  _verb: String,
  _target: String,
  args: BitArray,
  _deadline: Int,
  _intent_id: BitArray,
) -> Result(BitArray, #(String, String)) {
  Ok(args)
}
"#;
        std::fs::write(plugins.join("late.gleam"), source).expect("write hot-reload source");
        let started = Instant::now();
        let reloaded = loop {
            assert!(
                started.elapsed() < Duration::from_secs(20),
                "hot reload timed out"
            );
            let outcome =
                invoke(&supervisor, intent(32, "demo.late", output.clone(), 10_000)).await;
            match outcome {
                ResultOutcome::Success { output: actual, .. } => {
                    assert_eq!(actual, output);
                    break actual;
                }
                ResultOutcome::Failure { error } => {
                    assert_eq!(error.code, "verb_not_registered");
                    sleep(Duration::from_millis(50)).await;
                }
            }
        };
        assert_eq!(reloaded, output);
        supervisor.shutdown().await;
    }

    #[tokio::test]
    async fn supervisor_when_python_executor_runs_echo_and_undo_preserves_protocol() {
        let mut config = settings(vec![python_launch()], 0);
        config.handshake_timeout = Duration::from_secs(2);
        config.health_timeout = Duration::from_millis(150);
        let (events, _receiver) = mpsc::unbounded_channel();
        let mut supervisor =
            ExecutorSupervisor::start_test(&config, events).expect("start Python example executor");
        sleep(Duration::from_millis(250)).await;
        let output = vec![0xa1, 0x61, 0x7a, 0x03];
        let echoed = invoke(&supervisor, intent(60, "demo.echo", output.clone(), 5_000)).await;
        assert!(matches!(
            echoed,
            ResultOutcome::Success { output: actual, .. } if actual == output
        ));
        let undone = invoke(&supervisor, intent(61, "demo.undo", output.clone(), 5_000)).await;
        assert!(matches!(
            undone,
            ResultOutcome::Success { output: actual, .. } if actual == output
        ));
        supervisor.shutdown().await;
    }

    #[tokio::test]
    async fn supervisor_when_sample_verbs_run_real_service_and_snapshot_write() {
        let directory = TempDir::new().expect("temporary directory");
        let root = directory.path().join("sample");
        std::fs::create_dir(&root).expect("sample root");
        let launch = sample_launch(&root);
        let mut config = settings(vec![launch], 0);
        config.handshake_timeout = Duration::from_secs(10);
        config.health_timeout = Duration::from_secs(2);
        let (events, _receiver) = mpsc::unbounded_channel();
        let supervisor =
            ExecutorSupervisor::start_test(&config, events).expect("start sample Gleam executor");

        let deployed = invoke(
            &supervisor,
            intent(40, "svc.deploy", deploy_args("v1", "first"), 30_000),
        )
        .await;
        assert!(matches!(deployed, ResultOutcome::Success { .. }));
        let port = state_port(&root);
        assert!(http_get(port, "/healthy").contains("\"version\":\"v1\""));
        let healthy = invoke(&supervisor, intent(41, "svc.healthy", vec![0xa0], 5_000)).await;
        assert!(matches!(healthy, ResultOutcome::Success { .. }));

        let stopped = invoke(&supervisor, intent(42, "svc.stop", vec![0xa0], 30_000)).await;
        assert!(matches!(stopped, ResultOutcome::Success { .. }));
        let unhealthy = invoke(&supervisor, intent(43, "svc.healthy", vec![0xa0], 5_000)).await;
        assert_eq!(error_code(unhealthy), "probe_failed");
        assert!(TcpStream::connect(("127.0.0.1", port)).is_err());

        let started = invoke(&supervisor, intent(44, "svc.start", vec![0xa0], 30_000)).await;
        assert!(matches!(started, ResultOutcome::Success { .. }));
        let redeployed = invoke(
            &supervisor,
            intent(45, "svc.deploy", deploy_args("v2", "second"), 30_000),
        )
        .await;
        assert!(matches!(redeployed, ResultOutcome::Success { .. }));
        assert!(http_get(state_port(&root), "/").contains("\"version\":\"v2\""));
        let rolled_back = invoke(
            &supervisor,
            intent(
                46,
                "svc.rollback-deploy",
                deploy_args("v1", "first"),
                30_000,
            ),
        )
        .await;
        assert!(matches!(rolled_back, ResultOutcome::Success { .. }));
        assert!(http_get(state_port(&root), "/").contains("\"version\":\"v1\""));
        let final_stop = invoke(&supervisor, intent(47, "svc.stop", vec![0xa0], 30_000)).await;
        assert!(matches!(final_stop, ResultOutcome::Success { .. }));

        let database = root.join("db.sqlite3");
        let connection = rusqlite::Connection::open(&database).expect("open sample database");
        connection
            .execute_batch(
                "PRAGMA journal_mode = WAL;
                 CREATE TABLE items(value TEXT NOT NULL) STRICT;",
            )
            .expect("initialize sample database");
        drop(connection);

        let journal = Journal::open(&directory.path().join("agent.db")).expect("Agent journal");
        let capture = SqliteBeforeImage::new(
            BTreeMap::from([("db".to_owned(), database.clone())]),
            directory.path().join("quarantine"),
            test_retention_policy(),
        );
        let mut machine = StateMachine::new(journal, capture, supervisor, SystemClock);
        machine.on_lease_grant(1).expect("calibrate fencing");
        let mut write = intent(
            48,
            "db.write",
            encode(&Value::Map(vec![(
                Value::Text("value".to_owned()),
                Value::Text("persisted".to_owned()),
            )])),
            30_000,
        );
        write.target = "/svc/db".to_owned();
        write.touches_data = true;
        write.idempotent = false;
        let receipt = machine.receive(&write).expect("accept data write");
        assert!(matches!(receipt.response, IntentResponse::Ack { .. }));
        let response = machine
            .advance(&write.idempotency_key)
            .await
            .expect("execute data write");
        let IntentResponse::DataResult {
            result,
            snapshot_id,
            ..
        } = &response
        else {
            panic!("data write must return its durable snapshot reference");
        };
        assert_eq!(result, &vec![0xa0]);

        let entry = machine
            .journal_for_test()
            .load(&write.idempotency_key)
            .expect("read journal")
            .expect("journal entry");
        let baseline = decode_snapshot_baseline(
            entry
                .before_image
                .as_deref()
                .expect("snapshot before-image"),
            "db",
        )
        .expect("decode snapshot baseline")
        .expect("data snapshot baseline");
        assert_eq!(&baseline.snapshot_id, snapshot_id);
        assert!(directory
            .path()
            .join("quarantine/snapshots/db")
            .join(format!("{}.db", baseline.snapshot_id))
            .is_file());
        let chain = machine
            .journal_for_test()
            .load_reconciliation_chain("db", &baseline.snapshot_id)
            .expect("read reconciliation chain")
            .expect("snapshot reconciliation chain");
        assert_eq!(chain.attributed_writes.len(), 1);
        assert_eq!(
            chain.attributed_writes[0].idempotency_key,
            write.idempotency_key
        );
        let connection = rusqlite::Connection::open(&database).expect("verify data write");
        let item: String = connection
            .query_row("SELECT value FROM items", [], |row| row.get(0))
            .expect("inserted item");
        assert_eq!(item, "persisted");
        let marker: Vec<u8> = connection
            .query_row(
                "SELECT intent_id FROM _fouettes_write_attribution",
                [],
                |row| row.get(0),
            )
            .expect("Intent attribution marker");
        assert_eq!(marker, write.intent_id.as_bytes());
        drop(connection);
        machine.shutdown().await;
    }

    #[tokio::test]
    async fn supervisor_when_deadline_expires_kills_child_and_stops_at_budget() {
        let directory = TempDir::new().expect("temporary directory");
        let record = directory.path().join("calls.log");
        let launch = fixture(
            "timeout_ignore_term",
            &record.to_string_lossy(),
            "fake",
            "svc.stop",
        );
        let (events, mut receiver) = mpsc::unbounded_channel();
        let supervisor = ExecutorSupervisor::start_test(&settings(vec![launch], 0), events)
            .expect("start supervisor");
        let outcome = invoke(&supervisor, intent(2, "svc.stop", vec![0xa0], 100)).await;
        assert_eq!(error_code(outcome), "invoke_timeout");
        assert_eq!(
            receiver.try_recv().expect("restart exhaustion event").event,
            ExecutorEventKind::RestartExhausted
        );
        drop(supervisor);
    }

    #[tokio::test]
    async fn supervisor_when_child_crashes_restarts_and_fails_only_active_invoke() {
        let directory = TempDir::new().expect("temporary directory");
        let record = directory.path().join("calls.log");
        let launch = fixture("crash_once", &record.to_string_lossy(), "fake", "svc.stop");
        let (events, _receiver) = mpsc::unbounded_channel();
        let supervisor = ExecutorSupervisor::start_test(&settings(vec![launch], 1), events)
            .expect("start supervisor");
        let crashed = invoke(&supervisor, intent(3, "svc.stop", vec![0xa0], 1_000)).await;
        assert_eq!(error_code(crashed), "executor_crashed");
        let output = vec![0xa1, 0x61, 0x79, 0x02];
        let recovered = invoke(&supervisor, intent(4, "svc.stop", output.clone(), 1_000)).await;
        assert!(matches!(
            recovered,
            ResultOutcome::Success { output: actual, .. } if actual == output
        ));
        drop(supervisor);
    }

    #[tokio::test]
    async fn supervisor_when_handshake_version_differs_rejects_without_invoke() {
        let directory = TempDir::new().expect("temporary directory");
        let record = directory.path().join("calls.log");
        let launch = fixture(
            "version_mismatch",
            &record.to_string_lossy(),
            "fake",
            "svc.stop",
        );
        let (events, mut receiver) = mpsc::unbounded_channel();
        let supervisor = ExecutorSupervisor::start_test(&settings(vec![launch], 0), events)
            .expect("start supervisor");
        let outcome = invoke(&supervisor, intent(5, "svc.stop", vec![0xa0], 1_000)).await;
        assert_eq!(error_code(outcome), "executor_stopped");
        assert_eq!(
            receiver
                .try_recv()
                .expect("registration rejection event")
                .event,
            ExecutorEventKind::RegistrationRejected
        );
        assert_eq!(
            receiver.try_recv().expect("restart exhaustion event").event,
            ExecutorEventKind::RestartExhausted
        );
        assert!(!record.exists());
        drop(supervisor);
    }

    #[tokio::test]
    async fn supervisor_when_health_frames_stop_fails_active_invoke() {
        let directory = TempDir::new().expect("temporary directory");
        let record = directory.path().join("calls.log");
        let launch = fixture("no_health", &record.to_string_lossy(), "fake", "svc.stop");
        let (events, _receiver) = mpsc::unbounded_channel();
        let supervisor = ExecutorSupervisor::start_test(&settings(vec![launch], 0), events)
            .expect("start supervisor");
        let outcome = invoke(&supervisor, intent(6, "svc.stop", vec![0xa0], 1_000)).await;
        assert_eq!(error_code(outcome), "health_timeout");
        drop(supervisor);
    }

    #[tokio::test]
    async fn supervisor_when_invocations_share_one_kind_processes_them_serially() {
        let directory = TempDir::new().expect("temporary directory");
        let record = directory.path().join("calls.log");
        let launch = fixture("serial", &record.to_string_lossy(), "fake", "svc.stop");
        let (events, _receiver) = mpsc::unbounded_channel();
        let supervisor = ExecutorSupervisor::start_test(&settings(vec![launch], 0), events)
            .expect("start supervisor");
        let first_work = intent(7, "svc.stop", vec![0xa0], 2_000);
        let second_work = intent(8, "svc.stop", vec![0xa1, 0x61, 0x78, 0x01], 2_000);
        let first = supervisor.invoke(&first_work);
        let second = supervisor.invoke(&second_work);
        let (first, second) = timeout(Duration::from_secs(4), async {
            tokio::join!(first, second)
        })
        .await
        .expect("serial invocations timed out");
        assert!(matches!(first, ResultOutcome::Success { .. }));
        assert!(matches!(second, ResultOutcome::Success { .. }));
        let record = std::fs::read_to_string(record).expect("serial record");
        let phases: Vec<&str> = record
            .lines()
            .filter_map(|line| line.split_whitespace().next())
            .filter(|phase| matches!(*phase, "start" | "end"))
            .collect();
        assert_eq!(phases, ["start", "end", "start", "end"]);
        drop(supervisor);
    }

    #[tokio::test]
    async fn supervisor_when_kinds_differ_uses_independent_children() {
        let directory = TempDir::new().expect("temporary directory");
        let first_record = directory.path().join("first.log");
        let second_record = directory.path().join("second.log");
        let first = fixture(
            "normal",
            &first_record.to_string_lossy(),
            "first",
            "svc.stop",
        );
        let second = fixture(
            "normal",
            &second_record.to_string_lossy(),
            "second",
            "svc.start",
        );
        let (events, _receiver) = mpsc::unbounded_channel();
        let supervisor = ExecutorSupervisor::start_test(&settings(vec![first, second], 0), events)
            .expect("start supervisor");
        let stop_work = intent(9, "svc.stop", vec![0xa0], 1_000);
        let start_work = intent(10, "svc.start", vec![0xa1, 0x61, 0x78, 0x02], 1_000);
        let stopped = supervisor.invoke(&stop_work);
        let started = supervisor.invoke(&start_work);
        let (stopped, started) = timeout(Duration::from_secs(4), async {
            tokio::join!(stopped, started)
        })
        .await
        .expect("independent invocations timed out");
        assert!(matches!(stopped, ResultOutcome::Success { .. }));
        assert!(matches!(started, ResultOutcome::Success { .. }));
        assert!(first_record.exists());
        assert!(second_record.exists());
        drop(supervisor);
    }

    #[tokio::test]
    async fn supervisor_when_cleanup_fails_does_not_report_normal_shutdown() {
        let directory = TempDir::new().expect("temporary directory");
        let record = directory.path().join("calls.log");
        let launch = fixture("normal", &record.to_string_lossy(), "fake", "svc.stop");
        let mut config = settings(vec![launch.clone()], 0);
        config.sandbox.cgroup_root = directory.path().join("cgroup");
        config.sandbox.sudo_path = directory.path().join("missing-sudo");
        let observation = CgroupObservation::new(&config.sandbox, &launch);
        std::fs::create_dir_all(config.sandbox.cgroup_root.join(
            fouettes_agent_core::sandbox::executor_path_component("fake"),
        ))
        .expect("simulated existing cgroup");
        // NOTE: test injection replaces only the observation; process teardown itself remains real. 测试注入仅替换观测对象；进程清理仍真实执行。
        let command_factory: CommandFactory = Arc::new(direct_launch_command);
        let mut process = spawn_child(&launch, &config.sandbox, &command_factory)
            .await
            .expect("spawn direct test child");
        process.sandbox = Some(observation);
        match finish_shutdown(&mut process, &config, "fake").await {
            SessionEnd::Failure(failure) => {
                assert_eq!(failure.code, "sandbox_cleanup_failed");
            }
            SessionEnd::Shutdown => panic!("cleanup failure must not become normal shutdown"),
        }
    }

    #[tokio::test]
    async fn supervisor_when_oom_and_cleanup_fail_preserves_cleanup_failure_and_reports_oom() {
        let directory = TempDir::new().expect("temporary directory");
        let record = directory.path().join("calls.log");
        let launch = fixture("normal", &record.to_string_lossy(), "fake", "svc.stop");
        let mut config = settings(vec![launch.clone()], 0);
        config.sandbox.cgroup_root = directory.path().join("cgroup");
        config.sandbox.sudo_path = directory.path().join("missing-sudo");
        let cgroup =
            config
                .sandbox
                .cgroup_root
                .join(fouettes_agent_core::sandbox::executor_path_component(
                    "fake",
                ));
        std::fs::create_dir_all(&cgroup).expect("simulated existing cgroup");
        let observation = CgroupObservation::new(&config.sandbox, &launch);
        std::fs::write(cgroup.join("memory.events"), "oom_kill 1\n")
            .expect("simulated OOM counter");
        let command_factory: CommandFactory = Arc::new(direct_launch_command);
        let mut process = spawn_child(&launch, &config.sandbox, &command_factory)
            .await
            .expect("spawn direct test child");
        process.sandbox = Some(observation);
        let (events, mut receiver) = mpsc::unbounded_channel();
        let failure = SessionFailure {
            code: "executor_crashed",
            reason: "injected crash".to_owned(),
            invocation: None,
            is_registration_rejected: false,
        };
        match finish_failure(&mut process, failure, &events, "fake", &config).await {
            SessionEnd::Failure(failure) => {
                assert_eq!(failure.code, "sandbox_cleanup_failed");
            }
            SessionEnd::Shutdown => panic!("failed session must remain failed"),
        }
        assert_eq!(
            receiver.try_recv().expect("OOM event").event,
            ExecutorEventKind::OomKilled
        );
    }

    struct PrivilegedSandbox {
        directory: TempDir,
        cgroup_root: PathBuf,
        account_created: bool,
    }

    impl PrivilegedSandbox {
        fn new() -> Self {
            use std::os::unix::fs::PermissionsExt;

            let _ = tracing_subscriber::fmt().with_test_writer().try_init();
            assert_eq!(unsafe { libc::geteuid() }, 0, "root is required");
            let account_created = !std::process::Command::new("getent")
                .args(["passwd", "fouettes-exec"])
                .output()
                .expect("query executor account")
                .status
                .success();
            if account_created {
                let status = std::process::Command::new("useradd")
                    .args([
                        "--system",
                        "--no-create-home",
                        "--home-dir",
                        "/nonexistent",
                        "--shell",
                        "/usr/sbin/nologin",
                        "fouettes-exec",
                    ])
                    .status()
                    .expect("create executor account");
                assert!(status.success());
            }
            let directory = TempDir::new().expect("privileged sandbox directories");
            std::fs::set_permissions(directory.path(), std::fs::Permissions::from_mode(0o711))
                .expect("traversable test root");
            Self {
                cgroup_root: PathBuf::from(format!(
                    "/sys/fs/cgroup/fouettes-supervisor-test-{}",
                    std::process::id()
                )),
                directory,
                account_created,
            }
        }

        fn config(&self, mode: &str, max_restarts: u32) -> ExecutorConfig {
            let record = self.record_path();
            let mut launch = fixture(mode, &record.to_string_lossy(), "fake", "svc.stop");
            let mut config = settings(vec![], max_restarts);
            config.sandbox.cgroup_root = self.cgroup_root.clone();
            config.sandbox.work_root = self.directory.path().join("work");
            config.sandbox.quarantine_root = self.directory.path().join("quarantine");
            config.sandbox.memory_max_bytes = 32 * 1024 * 1024;
            config.sandbox.helper_path =
                PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../target/debug/fouettes-agent");
            let probe = ExecutorLaunch {
                name: "fake".to_owned(),
                program: PathBuf::from("/usr/bin/true"),
                args: vec![],
                verbs: vec!["svc.stop".to_owned()],
            };
            let (mut command, _observation) =
                crate::sandbox::sandboxed_command(&probe, &config.sandbox).expect("probe command");
            let status = command.status().expect("run privileged spawn probe");
            assert!(status.success(), "privileged spawn probe failed: {status}");
            let installed_script = self
                .record_path()
                .parent()
                .expect("executor work directory")
                .join("fake_executor.py");
            std::fs::copy(&launch.args[0], &installed_script)
                .expect("install test executor in its writable work directory");
            launch.program = PathBuf::from("/usr/bin/python3");
            launch.args[0] = installed_script.to_string_lossy().into_owned();
            config.launches = vec![launch];
            config
        }

        fn record_path(&self) -> PathBuf {
            self.directory
                .path()
                .join("work")
                .join(fouettes_agent_core::sandbox::executor_path_component(
                    "fake",
                ))
                .join("calls.log")
        }
    }

    impl Drop for PrivilegedSandbox {
        fn drop(&mut self) {
            let helper =
                PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../target/debug/fouettes-agent");
            let _ = std::process::Command::new(helper)
                .arg("--sandbox-cleanup")
                .arg("--cgroup-root")
                .arg(&self.cgroup_root)
                .arg("--executor-name")
                .arg(fouettes_agent_core::sandbox::executor_path_component(
                    "fake",
                ))
                .output();
            let cgroup =
                self.cgroup_root
                    .join(fouettes_agent_core::sandbox::executor_path_component(
                        "fake",
                    ));
            if cgroup.exists() {
                let _ = std::fs::remove_dir(cgroup);
            }
            if self.cgroup_root.exists() {
                let _ = std::fs::remove_dir(&self.cgroup_root);
            }
            if self.account_created {
                let _ = std::process::Command::new("userdel")
                    .arg("fouettes-exec")
                    .status();
            }
        }
    }

    #[tokio::test]
    #[ignore = "requires real root, cgroup v2 and a temporary fouettes-exec account"]
    async fn supervisor_when_sandboxed_executor_ooms_returns_failure_and_reports_event() {
        let sandbox = PrivilegedSandbox::new();
        let config = sandbox.config("memory_hog", 0);
        let (events, mut receiver) = mpsc::unbounded_channel();
        let supervisor =
            ExecutorSupervisor::start(&config, events).expect("start sandboxed worker");
        let outcome = invoke(&supervisor, intent(11, "svc.stop", vec![0xa0], 2_000)).await;
        assert_eq!(error_code(outcome), "executor_oom_killed");
        assert_eq!(
            receiver.try_recv().expect("OOM event").event,
            ExecutorEventKind::OomKilled
        );
        assert_eq!(
            receiver.try_recv().expect("restart exhaustion event").event,
            ExecutorEventKind::RestartExhausted
        );
        drop(supervisor);
    }

    #[tokio::test]
    #[ignore = "requires real root, cgroup v2 and a temporary fouettes-exec account"]
    async fn supervisor_when_executor_leaves_descendants_cleans_cgroup_and_restarts() {
        let sandbox = PrivilegedSandbox::new();
        let config = sandbox.config("orphan", 1);
        let (events, _receiver) = mpsc::unbounded_channel();
        let supervisor =
            ExecutorSupervisor::start(&config, events).expect("start sandboxed worker");
        let crashed = invoke(&supervisor, intent(12, "svc.stop", vec![0xa0], 2_000)).await;
        assert_eq!(error_code(crashed), "executor_crashed");
        let recovered = invoke(
            &supervisor,
            intent(13, "svc.stop", vec![0xa1, 0x61, 0x78, 0x01], 2_000),
        )
        .await;
        assert!(matches!(recovered, ResultOutcome::Success { .. }));
        assert_eq!(
            std::fs::read_to_string(sandbox.record_path())
                .expect("sandbox invocation record")
                .lines()
                .count(),
            2
        );
        drop(supervisor);
    }
}
