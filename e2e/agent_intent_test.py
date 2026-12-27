"""Real Hub and Agent process tests over loopback TCP and mTLS.
真实 Hub 与 Agent 进程通过回环 TCP 和 mTLS 进行测试。
"""

import grp
import json
import os
import pwd
import shutil
import signal
import socket
import sqlite3
import ssl
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

from ninep_server_test import (
    FIXTURES,
    HUB,
    MIN_MSIZE,
    NO_FID,
    ROOT,
    open_tls_connection,
    read_frame,
    request,
    string,
    u16,
    u32,
    u64,
)

NODE_NAME = "development-key"
VERB_PATH = f"/svc/{NODE_NAME}/ctl/svc.stop"
FAKE_EXECUTOR = (
    ROOT / "agent" / "fouettes-agent" / "tests" / "fixtures" / "fake_executor.py"
)
CROCKFORD = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"


def cbor_length(data, offset, additional):
    if additional < 24:
        return additional, offset
    widths = {24: 1, 25: 2, 26: 4, 27: 8}
    width = widths.get(additional)
    if width is None or offset + width > len(data):
        raise ValueError("unsupported or truncated CBOR length")
    return int.from_bytes(data[offset : offset + width], "big"), offset + width


def cbor_value(data, offset=0):
    initial = data[offset]
    major, additional = initial >> 5, initial & 0x1F
    length, offset = cbor_length(data, offset + 1, additional)
    if major == 0:
        return length, offset
    if major in (2, 3):
        end = offset + length
        value = data[offset:end]
        if len(value) != length:
            raise ValueError("truncated CBOR byte or text string")
        return (value.decode("utf-8") if major == 3 else value), end
    if major == 4:
        values = []
        for _ in range(length):
            value, offset = cbor_value(data, offset)
            values.append(value)
        return values, offset
    if major == 5:
        values = {}
        for _ in range(length):
            key, offset = cbor_value(data, offset)
            value, offset = cbor_value(data, offset)
            values[key] = value
        return values, offset
    if major == 7 and additional in (20, 21):
        return additional == 21, offset
    raise ValueError(f"unsupported CBOR major type {major}")


def decode_cbor(data):
    value, offset = cbor_value(data)
    if offset != len(data):
        raise ValueError("trailing CBOR bytes")
    return value


def ulid_text(identifier):
    value = int.from_bytes(identifier, "big")
    return "".join(CROCKFORD[(value >> shift) & 0x1F] for shift in range(125, -1, -5))


class AgentIntentTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if os.environ.get("FOUETTES_SANDBOX_E2E_READY") != "1":
            raise unittest.SkipTest(
                "Agent E2E requires an installed sandbox helper; run just test-sandbox for real isolation checks"
            )
        subprocess.run(
            ["cargo", "build", "-p", "fouettes-agent", "--features", "crash-injection"],
            cwd=ROOT,
            check=True,
            capture_output=True,
            text=True,
        )
        cls.agent_binary = ROOT / "target" / "debug" / "fouettes-agent"

    def setUp(self):
        self.temp_dir = tempfile.TemporaryDirectory(prefix="fouettes-agent-e2e-")
        self.database_path = Path(self.temp_dir.name) / "hub.db"
        self.agent_database_path = Path(self.temp_dir.name) / "agent.db"
        self.hub_log_path = Path(self.temp_dir.name) / "hub.log"
        self.agent_log_path = Path(self.temp_dir.name) / "agent.log"
        with socket.socket() as ninep_probe, socket.socket() as intent_probe:
            ninep_probe.bind(("127.0.0.1", 0))
            intent_probe.bind(("127.0.0.1", 0))
            self.ninep_port = ninep_probe.getsockname()[1]
            self.intent_port = intent_probe.getsockname()[1]
        self.environment = os.environ.copy()
        self.environment.update(
            {
                "FOUETTES_HUB_9P_PORT": str(self.ninep_port),
                "FOUETTES_HUB_INTENT_PORT": str(self.intent_port),
                "FOUETTES_HUB_DB_PATH": str(self.database_path),
                "FOUETTES_HUB_TLS_CA_CERT": str(FIXTURES / "ca-cert.pem"),
                "FOUETTES_HUB_TLS_SERVER_CERT": str(FIXTURES / "localhost-cert.pem"),
                "FOUETTES_HUB_TLS_SERVER_KEY": str(FIXTURES / "localhost-key.pem"),
                "FOUETTES_HUB_TLS_REVOCATIONS": str(FIXTURES / "revoked.txt"),
                "FOUETTES_AGENT_JOURNAL_PATH": str(self.agent_database_path),
            }
        )
        self.hub = None
        self.agent = None
        self.agent_prefix = []
        self.agent_certificate_dir = FIXTURES
        self.cgroup_root = None
        self.executor_record_path = None
        if os.geteuid() == 0:
            self.prepare_demoted_agent()
        self.start_hub()

    def tearDown(self):
        self.stop_agent()
        self.stop_hub()
        self.cleanup_cgroup()
        self.temp_dir.cleanup()

    def prepare_demoted_agent(self):
        """Give the demoted Agent private state and only the fixed helper policy.
        为降权 Agent 提供私有状态，并只允许固定 helper 策略。
        """
        account = pwd.getpwnam("fouettes-agent")
        group = grp.getgrnam("fouettes-agent")
        executor_group = grp.getgrnam("fouettes-exec")
        setpriv = shutil.which("setpriv")
        sudo = shutil.which("sudo")
        if setpriv is None or sudo is None:
            raise RuntimeError("setpriv and sudo are required for Agent demotion")
        state = Path(self.temp_dir.name) / "agent-state"
        Path(self.temp_dir.name).chmod(0o711)
        work_root = Path(self.temp_dir.name) / "work"
        quarantine_root = Path(self.temp_dir.name) / "quarantine"
        for path in (work_root, quarantine_root):
            path.mkdir(mode=0o755)
            path.chmod(0o755)
        self.executor_record_path = work_root / "66616b65" / "invocations.log"
        certificates = state / "pki"
        certificates.mkdir(parents=True, mode=0o700)
        for path in (state, certificates):
            os.chown(path, account.pw_uid, group.gr_gid)
            path.chmod(0o700)
        for name in (
            "ca-cert.pem",
            f"{NODE_NAME}-cert.pem",
            f"{NODE_NAME}-key.pem",
        ):
            destination = certificates / name
            shutil.copyfile(FIXTURES / name, destination)
            destination.chmod(0o600)
            os.chown(destination, account.pw_uid, group.gr_gid)
        self.agent_certificate_dir = certificates
        self.agent_database_path = state / "agent.db"
        self.agent_log_path = state / "agent.log"
        cgroup_suffix = Path(self.temp_dir.name).name.rsplit("-", 1)[-1]
        self.cgroup_root = (
            Path("/sys/fs/cgroup") / f"fouettes-agent-intent-{cgroup_suffix}"
        )
        self.environment.update(
            {
                "FOUETTES_AGENT_JOURNAL_PATH": str(self.agent_database_path),
                "FOUETTES_AGENT_SANDBOX_CGROUP_ROOT": str(self.cgroup_root),
                "FOUETTES_AGENT_SANDBOX_WORK_ROOT": str(work_root),
                "FOUETTES_AGENT_SANDBOX_QUARANTINE_ROOT": str(quarantine_root),
                "FOUETTES_AGENT_SANDBOX_HELPER_PATH": str(self.agent_binary),
                "FOUETTES_AGENT_SANDBOX_SUDO_PATH": sudo,
            }
        )
        self.agent_prefix = [
            setpriv,
            f"--reuid={account.pw_uid}",
            f"--regid={group.gr_gid}",
            f"--groups={executor_group.gr_gid}",
            "--",
        ]

    def cleanup_executor(self):
        if self.cgroup_root is None or not self.cgroup_root.exists():
            return
        subprocess.run(
            [
                str(self.agent_binary),
                "--sandbox-cleanup",
                "--cgroup-root",
                str(self.cgroup_root),
                "--executor-name",
                "66616b65",
            ],
            check=True,
            capture_output=True,
            text=True,
        )

    def cleanup_cgroup(self):
        if self.cgroup_root is None or not self.cgroup_root.exists():
            return
        self.cleanup_executor()
        component = self.cgroup_root / "66616b65"
        if component.exists():
            component.rmdir()
        self.cgroup_root.rmdir()

    def start_hub(self):
        environment = self.environment.copy()
        with self.hub_log_path.open("ab") as log:
            self.hub = subprocess.Popen(
                ["gleam", "run"],
                cwd=HUB,
                env=environment,
                stdout=log,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
        self.wait_for(self.hub_is_ready, description="Hub listeners")

    def stop_hub(self):
        if self.hub is not None:
            self.stop_process(self.hub)
            self.hub = None
            self.wait_for(
                lambda: (
                    not port_is_open(self.ninep_port)
                    and not port_is_open(self.intent_port)
                ),
                "Hub process-group shutdown",
                check_processes=False,
            )

    def start_agent(
        self, ttl_ms=1000, renew_ms=100, crash_after=None, executor_mode="normal"
    ):
        environment = self.environment.copy()
        executor_launch = {
            "name": "fake",
            "program": "/usr/bin/python3",
            "args": [
                str(FAKE_EXECUTOR),
                executor_mode,
                str(self.executor_record_path or ""),
                "fake",
                "svc.stop",
            ],
            "verbs": ["svc.stop"],
        }
        environment.update(
            {
                "FOUETTES_AGENT_HUB_ADDR": f"localhost:{self.intent_port}",
                "FOUETTES_AGENT_TLS_CA_CERT": str(
                    self.agent_certificate_dir / "ca-cert.pem"
                ),
                "FOUETTES_AGENT_TLS_CERT": str(
                    self.agent_certificate_dir / f"{NODE_NAME}-cert.pem"
                ),
                "FOUETTES_AGENT_TLS_KEY": str(
                    self.agent_certificate_dir / f"{NODE_NAME}-key.pem"
                ),
                "FOUETTES_AGENT_LEASE_TTL_MS": str(ttl_ms),
                "FOUETTES_AGENT_LEASE_RENEW_MS": str(renew_ms),
                "FOUETTES_AGENT_RECONNECT_INITIAL_MS": "50",
                "FOUETTES_AGENT_RECONNECT_MAX_MS": "200",
                "FOUETTES_AGENT_EXECUTORS": json.dumps([executor_launch]),
                "FOUETTES_AGENT_EXECUTOR_HANDSHAKE_TIMEOUT_MS": "1000",
                "FOUETTES_AGENT_EXECUTOR_HEALTH_TIMEOUT_MS": "1000",
                "FOUETTES_AGENT_EXECUTOR_TERMINATION_GRACE_MS": "100",
                "FOUETTES_AGENT_EXECUTOR_MAX_RESTARTS": "0",
            }
        )
        if crash_after is not None:
            environment["FOUETTES_AGENT_TEST_CRASH_AFTER"] = crash_after
        with self.agent_log_path.open("ab") as log:
            self.agent = subprocess.Popen(
                [*self.agent_prefix, str(self.agent_binary)],
                cwd=ROOT,
                env=environment,
                stdout=log,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
        self.wait_for(self.node_state, description="registered node lease")

    def stop_agent(self):
        if self.agent is not None:
            self.stop_process(self.agent)
            self.agent = None

    @staticmethod
    def stop_process(process):
        try:
            os.killpg(process.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait(timeout=5)

    def hub_is_ready(self):
        try:
            with open_tls_connection(self.ninep_port):
                return True
        except OSError:
            return False

    def wait_for(self, predicate, description, check_processes=True, timeout=10):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            value = predicate()
            if value:
                return value
            if check_processes:
                for name, process in (("hub", self.hub), ("agent", self.agent)):
                    if process is not None and process.poll() is not None:
                        self.fail(
                            f"{name} exited while waiting for {description}:\n{self.logs()}"
                        )
            time.sleep(0.05)
        self.fail(f"timed out waiting for {description}:\n{self.logs()}")

    def logs(self):
        hub = self.hub_log_path.read_text(errors="replace")
        agent = self.agent_log_path.read_text(errors="replace")
        return f"HUB:\n{hub}\nAGENT:\n{agent}"

    def agent_log(self):
        return self.agent_log_path.read_text(errors="replace")

    def hub_log(self):
        return self.hub_log_path.read_text(errors="replace")

    def agent_query(self, sql, parameters=()):
        with sqlite3.connect(self.agent_database_path, timeout=5) as connection:
            return connection.execute(sql, parameters).fetchall()

    def query(self, sql, parameters=()):
        with sqlite3.connect(self.database_path, timeout=5) as connection:
            return connection.execute(sql, parameters)

    def node_state(self):
        return self.query(
            "SELECT nodes.fencing_epoch, leases.expires_at FROM nodes "
            "JOIN leases ON leases.node_name = nodes.name WHERE nodes.name = ?",
            (NODE_NAME,),
        ).fetchone()

    def node_epoch(self):
        return self.query(
            "SELECT fencing_epoch FROM nodes WHERE name = ?", (NODE_NAME,)
        ).fetchone()[0]

    def seed_verb(self, idempotent=1):
        with sqlite3.connect(self.database_path, timeout=5) as connection:
            connection.execute(
                "INSERT INTO verbs VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                (
                    "svc.stop",
                    "people",
                    "svc",
                    b"\xa0",
                    "true",
                    "svc.stop",
                    0,
                    None,
                    5000,
                    "abort",
                    idempotent,
                    b"",
                    "",
                    1,
                ),
            )

    def trigger_twrite(self):
        connection = open_tls_connection(self.ninep_port)
        self.addCleanup(connection.close)
        connection.sendall(request(100, 1, u32(MIN_MSIZE) + string("9P2000.L")))
        self.assertEqual(read_frame(connection)[0], 101)
        connection.sendall(
            request(
                104, 2, u32(7) + u32(NO_FID) + string("root") + string("/") + u32(0)
            )
        )
        self.assertEqual(read_frame(connection)[0], 105)
        names = ["svc", NODE_NAME, "ctl", "svc.stop"]
        body = (
            u32(7) + u32(8) + u16(len(names)) + b"".join(string(name) for name in names)
        )
        connection.sendall(request(110, 3, body))
        self.assertEqual(read_frame(connection)[0], 111)
        connection.sendall(request(118, 4, u32(8) + u64(0) + u32(2) + b"{}"))
        response = read_frame(connection)
        self.assertEqual(response, bytes([119]) + u16(4) + u32(2))

    def test_intent_when_twrite_is_accepted_reaches_agent_and_returns_ack_then_result(
        self,
    ):
        self.start_agent()
        self.seed_verb()
        self.trigger_twrite()
        rows = self.query(
            "SELECT intent FROM twrite_journal WHERE path = ?", (VERB_PATH,)
        ).fetchall()
        self.assertEqual(len(rows), 1)
        work_order = decode_cbor(rows[0][0])
        intent_id = ulid_text(work_order["intent_id"])
        self.assertEqual(work_order["verb"], "svc.stop")
        self.assertEqual(work_order["target"], f"/svc/{NODE_NAME}")
        self.assertEqual(work_order["fencing_token"], 2)
        self.assertTrue(work_order["idempotent"])
        self.wait_for(
            lambda: (
                intent_id in self.agent_log()
                and self.agent_log().count("agent.response.sent") >= 2
            ),
            "Agent Intent decode and two responses",
        )
        responses = [
            json.loads(line)
            for line in self.agent_log().splitlines()
            if "agent.response.sent" in line
        ]
        self.assertEqual(
            [response["fields"]["status"] for response in responses[:2]],
            ["ack", "result"],
        )
        self.assertTrue(
            all(
                intent_id in line
                for line in self.agent_log().splitlines()
                if "agent.response.sent" in line
            )
        )
        self.wait_for(
            lambda: (
                self.query(
                    "SELECT result FROM intent_responses WHERE intent_id = ?",
                    (work_order["intent_id"],),
                ).fetchone()
                is not None
            ),
            "Hub persisted terminal result",
        )
        hub_result = self.query(
            "SELECT result FROM intent_responses WHERE intent_id = ?",
            (work_order["intent_id"],),
        ).fetchone()[0]
        agent_result = self.agent_query("SELECT result FROM journal")[0][0]
        self.assertEqual(hub_result, agent_result)

    def test_executor_failure_when_reported_persists_distinct_terminal_in_agent_and_hub(
        self,
    ):
        self.start_agent(executor_mode="failure")
        self.seed_verb()
        self.trigger_twrite()
        work_order = decode_cbor(
            self.query("SELECT intent FROM twrite_journal").fetchone()[0]
        )
        self.wait_for(
            lambda: (
                '"status":"failure"' in self.agent_log()
                and "Agent response received: failure" in self.hub_log()
            ),
            "executor failure reported to Hub",
        )
        self.wait_for(
            lambda: (
                self.query(
                    "SELECT status FROM intent_responses WHERE intent_id = ?",
                    (work_order["intent_id"],),
                ).fetchone()
                == ("failure",)
            ),
            "Hub persisted failure terminal",
        )
        self.assertEqual(
            self.agent_query("SELECT state, execution_error_code FROM journal")[0],
            ("result", "executor_failure"),
            self.logs(),
        )

    def test_executor_registration_when_protocol_version_differs_reports_rejection_to_hub(
        self,
    ):
        self.start_agent(executor_mode="version_mismatch")
        self.wait_for(
            lambda: (
                "Agent executor event: executor=fake category=registration_rejected"
                in self.hub_log()
                and "Agent executor event: executor=fake category=restart_exhausted"
                in self.hub_log()
            ),
            "Hub received registration rejection and restart exhaustion",
        )
        self.assertIn("agent.executor.restart.exhausted", self.agent_log())
        self.assertIsNone(self.agent.poll())

    def test_intent_when_new_work_is_dispatched_uses_strictly_increasing_fencing_tokens(
        self,
    ):
        self.start_agent()
        self.seed_verb()
        self.trigger_twrite()
        self.wait_for(
            lambda: self.agent_log().count("agent.response.sent") >= 2,
            "first Intent result",
        )
        first = decode_cbor(
            self.query("SELECT intent FROM twrite_journal").fetchone()[0]
        )

        self.trigger_twrite()
        self.wait_for(
            lambda: (
                self.agent_log().count("agent.response.sent") >= 4
                and self.query("SELECT COUNT(*) FROM intent_responses").fetchone()[0]
                == 2
            ),
            "second Intent result returned to Hub",
        )
        rows = self.query("SELECT intent FROM twrite_journal ORDER BY rowid").fetchall()
        self.assertEqual(len(rows), 2)
        tokens = [decode_cbor(row[0])["fencing_token"] for row in rows]
        self.assertGreater(tokens[1], tokens[0])
        self.assertEqual(tokens[0], first["fencing_token"])
        self.assertEqual(self.agent_query("SELECT COUNT(*) FROM journal")[0][0], 2)
        self.assertEqual(self.agent_query("SELECT epoch FROM fencing")[0][0], tokens[1])

    def executor_invocation_count(self):
        if self.executor_record_path is not None:
            if not self.executor_record_path.exists():
                return 0
            return sum(
                line.startswith("invoke ")
                for line in self.executor_record_path.read_text(
                    encoding="utf-8"
                ).splitlines()
            )
        return self.agent_log().count('"event":"agent.executor.result"')

    def assert_crash_recovery(
        self,
        state,
        expected_response,
        final_state,
        idempotent=1,
        expected_executions=1,
    ):
        self.start_agent(crash_after=state)
        self.seed_verb(idempotent=idempotent)
        self.trigger_twrite()
        self.wait_for(
            lambda: self.agent.poll() is not None,
            f"Agent SIGKILL after {state}",
            check_processes=False,
        )
        self.assertEqual(self.agent.wait(timeout=1), -signal.SIGKILL)
        self.agent = None
        self.cleanup_executor()
        rows = self.agent_query(
            "SELECT state, before_image, result, uncertain_reason FROM journal"
        )
        self.assertEqual(len(rows), 1)
        interrupted = rows[0]
        self.assertEqual(interrupted[0], state)
        if state != "received":
            self.assertEqual(interrupted[1], b"\xa0")
        if state == "result":
            self.assertIsNotNone(interrupted[2])

        self.start_agent()
        self.wait_for(
            lambda: f"Agent response received: {expected_response}" in self.hub_log(),
            f"Hub received recovered {expected_response} after {state}",
        )
        final = self.agent_query(
            "SELECT state, before_image, result, uncertain_reason FROM journal"
        )[0]
        self.assertEqual(final[0], final_state)
        self.assertEqual(final[1], b"\xa0")
        self.assertEqual(self.executor_invocation_count(), expected_executions)
        self.assertIn("agent.journal.recovered", self.agent_log())
        if expected_response == "result":
            self.assertIsNotNone(final[2])
            self.assertIsNone(final[3])
            if state == "result":
                self.assertEqual(final[2], interrupted[2])
        else:
            self.assertIsNone(final[2])
            self.assertIsNotNone(final[3])
            severity = self.query(
                "SELECT severity FROM audit WHERE action = 'intent.uncertain'"
            ).fetchone()[0]
            self.assertEqual(severity, "emergency")
            persisted = self.query(
                "SELECT status, uncertain_reason FROM intent_responses"
            ).fetchone()
            self.assertEqual(persisted, ("uncertain", final[3]))

    def test_journal_crash_after_received_when_restarted_resumes_and_returns_result(
        self,
    ):
        self.assert_crash_recovery("received", "result", "result")

    def test_journal_crash_after_before_image_when_restarted_resumes_and_returns_result(
        self,
    ):
        self.assert_crash_recovery("before-image", "result", "result")

    def test_journal_crash_after_executed_when_idempotent_replays_and_returns_result(
        self,
    ):
        self.assert_crash_recovery(
            "executed", "result", "result", idempotent=1, expected_executions=2
        )

    def test_journal_crash_after_executed_when_non_idempotent_persists_uncertain(self):
        self.assert_crash_recovery(
            "executed", "uncertain", "uncertain", idempotent=0, expected_executions=1
        )

    def test_journal_crash_after_result_when_restarted_reports_cached_result(self):
        self.assert_crash_recovery("result", "result", "result")

    def test_agent_when_hub_restarts_reconnects_without_changing_live_epoch(self):
        self.start_agent(ttl_ms=5000, renew_ms=200)
        agent_pid = self.agent.pid
        self.assertEqual(self.node_state()[0], 1)
        established = self.agent_log().count("agent.connection.established")
        self.stop_hub()
        time.sleep(0.2)
        self.start_hub()
        self.wait_for(
            lambda: (
                self.agent_log().count("agent.connection.established") > established
            ),
            "automatic Agent reconnect",
        )
        self.assertEqual(self.agent.pid, agent_pid)
        self.wait_for(
            lambda: self.node_state(), description="renewed lease after reconnect"
        )
        self.assertEqual(self.node_state()[0], 1)

    def test_agent_disconnect_when_ttl_expires_removes_lease_and_fences_once(self):
        self.start_agent(ttl_ms=600, renew_ms=50)
        self.assertEqual(self.node_state()[0], 1)
        self.stop_agent()
        self.assertIsNotNone(
            self.node_state(), "disconnect must not delete a live lease"
        )
        self.wait_for(
            lambda: self.node_state() is None,
            "lease countdown expiry",
            check_processes=False,
        )
        self.assertEqual(self.node_epoch(), 2)
        time.sleep(0.25)
        self.assertEqual(self.node_epoch(), 2)

    def test_intent_listener_when_peer_is_untrusted_or_tls12_rejects_connection(self):
        cases = ["without-certificate", "wrong-key", "revoked-key", "tls12"]
        for case in cases:
            with self.subTest(case=case):
                assert_intent_rejected(self.intent_port, case)


def port_is_open(port):
    with socket.socket() as probe:
        probe.settimeout(0.1)
        return probe.connect_ex(("127.0.0.1", port)) == 0


def assert_intent_rejected(port, case):
    try:
        connection = open_intent_tls(port, case)
    except (ssl.SSLError, OSError):
        return
    with connection:
        connection.settimeout(2)
        try:
            body = bytes.fromhex(
                "a264747970656d6c656173655f726571756573746674746c5f6d73191388"
            )
            connection.sendall(len(body).to_bytes(4, "big") + body)
            if connection.recv(1) != b"":
                raise AssertionError("untrusted Intent peer received application data")
        except (ssl.SSLError, OSError):
            pass


def open_intent_tls(port, case):
    raw = socket.create_connection(("127.0.0.1", port), timeout=2)
    try:
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        version = ssl.TLSVersion.TLSv1_2 if case == "tls12" else ssl.TLSVersion.TLSv1_3
        context.minimum_version = version
        context.maximum_version = version
        context.load_verify_locations(cafile=FIXTURES / "ca-cert.pem")
        if case not in ("without-certificate",):
            context.load_cert_chain(
                certfile=FIXTURES / f"{case}-cert.pem",
                keyfile=FIXTURES / f"{case}-key.pem",
            )
        connection = context.wrap_socket(raw, server_hostname="localhost")
        return connection
    except Exception:
        raw.close()
        raise


if __name__ == "__main__":
    unittest.main()
