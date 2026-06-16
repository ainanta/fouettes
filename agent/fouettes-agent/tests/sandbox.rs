//! Real root-only verification of the Linux executor sandbox.
//! Linux executor 沙箱的真实 root 专用验证。

#![cfg(target_os = "linux")]

use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::sync::Mutex;

use tempfile::TempDir;

static ACCOUNT_LOCK: Mutex<()> = Mutex::new(());
const COMPONENT: &str = "66616b65";

struct ExecutorAccount {
    created: bool,
}

impl ExecutorAccount {
    fn install() -> Self {
        assert_eq!(unsafe { libc::geteuid() }, 0, "sandbox tests require root");
        let present = Command::new("getent")
            .args(["passwd", "fouettes-exec"])
            .output()
            .expect("query executor account")
            .status
            .success();
        if !present {
            let status = Command::new("useradd")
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
            assert!(status.success(), "useradd must create fouettes-exec");
        }
        Self { created: !present }
    }
}

impl Drop for ExecutorAccount {
    fn drop(&mut self) {
        if self.created {
            let _ = Command::new("userdel")
                .arg("fouettes-exec")
                .status()
                .expect("remove temporary executor account");
        }
    }
}

struct SandboxFixture {
    _account: ExecutorAccount,
    _guard: std::sync::MutexGuard<'static, ()>,
    _directories: TempDir,
    work_root: PathBuf,
    quarantine_root: PathBuf,
    cgroup_root: PathBuf,
}

impl SandboxFixture {
    fn new() -> Self {
        let guard = ACCOUNT_LOCK.lock().expect("account lock");
        let account = ExecutorAccount::install();
        let directories = TempDir::new().expect("sandbox test directories");
        fs::set_permissions(directories.path(), fs::Permissions::from_mode(0o711))
            .expect("make sandbox fixture ancestors traversable");
        Self {
            _account: account,
            _guard: guard,
            work_root: directories.path().join("work"),
            quarantine_root: directories.path().join("quarantine"),
            cgroup_root: PathBuf::from(format!(
                "/sys/fs/cgroup/fouettes-sandbox-test-{}",
                std::process::id()
            )),
            _directories: directories,
        }
    }

    fn run(&self, program: &str, args: &[&str], memory_max: u64) -> Output {
        Command::new(env!("CARGO_BIN_EXE_fouettes-agent"))
            .arg("--sandbox-helper")
            .arg("--executor-name")
            .arg(COMPONENT)
            .arg("--cgroup-root")
            .arg(&self.cgroup_root)
            .arg("--work-root")
            .arg(&self.work_root)
            .arg("--quarantine-root")
            .arg(&self.quarantine_root)
            .args([
                "--cpu-max",
                "50000 100000",
                "--memory-max",
                &memory_max.to_string(),
                "--pids-max",
                "8",
                "--",
                program,
            ])
            .args(args)
            .output()
            .expect("run sandboxed process")
    }

    fn work(&self) -> PathBuf {
        self.work_root.join(COMPONENT)
    }

    fn quarantine(&self) -> PathBuf {
        self.quarantine_root.join(COMPONENT)
    }

    fn oom_kills(&self) -> u64 {
        let events = fs::read_to_string(self.cgroup_root.join(COMPONENT).join("memory.events"))
            .expect("memory events");
        events
            .lines()
            .find_map(|line| line.strip_prefix("oom_kill "))
            .expect("oom_kill counter")
            .parse()
            .expect("numeric oom_kill counter")
    }
}

impl Drop for SandboxFixture {
    fn drop(&mut self) {
        let cgroup = self.cgroup_root.join(COMPONENT);
        if cgroup.exists() {
            fs::remove_dir(&cgroup).expect("remove executor test cgroup");
        }
        if self.cgroup_root.exists() {
            fs::remove_dir(&self.cgroup_root).expect("remove executor test cgroup root");
        }
    }
}

