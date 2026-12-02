//! Linux executor sandbox and its constrained privileged helper entry point.
//! Linux executor 沙箱及其受控特权 helper 入口。

use std::ffi::{CString, OsString};
use std::fs;
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::PermissionsExt;
use std::os::unix::process::CommandExt;
use std::path::{Component, Path, PathBuf};
use std::process::Command;

use fouettes_agent_core::sandbox::{executor_path_component, has_new_oom_kill, ResourceLimits};
use fouettes_config::{ExecutorLaunch, SandboxConfig};

const EXECUTOR_USER: &str = "fouettes-exec";
const CGROUP_FILESYSTEM_ROOT: &str = "/sys/fs/cgroup";
const MOUNT_ATTR_RDONLY: u64 = 0x0000_0001;
const AT_RECURSIVE: i32 = 0x0000_8000;

/// Summary: prepares one executor command and its mandatory cgroup observation.
/// 准备一个 executor 命令及其强制 cgroup 观测。
/// Invariants: future hardening layers must add to the mandatory M0 sandbox, never replace it.
/// 不变量：未来加固层必须叠加在 M0 强制沙箱之上，绝不得取而代之。
pub(crate) trait Sandbox {
    /// Summary: validates the launch and constructs its sandboxed command without starting it.
    /// 校验启动参数并构造沙箱命令，但不启动进程。
    fn prepare(
        &self,
        launch: &ExecutorLaunch,
        config: &SandboxConfig,
    ) -> Result<(Command, CgroupObservation), String>;
}

/// Summary: production M0 sandbox backed by the constrained helper, cgroup and mount view.
/// 由受控 helper、cgroup 与挂载视图支撑的生产 M0 沙箱。
pub(crate) struct M0Sandbox;

impl Sandbox for M0Sandbox {
    fn prepare(
        &self,
        launch: &ExecutorLaunch,
        config: &SandboxConfig,
    ) -> Result<(Command, CgroupObservation), String> {
        sandboxed_command(launch, config)
    }
}

/// Summary: declared seccomp hardening layer with no implementation or runtime activation.
/// 已声明的 seccomp 加固层，没有实现或运行时启用路径。
// NOTE: declaration-only scaffolding is constructed by tests but intentionally unused in production. 声明式脚手架由测试构造，生产路径有意不使用。
#[allow(dead_code)]
pub(crate) struct SeccompSandbox;

impl Sandbox for SeccompSandbox {
    fn prepare(
        &self,
        _launch: &ExecutorLaunch,
        _config: &SandboxConfig,
    ) -> Result<(Command, CgroupObservation), String> {
        Err("seccomp sandbox is unimplemented".to_owned())
    }
}

/// Summary: declared Landlock hardening layer with no implementation or runtime activation.
/// 已声明的 Landlock 加固层，没有实现或运行时启用路径。
// NOTE: declaration-only scaffolding is constructed by tests but intentionally unused in production. 声明式脚手架由测试构造，生产路径有意不使用。
#[allow(dead_code)]
pub(crate) struct LandlockSandbox;

impl Sandbox for LandlockSandbox {
    fn prepare(
        &self,
        _launch: &ExecutorLaunch,
        _config: &SandboxConfig,
    ) -> Result<(Command, CgroupObservation), String> {
        Err("Landlock sandbox is unimplemented".to_owned())
    }
}

/// Summary: observes one executor cgroup's cumulative OOM-kill counter.
/// 观测单个 executor cgroup 的累计 OOM kill 计数。
#[derive(Debug)]
pub(crate) struct CgroupObservation {
    path: PathBuf,
    component: String,
    baseline: u64,
}

impl CgroupObservation {
    pub(crate) fn new(config: &SandboxConfig, launch: &ExecutorLaunch) -> Self {
        let component = executor_path_component(&launch.name);
        let path = config.cgroup_root.join(&component);
        let baseline = read_oom_kills(&path.join("memory.events")).unwrap_or(0);
        Self {
            path,
            component,
            baseline,
        }
    }

