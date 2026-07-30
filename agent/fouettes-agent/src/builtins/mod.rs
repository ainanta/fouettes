//! Compiled rollback capabilities and their journal-backed dispatch boundary.
//! 编译进 Agent 的回滚能力及其基于 journal 的分发边界。

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use async_trait::async_trait;
use fouettes_proto::{decode, encode, ExecutionError, Intent, ResultOutcome, Value};

use crate::journal::Journal;
use crate::reconciliation::SqliteReconciler;
use crate::state_machine::{Clock, IntentExecutor, SystemClock};
use crate::supervisor::ExecutorSupervisor;

mod config_restore;
mod quarantine_restore;
mod service_start;
mod service_stop;
pub(crate) mod snapshot_replace;
#[cfg(test)]
mod tests;

pub(crate) use service_stop::{run_service_helper, SystemdRunner};

/// Summary: static contract for one compiled rollback capability.
/// 一个编译内置回滚能力的静态契约。
pub(crate) struct BuiltinCapability {
    /// Exact Intent verb name. 精确的 Intent 动词名。
    pub(crate) name: &'static str,
    /// Whether replay after interruption is safe. 中断后重放是否安全。
    pub(crate) is_idempotent: bool,
}

/// Summary: exhaustive compiled capability table; registration cannot extend it.
/// 穷举编译能力表；注册机制不能扩展该表。
pub(crate) const BUILTINS: [BuiltinCapability; 5] = [
    BuiltinCapability {
        name: "config-restore",
        is_idempotent: true,
    },
    BuiltinCapability {
        name: "service-stop",
        is_idempotent: true,
    },
    BuiltinCapability {
        name: "service-start",
        is_idempotent: true,
    },
    BuiltinCapability {
        name: "quarantine-restore",
        is_idempotent: true,
    },
    BuiltinCapability {
        name: "snapshot-replace",
        is_idempotent: true,
    },
];

/// Summary: reports whether a verb is reserved for compiled rollback behavior.
/// 判断动词是否为编译回滚行为保留。
pub(crate) fn is_builtin(name: &str) -> bool {
    BUILTINS.iter().any(|capability| capability.name == name)
}

/// Summary: returns the only safe crash-replay declaration for a compiled capability.
/// 返回编译能力唯一允许的崩溃重放声明。
pub(crate) fn idempotency(name: &str) -> Option<bool> {
    BUILTINS
        .iter()
        .find(|capability| capability.name == name)
        .map(|capability| capability.is_idempotent)
}

/// Summary: routes compiled capabilities locally and all other verbs to supervisors.
/// 将编译能力本地分发，其余动词交给 executor 监管层。
pub(crate) struct BuiltinDispatcher<R = SystemdRunner> {
    journal: Journal,
    executor: ExecutorSupervisor,
    runner: R,
    sqlite_sources: BTreeMap<String, PathBuf>,
    quarantine_root: PathBuf,
    clock: Arc<dyn Clock>,
}

impl BuiltinDispatcher<SystemdRunner> {
    /// Summary: constructs the production dispatcher without opening executor channels for builtins.
    /// 构造生产分发器；内置能力不会打开 executor 通道。
    pub(crate) fn new(
        journal: Journal,
        executor: ExecutorSupervisor,
        sqlite_sources: BTreeMap<String, PathBuf>,
        quarantine_root: PathBuf,
        sudo_path: PathBuf,
        helper_path: PathBuf,
        service_timeout: Duration,
    ) -> Self {
        Self {
            journal,
            executor,
            runner: SystemdRunner::new(sudo_path, helper_path, service_timeout),
            sqlite_sources,
            quarantine_root,
            clock: Arc::new(SystemClock),
        }
    }
}

#[cfg(test)]
impl<R> BuiltinDispatcher<R> {
    fn with_runner(
        journal: Journal,
        executor: ExecutorSupervisor,
        runner: R,
        sqlite_sources: BTreeMap<String, PathBuf>,
        quarantine_root: PathBuf,
        clock: Arc<dyn Clock>,
    ) -> Self {
        Self {
            journal,
            executor,
            runner,
            sqlite_sources,
            quarantine_root,
            clock,
        }
    }
}

