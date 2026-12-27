//! Central environment loading and defaults for deployed components.
//! 部署组件的集中环境变量加载与默认值。

use std::collections::{BTreeMap, HashSet};
use std::env;
use std::fmt;
use std::path::PathBuf;
use std::time::Duration;

use serde::Deserialize;

const DEFAULT_HUB_ADDR: &str = "localhost:5641";
const DEFAULT_BRIDGE_HUB_ADDR: &str = "localhost:5640";
const DEFAULT_CLI_HUB_ADDR: &str = "localhost:5640";
const DEFAULT_CLI_IO_TIMEOUT_MS: u64 = 5_000;
const DEFAULT_BRIDGE_TASK_POLL_INTERVAL_MS: u64 = 1_000;
/// Summary: default cache hint for verb directory listings, in milliseconds.
/// 动词目录清单的默认缓存提示，单位为毫秒。
pub const DEFAULT_BRIDGE_VERB_CACHE_TTL_MS: u64 = 30_000;
const DEFAULT_BRIDGE_IO_TIMEOUT_MS: u64 = 5_000;
const DEFAULT_LEASE_TTL_MS: u64 = 5_000;
const DEFAULT_LEASE_RENEW_MS: u64 = 1_000;
const DEFAULT_RECONNECT_INITIAL_MS: u64 = 200;
const DEFAULT_RECONNECT_MAX_MS: u64 = 5_000;
const DEFAULT_AGENT_JOURNAL_PATH: &str = "fouettes-agent.db";
const DEFAULT_HUB_DATABASE_PATH: &str = "fouettes-hub.db";
const DEFAULT_SQLITE_SOURCES_JSON: &str = "{}";
const DEFAULT_SERVICE_TIMEOUT_MS: u64 = 30_000;
const DEFAULT_SNAPSHOT_KEEP_LATEST: usize = 3;
const DEFAULT_SNAPSHOT_TTL_MS: u64 = 7 * 24 * 60 * 60 * 1000;
const DEFAULT_SNAPSHOT_MIN_FREE_BYTES: u64 = 268_435_456;
const DEFAULT_SNAPSHOT_SWEEP_INTERVAL_MS: u64 = 60 * 60 * 1000;
const DEFAULT_EXECUTORS_JSON: &str = "[]";
const DEFAULT_EXECUTOR_HANDSHAKE_TIMEOUT_MS: u64 = 2_000;
const DEFAULT_EXECUTOR_HEALTH_TIMEOUT_MS: u64 = 3_000;
const DEFAULT_EXECUTOR_TERMINATION_GRACE_MS: u64 = 500;
const DEFAULT_EXECUTOR_RESTART_INITIAL_MS: u64 = 100;
const DEFAULT_EXECUTOR_RESTART_MAX_MS: u64 = 2_000;
const DEFAULT_EXECUTOR_MAX_RESTARTS: u32 = 5;
const DEFAULT_SANDBOX_CPU_QUOTA_PERCENT: u32 = 100;
const DEFAULT_SANDBOX_MEMORY_MAX_BYTES: u64 = 268_435_456;
const DEFAULT_SANDBOX_PIDS_MAX: u32 = 64;
const DEFAULT_SANDBOX_CGROUP_ROOT: &str = "/sys/fs/cgroup/fouettes/executors";
const DEFAULT_SANDBOX_WORK_ROOT: &str = "/var/lib/fouettes/executor";
const DEFAULT_SANDBOX_QUARANTINE_ROOT: &str = "/var/lib/fouettes/quarantine";
const DEFAULT_SANDBOX_HELPER_PATH: &str = "/usr/local/bin/fouettes-agent";
const DEFAULT_SANDBOX_SUDO_PATH: &str = "/usr/bin/sudo";

/// Summary: one executable and argument vector launched without shell interpretation.
/// 一个不经过 shell 解释的可执行文件及参数数组。
#[derive(Clone, Debug, Deserialize, Eq, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct ExecutorLaunch {
    /// Stable executor kind name used for logs, routing and events.
    /// 用于日志、路由和事件的稳定 executor 种类名称。
    pub name: String,
    /// Executable path or platform-resolved program name. 可执行文件路径或平台解析的程序名。
    pub program: PathBuf,
    /// Literal arguments passed directly to the child. 直接传给子进程的字面参数。
    #[serde(default)]
    pub args: Vec<String>,
    /// Exact non-empty verb allowlist required in the register handshake.
    /// register 握手必须原样声明的非空 verb 白名单。
    pub verbs: Vec<String>,
}

/// Summary: mandatory executor isolation, filesystem and resource-limit settings.
/// 强制启用的 executor 隔离、文件系统与资源限额设置。
/// Invariants: no value disables sandboxing; all resource limits are positive.
/// 不变量：任何取值都不能关闭沙箱；所有资源限额均为正数。
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct SandboxConfig {
    /// CPU ceiling as a percentage of one processor; values above 100 use multiple processors.
    /// 以单处理器百分比表示的 CPU 上限；超过 100 表示可使用多个处理器。
    pub cpu_quota_percent: u32,
    /// Hard memory ceiling in bytes. 以字节为单位的内存硬上限。
    pub memory_max_bytes: u64,
    /// Maximum task count per executor. 每个 executor 的最大任务数。
    pub pids_max: u32,
    /// Parent under which one cgroup per executor is created. 每 executor cgroup 的父目录。
    pub cgroup_root: PathBuf,
    /// Parent of the only per-executor general work directories. 每 executor 通用工作目录的父目录。
    pub work_root: PathBuf,
    /// Parent of the per-executor writable quarantine areas. 每 executor 可写 quarantine 区域的父目录。
    pub quarantine_root: PathBuf,
    /// Root-owned Agent binary used for the constrained helper entry point.
    /// 用于受限 helper 入口且由 root 所有的 Agent 二进制。
    pub helper_path: PathBuf,
    /// Privilege broker executable; the installed policy permits only the helper entry point.
    /// 权限代理可执行文件；安装策略只允许 helper 入口。
    pub sudo_path: PathBuf,
}