#[test]
#[ignore = "requires real root, cgroup v2 and a temporary fouettes-exec account"]
fn sandbox_when_root_launches_executor_drops_identity_and_applies_limits() {
    let fixture = SandboxFixture::new();
    let output = fixture.run(
        "/usr/bin/python3",
        &["-c", "import os; print(os.geteuid())"],
        64 * 1024 * 1024,
    );
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let euid = String::from_utf8(output.stdout)
        .expect("euid output")
        .trim()
        .parse::<u32>()
        .expect("numeric euid");
    assert_ne!(euid, 0);
    let cgroup = fixture.cgroup_root.join(COMPONENT);
    assert_eq!(
        fs::read_to_string(cgroup.join("cpu.max"))
            .expect("cpu.max")
            .trim(),
        "50000 100000"
    );
    assert_eq!(
        fs::read_to_string(cgroup.join("memory.max"))
            .expect("memory.max")
            .trim(),
        "67108864"
    );
    assert_eq!(
        fs::read_to_string(cgroup.join("pids.max"))
            .expect("pids.max")
            .trim(),
        "8"
    );

    let normal_agent = Command::new(env!("CARGO_BIN_EXE_fouettes-agent"))
        .output()
        .expect("start root Agent");
    assert!(
        !normal_agent.status.success(),
        "normal Agent must reject root"
    );
}

#[test]
#[ignore = "requires real root, cgroup v2 and a temporary fouettes-exec account"]
fn sandbox_when_memory_limit_is_exceeded_kills_executor_and_counts_oom() {
    let fixture = SandboxFixture::new();
    let output = fixture.run(
        "/usr/bin/python3",
        &[
            "-c",
            "import time; value = bytearray(256 * 1024 * 1024); time.sleep(5)",
        ],
        32 * 1024 * 1024,
    );
    assert!(!output.status.success(), "memory hog unexpectedly survived");
    assert!(fixture.oom_kills() > 0, "OOM kill must be observable");
}

#[test]
#[ignore = "requires real root, cgroup v2 and a temporary fouettes-exec account"]
fn sandbox_when_executor_leaves_descendants_cleanup_kills_entire_cgroup() {
    let fixture = SandboxFixture::new();
    let output = fixture.run(
        "/usr/bin/python3",
        &[
            "-c",
            "import subprocess; subprocess.Popen(['/bin/sleep', '60'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)",
        ],
        64 * 1024 * 1024,
    );
    assert!(output.status.success());
    let cgroup = fixture.cgroup_root.join(COMPONENT);
    assert!(!fs::read_to_string(cgroup.join("cgroup.procs"))
        .expect("populated cgroup")
        .trim()
        .is_empty());
    let cleanup = Command::new(env!("CARGO_BIN_EXE_fouettes-agent"))
        .arg("--sandbox-cleanup")
        .arg("--cgroup-root")
        .arg(&fixture.cgroup_root)
        .arg("--executor-name")
        .arg(COMPONENT)
        .output()
        .expect("cleanup executor cgroup");
    assert!(cleanup.status.success());
    assert!(fs::read_to_string(cgroup.join("cgroup.procs"))
        .expect("cleaned cgroup")
        .trim()
        .is_empty());
}

#[test]
#[ignore = "requires real root, cgroup v2 and a temporary fouettes-exec account"]
fn sandbox_when_executor_writes_allows_only_work_and_quarantine() {
    let fixture = SandboxFixture::new();
    let denied = fixture._directories.path().join("denied.txt");
    let temporary =
        Path::new("/tmp").join(format!("fouettes-sandbox-denied-{}", std::process::id()));
    if temporary.exists() {
        fs::remove_file(&temporary).expect("remove stale denial probe");
    }
    let script = r#"
import pathlib
import sys
pathlib.Path(sys.argv[1]).write_text('work')
pathlib.Path(sys.argv[2]).write_text('quarantine')
for target in sys.argv[3:]:
    try:
        pathlib.Path(target).write_text('denied')
    except OSError:
        pass
    else:
        raise SystemExit(23)
"#;
    let output = fixture.run(
        "/usr/bin/python3",
        &[
            "-c",
            script,
            &fixture.work().join("allowed.txt").to_string_lossy(),
            &fixture.quarantine().join("allowed.txt").to_string_lossy(),
            &denied.to_string_lossy(),
            &temporary.to_string_lossy(),
        ],
        64 * 1024 * 1024,
    );
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    assert_eq!(
        fs::read_to_string(fixture.work().join("allowed.txt")).expect("work write"),
        "work"
    );
    assert_eq!(
        fs::read_to_string(fixture.quarantine().join("allowed.txt")).expect("quarantine write"),
        "quarantine"
    );
    assert!(!denied.exists());
    assert!(!temporary.exists());
}