#[async_trait(?Send)]
impl<R> IntentExecutor for BuiltinDispatcher<R>
where
    R: service_stop::ServiceRunner,
{
    async fn execute(&self, intent: &Intent, _before_image: &[u8]) -> ResultOutcome {
        match intent.verb.as_str() {
            "config-restore" => config_restore::execute(&self.journal, intent),
            "service-stop" => service_stop::execute(&self.runner, intent).await,
            "service-start" => service_start::execute(&self.runner, intent).await,
            "quarantine-restore" => {
                let reconciler = SqliteReconciler::new(&self.journal, &self.sqlite_sources);
                quarantine_restore::execute(&self.quarantine_root, &reconciler, intent)
            }
            "snapshot-replace" => {
                let reconciler = SqliteReconciler::new(&self.journal, &self.sqlite_sources);
                snapshot_replace::execute(
                    &self.quarantine_root,
                    &self.runner,
                    &reconciler,
                    self.clock.as_ref(),
                    intent,
                )
                .await
            }
            _ => self.executor.execute(intent, &[]).await,
        }
    }

    async fn shutdown(&mut self) {
        self.executor.shutdown().await;
    }
}

fn decode_args(bytes: &[u8], expected: &[&str]) -> Result<BTreeMap<String, Value>, ExecutionError> {
    decode_args_inner(bytes, expected, &[])
}

fn decode_args_with_optional(
    bytes: &[u8],
    required: &[&str],
    optional: &[&str],
) -> Result<BTreeMap<String, Value>, ExecutionError> {
    decode_args_inner(bytes, required, optional)
}

fn decode_args_inner(
    bytes: &[u8],
    required: &[&str],
    optional: &[&str],
) -> Result<BTreeMap<String, Value>, ExecutionError> {
    let value = decode(bytes)
        .map_err(|_| failure("invalid_arguments", "arguments must be deterministic CBOR"))?;
    let Value::Map(entries) = value else {
        return Err(failure(
            "invalid_arguments",
            "arguments must be a closed map",
        ));
    };
    if entries.len() < required.len() || entries.len() > required.len() + optional.len() {
        return Err(failure(
            "invalid_arguments",
            "argument fields do not match the contract",
        ));
    }
    let mut fields = BTreeMap::new();
    for (key, value) in entries {
        let Value::Text(name) = key else {
            return Err(failure("invalid_arguments", "argument names must be text"));
        };
        let is_allowed = required.contains(&name.as_str()) || optional.contains(&name.as_str());
        if !is_allowed || fields.insert(name, value).is_some() {
            return Err(failure(
                "invalid_arguments",
                "argument fields do not match the contract",
            ));
        }
    }
    if required.iter().any(|name| !fields.contains_key(*name)) {
        return Err(failure(
            "invalid_arguments",
            "argument fields do not match the contract",
        ));
    }
    Ok(fields)
}

fn required_text<'a>(
    fields: &'a BTreeMap<String, Value>,
    name: &str,
) -> Result<&'a str, ExecutionError> {
    match fields.get(name) {
        Some(Value::Text(value)) if !value.is_empty() => Ok(value),
        _ => Err(failure(
            "invalid_arguments",
            "a required text argument is invalid",
        )),
    }
}

fn target_path(intent: &Intent) -> Result<&Path, ExecutionError> {
    let path = Path::new(&intent.target);
    if path.is_absolute() {
        Ok(path)
    } else {
        Err(failure(
            "invalid_target",
            "built-in file target must be absolute",
        ))
    }
}

fn success(value: Value) -> ResultOutcome {
    ResultOutcome::Success {
        output: encode(&value),
        data_write_proof: None,
    }
}

fn failure(code: &str, message: &str) -> ExecutionError {
    ExecutionError {
        code: code.to_owned(),
        message: message.to_owned(),
    }
}

fn boolean_field(name: &str, value: bool) -> (Value, Value) {
    (Value::Text(name.to_owned()), Value::Bool(value))
}