    /// Summary: reports whether this process lifetime added an OOM kill.
    /// 报告本次进程生命周期是否新增了 OOM kill。
    /// Errors: fails when the kernel counter cannot be read or parsed.
    /// 内核计数无法读取或解析时返回失败。
    pub(crate) fn has_oom_killed(&self) -> Result<bool, String> {
        let current = read_oom_kills(&self.path.join("memory.events"))
            .map_err(|error| format!("executor OOM counter is unavailable: {error}"))?;
        Ok(has_new_oom_kill(self.baseline, current))
    }

    /// Summary: kills every remaining process in this executor cgroup through the fixed helper.
    /// 通过固定 helper 终止该 executor cgroup 内所有剩余进程。
    /// Side effects: invokes the non-interactive privilege broker; no Executor output is captured or logged.
    /// 副作用：调用非交互权限代理；不捕获或记录 Executor 输出。
    pub(crate) async fn cleanup(&self, config: &SandboxConfig) -> Result<(), String> {
        // NOTE: the root helper owns existence checks; an unprivileged exists() hides EACCES and skips cleanup. 是否存在由 root helper 判断；非特权 exists() 会把 EACCES 隐藏为不存在并跳过清理。
        let status = tokio::process::Command::from(self.cleanup_command(config))
            .status()
            .await
            .map_err(|error| format!("sandbox cleanup helper failed to start: {error}"))?;
        if !status.success() {
            return Err("sandbox cleanup helper rejected the cgroup cleanup".to_owned());
        }
        Ok(())
    }

    /// Summary: runs the same fixed cleanup helper when an aborted worker cannot await.
    /// 被中止的 worker 无法等待时运行同一固定清理 helper。
    /// WARN: this is a blocking last-resort Drop path; normal shutdown must use `cleanup`.
    /// 这是 Drop 最后防线中的阻塞路径；正常关闭必须使用 cleanup。
    pub(crate) fn cleanup_blocking(&self, config: &SandboxConfig) -> Result<(), String> {
        // NOTE: the root helper owns existence checks here as well; never preflight with Agent privileges. 这里同样由 root helper 判断路径；绝不以 Agent 权限预检。
        let status = self
            .cleanup_command(config)
            .status()
            .map_err(|error| format!("sandbox cleanup helper failed to start: {error}"))?;
        if !status.success() {
            return Err("sandbox cleanup helper rejected the cgroup cleanup".to_owned());
        }
        Ok(())
    }

    fn cleanup_command(&self, config: &SandboxConfig) -> Command {
        let mut command = Command::new(&config.sudo_path);
        command
            .arg("--non-interactive")
            .arg("--")
            .arg(&config.helper_path)
            .arg("--sandbox-cleanup")
            .arg("--cgroup-root")
            .arg(&config.cgroup_root)
            .arg("--executor-name")
            .arg(&self.component)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null());
        command
    }
}

/// Summary: builds the mandatory non-interactive privilege-broker command for one executor.
/// 为单个 executor 构造强制且非交互的权限代理命令。
/// Returns: the command and its pre-launch OOM baseline; no process is started here.
/// 返回命令及启动前 OOM 基线；此处不启动进程。
pub(crate) fn sandboxed_command(
    launch: &ExecutorLaunch,
    config: &SandboxConfig,
) -> Result<(Command, CgroupObservation), String> {
    let limits = ResourceLimits::new(
        config.cpu_quota_percent,
        config.memory_max_bytes,
        config.pids_max,
    )
    .map_err(|error| error.to_string())?;
    let observation = CgroupObservation::new(config, launch);
    let mut command = Command::new(&config.sudo_path);
    command
        .arg("--non-interactive")
        .arg("--")
        .arg(&config.helper_path)
        .arg("--sandbox-helper")
        .arg("--executor-name")
        .arg(executor_path_component(&launch.name))
        .arg("--cgroup-root")
        .arg(&config.cgroup_root)
        .arg("--work-root")
        .arg(&config.work_root)
        .arg("--quarantine-root")
        .arg(&config.quarantine_root)
        .arg("--cpu-max")
        .arg(limits.cpu_max())
        .arg("--memory-max")
        .arg(limits.memory_max_bytes().to_string())
        .arg("--pids-max")
        .arg(limits.pids_max().to_string())
        .arg("--")
        .arg(&launch.program)
        .args(&launch.args);
    Ok((command, observation))
}

