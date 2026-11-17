"""Isolated process orchestration for real CLI and wire-level scenarios.
用于真实 CLI 与线上字节场景的隔离进程编排。
"""

from __future__ import annotations

import grp
import json
import os
import pwd
import re
import shlex
import shutil
import signal
import sqlite3
import subprocess
import tempfile
import time
from dataclasses import dataclass
from pathlib import Path
from urllib.request import urlopen

ROOT = Path(__file__).resolve().parents[1]
SAMPLE_VERBS = (
    "svc.deploy",
    "svc.rollback-deploy",
    "svc.stop",
    "svc.start",
    "svc.healthy",
    "db.write",
)
EXECUTOR_NAME = "gleam-sample"
EXECUTOR_COMPONENT = EXECUTOR_NAME.encode("utf-8").hex()
STARTUP_TIMEOUT_SECONDS = 60
STOP_TIMEOUT_SECONDS = 5
LOG_TAIL_BYTES = 65_536
HUB_INTENT_LISTENER = re.compile(r"Intent uplink listening on 127\.0\.0\.1:(\d+)")
HUB_NINEP_LISTENER = re.compile(r"9P2000\.L listening on 127\.0\.0\.1:(\d+)")


class HarnessError(RuntimeError):
    """A process, fixture, protocol or cleanup contract failed.
    进程、fixture、协议或清理契约失败。
    """


@dataclass
class ManagedProcess:
    """One direct child and its independently owned process group.
    一个直接子进程及其独立拥有的进程组。
    """

    name: str
    process: subprocess.Popen[bytes]
    log_path: Path

    @property
    def group_id(self) -> int:
        """Return the process-group identifier fixed at launch.
        返回启动时固定的进程组标识。
        """

        return self.process.pid