impl Default for SandboxConfig {
    fn default() -> Self {
        Self {
            cpu_quota_percent: DEFAULT_SANDBOX_CPU_QUOTA_PERCENT,
            memory_max_bytes: DEFAULT_SANDBOX_MEMORY_MAX_BYTES,
            pids_max: DEFAULT_SANDBOX_PIDS_MAX,
            cgroup_root: PathBuf::from(DEFAULT_SANDBOX_CGROUP_ROOT),
            work_root: PathBuf::from(DEFAULT_SANDBOX_WORK_ROOT),
            quarantine_root: PathBuf::from(DEFAULT_SANDBOX_QUARANTINE_ROOT),
            helper_path: PathBuf::from(DEFAULT_SANDBOX_HELPER_PATH),
            sudo_path: PathBuf::from(DEFAULT_SANDBOX_SUDO_PATH),
        }
    }
}

/// Summary: validated snapshot-retention limits and background sweep timing.
/// 经校验的快照保留限制与后台清扫周期。
/// Invariants: count and TTL defaults are fixed by the data-recovery contract; space and sweep settings are positive.
/// 数量与 TTL 默认值由数据恢复契约固定；空间与清扫配置均为正数。
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct SnapshotRetentionConfig {
    /// Newest snapshots retained per service before active-reference exemptions.
    /// 活动引用豁免前每服务保留的最新快照数。
    pub keep_latest: usize,
    /// Maximum age of an unprotected snapshot. 未受保护快照的最大年龄。
    pub ttl: Duration,
    /// Required available bytes on the quarantine volume before capture.
    /// 捕获前 quarantine 所在卷必须可用的字节数。
    pub min_free_bytes: u64,
    /// Interval between completed background sweep attempts. 后台清扫尝试之间的间隔。
    pub sweep_interval: Duration,
}

impl Default for SnapshotRetentionConfig {
    fn default() -> Self {
        Self {
            keep_latest: DEFAULT_SNAPSHOT_KEEP_LATEST,
            ttl: Duration::from_millis(DEFAULT_SNAPSHOT_TTL_MS),
            min_free_bytes: DEFAULT_SNAPSHOT_MIN_FREE_BYTES,
            sweep_interval: Duration::from_millis(DEFAULT_SNAPSHOT_SWEEP_INTERVAL_MS),
        }
    }
}

/// Summary: validated child-process supervision settings shared by every executor kind.
/// 所有 executor 种类共享且经校验的子进程监管设置。
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct ExecutorConfig {
    /// Configured kinds; an empty list accepts no executor-backed verbs.
    /// 配置的种类；空列表不接受任何 executor 支撑的动词。
    pub launches: Vec<ExecutorLaunch>,
    /// Maximum wait for the first valid register frame. 等待首个合法 register 帧的最长时间。
    pub handshake_timeout: Duration,
    /// Maximum interval between valid health frames. 合法 health 帧之间的最大间隔。
    pub health_timeout: Duration,
    /// Grace between SIGTERM and SIGKILL. SIGTERM 与 SIGKILL 之间的宽限期。
    pub termination_grace: Duration,
    /// First restart backoff ceiling. 首次重启退避上限。
    pub restart_initial: Duration,
    /// Maximum restart backoff ceiling. 最大重启退避上限。
    pub restart_max: Duration,
    /// Total lifetime restart budget per supervisor. 每个 supervisor 生命周期内的总重启预算。
    pub max_restarts: u32,
    /// Mandatory sandbox applied to every production launch. 每次生产启动都强制应用的沙箱。
    pub sandbox: SandboxConfig,
}

/// Summary: validated Agent socket, certificate and timing configuration.
/// 经校验的 Agent socket、证书与定时配置。
/// Invariants: all durations are non-zero, renewal precedes expiry, and maximum
/// reconnect delay is not below the initial delay. 所有时长非零，续租早于过期，最大重连延迟不小于初始值。
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct AgentConfig {
    /// Hub host and port used for both TCP resolution and TLS server identity.
    /// 同时用于 TCP 解析与 TLS 服务端身份的 Hub 主机和端口。
    pub hub_addr: String,
    /// Enrollment CA certificate used to authenticate Hub. 用于认证 Hub 的 enrollment CA 证书。
    pub ca_certificate: PathBuf,
    /// Node certificate presented to Hub. 向 Hub 出示的节点证书。
    pub certificate: PathBuf,
    /// Node private key loaded only by the Agent process. 仅由 Agent 进程加载的节点私钥。
    pub private_key: PathBuf,
    /// Requested lease lifetime. 请求的租约寿命。
    pub lease_ttl: Duration,
    /// Interval between successful lease requests. 成功租约请求之间的间隔。
    pub lease_renew_interval: Duration,
    /// First reconnect backoff ceiling. 首次重连退避上限。
    pub reconnect_initial: Duration,
    /// Maximum reconnect backoff ceiling. 最大重连退避上限。
    pub reconnect_max: Duration,
    /// Agent-local SQLite journal path, independent from Hub storage.
    /// Agent 本地 SQLite journal 路径，独立于 Hub 存储。
    pub journal_path: PathBuf,
    /// Locally controlled service-name to absolute SQLite database mapping for data snapshots.
    /// 数据快照使用的本地受控“服务名到 SQLite 绝对路径”映射。
    pub sqlite_sources: BTreeMap<String, PathBuf>,
    /// Snapshot retention policy and mandatory free-space watermark.
    /// 快照保留策略与强制可用空间低水位。
    pub snapshot_retention: SnapshotRetentionConfig,
    /// Executor launch and supervision configuration. executor 启动与监管配置。
    pub executor: ExecutorConfig,
    /// Maximum time for one built-in systemd transition. 单次内置 systemd 迁移的最长耗时。
    pub service_timeout: Duration,
}