#[derive(Debug)]
struct HelperRequest {
    executor_name: String,
    cgroup_root: PathBuf,
    work_root: PathBuf,
    quarantine_root: PathBuf,
    cpu_max: String,
    memory_max: u64,
    pids_max: u32,
    program: PathBuf,
    args: Vec<OsString>,
}

impl HelperRequest {
    fn parse(arguments: Vec<OsString>) -> Result<Self, String> {
        let mut executor_name = None;
        let mut cgroup_root = None;
        let mut work_root = None;
        let mut quarantine_root = None;
        let mut cpu_max = None;
        let mut memory_max = None;
        let mut pids_max = None;
        let mut iterator = arguments.into_iter();
        while let Some(argument) = iterator.next() {
            if argument == "--" {
                let program = iterator
                    .next()
                    .map(PathBuf::from)
                    .ok_or_else(|| "sandbox helper requires an executor program".to_owned())?;
                return Ok(Self {
                    executor_name: required_option(executor_name, "executor-name")?,
                    cgroup_root: required_option(cgroup_root, "cgroup-root")?,
                    work_root: required_option(work_root, "work-root")?,
                    quarantine_root: required_option(quarantine_root, "quarantine-root")?,
                    cpu_max: required_option(cpu_max, "cpu-max")?,
                    memory_max: parse_number(
                        required_option(memory_max, "memory-max")?,
                        "memory-max",
                    )?,
                    pids_max: parse_number(required_option(pids_max, "pids-max")?, "pids-max")?,
                    program,
                    args: iterator.collect(),
                });
            }
            let value = iterator
                .next()
                .ok_or_else(|| "sandbox helper option is missing its value".to_owned())?;
            match argument.to_str() {
                Some("--executor-name") => set_once(
                    &mut executor_name,
                    os_text(value, "executor-name")?,
                    "executor-name",
                )?,
                Some("--cgroup-root") => {
                    set_once(&mut cgroup_root, PathBuf::from(value), "cgroup-root")?
                }
                Some("--work-root") => set_once(&mut work_root, PathBuf::from(value), "work-root")?,
                Some("--quarantine-root") => set_once(
                    &mut quarantine_root,
                    PathBuf::from(value),
                    "quarantine-root",
                )?,
                Some("--cpu-max") => set_once(&mut cpu_max, os_text(value, "cpu-max")?, "cpu-max")?,
                Some("--memory-max") => set_once(&mut memory_max, value, "memory-max")?,
                Some("--pids-max") => set_once(&mut pids_max, value, "pids-max")?,
                _ => return Err("sandbox helper received an unknown option".to_owned()),
            }
        }
        Err("sandbox helper requires -- before the executor program".to_owned())
    }
}

fn set_once<T>(slot: &mut Option<T>, value: T, name: &str) -> Result<(), String> {
    if slot.replace(value).is_some() {
        return Err(format!("sandbox helper option {name} was supplied twice"));
    }
    Ok(())
}

fn required_option<T>(value: Option<T>, name: &str) -> Result<T, String> {
    value.ok_or_else(|| format!("sandbox helper option {name} is required"))
}

fn os_text(value: OsString, name: &str) -> Result<String, String> {
    value
        .into_string()
        .map_err(|_| format!("sandbox helper option {name} must be UTF-8"))
}

fn parse_number<T: std::str::FromStr>(value: OsString, name: &str) -> Result<T, String> {
    value
        .to_str()
        .ok_or_else(|| format!("sandbox helper option {name} must be UTF-8"))?
        .parse()
        .map_err(|_| format!("sandbox helper option {name} must be numeric"))
}