class E2EEnvironment:
    """Own all state and processes for exactly one process-level test.
    拥有恰好一个进程级测试的全部状态与进程。

    Summary: creates isolated PKI, databases, sandbox paths, logs and real processes.
    创建隔离 PKI、数据库、沙箱路径、日志与真实进程。
    Invariants: runtime observations use the public CLI; no Hub internal API is exposed.
    运行观测只使用公开 CLI；不暴露 Hub 内部 API。
    Side effects: starts process groups and creates privileged per-case sandbox resources.
    启动进程组并创建特权每用例沙箱资源。
    """

    def __init__(self, node_name: str = "development-key") -> None:
        if os.name != "posix":
            raise HarnessError("process-group E2E requires a POSIX host")
        self.node_name = node_name
        self._temporary = tempfile.TemporaryDirectory(prefix="fouettes-e2e-")
        self.root = Path(self._temporary.name)
        self.root.chmod(0o711)
        self.pki_dir = self._private_directory("pki")
        self.hub_dir = self._private_directory("hub")
        self.agent_dir = self._private_directory("agent")
        self.log_dir = self._private_directory("logs")
        self.web_dir = self._private_directory("web-fixture")
        self.work_root = self.root / "work"
        self.quarantine_root = self.root / "quarantine"
        self.work_root.mkdir(mode=0o755)
        self.quarantine_root.mkdir(mode=0o755)
        self.work_root.chmod(0o755)
        self.quarantine_root.chmod(0o755)
        self.cgroup_root = (
            Path("/sys/fs/cgroup") / f"fouettes-e2e-{self.root.name.rsplit('-', 1)[-1]}"
        )
        self.database_path = self.agent_dir / "db.sqlite3"
        self.hub_database_path = self.hub_dir / "hub.db"
        self.agent_journal_path = self.agent_dir / "agent.db"
        self.hub_process: ManagedProcess | None = None
        self.agent_process: ManagedProcess | None = None
        self.web_process: ManagedProcess | None = None
        self.ninep_port: int | None = None
        self.intent_port: int | None = None
        self.sample_web_port: int | None = None
        self._processes: list[ManagedProcess] = []
        self._extra_group_ids: set[int] = set()
        self._closed = False
        self._disposed = False
        self._issue_certificates()
        self._create_empty_data_service()

    @property
    def is_closed(self) -> bool:
        """Report whether process and cgroup cleanup has completed.
        报告进程与 cgroup 清理是否已完成。
        """

        return self._closed

    def certificate(self, identity: str) -> tuple[Path, Path]:
        """Return certificate and private-key paths for one generated test identity.
        返回一个已生成测试身份的证书与私钥路径。
        """

        if identity not in {"localhost", "operations-key", self.node_name}:
            raise HarnessError(f"unknown test certificate identity: {identity}")
        return (
            self.pki_dir / f"{identity}-cert.pem",
            self.pki_dir / f"{identity}-key.pem",
        )

    def register_sample_verbs(self) -> None:
        """Register the signed sample set through the official server-side command.
        通过官方服务端命令注册已签名示例动词集。
        Side effects: creates the isolated Hub database before the Hub starts.
        在 Hub 启动前创建隔离 Hub 数据库。
        """

        environment = self._base_environment()
        environment.update(
            {
                "FOUETTES_HUB_DB_PATH": str(self.hub_database_path),
                "FOUETTES_HUB_REVIEWER_CERT_DIR": str(self.pki_dir),
                "FOUETTES_HUB_TLS_CA_CERT": str(self.pki_dir / "ca-cert.pem"),
                "FOUETTES_HUB_TLS_REVOCATIONS": str(self.pki_dir / "revoked.txt"),
                "FOUETTES_REVIEWER_PRIVATE_KEY": str(
                    self.pki_dir / "operations-key-key.pem"
                ),
            }
        )
        self._run_setup(
            "registration",
            [str(ROOT / "scripts" / "register-verbs.sh")],
            ROOT,
            environment,
            timeout=120,
        )

    def start_hub(self) -> None:
        """Start a real Hub on kernel-assigned loopback ports and await both listeners.
        在内核分配的回环端口启动真实 Hub 并等待两个监听器。
        Errors: any early process exit fails even when its status is zero.
        任何提前退出均失败，即使退出状态为零。
        """

        if self.hub_process is not None:
            raise HarnessError("Hub is already started")
        environment = self._base_environment()
        environment.update(
            {
                "FOUETTES_HUB_9P_PORT": "0",
                "FOUETTES_HUB_INTENT_PORT": "0",
                "FOUETTES_HUB_DB_PATH": str(self.hub_database_path),
                "FOUETTES_HUB_TLS_CA_CERT": str(self.pki_dir / "ca-cert.pem"),
                "FOUETTES_HUB_TLS_SERVER_CERT": str(
                    self.pki_dir / "localhost-cert.pem"
                ),
                "FOUETTES_HUB_TLS_SERVER_KEY": str(self.pki_dir / "localhost-key.pem"),
                "FOUETTES_HUB_TLS_REVOCATIONS": str(self.pki_dir / "revoked.txt"),
            }
        )
        self.hub_process = self._start_process(
            "hub", ["gleam", "run"], ROOT / "hub", environment
        )
        deadline = time.monotonic() + STARTUP_TIMEOUT_SECONDS
        while time.monotonic() < deadline:
            self._require_running()
            text = self._read_log(self.hub_process.log_path)
            intent_match = HUB_INTENT_LISTENER.search(text)
            ninep_match = HUB_NINEP_LISTENER.search(text)
            if intent_match and ninep_match:
                self.intent_port = int(intent_match.group(1))
                self.ninep_port = int(ninep_match.group(1))
                return
            time.sleep(0.05)
        raise HarnessError(f"Hub listeners did not start:\n{self.log_summary()}")

    def start_agent(self) -> list[dict[str, object]]:
        """Start a demoted real Agent and its sandboxed Gleam Executor.
        启动降权真实 Agent 及其沙箱化 Gleam Executor。
        Returns: the six verb rows observed through `fouettes verbs list --json`.
        返回通过 `fouettes verbs list --json` 观测到的六条动词记录。
        Errors: requires the prepared fixed helper policy and a privileged orchestrator.
        需要已准备的固定 helper 策略与特权编排器。
        """

        if self.agent_process is not None:
            raise HarnessError("Agent is already started")
        if self.intent_port is None:
            raise HarnessError("Hub must start before Agent")
        if os.geteuid() != 0:
            raise HarnessError(
                "sandbox process orchestration requires a privileged test runner"
            )
        account = pwd.getpwnam("fouettes-agent")
        group = grp.getgrnam("fouettes-agent")
        setpriv = shutil.which("setpriv")
        sudo = shutil.which("sudo")
        if setpriv is None or sudo is None:
            raise HarnessError(
                "setpriv and sudo are required for demoted Agent startup"
            )
        agent_pki = self.agent_dir / "pki"
        agent_pki.mkdir(mode=0o700)
        for name in (
            "ca-cert.pem",
            f"{self.node_name}-cert.pem",
            f"{self.node_name}-key.pem",
        ):
            destination = agent_pki / name
            shutil.copyfile(self.pki_dir / name, destination)
            destination.chmod(0o600)
        for path in (
            self.agent_dir,
            agent_pki,
            *agent_pki.iterdir(),
            self.database_path,
        ):
            os.chown(path, account.pw_uid, group.gr_gid)
        sample_root = self.work_root / EXECUTOR_COMPONENT
        executor_program = ROOT / "executors" / "gleam-ref" / "fouettes_gleam_ref"
        if not executor_program.is_file():
            raise HarnessError("Gleam Executor escript has not been exported")
        verb_list = ",".join(SAMPLE_VERBS)
        launch = {
            "name": EXECUTOR_NAME,
            "program": str(executor_program),
            "args": [
                "--executor",
                EXECUTOR_NAME,
                "--verbs",
                verb_list,
                "--sample-root",
                str(sample_root),
                "--sample-runtime",
                str(ROOT / "examples" / "sample_runtime.py"),
                "--sample-server",
                str(ROOT / "examples" / "web_server.py"),
                "--health-interval-ms",
                "50",
            ],
            "verbs": list(SAMPLE_VERBS),
        }
        environment = self._base_environment()
        environment.update(
            {
                "FOUETTES_AGENT_HUB_ADDR": f"localhost:{self.intent_port}",
                "FOUETTES_AGENT_TLS_CA_CERT": str(agent_pki / "ca-cert.pem"),
                "FOUETTES_AGENT_TLS_CERT": str(
                    agent_pki / f"{self.node_name}-cert.pem"
                ),
                "FOUETTES_AGENT_TLS_KEY": str(agent_pki / f"{self.node_name}-key.pem"),
                "FOUETTES_AGENT_JOURNAL_PATH": str(self.agent_journal_path),
                "FOUETTES_AGENT_SQLITE_SOURCES": json.dumps(
                    {"db": str(self.database_path)}
                ),
                "FOUETTES_AGENT_EXECUTORS": json.dumps([launch], separators=(",", ":")),
                "FOUETTES_AGENT_EXECUTOR_HANDSHAKE_TIMEOUT_MS": "10000",
                "FOUETTES_AGENT_EXECUTOR_HEALTH_TIMEOUT_MS": "2000",
                "FOUETTES_AGENT_EXECUTOR_TERMINATION_GRACE_MS": "100",
                "FOUETTES_AGENT_EXECUTOR_MAX_RESTARTS": "0",
                "FOUETTES_AGENT_LEASE_TTL_MS": "5000",
                "FOUETTES_AGENT_LEASE_RENEW_MS": "1000",
                "FOUETTES_AGENT_RECONNECT_INITIAL_MS": "50",
                "FOUETTES_AGENT_RECONNECT_MAX_MS": "200",
                "FOUETTES_AGENT_SANDBOX_CGROUP_ROOT": str(self.cgroup_root),
                "FOUETTES_AGENT_SANDBOX_WORK_ROOT": str(self.work_root),
                "FOUETTES_AGENT_SANDBOX_QUARANTINE_ROOT": str(self.quarantine_root),
                "FOUETTES_AGENT_SANDBOX_HELPER_PATH": str(
                    ROOT / "target" / "debug" / "fouettes-agent"
                ),
                "FOUETTES_AGENT_SANDBOX_SUDO_PATH": sudo,
            }
        )
        command = [
            setpriv,
            f"--reuid={account.pw_uid}",
            f"--regid={group.gr_gid}",
            "--clear-groups",
            "--",
            str(ROOT / "target" / "debug" / "fouettes-agent"),
        ]
        self.agent_process = self._start_process("agent", command, ROOT, environment)
        deadline = time.monotonic() + STARTUP_TIMEOUT_SECONDS
        while time.monotonic() < deadline:
            self._require_running()
            agent_log = self._read_log(self.agent_process.log_path)
            if "agent.executor.registered" in agent_log:
                return self.wait_for_sample_verbs()
            if (
                "agent.executor.restart.exhausted" in agent_log
                or "agent.executor.restart.policy_failed" in agent_log
            ):
                raise HarnessError(
                    f"Gleam Executor startup failed:\n{self.log_summary()}"
                )
            time.sleep(0.05)
        raise HarnessError(f"Gleam Executor did not register:\n{self.log_summary()}")

    def start_sample_web(self) -> int:
        """Start the real sample HTTP service on port zero and await its health response.
        在端口零启动真实示例 HTTP 服务并等待健康响应。
        Returns: the actual loopback port from the health-checked runtime state.
        返回经健康检查的运行状态中的实际回环端口。
        """

        if self.web_process is not None:
            raise HarnessError("sample Web service is already started")
        configuration = self.web_dir / "config.json"
        state = self.web_dir / "web.json"
        configuration.write_text(
            json.dumps({"message": "harness", "port": 0, "version": "v1"}),
            encoding="utf-8",
        )
        self.web_process = self._start_process(
            "web",
            [
                shutil.which("python3") or "python3",
                str(ROOT / "examples" / "web_server.py"),
                "--config",
                str(configuration),
                "--state",
                str(state),
            ],
            ROOT,
            self._base_environment(),
        )
        deadline = time.monotonic() + STARTUP_TIMEOUT_SECONDS
        while time.monotonic() < deadline:
            self._require_running()
            try:
                report = json.loads(state.read_text(encoding="utf-8"))
                port = report["port"]
                with urlopen(f"http://127.0.0.1:{port}/healthy", timeout=1) as response:
                    payload = json.loads(response.read(16_384))
                if response.status == 200 and payload.get("ok") is True:
                    self.sample_web_port = port
                    return port
            except (FileNotFoundError, OSError, ValueError, KeyError, TypeError):
                time.sleep(0.05)
        raise HarnessError(
            f"sample Web service did not become healthy:\n{self.log_summary()}"
        )

    def run_cli(
        self,
        *arguments: str,
        certificate: str = "operations",
        timeout: float = 15,
    ) -> subprocess.CompletedProcess[str]:
        """Run the real human CLI with one of the two per-case key classes.
        使用每用例两类密钥之一运行真实人员 CLI。
        Params: certificate selects `operations` or `development`; no key material is logged.
        certificate 选择 `operations` 或 `development`；不记录密钥材料。
        """

        if self.ninep_port is None:
            raise HarnessError("CLI requires a running Hub")
        identity = "operations-key" if certificate == "operations" else self.node_name
        if certificate not in {"operations", "development"}:
            raise HarnessError(f"unknown CLI certificate class: {certificate}")
        cert, key = self.certificate(identity)
        environment = self._base_environment()
        environment.update(
            {
                "FOUETTES_CLI_HUB_ADDR": f"localhost:{self.ninep_port}",
                "FOUETTES_CLI_TLS_CA_CERT": str(self.pki_dir / "ca-cert.pem"),
                "FOUETTES_CLI_TLS_CERT": str(cert),
                "FOUETTES_CLI_TLS_KEY": str(key),
                "FOUETTES_CLI_IO_TIMEOUT_MS": "2000",
            }
        )
        command = [str(ROOT / "target" / "debug" / "fouettes"), *arguments]
        try:
            result = subprocess.run(
                command,
                cwd=ROOT,
                env=environment,
                capture_output=True,
                text=True,
                timeout=timeout,
                check=False,
            )
        except subprocess.TimeoutExpired as error:
            self._append_command_log(
                command, f"timeout after {timeout} seconds\n{error}"
            )
            raise HarnessError(f"CLI timed out: {shlex.join(command)}") from error
        self._append_command_log(
            command,
            f"exit={result.returncode}\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}",
        )
        return result

    def wait_for_sample_verbs(self) -> list[dict[str, object]]:
        """Poll only the public CLI until all six sample verbs are visible.
        仅轮询公开 CLI，直至六个示例动词全部可见。
        """

        deadline = time.monotonic() + STARTUP_TIMEOUT_SECONDS
        last_result: subprocess.CompletedProcess[str] | None = None
        while time.monotonic() < deadline:
            self._require_running()
            result = self.run_cli("verbs", "list", "--json")
            last_result = result
            if result.returncode == 0:
                try:
                    rows = json.loads(result.stdout)["verbs"]
                    names = {row["name"] for row in rows}
                    if set(SAMPLE_VERBS).issubset(names):
                        return rows
                except (ValueError, KeyError, TypeError):
                    pass
            time.sleep(0.1)
        detail = "" if last_result is None else last_result.stdout + last_result.stderr
        raise HarnessError(
            f"sample verbs were not visible: {detail}\n{self.log_summary()}"
        )

    def close(self) -> None:
        """Terminate every owned process group and drain the Executor cgroup.
        终止全部拥有的进程组并清空 Executor cgroup。
        Invariants: idempotent; TERM precedes KILL; detached sample sessions are included.
        幂等；TERM 先于 KILL；包含分离的示例会话。
        """

        if self._closed:
            return
        self._closed = True
        errors: list[str] = []
        self._track_detached_sample_web()
        groups = {
            process.group_id for process in self._processes
        } | self._extra_group_ids
        for group_id in groups:
            self._signal_group(group_id, signal.SIGTERM)
        deadline = time.monotonic() + STOP_TIMEOUT_SECONDS
        while time.monotonic() < deadline:
            for managed in self._processes:
                managed.process.poll()
            if not any(self._group_is_alive(group_id) for group_id in groups):
                break
            time.sleep(0.05)
        for group_id in groups:
            if self._group_is_alive(group_id):
                self._signal_group(group_id, signal.SIGKILL)
        for managed in self._processes:
            try:
                managed.process.wait(timeout=STOP_TIMEOUT_SECONDS)
            except subprocess.TimeoutExpired:
                errors.append(f"{managed.name} direct child did not exit")
        if os.geteuid() == 0:
            try:
                self._cleanup_executor_cgroup()
            except HarnessError as error:
                errors.append(str(error))
        alive = sorted(
            group_id for group_id in groups if self._group_is_alive(group_id)
        )
        if alive:
            errors.append(f"residual process groups: {alive}")
        if errors:
            raise HarnessError("; ".join(errors))

    def assert_no_residual_processes(self) -> None:
        """Assert that all tracked groups contain no live or zombie members.
        断言全部跟踪进程组不含存活或僵尸成员。
        """

        groups = {
            process.group_id for process in self._processes
        } | self._extra_group_ids
        alive = sorted(
            group_id for group_id in groups if self._group_is_alive(group_id)
        )
        if alive:
            raise HarnessError(f"residual process groups: {alive}")

    def log_summary(self) -> str:
        """Render bounded per-process and command logs without environment values.
        渲染有界进程与命令日志，不包含环境变量值。
        """

        sections = []
        for path in sorted(self.log_dir.glob("*.log")):
            sections.append(f"===== {path.name} =====\n{self._read_log(path)}")
        return "\n".join(sections) or "no logs were created"

    def dispose(self) -> None:
        """Remove the isolated temporary tree after process cleanup.
        进程清理后删除隔离临时目录树。
        """

        if self._disposed:
            return
        if not self._closed:
            self.close()
        self._temporary.cleanup()
        self._disposed = True

    def _private_directory(self, name: str) -> Path:
        path = self.root / name
        path.mkdir(mode=0o700)
        return path

    @staticmethod
    def _base_environment() -> dict[str, str]:
        return {
            name: value
            for name, value in os.environ.items()
            if not name.startswith("FOUETTES_")
        }

    def _issue_certificates(self) -> None:
        binary = str(ROOT / "target" / "debug" / "fouettes-ca")
        self._run_setup(
            "pki",
            [binary, "init-ca", "--out-dir", str(self.pki_dir)],
            ROOT,
            self._base_environment(),
        )
        for identity, key_class in (
            ("localhost", "operations"),
            ("operations-key", "operations"),
            (self.node_name, "development"),
        ):
            self._run_setup(
                "pki",
                [
                    binary,
                    "issue",
                    "--ca-cert",
                    str(self.pki_dir / "ca-cert.pem"),
                    "--ca-key",
                    str(self.pki_dir / "ca-key.pem"),
                    "--identity",
                    identity,
                    "--key-class",
                    key_class,
                    "--node-class",
                    "people",
                    "--out-dir",
                    str(self.pki_dir),
                ],
                ROOT,
                self._base_environment(),
            )

    def _create_empty_data_service(self) -> None:
        with sqlite3.connect(self.database_path) as connection:
            connection.execute("PRAGMA journal_mode = WAL")
            connection.execute("CREATE TABLE items(value TEXT NOT NULL) STRICT")
        self.database_path.chmod(0o600)

    def _run_setup(
        self,
        log_name: str,
        command: list[str],
        cwd: Path,
        environment: dict[str, str],
        timeout: float = 30,
    ) -> None:
        try:
            result = subprocess.run(
                command,
                cwd=cwd,
                env=environment,
                capture_output=True,
                text=True,
                timeout=timeout,
                check=False,
            )
        except subprocess.TimeoutExpired as error:
            raise HarnessError(
                f"setup command timed out: {shlex.join(command)}"
            ) from error
        log_path = self.log_dir / f"{log_name}.log"
        with log_path.open("a", encoding="utf-8") as log:
            log.write(f"$ {shlex.join(command)}\n{result.stdout}{result.stderr}")
        if result.returncode != 0:
            raise HarnessError(
                f"setup command failed: {shlex.join(command)}\n{self.log_summary()}"
            )

    def _start_process(
        self,
        name: str,
        command: list[str],
        cwd: Path,
        environment: dict[str, str],
    ) -> ManagedProcess:
        log_path = self.log_dir / f"{name}.log"
        with log_path.open("ab") as log:
            log.write(f"$ {shlex.join(command)}\n".encode())
            log.flush()
            process = subprocess.Popen(
                command,
                cwd=cwd,
                env=environment,
                stdin=subprocess.DEVNULL,
                stdout=log,
                stderr=subprocess.STDOUT,
                start_new_session=True,
                close_fds=True,
            )
        managed = ManagedProcess(name=name, process=process, log_path=log_path)
        self._processes.append(managed)
        return managed

    def _require_running(self) -> None:
        for managed in self._processes:
            status = managed.process.poll()
            if status is not None:
                raise HarnessError(
                    f"{managed.name} exited early with status {status}:\n{self.log_summary()}"
                )

    def _append_command_log(self, command: list[str], detail: str) -> None:
        with (self.log_dir / "cli.log").open("a", encoding="utf-8") as log:
            log.write(f"$ {shlex.join(command)}\n{detail}\n")

    def _read_log(self, path: Path) -> str:
        try:
            with path.open("rb") as source:
                source.seek(0, os.SEEK_END)
                size = source.tell()
                source.seek(max(0, size - LOG_TAIL_BYTES))
                data = source.read()
            return data.decode("utf-8", errors="replace")
        except FileNotFoundError:
            return ""

    def _track_detached_sample_web(self) -> None:
        state = self.work_root / EXECUTOR_COMPONENT / "runtime" / "web.json"
        try:
            report = json.loads(state.read_text(encoding="utf-8"))
            pid = report["pid"]
            if not isinstance(pid, int) or pid <= 0:
                return
            command = Path(f"/proc/{pid}/cmdline").read_bytes().split(b"\0")
        except (FileNotFoundError, OSError, ValueError, TypeError):
            return
        expected_server = os.fsencode(ROOT / "examples" / "web_server.py")
        expected_state = os.fsencode(state)
        if expected_server in command and expected_state in command:
            self._extra_group_ids.add(pid)

    def _cleanup_executor_cgroup(self) -> None:
        helper = ROOT / "target" / "debug" / "fouettes-agent"
        command = [
            str(helper),
            "--sandbox-cleanup",
            "--cgroup-root",
            str(self.cgroup_root),
            "--executor-name",
            EXECUTOR_COMPONENT,
        ]
        try:
            result = subprocess.run(
                command, capture_output=True, text=True, timeout=15, check=False
            )
        except (OSError, subprocess.TimeoutExpired) as error:
            with (self.log_dir / "cleanup.log").open("a", encoding="utf-8") as log:
                log.write(f"$ {shlex.join(command)}\ncleanup failed: {error}\n")
            raise HarnessError(f"Executor cgroup cleanup failed: {error}") from error
        with (self.log_dir / "cleanup.log").open("a", encoding="utf-8") as log:
            log.write(
                f"$ {shlex.join(command)}\nexit={result.returncode}\n{result.stdout}{result.stderr}"
            )
        if result.returncode != 0:
            raise HarnessError("Executor cgroup cleanup helper failed")
        component = self.cgroup_root / EXECUTOR_COMPONENT
        for path in (component, self.cgroup_root):
            try:
                path.rmdir()
            except FileNotFoundError:
                pass
            except OSError as error:
                raise HarnessError(
                    f"cannot remove empty cgroup {path}: {error}"
                ) from error

    @staticmethod
    def _signal_group(group_id: int, sig: signal.Signals) -> None:
        try:
            os.killpg(group_id, sig)
        except ProcessLookupError:
            pass

    @staticmethod
    def _group_is_alive(group_id: int) -> bool:
        proc = Path("/proc")
        if proc.is_dir():
            try:
                entries = list(proc.iterdir())
            except OSError:
                entries = []
            for entry in entries:
                if not entry.name.isdigit():
                    continue
                try:
                    stat = (entry / "stat").read_bytes()
                    fields = stat.rsplit(b") ", 1)[1].split()
                    if int(fields[2]) == group_id:
                        return True
                except (OSError, IndexError, ValueError):
                    continue
            return False
        try:
            os.killpg(group_id, 0)
        except ProcessLookupError:
            return False
        except PermissionError:
            return True
        return True