/// Summary: validated client-side bridge socket, certificate and protocol-hint settings.
/// 经校验的客户端桥接 socket、证书与协议提示配置。
/// Invariants: all certificate paths are non-empty and all durations are positive.
/// 不变量：所有证书路径非空且所有时长为正。
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct BridgeConfig {
    /// Hub 9P host and port used for TCP and TLS server identity.
    /// 用于 TCP 与 TLS 服务端身份的 Hub 9P 主机和端口。
    pub hub_addr: String,
    /// Enrollment CA certificate used to authenticate Hub. 用于认证 Hub 的 enrollment CA 证书。
    pub ca_certificate: PathBuf,
    /// Client certificate presented to Hub. 向 Hub 出示的客户端证书。
    pub certificate: PathBuf,
    /// Client private key loaded only by the bridge process. 仅由桥进程加载的客户端私钥。
    pub private_key: PathBuf,
    /// Suggested Tasks polling interval. Tasks 建议轮询间隔。
    pub task_poll_interval: Duration,
    /// Cache hint for verb directory metadata only. 仅用于动词目录元数据的缓存提示。
    pub verb_cache_ttl: Duration,
    /// Timeout for DNS resolution, TCP and each blocking socket operation. DNS 解析、TCP 与每次阻塞 socket 操作的统一超时。
    pub io_timeout: Duration,
}

/// Summary: validated human CLI socket, certificate and timeout settings.
/// 经校验的人员 CLI socket、证书与超时配置。
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct CliConfig {
    /// Hub 9P host and port used for TCP and TLS server identity.
    /// 用于 TCP 与 TLS 服务端身份的 Hub 9P 主机和端口。
    pub hub_addr: String,
    /// Enrollment CA certificate used to authenticate Hub. 用于认证 Hub 的 enrollment CA 证书。
    pub ca_certificate: PathBuf,
    /// Client certificate presented to Hub. 向 Hub 出示的客户端证书。
    pub certificate: PathBuf,
    /// Client private key loaded only by the CLI process. 仅由 CLI 进程加载的客户端私钥。
    pub private_key: PathBuf,
    /// Timeout for DNS resolution, TCP and each blocking socket operation.
    /// DNS 解析、TCP 与每次阻塞 socket 操作的统一超时。
    pub io_timeout: Duration,
}

/// Summary: configuration loading failure without environment or key-material contents.
/// 不包含环境变量值或密钥材料内容的配置加载失败。
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct ConfigError {
    message: String,
}

impl ConfigError {
    fn new(message: impl Into<String>) -> Self {
        Self {
            message: message.into(),
        }
    }
}

impl fmt::Display for ConfigError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(&self.message)
    }
}

impl std::error::Error for ConfigError {}

/// Summary: loads bridge configuration from `FOUETTES_BRIDGE_*` environment variables.
/// 从 `FOUETTES_BRIDGE_*` 环境变量加载桥接配置。
/// Errors: missing/empty certificate paths, malformed socket addresses and non-positive durations are rejected.
/// 缺失或空证书路径、畸形 socket 地址及非正时长均被拒绝。
/// Side effects: reads process environment only; no certificate file is opened here.
/// 副作用：仅读取进程环境；此处不打开证书文件。
pub fn load_bridge_from_env() -> Result<BridgeConfig, ConfigError> {
    load_bridge(|name| env::var(name).ok())
}

fn load_bridge(read: impl Fn(&str) -> Option<String>) -> Result<BridgeConfig, ConfigError> {
    let hub_addr = optional(&read, "FOUETTES_BRIDGE_HUB_ADDR", DEFAULT_BRIDGE_HUB_ADDR)?;
    hub_host(&hub_addr).map_err(|_| invalid_bridge_hub_addr())?;
    Ok(BridgeConfig {
        hub_addr,
        ca_certificate: required(&read, "FOUETTES_BRIDGE_TLS_CA_CERT")?,
        certificate: required(&read, "FOUETTES_BRIDGE_TLS_CERT")?,
        private_key: required(&read, "FOUETTES_BRIDGE_TLS_KEY")?,
        task_poll_interval: duration(
            &read,
            "FOUETTES_BRIDGE_TASK_POLL_INTERVAL_MS",
            DEFAULT_BRIDGE_TASK_POLL_INTERVAL_MS,
        )?,
        verb_cache_ttl: duration(
            &read,
            "FOUETTES_BRIDGE_VERB_CACHE_TTL_MS",
            DEFAULT_BRIDGE_VERB_CACHE_TTL_MS,
        )?,
        io_timeout: duration(
            &read,
            "FOUETTES_BRIDGE_IO_TIMEOUT_MS",
            DEFAULT_BRIDGE_IO_TIMEOUT_MS,
        )?,
    })
}

/// Summary: loads human CLI configuration from `FOUETTES_CLI_*` environment variables.
/// 从 `FOUETTES_CLI_*` 环境变量加载人员 CLI 配置。
/// Errors: missing/empty certificate paths, malformed socket addresses and non-positive timeouts are rejected.
/// 缺失或空证书路径、畸形 socket 地址及非正超时均被拒绝。
/// Side effects: reads process environment only; no certificate file is opened here.
/// 副作用：仅读取进程环境；此处不打开证书文件。
pub fn load_cli_from_env() -> Result<CliConfig, ConfigError> {
    load_cli(|name| env::var(name).ok())
}

fn load_cli(read: impl Fn(&str) -> Option<String>) -> Result<CliConfig, ConfigError> {
    let hub_addr = optional(&read, "FOUETTES_CLI_HUB_ADDR", DEFAULT_CLI_HUB_ADDR)?;
    cli_hub_host_from_address(&hub_addr)?;
    Ok(CliConfig {
        hub_addr,
        ca_certificate: required(&read, "FOUETTES_CLI_TLS_CA_CERT")?,
        certificate: required(&read, "FOUETTES_CLI_TLS_CERT")?,
        private_key: required(&read, "FOUETTES_CLI_TLS_KEY")?,
        io_timeout: duration(
            &read,
            "FOUETTES_CLI_IO_TIMEOUT_MS",
            DEFAULT_CLI_IO_TIMEOUT_MS,
        )?,
    })
}

/// Summary: loads Agent configuration from `FOUETTES_AGENT_*` environment variables.
/// 从 `FOUETTES_AGENT_*` 环境变量加载 Agent 配置。
/// Errors: missing/empty certificate paths, malformed socket addresses and invalid timing values are rejected.
/// 缺失或空证书路径、畸形 socket 地址及非法定时值均被拒绝。
/// Side effects: reads process environment only; no certificate file is opened here.
/// 副作用：仅读取进程环境；此处不打开证书文件。
pub fn load_agent_from_env() -> Result<AgentConfig, ConfigError> {
    load_agent(|name| env::var(name).ok())
}