/// Summary: executes the constrained root helper and never returns on success.
/// 执行受控 root helper；成功时通过 exec 不再返回。
/// Errors: every setup, namespace, cgroup or identity failure rejects the launch.
/// 任何准备、命名空间、cgroup 或身份失败都会拒绝启动。
/// Side effects: creates dedicated directories/cgroups, alters only the helper process, drops privileges and execs.
/// 副作用：创建专用目录/cgroup，仅修改 helper 进程自身，随后降权并 exec。
pub(crate) fn run_helper(arguments: Vec<OsString>) -> Result<(), String> {
    // NOTE: the normal Agent entry point rejects root; only this auditable helper may hold privilege. 普通 Agent 入口拒绝 root；仅此可审计 helper 可持有特权。
    if unsafe { libc::geteuid() } != 0 {
        return Err("sandbox helper requires root".to_owned());
    }
    let request = HelperRequest::parse(arguments)?;
    validate_helper_request(&request)?;
    let (uid, gid) = executor_identity()?;
    let component = request.executor_name.clone();
    let work = prepare_writable_directory(&request.work_root, &component, uid, gid)?;
    let quarantine = prepare_writable_directory(&request.quarantine_root, &component, uid, gid)?;
    let cgroup = prepare_cgroup(&request, &component)?;
    join_cgroup(&cgroup)?;
    prepare_mount_view(&work, &quarantine)?;
    // NOTE: shared SQLite WAL/SHM files must be group-writable and never world-accessible. 共享 SQLite WAL/SHM 文件必须组内可写且其他身份不可访问。
    unsafe { libc::umask(0o007) };
    drop_privileges(uid, gid)?;
    let error = Command::new(&request.program)
        .args(&request.args)
        .current_dir(&work)
        .env("HOME", &work)
        .env("TMPDIR", &work)
        .exec();
    Err(format!(
        "sandbox helper could not execute the executor: {error}"
    ))
}

/// Summary: kills and drains exactly one encoded executor cgroup.
/// 终止并清空恰好一个编码后的 executor cgroup。
/// Errors: rejects non-root execution, malformed paths, missing kill support and non-empty cgroups after the wait.
/// 拒绝非 root 执行、畸形路径、缺少 kill 支持及等待后仍非空的 cgroup。
pub(crate) fn run_cleanup(arguments: Vec<OsString>) -> Result<(), String> {
    if !is_effective_root() {
        return Err("sandbox cleanup helper requires root".to_owned());
    }
    let (root, component) = parse_cleanup_request(arguments)?;
    validate_absolute_normal_path(&root)?;
    validate_component(&component)?;
    if !root.starts_with(CGROUP_FILESYSTEM_ROOT) {
        return Err("sandbox cleanup cgroup root must be inside cgroup v2".to_owned());
    }
    let cgroup = root.join(component);
    if !cgroup.exists() {
        return Ok(());
    }
    write_control(&cgroup, "cgroup.kill", "1")?;
    for _ in 0..100 {
        let processes = fs::read_to_string(cgroup.join("cgroup.procs"))
            .map_err(|error| format!("cannot inspect cleaned executor cgroup: {error}"))?;
        if processes.lines().all(|line| line.trim().is_empty()) {
            return Ok(());
        }
        std::thread::sleep(std::time::Duration::from_millis(20));
    }
    Err("executor cgroup remained populated after kill".to_owned())
}

fn parse_cleanup_request(arguments: Vec<OsString>) -> Result<(PathBuf, String), String> {
    if arguments.len() != 4 || arguments[0] != "--cgroup-root" || arguments[2] != "--executor-name"
    {
        return Err("sandbox cleanup requires only cgroup-root and executor-name".to_owned());
    }
    Ok((
        PathBuf::from(&arguments[1]),
        os_text(arguments[3].clone(), "executor-name")?,
    ))
}

fn validate_component(component: &str) -> Result<(), String> {
    if component.is_empty()
        || component
            .bytes()
            .any(|byte| !byte.is_ascii_hexdigit() || byte.is_ascii_uppercase())
    {
        return Err("sandbox helper executor name must be lowercase hex".to_owned());
    }
    Ok(())
}

fn validate_helper_request(request: &HelperRequest) -> Result<(), String> {
    validate_component(&request.executor_name)?;
    for path in [
        &request.cgroup_root,
        &request.work_root,
        &request.quarantine_root,
    ] {
        validate_absolute_normal_path(path)?;
    }
    if !request.cgroup_root.starts_with(CGROUP_FILESYSTEM_ROOT) {
        return Err("sandbox helper cgroup root must be inside cgroup v2".to_owned());
    }
    if request.cpu_max.split(' ').count() != 2 || request.memory_max == 0 || request.pids_max == 0 {
        return Err("sandbox helper resource limits are invalid".to_owned());
    }
    Ok(())
}

