use std::process::ExitCode;
use std::sync::Arc;

use fouettes_agent_core::retention::RetentionPolicy;
use fouettes_config::{agent_hub_host, load_agent_from_env, AgentConfig};
use fouettes_pki::{load_client_config, ClientTlsPaths};
use rustls::pki_types::ServerName;
use tracing::{error, info};

mod builtins;
mod crash_injection;
mod journal;
// NOTE: the approval gate consumes this interface; rollback orchestration remains outside this module. 人工闸门消费此接口；回滚编排保持在本模块之外。
#[allow(dead_code)]
mod reconciliation;
mod retention;
mod sandbox;
mod snapshot;
mod state_machine;
mod supervisor;
mod uplink;

#[tokio::main]
async fn main() -> ExitCode {
    let _ = tracing_subscriber::fmt()
        .json()
        .with_current_span(false)
        .with_span_list(false)
        .try_init();
    let mut arguments = std::env::args_os();
    let _program = arguments.next();
    let argument = arguments.next();
    if let Some(value) = &argument {
        if value == "--service-control" {
            match builtins::run_service_helper(arguments.collect()) {
                Ok(code) => return ExitCode::from(code),
                Err(error) => {
                    error!(event = "agent.service.helper_failed", error);
                    return ExitCode::FAILURE;
                }
            }
        }
    }
    let helper_result = match argument.as_deref() {
        Some(argument) if argument == "--sandbox-helper" => {
            Some(sandbox::run_helper(arguments.collect()))
        }
        Some(argument) if argument == "--sandbox-cleanup" => {
            Some(sandbox::run_cleanup(arguments.collect()))
        }
        _ => None,
    };
    if let Some(result) = helper_result {
        match result {
            Ok(()) => return ExitCode::SUCCESS,
            Err(error) => {
                error!(event = "agent.sandbox.helper_failed", error);
                return ExitCode::FAILURE;
            }
        }
    }
    if sandbox::is_effective_root() {
        error!(event = "agent.sandbox.root_rejected");
        return ExitCode::FAILURE;
    }
    // NOTE: shared SQLite sidecars stay owner/group only; explicit private modes still win. 共享 SQLite 附属文件仅 owner/group 可访问；显式私有权限仍优先。
    #[cfg(unix)]
    unsafe {
        libc::umask(0o007);
    }
    let config = match load_agent_from_env() {
        Ok(config) => config,
        Err(error) => {
            error!(event = "agent.config.invalid", error = %error);
            return ExitCode::FAILURE;
        }
    };
    let snapshot_policy = match snapshot_retention_policy(&config) {
        Ok(policy) => policy,
        Err(error) => {
            error!(event = "agent.config.invalid", error);
            return ExitCode::FAILURE;
        }
    };
    let journal = match journal::Journal::open(&config.journal_path) {
        Ok(journal) => journal,
        Err(error) => {
            error!(event = "agent.journal.open_failed", error = %error);
            return ExitCode::FAILURE;
        }
    };
    let builtin_journal = match journal::Journal::open(&config.journal_path) {
        Ok(journal) => journal,
        Err(error) => {
            error!(event = "agent.journal.open_failed", error = %error);
            return ExitCode::FAILURE;
        }
    };
    let retention_journal = match journal::Journal::open(&config.journal_path) {
        Ok(journal) => journal,
        Err(error) => {
            error!(event = "agent.journal.open_failed", error = %error);
            return ExitCode::FAILURE;
        }
    };
    let snapshot_sweeper = retention::SnapshotSweeper::new(
        config.executor.sandbox.quarantine_root.clone(),
        retention_journal,
        snapshot_policy,
        config.snapshot_retention.sweep_interval,
    );
    let (executor_events, event_receiver) = tokio::sync::mpsc::unbounded_channel();
    let executor = match supervisor::ExecutorSupervisor::start(&config.executor, executor_events) {
        Ok(executor) => executor,
        Err(error) => {
            error!(event = "agent.executor.config.invalid", error);
            return ExitCode::FAILURE;
        }
    };
    let dispatcher = builtins::BuiltinDispatcher::new(
        builtin_journal,
        executor,
        config.sqlite_sources.clone(),
        config.executor.sandbox.quarantine_root.clone(),
        config.executor.sandbox.sudo_path.clone(),
        config.executor.sandbox.helper_path.clone(),
        config.service_timeout,
    );
    let mut state_machine = state_machine::StateMachine::new(
        journal,
        snapshot::SqliteBeforeImage::new(
            config.sqlite_sources.clone(),
            config.executor.sandbox.quarantine_root.clone(),
            snapshot_policy,
        ),
        dispatcher,
        state_machine::SystemClock,
    );
    let tls_paths = ClientTlsPaths {
        ca_certificate: config.ca_certificate.clone(),
        certificate: config.certificate.clone(),
        private_key: config.private_key.clone(),
    };
    let tls_config = match load_client_config(&tls_paths) {
        Ok(config) => Arc::new(config),
        Err(error) => {
            error!(event = "agent.tls.invalid", error = %error);
            return ExitCode::FAILURE;
        }
    };
    let server_name = match agent_hub_host(&config)
        .map_err(|error| error.to_string())
        .and_then(|host| {
            ServerName::try_from(host.to_owned())
                .map_err(|_| "TLS server name is invalid".to_owned())
        }) {
        Ok(name) => name,
        Err(error) => {
            error!(event = "agent.tls.invalid", error);
            return ExitCode::FAILURE;
        }
    };
    info!(event = "agent.started", version = env!("CARGO_PKG_VERSION"));
    let retention_task = tokio::spawn(snapshot_sweeper.run());
    let runtime_result = uplink::run(
        config,
        tls_config,
        server_name,
        &state_machine,
        event_receiver,
    )
    .await;
    state_machine.shutdown().await;
    retention_task.abort();
    let _ = retention_task.await;
    match runtime_result {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            error!(event = "agent.runtime.failed", error);
            ExitCode::FAILURE
        }
    }
}

fn snapshot_retention_policy(config: &AgentConfig) -> Result<RetentionPolicy, String> {
    let ttl_ms = u64::try_from(config.snapshot_retention.ttl.as_millis())
        .map_err(|_| "snapshot retention TTL exceeds u64 milliseconds".to_owned())?;
    Ok(RetentionPolicy {
        keep_latest: config.snapshot_retention.keep_latest,
        ttl_ms,
        min_free_bytes: config.snapshot_retention.min_free_bytes,
    })
}