fn load_agent(read: impl Fn(&str) -> Option<String>) -> Result<AgentConfig, ConfigError> {
    let hub_addr = optional(&read, "FOUETTES_AGENT_HUB_ADDR", DEFAULT_HUB_ADDR)?;
    validate_hub_addr(&hub_addr)?;
    let lease_ttl = duration(&read, "FOUETTES_AGENT_LEASE_TTL_MS", DEFAULT_LEASE_TTL_MS)?;
    let lease_renew_interval = duration(
        &read,
        "FOUETTES_AGENT_LEASE_RENEW_MS",
        DEFAULT_LEASE_RENEW_MS,
    )?;
    if lease_renew_interval >= lease_ttl {
        return Err(ConfigError::new(
            "FOUETTES_AGENT_LEASE_RENEW_MS must be less than FOUETTES_AGENT_LEASE_TTL_MS",
        ));
    }
    let reconnect_initial = duration(
        &read,
        "FOUETTES_AGENT_RECONNECT_INITIAL_MS",
        DEFAULT_RECONNECT_INITIAL_MS,
    )?;
    let reconnect_max = duration(
        &read,
        "FOUETTES_AGENT_RECONNECT_MAX_MS",
        DEFAULT_RECONNECT_MAX_MS,
    )?;
    if reconnect_max < reconnect_initial {
        return Err(ConfigError::new(
            "FOUETTES_AGENT_RECONNECT_MAX_MS must not be less than FOUETTES_AGENT_RECONNECT_INITIAL_MS",
        ));
    }
    let journal_path = PathBuf::from(optional(
        &read,
        "FOUETTES_AGENT_JOURNAL_PATH",
        DEFAULT_AGENT_JOURNAL_PATH,
    )?);
    let hub_database_path = PathBuf::from(optional(
        &read,
        "FOUETTES_HUB_DB_PATH",
        DEFAULT_HUB_DATABASE_PATH,
    )?);
    let journal_absolute =
        std::path::absolute(&journal_path).unwrap_or_else(|_| journal_path.clone());
    let hub_database_absolute =
        std::path::absolute(&hub_database_path).unwrap_or_else(|_| hub_database_path.clone());
    if journal_absolute == hub_database_absolute {
        return Err(ConfigError::new(
            "FOUETTES_AGENT_JOURNAL_PATH must identify a different file from FOUETTES_HUB_DB_PATH",
        ));
    }
    let sqlite_sources = load_sqlite_sources(&read)?;
    let snapshot_retention = load_snapshot_retention(&read)?;
    let executor = load_executor(&read)?;
    let service_timeout = duration(
        &read,
        "FOUETTES_AGENT_SERVICE_TIMEOUT_MS",
        DEFAULT_SERVICE_TIMEOUT_MS,
    )?;
    Ok(AgentConfig {
        hub_addr,
        ca_certificate: required(&read, "FOUETTES_AGENT_TLS_CA_CERT")?,
        certificate: required(&read, "FOUETTES_AGENT_TLS_CERT")?,
        private_key: required(&read, "FOUETTES_AGENT_TLS_KEY")?,
        lease_ttl,
        lease_renew_interval,
        reconnect_initial,
        reconnect_max,
        journal_path,
        sqlite_sources,
        snapshot_retention,
        executor,
        service_timeout,
    })
}

fn load_sqlite_sources(
    read: &impl Fn(&str) -> Option<String>,
) -> Result<BTreeMap<String, PathBuf>, ConfigError> {
    let encoded = optional(
        read,
        "FOUETTES_AGENT_SQLITE_SOURCES",
        DEFAULT_SQLITE_SOURCES_JSON,
    )?;
    let sources: BTreeMap<String, String> = serde_json::from_str(&encoded).map_err(|_| {
        ConfigError::new("FOUETTES_AGENT_SQLITE_SOURCES must be a service-to-path JSON object")
    })?;
    sources
        .into_iter()
        .map(|(service, path)| {
            if !is_valid_snapshot_service(&service) {
                return Err(ConfigError::new(
                    "FOUETTES_AGENT_SQLITE_SOURCES contains an invalid service name",
                ));
            }
            let path = absolute_path(path, "FOUETTES_AGENT_SQLITE_SOURCES")?;
            Ok((service, path))
        })
        .collect()
}

fn is_valid_snapshot_service(service: &str) -> bool {
    !service.is_empty()
        && service.len() <= 64
        && service != "."
        && service != ".."
        && service
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || b"-_.".contains(&byte))
}

fn load_snapshot_retention(
    read: &impl Fn(&str) -> Option<String>,
) -> Result<SnapshotRetentionConfig, ConfigError> {
    let defaults = SnapshotRetentionConfig::default();
    Ok(SnapshotRetentionConfig {
        min_free_bytes: positive_unsigned64(
            read,
            "FOUETTES_AGENT_SNAPSHOT_MIN_FREE_BYTES",
            defaults.min_free_bytes,
        )?,
        sweep_interval: duration(
            read,
            "FOUETTES_AGENT_SNAPSHOT_SWEEP_INTERVAL_MS",
            u64::try_from(defaults.sweep_interval.as_millis())
                .map_err(|_| ConfigError::new("default snapshot sweep interval is too large"))?,
        )?,
        ..defaults
    })
}

