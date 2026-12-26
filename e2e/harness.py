"""Isolated process orchestration for real CLI and wire-level scenarios.
用于真实 CLI 与线上字节场景的隔离进程编排。
"""

from __future__ import annotations

import grp
import json
import os
import pwd
import re
import select
import shlex
import shutil
import signal
import sqlite3
import stat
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
    is_expected_exit: bool = False

    @property
    def group_id(self) -> int:
        """Return the process-group identifier fixed at launch.
        返回启动时固定的进程组标识。
        """

        return self.process.pid


class McpClient:
    """Drive one managed newline-delimited MCP stdio process synchronously.
    同步驱动一个受管的换行分隔 MCP stdio 进程。
    """

    def __init__(self, managed: ManagedProcess) -> None:
        self._managed = managed
        self._next_id = 1

    def call(self, method: str, params: dict | None = None) -> dict:
        """Return one successful JSON-RPC result or fail with the remote error.
        返回一个成功的 JSON-RPC result，或携带远端错误失败。
        """

        response = self.call_raw(method, params)
        if "error" in response or "result" not in response:
            raise HarnessError(f"MCP call failed: {method}: {response}")
        return response["result"]

    def call_raw(self, method: str, params: dict | None = None) -> dict:
        """Return one complete response, including expected protocol rejections.
        返回一个完整响应，包括预期中的协议拒绝。
        """

        process = self._managed.process
        if process.stdin is None or process.stdout is None:
            raise HarnessError("MCP process has no interactive pipes")
        identifier = self._next_id
        self._next_id += 1
        request = {
            "jsonrpc": "2.0",
            "id": identifier,
            "method": method,
            "params": params or {},
        }
        try:
            process.stdin.write(
                json.dumps(request, separators=(",", ":")).encode("utf-8") + b"\n"
            )
            process.stdin.flush()
            ready, _, _ = select.select([process.stdout], [], [], 10)
        except (BrokenPipeError, OSError) as error:
            raise HarnessError(f"MCP transport failed: {method}: {error}") from error
        if not ready:
            raise HarnessError(f"MCP call timed out: {method}")
        line = process.stdout.readline()
        if not line:
            raise HarnessError(
                f"MCP bridge exited during {method} with status {process.poll()}"
            )
        try:
            response = json.loads(line)
        except (UnicodeDecodeError, json.JSONDecodeError) as error:
            raise HarnessError(f"MCP returned invalid JSON: {line!r}") from error
        if not isinstance(response, dict) or response.get("id") != identifier:
            raise HarnessError(f"MCP response identifier mismatch: {response}")
        return response

    def tool(self, name: str, arguments: dict, *, tasks: bool = False) -> dict:
        """Call one of the four fixed tools and require a successful result.
        调用四个固定工具之一并要求成功结果。
        """

        return self.call("tools/call", self._tool_params(name, arguments, tasks))

    def tool_raw(self, name: str, arguments: dict, *, tasks: bool = False) -> dict:
        """Call one fixed tool while preserving an expected error response.
        调用一个固定工具，同时保留预期错误响应。
        """

        return self.call_raw("tools/call", self._tool_params(name, arguments, tasks))

    @staticmethod
    def _tool_params(name: str, arguments: dict, tasks: bool) -> dict:
        params = {"name": name, "arguments": arguments}
        if tasks:
            params["_meta"] = {
                "io.modelcontextprotocol/clientCapabilities": {
                    "extensions": {"io.modelcontextprotocol/tasks": {}}
                }
            }
        return params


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

    def __init__(self, node_name: str = "web") -> None:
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
        self.sample_root = self.work_root / EXECUTOR_COMPONENT
        self.sample_root.mkdir(mode=0o755)
        self.cgroup_root = (
            Path("/sys/fs/cgroup") / f"fouettes-e2e-{self.root.name.rsplit('-', 1)[-1]}"
        )
        self.database_path = self.sample_root / "db.sqlite3"
        self.hub_database_path = self.hub_dir / "hub.db"
        self.agent_journal_path = self.agent_dir / "agent.db"
        self.executor_invocation_path = self.sample_root / "executor-invocations.log"
        self.hub_process: ManagedProcess | None = None
        self.agent_process: ManagedProcess | None = None
        self.web_process: ManagedProcess | None = None
        self.mcp_process: ManagedProcess | None = None
        self.ninep_port: int | None = None
        self.intent_port: int | None = None
        self.sample_web_port: int | None = None
        self._processes: list[ManagedProcess] = []
        self._goal_sequence = 0
        self._closed = False
        self._disposed = False
        self._agent_paused = False
        self._issue_certificates()
        self._seed_sample_web_baseline()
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

    def start_hub(
        self,
        *,
        configure_playbook: bool = True,
        playbook_path: Path | None = None,
    ) -> None:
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
        selected_playbook = playbook_path
        if selected_playbook is None and configure_playbook:
            selected_playbook = ROOT / "examples" / "playbook.json"
        if selected_playbook is not None:
            environment["FOUETTES_HUB_PLAYBOOK_PATH"] = str(selected_playbook)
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

    def start_agent(
        self,
        *,
        invoke_delay_ms: int = 0,
        executor_max_restarts: int = 0,
        crash_after: str | None = None,
    ) -> list[dict[str, object]]:
        """Start a demoted real Agent and its sandboxed Gleam Executor.
        启动降权真实 Agent 及其沙箱化 Gleam Executor。
        Returns: the six verb rows observed through `fouettes verbs list --json`.
        返回通过 `fouettes verbs list --json` 观测到的六条动词记录。
        Errors: requires the prepared fixed helper policy and a privileged orchestrator.
        需要已准备的固定 helper 策略与特权编排器。
        """

        if self.agent_process is not None:
            raise HarnessError("Agent is already started")
        if invoke_delay_ms < 0 or executor_max_restarts < 0:
            raise HarnessError(
                "Executor delays and restart budgets must be nonnegative"
            )
        if crash_after is not None and crash_after not in {
            "received",
            "before-image",
            "executed",
            "result",
            "uncertain",
        }:
            raise HarnessError("unknown Agent crash point")
        if self.intent_port is None:
            raise HarnessError("Hub must start before Agent")
        if os.geteuid() != 0:
            raise HarnessError(
                "sandbox process orchestration requires a privileged test runner"
            )
        account = pwd.getpwnam("fouettes-agent")
        group = grp.getgrnam("fouettes-agent")
        executor_account = pwd.getpwnam("fouettes-exec")
        executor_group = grp.getgrnam("fouettes-exec")
        setpriv = shutil.which("setpriv")
        sudo = shutil.which("sudo")
        if setpriv is None or sudo is None:
            raise HarnessError(
                "setpriv and sudo are required for demoted Agent startup"
            )
        agent_pki = self.agent_dir / "pki"
        agent_pki.mkdir(mode=0o700, exist_ok=True)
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
        ):
            os.chown(path, account.pw_uid, group.gr_gid)
        sample_root = self.sample_root
        self._prepare_sample_tree(executor_account, executor_group)
        self._prepare_snapshot_tree(account, group)
        executor_program = ROOT / "executors" / "gleam-ref" / "fouettes_gleam_ref"
        if not executor_program.is_file():
            raise HarnessError("Gleam Executor escript has not been exported")
        tool_dir = self.root / "executor-tools"
        tool_dir.mkdir(mode=0o755, exist_ok=True)
        staged_program = tool_dir / "fouettes_gleam_ref"
        staged_runtime = tool_dir / "sample_runtime.py"
        staged_server = tool_dir / "web_server.py"
        for source, destination in (
            (executor_program, staged_program),
            (ROOT / "examples" / "web_server.py", staged_server),
        ):
            shutil.copyfile(source, destination)
        staged_program.chmod(0o755)
        staged_server.chmod(0o644)
        runtime_source = (ROOT / "examples" / "sample_runtime.py").read_text(
            encoding="utf-8"
        )
        counting = (
            "import sys\n"
            f"with open({str(self.executor_invocation_path)!r}, 'a', "
            "encoding='utf-8') as stream:\n"
            "    stream.write((sys.argv[1] if len(sys.argv) > 1 else '') + '\\n')\n"
        )
        staged_runtime.write_text(counting + runtime_source, encoding="utf-8")
        staged_runtime.chmod(0o644)
        self.executor_invocation_path.touch(mode=0o600, exist_ok=True)
        os.chown(
            self.executor_invocation_path,
            executor_account.pw_uid,
            executor_group.gr_gid,
        )
        self.executor_invocation_path.chmod(0o600)
        verb_list = ",".join(SAMPLE_VERBS)
        executor_args = [
            "--executor",
            EXECUTOR_NAME,
            "--verbs",
            verb_list,
            "--sample-root",
            str(sample_root),
            "--sample-runtime",
            str(staged_runtime),
            "--sample-server",
            str(staged_server),
            "--health-interval-ms",
            "50",
        ]
        if invoke_delay_ms > 0:
            executor_args.extend(["--invoke-delay-ms", str(invoke_delay_ms)])
        launch = {
            "name": EXECUTOR_NAME,
            "program": str(staged_program),
            "args": executor_args,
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
                "FOUETTES_AGENT_EXECUTOR_MAX_RESTARTS": str(executor_max_restarts),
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
        if crash_after is not None:
            environment["FOUETTES_AGENT_TEST_CRASH_AFTER"] = crash_after
        command = [
            setpriv,
            f"--reuid={account.pw_uid}",
            f"--regid={group.gr_gid}",
            f"--groups={executor_group.gr_gid}",
            "--",
            str(ROOT / "target" / "e2e" / "fouettes-agent"),
        ]
        agent_log_path = self.log_dir / "agent.log"
        agent_log_offset = (
            agent_log_path.stat().st_size if agent_log_path.exists() else 0
        )
        self.agent_process = self._start_process("agent", command, ROOT, environment)
        deadline = time.monotonic() + STARTUP_TIMEOUT_SECONDS
        while time.monotonic() < deadline:
            self._require_running()
            agent_log = self._read_log_since(
                self.agent_process.log_path, agent_log_offset
            )
            if all(
                marker in agent_log
                for marker in (
                    "agent.executor.registered",
                    "agent.journal.recovery.scanned",
                    "agent.lease.granted",
                )
            ):
                rows = self.wait_for_sample_verbs()
                self._share_sample_data(account, executor_group)
                return rows
            if (
                "agent.executor.restart.exhausted" in agent_log
                or "agent.executor.restart.policy_failed" in agent_log
            ):
                raise HarnessError(
                    f"Gleam Executor startup failed:\n{self.log_summary()}"
                )
            time.sleep(0.05)
        raise HarnessError(f"Gleam Executor did not register:\n{self.log_summary()}")

    def wait_for_agent_crash(self) -> None:
        """Wait for the injected SIGKILL and exclude only that exit from liveness checks.
        等待注入的 SIGKILL，并仅将此次退出排除在存活检查之外。
        Errors: any exit other than SIGKILL fails the crash-injection contract.
        任何非 SIGKILL 退出均违反崩溃注入契约。
        """

        managed = self.agent_process
        if managed is None:
            raise HarnessError("Agent is not running")
        try:
            status = managed.process.wait(timeout=STARTUP_TIMEOUT_SECONDS)
        except subprocess.TimeoutExpired as error:
            raise HarnessError(
                "Agent did not reach the configured crash point"
            ) from error
        if status != -signal.SIGKILL:
            raise HarnessError(f"Agent exited with status {status}, expected SIGKILL")
        managed.is_expected_exit = True
        self.agent_process = None

    def kill_agent(self) -> None:
        """Kill the current Agent with SIGKILL for an additional cache-only recovery.
        以 SIGKILL 终止当前 Agent，以额外验证仅读取缓存的恢复。
        """

        if self.agent_process is None:
            raise HarnessError("Agent is not running")
        os.kill(self.agent_process.process.pid, signal.SIGKILL)
        self.wait_for_agent_crash()

    def restart_agent(self) -> list[dict[str, object]]:
        """Drain the old sandbox and restart without clearing journal or invocation counts.
        清理旧沙箱并重启，保留 journal 与调用计数。
        """

        if self.agent_process is not None or not self.agent_journal_path.is_file():
            raise HarnessError("Agent cannot be restarted in its current state")
        self._cleanup_executor_cgroup()
        return self.start_agent()

    def execution_count(self, command: str) -> int:
        """Return the number of started wrapper entries for one fixed runtime command.
        返回一个固定 runtime 命令已写入包装器启动日志的次数。
        """

        try:
            invocations = self.executor_invocation_path.read_text(
                encoding="utf-8"
            ).splitlines()
        except FileNotFoundError:
            return 0
        return invocations.count(command)

    def agent_journal_entry(self, idempotency_key: str) -> dict[str, object]:
        """Read one Agent-local durable row without inspecting the Hub store.
        读取一条 Agent 本地持久行，不检查 Hub 内部存储。
        """

        connection = sqlite3.connect(
            f"{self.agent_journal_path.as_uri()}?mode=ro", uri=True, timeout=5
        )
        try:
            row = connection.execute(
                "SELECT state, before_image, result, uncertain_reason FROM journal "
                "WHERE idempotency_key = ?",
                (idempotency_key,),
            ).fetchone()
        finally:
            connection.close()
        if row is None:
            raise HarnessError("Agent journal entry is missing")
        return {
            "state": row[0],
            "before_image": row[1],
            "result": row[2],
            "uncertain_reason": row[3],
        }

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

    def write_playbook(self, action_count: int) -> Path:
        """Create one server-local deterministic plan with repeatable sample actions.
        为服务端本地计划生成可重复的确定性示例动作。
        """

        if action_count <= 0:
            raise HarnessError("budget playbook requires at least one action")
        source = json.loads((ROOT / "examples" / "playbook.json").read_text())
        action = source["plans"][0]["actions"][0]
        path = self.root / "budget-playbook.json"
        path.write_text(
            json.dumps(
                {
                    "plans": [
                        {
                            "goal": "deploy",
                            "service": self.node_name,
                            "actions": [action] * action_count,
                        }
                    ]
                }
            ),
            encoding="utf-8",
        )
        return path

    def start_mcp_bridge(self) -> McpClient:
        """Start one managed MCP stdio bridge with the operations certificate.
        使用运维证书启动一个受管 MCP stdio 桥。
        Returns: a synchronous client whose process shares harness logs and cleanup.
        返回一个同步客户端，其进程共享 harness 日志与清理。
        """

        if self.ninep_port is None:
            raise HarnessError("MCP bridge requires a running Hub")
        if self.mcp_process is not None:
            raise HarnessError("MCP bridge is already started")
        cert, key = self.certificate("operations-key")
        environment = self._base_environment()
        environment.update(
            {
                "FOUETTES_BRIDGE_HUB_ADDR": f"localhost:{self.ninep_port}",
                "FOUETTES_BRIDGE_TLS_CA_CERT": str(self.pki_dir / "ca-cert.pem"),
                "FOUETTES_BRIDGE_TLS_CERT": str(cert),
                "FOUETTES_BRIDGE_TLS_KEY": str(key),
                "FOUETTES_BRIDGE_TASK_POLL_INTERVAL_MS": "20",
                "FOUETTES_BRIDGE_IO_TIMEOUT_MS": "2000",
            }
        )
        self.mcp_process = self._start_process(
            "mcp-bridge",
            [str(ROOT / "target" / "debug" / "fouettes-mcp-bridge")],
            ROOT,
            environment,
            interactive=True,
        )
        return McpClient(self.mcp_process)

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
                "FOUETTES_HUB_DB_PATH": str(self.hub_database_path),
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

    def submit_goal(
        self,
        goal_kind: str = "deploy",
        probe_duration: str | None = "1s",
        deadline: str = "10m",
        budget: dict[str, int | str] | None = None,
        certificate: str = "operations",
    ) -> str:
        """Submit one real M0 manifest through the human CLI.
        通过人员 CLI 提交一个真实 M0 manifest。
        Returns: the accepted canonical Goal identifier.
        返回已受理的规范 Goal 标识。
        """
        self._goal_sequence += 1
        manifest = self.root / f"goal-{self._goal_sequence}.yaml"
        limits: dict[str, int | str] = {"deadline": deadline}
        if budget is not None:
            limits.update(budget)
        encoded_limits = ", ".join(f"{key}: {value}" for key, value in limits.items())
        success = (
            "success: []"
            if probe_duration is None
            else f"success: [ {{ probe: svc/{self.node_name}.healthy, duration: {probe_duration} }} ]"
        )
        manifest.write_text(
            f"goal: {goal_kind}\n"
            f"target: {{ svc: {self.node_name}, nodes: {{ selector: {{}} }} }}\n"
            f"budget: {{ {encoded_limits} }}\n"
            f"{success}\n"
            "rollback: { scope: failed-stage, approval: human-if-data-written }\n",
            encoding="utf-8",
        )
        result = self.run_cli(
            "goal",
            "submit",
            str(manifest),
            "--json",
            certificate=certificate,
            timeout=20,
        )
        if result.returncode != 0:
            raise HarnessError(
                f"Goal submission failed: {result.stdout}{result.stderr}\n{self.log_summary()}"
            )
        return json.loads(result.stdout)["goal_id"]

    def goal_show(self, goal_id: str) -> dict[str, object]:
        """Read the complete durable Goal chain through the official CLI.
        通过官方 CLI 读取完整持久 Goal 链。
        """
        result = self.run_cli("goal", "show", goal_id, "--json", timeout=20)
        if result.returncode != 0:
            raise HarnessError(
                f"Goal report failed: {result.stdout}{result.stderr}\n{self.log_summary()}"
            )
        return json.loads(result.stdout)

    def wait_for_goal(
        self, goal_id: str, status: str, timeout: float = 90
    ) -> dict[str, object]:
        """Wait for one terminal or approval state without reading Hub internals.
        不读取 Hub 内部状态，等待一个终态或批准状态。
        """
        return self.wait_for_goal_report(
            goal_id, lambda report: report["status"] == status, timeout
        )

    def wait_for_successful_probe(
        self, goal_id: str, timeout: float = 30
    ) -> dict[str, object]:
        """Wait until a real registered probe has a persisted successful result.
        等待真实注册 probe 具有持久成功结果。
        """

        def has_success(report: dict[str, object]) -> bool:
            return any(
                intent["role"] == "probe"
                and (intent.get("outcome") or {}).get("status") == "result"
                for intent in report["intents"]
            )

        return self.wait_for_goal_report(goal_id, has_success, timeout)

    def wait_for_goal_report(self, goal_id: str, predicate, timeout: float):
        """Poll public Goal reports until a condition or timeout is reached.
        轮询公开 Goal 报告，直至条件满足或超时。
        """
        deadline = time.monotonic() + timeout
        latest = None
        while time.monotonic() < deadline:
            self._require_running()
            latest = self.goal_show(goal_id)
            if predicate(latest):
                return latest
            time.sleep(0.05)
        raise HarnessError(
            f"Goal condition did not arrive: {goal_id}\n{json.dumps(latest, indent=2)}\n"
            f"{self.log_summary()}"
        )

    def wait_for_action_steps(self, goal_id: str, steps: int) -> dict[str, object]:
        """Wait for a planner step boundary through the public Goal budget report.
        通过公开 Goal 预算报告等待 planner 步数边界。
        """

        return self.wait_for_goal_report(
            goal_id,
            lambda report: report["budget"]["actions_settled"] >= steps,
            30,
        )

    def pause_agent(self) -> None:
        """Stop only the Agent process so queued Executor work cannot overtake a check.
        仅暂停 Agent 进程，防止排队 Executor 工作越过检查点。
        """

        if self.agent_process is None or self._agent_paused:
            raise HarnessError("Agent is not running and unpaused")
        os.kill(self.agent_process.process.pid, signal.SIGSTOP)
        deadline = time.monotonic() + STOP_TIMEOUT_SECONDS
        stat_path = Path(f"/proc/{self.agent_process.process.pid}/stat")
        while time.monotonic() < deadline:
            fields = stat_path.read_bytes().rsplit(b") ", 1)[1].split()
            if fields[0] in {b"T", b"t"}:
                self._agent_paused = True
                return
            time.sleep(0.01)
        raise HarnessError("Agent did not enter the stopped state")

    def resume_agent(self) -> None:
        """Resume a paused Agent and allow already-journalled compensation to finish.
        恢复已暂停 Agent，使已落 journal 的补偿完成。
        """

        if self.agent_process is None or not self._agent_paused:
            return
        try:
            os.kill(self.agent_process.process.pid, signal.SIGCONT)
        except ProcessLookupError:
            pass
        self._agent_paused = False

    def request_replan(self, goal_id: str) -> None:
        """Invoke the Hub-internal planner boundary through the local E2E driver.
        通过本地 E2E 驱动调用 Hub 内部 planner 边界。
        """

        command = [
            shutil.which("escript") or "escript",
            str(ROOT / "e2e" / "replan_driver.escript"),
            str(ROOT),
            str(self.hub_database_path),
            goal_id,
        ]
        try:
            result = subprocess.run(
                command,
                cwd=ROOT,
                env=self._base_environment(),
                capture_output=True,
                text=True,
                timeout=15,
                check=False,
            )
        except subprocess.TimeoutExpired as error:
            raise HarnessError("internal replan driver timed out") from error
        self._append_command_log(
            command,
            f"exit={result.returncode}\nstdout:\n{result.stdout}\nstderr:\n{result.stderr}",
        )
        if result.returncode != 0:
            raise HarnessError(f"internal replan driver failed: {result.stderr}")

    def approve_rollback(self, goal_id: str) -> None:
        """Approve exactly the visible pending gate with the operations certificate.
        使用运维证书批准当前可见的待处理闸门。
        """
        result = self.run_cli("goal", "approve-rollback", goal_id, "--json", timeout=20)
        if result.returncode != 0:
            raise HarnessError(
                f"rollback approval failed: {result.stdout}{result.stderr}\n{self.log_summary()}"
            )

    def kill_sample_web(self) -> None:
        """Kill only the validated deployed Web process through a pinned pidfd.
        仅通过固定 pidfd 杀死经过校验的部署 Web 进程。
        """
        state_path = self.sample_root / "runtime" / "web.json"
        state = json.loads(state_path.read_text(encoding="utf-8"))
        pid = state["pid"]
        if not isinstance(pid, int) or pid <= 0:
            raise HarnessError("sample runtime published an invalid process identifier")
        try:
            pidfd = os.pidfd_open(pid)
        except OSError as error:
            raise HarnessError(
                "sample Web process identifier cannot be pinned"
            ) from error
        try:
            command = Path(f"/proc/{pid}/cmdline").read_bytes().split(b"\0")
            status = Path(f"/proc/{pid}/status").read_text(encoding="utf-8")
            process_stat = Path(f"/proc/{pid}/stat").read_bytes()
            fields = process_stat.rsplit(b") ", 1)[1].split()
            cgroup_processes = (
                (self.cgroup_root / EXECUTOR_COMPONENT / "cgroup.procs")
                .read_text(encoding="utf-8")
                .split()
            )
            uid_line = next(
                line for line in status.splitlines() if line.startswith("Uid:")
            )
            actual_uid = int(uid_line.split()[1])
            expected_server = os.fsencode(
                self.root / "executor-tools" / "web_server.py"
            )
            expected_state = os.fsencode(state_path)
            expected_uid = pwd.getpwnam("fouettes-exec").pw_uid
            if (
                expected_server not in command
                or expected_state not in command
                or actual_uid != expected_uid
                or int(fields[2]) != pid
                or int(fields[3]) != pid
                or str(pid) not in cgroup_processes
            ):
                raise HarnessError("sample Web process failed ownership validation")
            signal.pidfd_send_signal(pidfd, signal.SIGKILL)
            poller = select.poll()
            poller.register(pidfd, select.POLLIN)
            if not poller.poll(STOP_TIMEOUT_SECONDS * 1000):
                raise HarnessError("deployed Web process did not die after SIGKILL")
        except (OSError, ValueError, IndexError, StopIteration) as error:
            raise HarnessError("sample Web process validation failed") from error
        finally:
            os.close(pidfd)

    def simulate_human_database_write(self) -> None:
        """Modify the database as the demoted fixture identity outside registered verbs.
        以降权 fixture 身份在注册动词之外修改数据库。
        """
        account = pwd.getpwnam("fouettes-exec")
        group = grp.getgrnam("fouettes-exec")
        program = (
            "import os,sqlite3,sys\n"
            "os.umask(0o007)\n"
            "with sqlite3.connect(sys.argv[1], timeout=5) as connection:\n"
            "    connection.execute('DROP TABLE items')\n"
            "    connection.execute('CREATE TABLE human_write(value BLOB NOT NULL)')\n"
            "    connection.execute('INSERT INTO human_write(value) VALUES (zeroblob(262144))')\n"
            "    connection.commit()\n"
            "    result = connection.execute('PRAGMA wal_checkpoint(TRUNCATE)').fetchone()\n"
            "if result != (0, 0, 0):\n"
            "    raise SystemExit('human write checkpoint failed')\n"
        )
        # NOTE: use the system interpreter because demotion can make a virtualenv inaccessible. 使用系统解释器，因为降权后可能无法访问虚拟环境。
        command = [
            shutil.which("setpriv") or "setpriv",
            f"--reuid={account.pw_uid}",
            f"--regid={group.gr_gid}",
            "--clear-groups",
            "--",
            shutil.which("python3", path="/usr/bin:/bin") or "python3",
            "-I",
            "-c",
            program,
            str(self.database_path),
        ]
        result = subprocess.run(
            command,
            cwd=ROOT,
            env=self._base_environment(),
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        if result.returncode != 0:
            raise HarnessError(f"human database write failed: {result.stderr}")

    def sample_web_payload(self) -> dict[str, object]:
        """Read the real deployed HTTP root resource for release verification.
        读取真实部署 HTTP 根资源以验证版本。
        """
        state = json.loads(
            (self.sample_root / "runtime" / "web.json").read_text(encoding="utf-8")
        )
        with urlopen(f"http://127.0.0.1:{state['port']}/", timeout=2) as response:
            return json.loads(response.read(16_384))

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
        self.resume_agent()
        errors: list[str] = []
        groups = {process.group_id for process in self._processes}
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
            for stream in (managed.process.stdin, managed.process.stdout):
                if stream is not None:
                    stream.close()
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

        groups = {process.group_id for process in self._processes}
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

    def _seed_sample_web_baseline(self) -> None:
        release = self.sample_root / "releases" / "baseline"
        release.mkdir(parents=True, mode=0o755)
        configuration = release / "config.json"
        configuration.write_text(
            json.dumps({"message": "baseline", "port": 0, "version": "baseline"}),
            encoding="utf-8",
        )
        configuration.chmod(0o600)
        (self.sample_root / "current").symlink_to(
            Path("releases") / "baseline", target_is_directory=True
        )

    def _prepare_sample_tree(self, account, group) -> None:
        for path in (self.sample_root, *self.sample_root.rglob("*")):
            os.chown(path, account.pw_uid, group.gr_gid, follow_symlinks=False)
        self.sample_root.chmod(0o755)
        self.database_path.chmod(0o660)

    def _prepare_snapshot_tree(self, account, group) -> None:
        snapshots = self.quarantine_root / "snapshots"
        snapshots.mkdir(mode=0o700, exist_ok=True)
        os.chown(snapshots, account.pw_uid, group.gr_gid)
        snapshots.chmod(0o700)

    def _share_sample_data(self, account, executor_group) -> None:
        os.chown(self.sample_root, account.pw_uid, executor_group.gr_gid)
        self.sample_root.chmod(0o770)
        # NOTE: the Executor can replace this directory entry; never follow it with root chown. Executor 可替换此目录项；root chown 绝不跟随该路径。
        descriptor = os.open(self.database_path, os.O_RDWR | os.O_NOFOLLOW)
        try:
            opened = os.fstat(descriptor)
            if not stat.S_ISREG(opened.st_mode):
                raise HarnessError("sample database is not a regular file")
            os.fchown(descriptor, account.pw_uid, executor_group.gr_gid)
            os.fchmod(descriptor, 0o660)
            current = os.stat(self.database_path, follow_symlinks=False)
            if not stat.S_ISREG(current.st_mode) or (
                current.st_dev,
                current.st_ino,
            ) != (opened.st_dev, opened.st_ino):
                raise HarnessError("sample database changed during permission setup")
        finally:
            os.close(descriptor)

    def _create_empty_data_service(self) -> None:
        connection = sqlite3.connect(self.database_path)
        try:
            connection.execute("PRAGMA journal_mode = WAL")
            connection.execute("CREATE TABLE items(value TEXT NOT NULL) STRICT")
            connection.execute("PRAGMA wal_checkpoint(TRUNCATE)")
            connection.commit()
        finally:
            connection.close()
        self.database_path.chmod(0o600)
        for suffix in ("-wal", "-shm"):
            Path(f"{self.database_path}{suffix}").unlink(missing_ok=True)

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
        *,
        interactive: bool = False,
    ) -> ManagedProcess:
        log_path = self.log_dir / f"{name}.log"
        with log_path.open("ab") as log:
            log.write(f"$ {shlex.join(command)}\n".encode())
            log.flush()
            process = subprocess.Popen(
                command,
                cwd=cwd,
                env=environment,
                stdin=subprocess.PIPE if interactive else subprocess.DEVNULL,
                stdout=subprocess.PIPE if interactive else log,
                stderr=log,
                start_new_session=True,
                close_fds=True,
            )
        managed = ManagedProcess(name=name, process=process, log_path=log_path)
        self._processes.append(managed)
        return managed

    def _require_running(self) -> None:
        for managed in self._processes:
            status = managed.process.poll()
            if status is not None and not managed.is_expected_exit:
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

    def _read_log_since(self, path: Path, offset: int) -> str:
        try:
            with path.open("rb") as source:
                source.seek(offset)
                data = source.read(LOG_TAIL_BYTES)
            return data.decode("utf-8", errors="replace")
        except FileNotFoundError:
            return ""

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