fn validate_absolute_normal_path(path: &Path) -> Result<(), String> {
    if !path.is_absolute()
        || path == Path::new("/")
        || path
            .components()
            .any(|component| !matches!(component, Component::RootDir | Component::Normal(_)))
    {
        return Err("sandbox helper paths must be absolute, normalized and non-root".to_owned());
    }
    Ok(())
}

fn executor_identity() -> Result<(libc::uid_t, libc::gid_t), String> {
    let name = CString::new(EXECUTOR_USER).map_err(|error| error.to_string())?;
    // NOTE: getpwnam is called once in this single-purpose process before any concurrent lookup. getpwnam 在此专用进程中仅调用一次，不存在并发查询。
    let entry = unsafe { libc::getpwnam(name.as_ptr()) };
    if entry.is_null() {
        return Err("sandbox executor account is not installed".to_owned());
    }
    // NOTE: the non-null passwd entry remains valid until this function returns without another lookup. 非空 passwd 项在函数返回前有效，期间不会再次查询。
    let (uid, gid) = unsafe { ((*entry).pw_uid, (*entry).pw_gid) };
    if uid == 0 || gid == 0 {
        return Err("sandbox executor account must have non-root uid and gid".to_owned());
    }
    Ok((uid, gid))
}

fn prepare_writable_directory(
    root: &Path,
    component: &str,
    uid: libc::uid_t,
    gid: libc::gid_t,
) -> Result<PathBuf, String> {
    fs::create_dir_all(root).map_err(|error| format!("cannot create sandbox root: {error}"))?;
    let root = root
        .canonicalize()
        .map_err(|error| format!("cannot resolve sandbox root: {error}"))?;
    let directory = root.join(component);
    fs::create_dir_all(&directory)
        .map_err(|error| format!("cannot create executor directory: {error}"))?;
    let directory = directory
        .canonicalize()
        .map_err(|error| format!("cannot resolve executor directory: {error}"))?;
    if directory.parent() != Some(root.as_path()) {
        return Err("executor directory escaped its configured root".to_owned());
    }
    let path = c_path(&directory)?;
    // NOTE: paths are resolved, normalized directory paths owned by the privileged installation. 路径是经解析、规范化且由特权安装管理的目录。
    if unsafe { libc::chown(path.as_ptr(), uid, gid) } != 0 {
        return Err(format!(
            "cannot assign executor directory: {}",
            io::Error::last_os_error()
        ));
    }
    fs::set_permissions(&directory, fs::Permissions::from_mode(0o700))
        .map_err(|error| format!("cannot restrict executor directory: {error}"))?;
    Ok(directory)
}

fn prepare_cgroup(request: &HelperRequest, component: &str) -> Result<PathBuf, String> {
    fs::create_dir_all(&request.cgroup_root)
        .map_err(|error| format!("cannot create executor cgroup root: {error}"))?;
    enable_controllers(&request.cgroup_root)?;
    let cgroup = request.cgroup_root.join(component);
    fs::create_dir_all(&cgroup)
        .map_err(|error| format!("cannot create executor cgroup: {error}"))?;
    let processes = fs::read_to_string(cgroup.join("cgroup.procs"))
        .map_err(|error| format!("cannot inspect executor cgroup: {error}"))?;
    if processes.lines().any(|line| !line.trim().is_empty()) {
        return Err("executor cgroup still contains a process".to_owned());
    }
    write_control(&cgroup, "cpu.max", &request.cpu_max)?;
    write_control(&cgroup, "memory.max", &request.memory_max.to_string())?;
    write_control(&cgroup, "memory.oom.group", "1")?;
    write_control(&cgroup, "pids.max", &request.pids_max.to_string())?;
    Ok(cgroup)
}