fn load_executor(read: &impl Fn(&str) -> Option<String>) -> Result<ExecutorConfig, ConfigError> {
    let launches_json = optional(read, "FOUETTES_AGENT_EXECUTORS", DEFAULT_EXECUTORS_JSON)?;
    let launches: Vec<ExecutorLaunch> = serde_json::from_str(&launches_json)
        .map_err(|_| ConfigError::new("FOUETTES_AGENT_EXECUTORS must be a valid launch array"))?;
    let mut names = HashSet::with_capacity(launches.len());
    let mut verbs = HashSet::new();
    for launch in &launches {
        if launch.name.trim().is_empty()
            || launch.program.as_os_str().is_empty()
            || launch.verbs.is_empty()
        {
            return Err(ConfigError::new(
                "executor name, program and verbs must not be empty",
            ));
        }
        if !names.insert(launch.name.as_str()) {
            return Err(ConfigError::new("executor names must be unique"));
        }
        let mut local_verbs = HashSet::with_capacity(launch.verbs.len());
        for verb in &launch.verbs {
            if verb.trim().is_empty() || !local_verbs.insert(verb.as_str()) {
                return Err(ConfigError::new(
                    "executor verbs must be non-empty and unique per executor",
                ));
            }
            if !verbs.insert(verb.as_str()) {
                return Err(ConfigError::new(
                    "executor verbs must be unique across executors",
                ));
            }
        }
    }
    let handshake_timeout = duration(
        read,
        "FOUETTES_AGENT_EXECUTOR_HANDSHAKE_TIMEOUT_MS",
        DEFAULT_EXECUTOR_HANDSHAKE_TIMEOUT_MS,
    )?;
    let health_timeout = duration(
        read,
        "FOUETTES_AGENT_EXECUTOR_HEALTH_TIMEOUT_MS",
        DEFAULT_EXECUTOR_HEALTH_TIMEOUT_MS,
    )?;
    let termination_grace = duration(
        read,
        "FOUETTES_AGENT_EXECUTOR_TERMINATION_GRACE_MS",
        DEFAULT_EXECUTOR_TERMINATION_GRACE_MS,
    )?;
    let restart_initial = duration(
        read,
        "FOUETTES_AGENT_EXECUTOR_RESTART_INITIAL_MS",
        DEFAULT_EXECUTOR_RESTART_INITIAL_MS,
    )?;
    let restart_max = duration(
        read,
        "FOUETTES_AGENT_EXECUTOR_RESTART_MAX_MS",
        DEFAULT_EXECUTOR_RESTART_MAX_MS,
    )?;
    if restart_max < restart_initial {
        return Err(ConfigError::new(
            "FOUETTES_AGENT_EXECUTOR_RESTART_MAX_MS must not be less than FOUETTES_AGENT_EXECUTOR_RESTART_INITIAL_MS",
        ));
    }
    let max_restarts = unsigned(
        read,
        "FOUETTES_AGENT_EXECUTOR_MAX_RESTARTS",
        DEFAULT_EXECUTOR_MAX_RESTARTS,
    )?;
    Ok(ExecutorConfig {
        launches,
        handshake_timeout,
        health_timeout,
        termination_grace,
        restart_initial,
        restart_max,
        max_restarts,
        sandbox: load_sandbox(read)?,
    })
}

fn load_sandbox(read: &impl Fn(&str) -> Option<String>) -> Result<SandboxConfig, ConfigError> {
    let defaults = SandboxConfig::default();
    let config = SandboxConfig {
        cpu_quota_percent: positive_unsigned(
            read,
            "FOUETTES_AGENT_SANDBOX_CPU_QUOTA_PERCENT",
            defaults.cpu_quota_percent,
        )?,
        memory_max_bytes: positive_unsigned64(
            read,
            "FOUETTES_AGENT_SANDBOX_MEMORY_MAX_BYTES",
            defaults.memory_max_bytes,
        )?,
        pids_max: positive_unsigned(read, "FOUETTES_AGENT_SANDBOX_PIDS_MAX", defaults.pids_max)?,
        cgroup_root: absolute_path(
            optional(
                read,
                "FOUETTES_AGENT_SANDBOX_CGROUP_ROOT",
                &defaults.cgroup_root.to_string_lossy(),
            )?,
            "FOUETTES_AGENT_SANDBOX_CGROUP_ROOT",
        )?,
        work_root: absolute_path(
            optional(
                read,
                "FOUETTES_AGENT_SANDBOX_WORK_ROOT",
                &defaults.work_root.to_string_lossy(),
            )?,
            "FOUETTES_AGENT_SANDBOX_WORK_ROOT",
        )?,
        quarantine_root: absolute_path(
            optional(
                read,
                "FOUETTES_AGENT_SANDBOX_QUARANTINE_ROOT",
                &defaults.quarantine_root.to_string_lossy(),
            )?,
            "FOUETTES_AGENT_SANDBOX_QUARANTINE_ROOT",
        )?,
        helper_path: absolute_path(
            optional(
                read,
                "FOUETTES_AGENT_SANDBOX_HELPER_PATH",
                &defaults.helper_path.to_string_lossy(),
            )?,
            "FOUETTES_AGENT_SANDBOX_HELPER_PATH",
        )?,
        sudo_path: absolute_path(
            optional(
                read,
                "FOUETTES_AGENT_SANDBOX_SUDO_PATH",
                &defaults.sudo_path.to_string_lossy(),
            )?,
            "FOUETTES_AGENT_SANDBOX_SUDO_PATH",
        )?,
    };
    if config.cpu_quota_percent.checked_mul(1_000).is_none() {
        return Err(ConfigError::new(
            "FOUETTES_AGENT_SANDBOX_CPU_QUOTA_PERCENT is too large",
        ));
    }
    Ok(config)
}

/// Summary: extracts the validated host portion for rustls server-name verification.
/// 提取经校验的主机部分，供 rustls 服务端名称验证。
/// Errors: rejects missing ports, unbracketed IPv6, empty hosts and out-of-range ports.
/// 拒绝缺少端口、未加方括号的 IPv6、空主机及越界端口。
pub fn agent_hub_host(config: &AgentConfig) -> Result<&str, ConfigError> {
    hub_host(&config.hub_addr)
}

/// Summary: extracts the bridge Hub host for rustls server-name verification.
/// 提取桥接 Hub 主机部分，供 rustls 服务端名称验证。
/// Errors: rejects missing ports, unbracketed IPv6, empty hosts and out-of-range ports.
/// 拒绝缺少端口、未加方括号的 IPv6、空主机及越界端口。
pub fn bridge_hub_host(config: &BridgeConfig) -> Result<&str, ConfigError> {
    hub_host(&config.hub_addr).map_err(|_| invalid_bridge_hub_addr())
}

/// Summary: extracts the human CLI Hub host for rustls server-name verification.
/// 提取人员 CLI 的 Hub 主机部分，供 rustls 服务端名称验证。
/// Errors: rejects missing ports, unbracketed IPv6, empty hosts and out-of-range ports.
/// 拒绝缺少端口、未加方括号的 IPv6、空主机及越界端口。
pub fn cli_hub_host(config: &CliConfig) -> Result<&str, ConfigError> {
    cli_hub_host_from_address(&config.hub_addr)
}

fn cli_hub_host_from_address(address: &str) -> Result<&str, ConfigError> {
    hub_host(address)
        .map_err(|_| ConfigError::new("FOUETTES_CLI_HUB_ADDR must be host:port or [IPv6]:port"))
}

fn hub_host(address: &str) -> Result<&str, ConfigError> {
    if let Some(rest) = address.strip_prefix('[') {
        let (host, port) = rest.split_once("]:").ok_or_else(invalid_hub_addr)?;
        if host.is_empty() || port.parse::<u16>().is_err() {
            return Err(invalid_hub_addr());
        }
        return Ok(host);
    }
    let (host, port) = address.rsplit_once(':').ok_or_else(invalid_hub_addr)?;
    if host.is_empty() || host.contains(':') || port.parse::<u16>().is_err() {
        return Err(invalid_hub_addr());
    }
    Ok(host)
}

fn validate_hub_addr(address: &str) -> Result<(), ConfigError> {
    hub_host(address).map(|_| ())
}

fn invalid_hub_addr() -> ConfigError {
    ConfigError::new("FOUETTES_AGENT_HUB_ADDR must be host:port or [IPv6]:port")
}

fn invalid_bridge_hub_addr() -> ConfigError {
    ConfigError::new("FOUETTES_BRIDGE_HUB_ADDR must be host:port or [IPv6]:port")
}

fn required(read: &impl Fn(&str) -> Option<String>, name: &str) -> Result<PathBuf, ConfigError> {
    match read(name) {
        None => Err(ConfigError::new(format!("{name} must be set"))),
        Some(value) if value.trim().is_empty() => {
            Err(ConfigError::new(format!("{name} must not be empty")))
        }
        Some(value) => Ok(PathBuf::from(value)),
    }
}

fn optional(
    read: &impl Fn(&str) -> Option<String>,
    name: &str,
    default: &str,
) -> Result<String, ConfigError> {
    match read(name) {
        Some(value) if value.trim().is_empty() => {
            Err(ConfigError::new(format!("{name} must not be empty")))
        }
        Some(value) => Ok(value),
        None => Ok(default.to_owned()),
    }
}

fn unsigned(
    read: &impl Fn(&str) -> Option<String>,
    name: &str,
    default: u32,
) -> Result<u32, ConfigError> {
    match read(name) {
        None => Ok(default),
        Some(value) if value.trim().is_empty() => {
            Err(ConfigError::new(format!("{name} must not be empty")))
        }
        Some(value) => value
            .parse::<u32>()
            .map_err(|_| ConfigError::new(format!("{name} must be an unsigned 32-bit integer"))),
    }
}

fn positive_unsigned(
    read: &impl Fn(&str) -> Option<String>,
    name: &str,
    default: u32,
) -> Result<u32, ConfigError> {
    let value = unsigned(read, name, default)?;
    if value == 0 {
        return Err(ConfigError::new(format!("{name} must be positive")));
    }
    Ok(value)
}

fn positive_unsigned64(
    read: &impl Fn(&str) -> Option<String>,
    name: &str,
    default: u64,
) -> Result<u64, ConfigError> {
    let value = match read(name) {
        None => default,
        Some(value) if value.trim().is_empty() => {
            return Err(ConfigError::new(format!("{name} must not be empty")));
        }
        Some(value) => value
            .parse::<u64>()
            .map_err(|_| ConfigError::new(format!("{name} must be an unsigned 64-bit integer")))?,
    };
    if value == 0 {
        return Err(ConfigError::new(format!("{name} must be positive")));
    }
    Ok(value)
}

fn absolute_path(value: String, name: &str) -> Result<PathBuf, ConfigError> {
    let path = PathBuf::from(value);
    if !path.is_absolute() {
        return Err(ConfigError::new(format!("{name} must be an absolute path")));
    }
    Ok(path)
}