fn enable_controllers(root: &Path) -> Result<(), String> {
    let relative = root
        .strip_prefix(CGROUP_FILESYSTEM_ROOT)
        .map_err(|_| "executor cgroup root escaped cgroup v2".to_owned())?;
    let mut current = PathBuf::from(CGROUP_FILESYSTEM_ROOT);
    enable_controller_directory(&current)?;
    for component in relative.components() {
        if let Component::Normal(name) = component {
            current.push(name);
            enable_controller_directory(&current)?;
        }
    }
    Ok(())
}

fn enable_controller_directory(directory: &Path) -> Result<(), String> {
    let path = directory.join("cgroup.subtree_control");
    fs::write(&path, "+cpu +memory +pids").map_err(|error| {
        format!(
            "cannot enable cgroup controllers at {}: {error}",
            path.display()
        )
    })
}

fn write_control(cgroup: &Path, name: &str, value: &str) -> Result<(), String> {
    fs::write(cgroup.join(name), value)
        .map_err(|error| format!("cannot write executor cgroup {name}: {error}"))
}

fn join_cgroup(cgroup: &Path) -> Result<(), String> {
    write_control(cgroup, "cgroup.procs", &std::process::id().to_string())
}

fn prepare_mount_view(work: &Path, quarantine: &Path) -> Result<(), String> {
    // NOTE: an isolated mount namespace affects only the helper and its exec replacement. 隔离挂载命名空间仅影响 helper 及其 exec 替换进程。
    syscall_result(
        unsafe { libc::unshare(libc::CLONE_NEWNS) },
        "create executor mount namespace",
    )?;
    // NOTE: recursive private propagation prevents sandbox mount changes from reaching the host. 递归私有传播防止沙箱挂载变化传到宿主机。
    syscall_result(
        unsafe {
            libc::mount(
                std::ptr::null(),
                c_string("/").as_ptr(),
                std::ptr::null(),
                libc::MS_PRIVATE | libc::MS_REC,
                std::ptr::null(),
            )
        },
        "make executor mounts private",
    )?;
    update_mount_attributes("/", MOUNT_ATTR_RDONLY, 0, AT_RECURSIVE)?;
    bind_writable(work)?;
    bind_writable(quarantine)?;
    Ok(())
}

fn bind_writable(path: &Path) -> Result<(), String> {
    let path = c_path(path)?;
    // NOTE: only the two prepared per-executor directories become writable bind mounts. 仅两个预准备的每 executor 目录成为可写 bind 挂载。
    syscall_result(
        unsafe {
            libc::mount(
                path.as_ptr(),
                path.as_ptr(),
                std::ptr::null(),
                libc::MS_BIND,
                std::ptr::null(),
            )
        },
        "bind executor writable directory",
    )?;
    let text = path
        .to_str()
        .map_err(|_| "executor writable path is not UTF-8".to_owned())?;
    update_mount_attributes(text, 0, MOUNT_ATTR_RDONLY, 0)
}

#[repr(C)]
struct MountAttributes {
    attr_set: u64,
    attr_clear: u64,
    propagation: u64,
    user_namespace_fd: u64,
}

fn update_mount_attributes(
    path: &str,
    attr_set: u64,
    attr_clear: u64,
    flags: i32,
) -> Result<(), String> {
    let attributes = MountAttributes {
        attr_set,
        attr_clear,
        propagation: 0,
        user_namespace_fd: 0,
    };
    let path = c_string(path);
    // NOTE: mount_setattr uses a valid path, a correctly sized attribute struct and no borrowed pointers. mount_setattr 使用有效路径、尺寸正确的属性结构且不借用指针。
    syscall_result(
        unsafe {
            libc::syscall(
                libc::SYS_mount_setattr,
                libc::AT_FDCWD,
                path.as_ptr(),
                flags,
                &attributes as *const MountAttributes,
                std::mem::size_of::<MountAttributes>(),
            )
        },
        "update executor mount view",
    )
}