fn duration(
    read: &impl Fn(&str) -> Option<String>,
    name: &str,
    default_ms: u64,
) -> Result<Duration, ConfigError> {
    let value = match read(name) {
        None => default_ms,
        Some(value) if value.trim().is_empty() => {
            return Err(ConfigError::new(format!("{name} must not be empty")));
        }
        Some(value) => value
            .parse::<u64>()
            .map_err(|_| ConfigError::new(format!("{name} must be an unsigned integer")))?,
    };
    if value == 0 {
        return Err(ConfigError::new(format!("{name} must be positive")));
    }
    Ok(Duration::from_millis(value))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    fn values() -> HashMap<&'static str, &'static str> {
        HashMap::from([
            ("FOUETTES_AGENT_TLS_CA_CERT", "/test/ca.pem"),
            ("FOUETTES_AGENT_TLS_CERT", "/test/node.pem"),
            ("FOUETTES_AGENT_TLS_KEY", "/test/node-key.pem"),
        ])
    }

    fn load(values: &HashMap<&'static str, &'static str>) -> Result<AgentConfig, ConfigError> {
        load_agent(|name| values.get(name).map(|value| (*value).to_owned()))
    }

    #[test]
    fn agent_config_when_only_certificates_are_set_uses_validated_defaults() {
        let config = load(&values()).expect("valid defaults");
        assert_eq!(config.hub_addr, DEFAULT_HUB_ADDR);
        assert_eq!(agent_hub_host(&config), Ok("localhost"));
        assert_eq!(config.lease_ttl, Duration::from_millis(5_000));
        assert!(config.lease_renew_interval < config.lease_ttl);
        assert!(config.reconnect_initial <= config.reconnect_max);
        assert_eq!(
            config.journal_path,
            PathBuf::from(DEFAULT_AGENT_JOURNAL_PATH)
        );
        assert!(config.executor.launches.is_empty());
        assert!(config.sqlite_sources.is_empty());
        assert_eq!(
            config.snapshot_retention,
            SnapshotRetentionConfig::default()
        );
        assert_eq!(config.service_timeout, Duration::from_millis(30_000));
        assert_eq!(config.executor.max_restarts, DEFAULT_EXECUTOR_MAX_RESTARTS);
        assert!(config.executor.restart_initial <= config.executor.restart_max);
        assert_eq!(
            config.executor.sandbox,
            SandboxConfig::default(),
            "sandbox defaults must remain mandatory and stable"
        );
    }

    #[test]
    fn agent_config_when_sqlite_sources_are_valid_preserves_local_mapping() {
        let mut values = values();
        values.insert(
            "FOUETTES_AGENT_SQLITE_SOURCES",
            r#"{"db":"/var/lib/fouettes/data/db.db"}"#,
        );
        let config = load(&values).expect("valid SQLite sources");
        assert_eq!(
            config.sqlite_sources.get("db"),
            Some(&PathBuf::from("/var/lib/fouettes/data/db.db"))
        );
    }

    #[test]
    fn agent_config_when_sqlite_sources_are_invalid_rejects_without_echoing_contents() {
        for sources in [
            "not-json-private-material",
            r#"{"../db":"/var/lib/fouettes/data/db.db"}"#,
            r#"{"db":"relative/db.db"}"#,
        ] {
            let mut values = values();
            values.insert("FOUETTES_AGENT_SQLITE_SOURCES", sources);
            let error = load(&values).expect_err("invalid SQLite sources");
            assert!(!error.to_string().contains("private-material"));
        }
    }

    #[test]
    fn agent_config_when_executor_launch_is_valid_preserves_literal_arguments_and_verbs() {
        let mut values = values();
        values.insert(
            "FOUETTES_AGENT_EXECUTORS",
            r#"[{"name":"fake","program":"python3","args":["script path.py","--mode","normal"],"verbs":["svc.stop"]}]"#,
        );
        let config = load(&values).expect("valid executor launch");
        assert_eq!(config.executor.launches.len(), 1);
        let launch = &config.executor.launches[0];
        assert_eq!(launch.name, "fake");
        assert_eq!(launch.args[0], "script path.py");
        assert_eq!(launch.verbs, ["svc.stop"]);
    }

    #[test]
    fn agent_config_when_executor_verbs_are_empty_or_duplicated_rejects() {
        for launches in [
            r#"[{"name":"fake","program":"python3","verbs":[]}]"#,
            r#"[{"name":"one","program":"python3","verbs":["svc.stop"]},{"name":"two","program":"python3","verbs":["svc.stop"]}]"#,
        ] {
            let mut values = values();
            values.insert("FOUETTES_AGENT_EXECUTORS", launches);
            assert!(load(&values).is_err());
        }
    }

    #[test]
    fn agent_config_when_sandbox_limit_is_zero_or_path_is_relative_rejects() {
        for (name, value) in [
            ("FOUETTES_AGENT_SANDBOX_CPU_QUOTA_PERCENT", "0"),
            ("FOUETTES_AGENT_SANDBOX_MEMORY_MAX_BYTES", "0"),
            ("FOUETTES_AGENT_SANDBOX_PIDS_MAX", "0"),
            ("FOUETTES_AGENT_SANDBOX_WORK_ROOT", "relative/work"),
            ("FOUETTES_AGENT_SANDBOX_HELPER_PATH", "fouettes-agent"),
        ] {
            let mut values = values();
            values.insert(name, value);
            assert!(load(&values).is_err(), "{name} must reject invalid input");
        }
    }

    #[test]
    fn agent_config_when_sandbox_values_are_valid_preserves_limits_and_paths() {
        let mut values = values();
        values.insert("FOUETTES_AGENT_SANDBOX_CPU_QUOTA_PERCENT", "150");
        values.insert("FOUETTES_AGENT_SANDBOX_MEMORY_MAX_BYTES", "1048576");
        values.insert("FOUETTES_AGENT_SANDBOX_PIDS_MAX", "8");
        values.insert("FOUETTES_AGENT_SANDBOX_WORK_ROOT", "/srv/executor");
        let config = load(&values).expect("valid sandbox configuration");
        assert_eq!(config.executor.sandbox.cpu_quota_percent, 150);
        assert_eq!(config.executor.sandbox.memory_max_bytes, 1_048_576);
        assert_eq!(config.executor.sandbox.pids_max, 8);
        assert_eq!(
            config.executor.sandbox.work_root,
            PathBuf::from("/srv/executor")
        );
    }

    #[test]
    fn agent_config_when_executor_json_is_invalid_rejects_without_echoing_contents() {
        let mut values = values();
        values.insert("FOUETTES_AGENT_EXECUTORS", "not-json-private-material");
        let error = load(&values).expect_err("invalid executor JSON");
        assert!(!error.to_string().contains("private-material"));
    }

    #[test]
    fn agent_config_when_journal_path_is_empty_rejects() {
        let mut values = values();
        values.insert("FOUETTES_AGENT_JOURNAL_PATH", " ");
        let error = load(&values).expect_err("empty journal path");
        assert_eq!(
            error.to_string(),
            "FOUETTES_AGENT_JOURNAL_PATH must not be empty"
        );
    }

    #[test]
    fn agent_config_when_journal_shares_hub_database_rejects() {
        let mut values = values();
        values.insert("FOUETTES_HUB_DB_PATH", "/test/shared.db");
        values.insert("FOUETTES_AGENT_JOURNAL_PATH", "/test/shared.db");
        let error = load(&values).expect_err("shared database path");
        assert_eq!(
            error.to_string(),
            "FOUETTES_AGENT_JOURNAL_PATH must identify a different file from FOUETTES_HUB_DB_PATH"
        );
    }

    #[test]
    fn agent_config_when_snapshot_retention_is_valid_preserves_limits() {
        let mut values = values();
        values.insert("FOUETTES_AGENT_SNAPSHOT_MIN_FREE_BYTES", "1048576");
        values.insert("FOUETTES_AGENT_SNAPSHOT_SWEEP_INTERVAL_MS", "60000");
        let config = load(&values).expect("valid snapshot retention");
        assert_eq!(config.snapshot_retention.min_free_bytes, 1_048_576);
        assert_eq!(
            config.snapshot_retention.sweep_interval,
            Duration::from_millis(60_000)
        );
        assert_eq!(config.snapshot_retention.keep_latest, 3);
        assert_eq!(
            config.snapshot_retention.ttl,
            Duration::from_millis(7 * 24 * 60 * 60 * 1000)
        );
    }

    #[test]
    fn agent_config_when_snapshot_retention_is_zero_rejects() {
        for name in [
            "FOUETTES_AGENT_SNAPSHOT_MIN_FREE_BYTES",
            "FOUETTES_AGENT_SNAPSHOT_SWEEP_INTERVAL_MS",
        ] {
            let mut values = values();
            values.insert(name, "0");
            assert!(load(&values).is_err(), "{name} must reject zero");
        }
    }

    #[test]
    fn agent_config_when_service_timeout_is_zero_rejects() {
        let mut values = values();
        values.insert("FOUETTES_AGENT_SERVICE_TIMEOUT_MS", "0");
        assert!(load(&values).is_err());
    }

    #[test]
    fn agent_config_when_renewal_is_not_before_expiry_rejects() {
        let mut values = values();
        values.insert("FOUETTES_AGENT_LEASE_TTL_MS", "100");
        values.insert("FOUETTES_AGENT_LEASE_RENEW_MS", "100");
        assert!(load(&values).is_err());
    }

    #[test]
    fn agent_config_when_certificate_path_is_missing_rejects_without_values() {
        let mut values = values();
        values.remove("FOUETTES_AGENT_TLS_KEY");
        let error = load(&values).expect_err("missing key path");
        assert_eq!(error.to_string(), "FOUETTES_AGENT_TLS_KEY must be set");
    }

    #[test]
    fn agent_config_when_hub_address_is_valid_extracts_tls_host() {
        for (address, expected) in [
            ("localhost:5641", "localhost"),
            ("127.0.0.1:5641", "127.0.0.1"),
            ("[::1]:5641", "::1"),
        ] {
            let mut values = values();
            values.insert("FOUETTES_AGENT_HUB_ADDR", address);
            let config = load(&values).expect("valid Hub address");
            assert_eq!(agent_hub_host(&config), Ok(expected));
        }
        let mut values = values();
        values.insert("FOUETTES_AGENT_HUB_ADDR", "::1:5641");
        assert!(load(&values).is_err());
    }

    #[test]
    fn bridge_config_when_values_are_valid_uses_bridge_defaults_and_host() {
        let values = HashMap::from([
            ("FOUETTES_BRIDGE_TLS_CA_CERT", "/test/ca.pem"),
            ("FOUETTES_BRIDGE_TLS_CERT", "/test/client.pem"),
            ("FOUETTES_BRIDGE_TLS_KEY", "/test/client-key.pem"),
        ]);
        let config = load_bridge(|name| values.get(name).map(|value| (*value).to_owned()))
            .expect("valid bridge configuration");
        assert_eq!(config.hub_addr, "localhost:5640");
        assert_eq!(bridge_hub_host(&config), Ok("localhost"));
        assert_eq!(config.task_poll_interval, Duration::from_millis(1_000));
        assert_eq!(config.verb_cache_ttl, Duration::from_millis(30_000));
        assert_eq!(config.io_timeout, Duration::from_millis(5_000));
    }

    #[test]
    fn bridge_config_when_address_or_interval_is_invalid_rejects() {
        let values = HashMap::from([
            ("FOUETTES_BRIDGE_TLS_CA_CERT", "/test/ca.pem"),
            ("FOUETTES_BRIDGE_TLS_CERT", "/test/client.pem"),
            ("FOUETTES_BRIDGE_TLS_KEY", "/test/client-key.pem"),
            ("FOUETTES_BRIDGE_HUB_ADDR", "::1:5640"),
            ("FOUETTES_BRIDGE_TASK_POLL_INTERVAL_MS", "0"),
        ]);
        let result = load_bridge(|name| values.get(name).map(|value| (*value).to_owned()));
        assert_eq!(result, Err(invalid_bridge_hub_addr()));

        let values = HashMap::from([
            ("FOUETTES_BRIDGE_TLS_CA_CERT", "/test/ca.pem"),
            ("FOUETTES_BRIDGE_TLS_CERT", "/test/client.pem"),
            ("FOUETTES_BRIDGE_TLS_KEY", "/test/client-key.pem"),
            ("FOUETTES_BRIDGE_TASK_POLL_INTERVAL_MS", "0"),
        ]);
        assert!(load_bridge(|name| values.get(name).map(|value| (*value).to_owned())).is_err());
    }

    #[test]
    fn cli_config_when_values_are_valid_uses_cli_namespace_and_defaults() {
        let values = HashMap::from([
            ("FOUETTES_CLI_TLS_CA_CERT", "/test/ca.pem"),
            ("FOUETTES_CLI_TLS_CERT", "/test/client.pem"),
            ("FOUETTES_CLI_TLS_KEY", "/test/client-key.pem"),
        ]);
        let config = load_cli(|name| values.get(name).map(|value| (*value).to_owned()))
            .expect("valid CLI configuration");
        assert_eq!(config.hub_addr, "localhost:5640");
        assert_eq!(cli_hub_host(&config), Ok("localhost"));
        assert_eq!(config.io_timeout, Duration::from_millis(5_000));
    }

    #[test]
    fn cli_config_when_address_or_timeout_is_invalid_rejects_configuration() {
        let values = HashMap::from([
            ("FOUETTES_CLI_TLS_CA_CERT", "/test/ca.pem"),
            ("FOUETTES_CLI_TLS_CERT", "/test/client.pem"),
            ("FOUETTES_CLI_TLS_KEY", "/test/client-key.pem"),
            ("FOUETTES_CLI_HUB_ADDR", "::1:5640"),
        ]);
        assert!(load_cli(|name| values.get(name).map(|value| (*value).to_owned())).is_err());

        let values = HashMap::from([
            ("FOUETTES_CLI_TLS_CA_CERT", "/test/ca.pem"),
            ("FOUETTES_CLI_TLS_CERT", "/test/client.pem"),
            ("FOUETTES_CLI_TLS_KEY", "/test/client-key.pem"),
            ("FOUETTES_CLI_IO_TIMEOUT_MS", "0"),
        ]);
        assert!(load_cli(|name| values.get(name).map(|value| (*value).to_owned())).is_err());
    }
}