fn drop_privileges(uid: libc::uid_t, gid: libc::gid_t) -> Result<(), String> {
    // NOTE: supplementary groups are cleared before the permanent gid/uid transition. 永久切换 gid/uid 前先清空附加组。
    syscall_result(
        unsafe { libc::setgroups(0, std::ptr::null()) },
        "clear executor supplementary groups",
    )?;
    syscall_result(unsafe { libc::setgid(gid) }, "set executor gid")?;
    syscall_result(unsafe { libc::setuid(uid) }, "set executor uid")?;
    // NOTE: no-new-privs prevents the unprivileged executor from regaining privilege through file bits. no-new-privs 防止低权限 executor 通过文件权限位重新提权。
    syscall_result(
        unsafe { libc::prctl(libc::PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) },
        "seal executor privileges",
    )
}

fn syscall_result(result: impl Into<i64>, action: &str) -> Result<(), String> {
    if result.into() == -1 {
        return Err(format!("cannot {action}: {}", io::Error::last_os_error()));
    }
    Ok(())
}

fn c_path(path: &Path) -> Result<CString, String> {
    CString::new(path.as_os_str().as_bytes()).map_err(|_| "sandbox path contains NUL".to_owned())
}

fn c_string(value: &str) -> CString {
    CString::new(value).unwrap_or_default()
}

fn read_oom_kills(path: &Path) -> io::Result<u64> {
    let events = fs::read_to_string(path)?;
    for line in events.lines() {
        if let Some(value) = line.strip_prefix("oom_kill ") {
            return value.trim().parse().map_err(|_| {
                io::Error::new(io::ErrorKind::InvalidData, "invalid oom_kill counter")
            });
        }
    }
    Err(io::Error::new(
        io::ErrorKind::InvalidData,
        "missing oom_kill counter",
    ))
}

/// Summary: reports whether this process is running with effective root identity.
/// 报告当前进程是否具有 root 有效身份。
pub(crate) fn is_effective_root() -> bool {
    // NOTE: effective identity is checked before normal Agent configuration or journal access. 在普通 Agent 读取配置或访问 journal 前检查有效身份。
    unsafe { libc::geteuid() == 0 }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn launch() -> ExecutorLaunch {
        ExecutorLaunch {
            name: "fake/../executor".to_owned(),
            program: PathBuf::from("/usr/bin/true"),
            args: vec!["literal argument".to_owned()],
            verbs: vec!["svc.stop".to_owned()],
        }
    }

    #[test]
    fn m0_sandbox_when_extension_scaffolds_exist_preserves_literal_arguments() {
        let (command, observation) = M0Sandbox
            .prepare(&launch(), &SandboxConfig::default())
            .expect("sandbox command");
        let arguments: Vec<&str> = command
            .get_args()
            .map(|argument| argument.to_str().expect("UTF-8 argument"))
            .collect();
        assert_eq!(arguments[0], "--non-interactive");
        assert!(arguments.contains(&"literal argument"));
        assert!(!arguments.contains(&"fake/../executor"));
        assert!(!observation.path.to_string_lossy().contains(".."));
    }

    #[test]
    fn hardening_sandboxes_when_called_return_unimplemented_without_preparing_io() {
        let config = SandboxConfig::default();
        assert_eq!(
            SeccompSandbox.prepare(&launch(), &config).err().as_deref(),
            Some("seccomp sandbox is unimplemented")
        );
        assert_eq!(
            LandlockSandbox.prepare(&launch(), &config).err().as_deref(),
            Some("Landlock sandbox is unimplemented")
        );
    }

    #[test]
    fn helper_request_when_option_is_unknown_or_duplicated_rejects() {
        for arguments in [
            vec![OsString::from("--unknown"), OsString::from("value")],
            vec![
                OsString::from("--memory-max"),
                OsString::from("1"),
                OsString::from("--memory-max"),
                OsString::from("2"),
            ],
        ] {
            assert!(HelperRequest::parse(arguments).is_err());
        }
    }

    #[test]
    fn helper_path_when_relative_or_traversing_rejects() {
        for path in [
            Path::new("relative"),
            Path::new("/tmp/../escape"),
            Path::new("/"),
        ] {
            assert!(validate_absolute_normal_path(path).is_err());
        }
        assert!(validate_absolute_normal_path(Path::new("/var/lib/fouettes/executor")).is_ok());
    }
}
