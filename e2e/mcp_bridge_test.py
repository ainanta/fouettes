"""Real Hub round-trip tests for the stateless MCP bridge.
无状态 MCP 桥对真实 Hub 的往返测试。
"""

import json
import os
from contextlib import contextmanager
from pathlib import Path
import selectors
import signal
import socket
import sqlite3
import ssl
import subprocess
import tempfile
import threading
import time
import unittest

from ninep_server_test import FIXTURES, HUB, ROOT, open_tls_connection
from agent_intent_test import decode_cbor


NODE_NAME = "development-key"
GOAL_ID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
ORIGINAL_INTENT_ID = bytes(range(16))
SIBLING_INTENT_ID = bytes(range(16, 32))
TASKS_META = {
    "io.modelcontextprotocol/clientCapabilities": {
        "extensions": {"io.modelcontextprotocol/tasks": {}}
    }
}


@contextmanager
def open_database(path):
    connection = sqlite3.connect(path, timeout=5)
    try:
        yield connection
        connection.commit()
    finally:
        connection.close()


def encode_cbor(value):
    if value is None:
        return b"\xf6"
    if isinstance(value, bool):
        return b"\xf5" if value else b"\xf4"
    if isinstance(value, int):
        if value < 0:
            raise ValueError("test encoder only needs unsigned integers")
        return cbor_head(0, value)
    if isinstance(value, bytes):
        return cbor_head(2, len(value)) + value
    if isinstance(value, str):
        encoded = value.encode("utf-8")
        return cbor_head(3, len(encoded)) + encoded
    if isinstance(value, (list, tuple)):
        return cbor_head(4, len(value)) + b"".join(encode_cbor(item) for item in value)
    if isinstance(value, dict):
        encoded = [(encode_cbor(key), encode_cbor(item)) for key, item in value.items()]
        encoded.sort(key=lambda entry: (len(entry[0]), entry[0]))
        return cbor_head(5, len(encoded)) + b"".join(
            key + item for key, item in encoded
        )
    raise TypeError(f"unsupported test CBOR value: {type(value)}")


def cbor_head(major, argument):
    if argument < 24:
        return bytes([(major << 5) | argument])
    for width, additional in ((1, 24), (2, 25), (4, 26), (8, 27)):
        if argument < 1 << (width * 8):
            return bytes([(major << 5) | additional]) + argument.to_bytes(width, "big")
    raise ValueError("CBOR argument exceeds u64")


def receive_frame(connection):
    prefix = receive_exact(connection, 4)
    size = int.from_bytes(prefix, "big")
    if not 0 < size <= 1024 * 1024:
        raise ValueError("invalid Intent frame size")
    return receive_exact(connection, size)


def receive_exact(connection, length):
    chunks = []
    while length:
        chunk = connection.recv(length)
        if not chunk:
            raise EOFError("connection closed during a frame")
        chunks.append(chunk)
        length -= len(chunk)
    return b"".join(chunks)


class FakeNode:
    """Minimal mTLS peer driving real Hub Intent response persistence.
    通过真实 Hub Intent 响应持久化驱动状态机的最小 mTLS 对端。
    """

    def __init__(self, port):
        raw = socket.create_connection(("127.0.0.1", port), timeout=2)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        context.minimum_version = ssl.TLSVersion.TLSv1_3
        context.maximum_version = ssl.TLSVersion.TLSv1_3
        context.load_verify_locations(cafile=FIXTURES / "ca-cert.pem")
        context.load_cert_chain(
            certfile=FIXTURES / f"{NODE_NAME}-cert.pem",
            keyfile=FIXTURES / f"{NODE_NAME}-key.pem",
        )
        self.connection = context.wrap_socket(raw, server_hostname="localhost")
        self.connection.settimeout(10)
        self.send_lock = threading.Lock()
        self.send({"type": "lease_request", "ttl_ms": 60_000})
        grant = decode_cbor(receive_frame(self.connection))
        assert grant["type"] == "lease_grant"
        self.running = True
        self.thread = threading.Thread(target=self.run, daemon=True)
        self.thread.start()

    def send(self, message):
        body = encode_cbor(message)
        with self.send_lock:
            self.connection.sendall(len(body).to_bytes(4, "big") + body)

    def send_response(self, response):
        self.send({"type": "intent_response", "response": encode_cbor(response)})

    def run(self):
        try:
            while self.running:
                envelope = decode_cbor(receive_frame(self.connection))
                if envelope["type"] != "intent":
                    continue
                work = decode_cbor(envelope["intent"])
                arguments = decode_cbor(work["args"])
                intent_id = work["intent_id"]
                self.send_response({"intent_id": intent_id, "status": "ack"})
                if work["verb"] == "snapshot-replace" and "approval" not in arguments:
                    self.send_response(
                        {
                            "intent_id": intent_id,
                            "status": "failure",
                            "error": {
                                "code": "human_approval_required",
                                "message": "concurrent data write detected",
                            },
                        }
                    )
                else:
                    self.send_response(
                        {
                            "intent_id": intent_id,
                            "status": "result",
                            "result": encode_cbor({"ok": True}),
                        }
                    )
        except (EOFError, OSError, ssl.SSLError):
            return

    def close(self):
        self.running = False
        self.connection.close()
        self.thread.join(timeout=2)


class McpClient:
    def __init__(self, process):
        self.process = process
        self.next_id = 1

    def call(self, method, params=None):
        identifier = self.next_id
        self.next_id += 1
        request = {
            "jsonrpc": "2.0",
            "id": identifier,
            "method": method,
            "params": params or {},
        }
        self.process.stdin.write(json.dumps(request, separators=(",", ":")) + "\n")
        self.process.stdin.flush()
        selector = selectors.DefaultSelector()
        selector.register(self.process.stdout, selectors.EVENT_READ)
        if not selector.select(timeout=10):
            raise AssertionError(f"MCP call timed out: {method}")
        line = self.process.stdout.readline()
        if not line:
            raise AssertionError(f"MCP bridge exited: {self.process.stderr.read()}")
        response = json.loads(line)
        self.assert_no_error(response)
        return response["result"]

    @staticmethod
    def assert_no_error(response):
        if "error" in response:
            raise AssertionError(response["error"])

    def tool(self, name, arguments, tasks=False):
        params = {"name": name, "arguments": arguments}
        if tasks:
            params["_meta"] = TASKS_META
        return self.call("tools/call", params)


class McpBridgeTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        subprocess.run(
            ["cargo", "build", "-p", "fouettes-mcp-bridge"],
            cwd=ROOT,
            check=True,
            stdout=subprocess.DEVNULL,
        )
        with socket.socket() as ninep_probe, socket.socket() as intent_probe:
            ninep_probe.bind(("127.0.0.1", 0))
            intent_probe.bind(("127.0.0.1", 0))
            cls.ninep_port = ninep_probe.getsockname()[1]
            cls.intent_port = intent_probe.getsockname()[1]
        cls.temp_dir = tempfile.TemporaryDirectory(prefix="fouettes-mcp-e2e-")
        cls.database_path = Path(cls.temp_dir.name) / "hub.db"
        environment = os.environ.copy()
        environment.update(
            {
                "FOUETTES_HUB_9P_PORT": str(cls.ninep_port),
                "FOUETTES_HUB_INTENT_PORT": str(cls.intent_port),
                "FOUETTES_HUB_DB_PATH": str(cls.database_path),
                "FOUETTES_HUB_TLS_CA_CERT": str(FIXTURES / "ca-cert.pem"),
                "FOUETTES_HUB_TLS_SERVER_CERT": str(FIXTURES / "localhost-cert.pem"),
                "FOUETTES_HUB_TLS_SERVER_KEY": str(FIXTURES / "localhost-key.pem"),
                "FOUETTES_HUB_TLS_REVOCATIONS": str(FIXTURES / "revoked.txt"),
            }
        )
        cls.hub = subprocess.Popen(
            ["gleam", "run"],
            cwd=HUB,
            env=environment,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            start_new_session=True,
        )
        deadline = time.monotonic() + 20
        while True:
            if cls.hub.poll() is not None:
                raise RuntimeError(f"Hub exited: {cls.hub.stdout.read()}")
            try:
                with open_tls_connection(cls.ninep_port):
                    break
            except OSError:
                if time.monotonic() >= deadline:
                    raise RuntimeError("Hub did not start")
                time.sleep(0.05)
        with open_database(cls.database_path) as connection:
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
                    1,
                    b"",
                    "",
                    1,
                ),
            )
            connection.execute(
                "INSERT INTO verbs VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                (
                    "svc.deploy",
                    "people",
                    "svc",
                    b"\xa0",
                    "true",
                    "svc.deploy",
                    0,
                    None,
                    5000,
                    "abort",
                    1,
                    b"",
                    "",
                    1,
                ),
            )
        cls.node = FakeNode(cls.intent_port)
        bridge_environment = os.environ.copy()
        bridge_environment.update(
            {
                "FOUETTES_BRIDGE_HUB_ADDR": f"localhost:{cls.ninep_port}",
                "FOUETTES_BRIDGE_TLS_CA_CERT": str(FIXTURES / "ca-cert.pem"),
                "FOUETTES_BRIDGE_TLS_CERT": str(FIXTURES / "operations-key-cert.pem"),
                "FOUETTES_BRIDGE_TLS_KEY": str(FIXTURES / "operations-key-key.pem"),
                "FOUETTES_BRIDGE_TASK_POLL_INTERVAL_MS": "20",
                "FOUETTES_BRIDGE_IO_TIMEOUT_MS": "2000",
            }
        )
        cls.bridge = subprocess.Popen(
            [str(ROOT / "target" / "debug" / "fouettes-mcp-bridge")],
            cwd=ROOT,
            env=bridge_environment,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        cls.mcp = McpClient(cls.bridge)

    @classmethod
    def tearDownClass(cls):
        if hasattr(cls, "bridge"):
            cls.bridge.terminate()
            cls.bridge.wait(timeout=5)
        if hasattr(cls, "node"):
            cls.node.close()
        os.killpg(cls.hub.pid, signal.SIGTERM)
        cls.hub.wait(timeout=5)
        cls.temp_dir.cleanup()

    def test_01_four_tools_and_cache_hints_round_trip(self):
        discovered = self.mcp.call("server/discover")
        self.assertIn(
            "io.modelcontextprotocol/tasks", discovered["capabilities"]["extensions"]
        )
        tools = self.mcp.call("tools/list")["tools"]
        self.assertEqual(
            [tool["name"] for tool in tools], ["walk", "read", "write", "stat"]
        )

        root = self.mcp.tool("walk", {"path": "/"})
        names = [entry["name"] for entry in root["structuredContent"]["entries"]]
        self.assertEqual(names, ["config", "goal", "intent", "node", "svc", "sys"])
        verbs = self.mcp.tool("walk", {"path": f"/svc/{NODE_NAME}/ctl"})
        self.assertEqual(verbs["_meta"]["ttlMs"], 30_000)
        self.assertEqual(
            [entry["name"] for entry in verbs["structuredContent"]["entries"]],
            ["svc.deploy", "svc.stop"],
        )
        status = self.mcp.tool("read", {"path": "/sys/status"})
        self.assertEqual(status["structuredContent"]["value"], "ok\n")
        self.assertEqual(status["_meta"]["ttlMs"], 0)
        stat = self.mcp.tool("stat", {"path": "/sys/status"})
        self.assertEqual(stat["structuredContent"]["mode"], 0o400)
        self.assertEqual(stat["structuredContent"]["size"], 3)

    def test_02_skill_checklist_deploy_reaches_terminal_result_without_stale_status(
        self,
    ):
        verbs = self.mcp.tool("walk", {"path": f"/svc/{NODE_NAME}/ctl"})
        listing = verbs["structuredContent"]
        deploy = next(
            entry for entry in listing["entries"] if entry["name"] == "svc.deploy"
        )
        path = f"{listing['path']}/{deploy['name']}"
        definition = self.mcp.tool("read", {"path": path})
        self.assertEqual(
            definition["structuredContent"]["value"],
            {
                "inverse": "svc.deploy",
                "preconditions": "true",
                "request_schema": {"$bytes": "a0"},
            },
        )
        self.assertEqual(definition["_meta"]["ttlMs"], 0)
        stat = self.mcp.tool("stat", {"path": path})
        self.assertEqual(stat["structuredContent"]["mode"], 0o600)
        self.assertGreater(stat["structuredContent"]["size"], 0)

        created = self.mcp.tool("write", {"path": path, "body": {}}, tasks=True)
        self.assertEqual(created["resultType"], "task")
        self.assertTrue(created["taskId"].startswith("intent:"))
        task = self.wait_for_task(created["taskId"], {"working", "completed"})
        self.assertEqual(task["result"]["structuredContent"]["value"], {"ok": True})
        repeated = self.mcp.call("tasks/get", {"taskId": created["taskId"]})
        self.assertEqual(repeated["status"], "completed")
        self.assertEqual(repeated["result"], task["result"])

    def test_03_goal_write_returns_durable_goal_handle(self):
        manifest = (
            "goal: deploy\n"
            f"target: {{ svc: {NODE_NAME}, nodes: {{ selector: {{}} }} }}\n"
            "success: []\n"
        )
        created = self.mcp.tool(
            "write", {"path": "/goal/new", "body": manifest}, tasks=True
        )
        self.assertTrue(created["taskId"].startswith("goal:"))
        goal_id = created["taskId"].removeprefix("goal:")
        status = self.mcp.tool("read", {"path": f"/goal/{goal_id}/status"})
        self.assertIn("state", status["structuredContent"]["value"])
        with open_database(self.database_path) as connection:
            connection.execute(
                "UPDATE goals SET finished_at = ?, result = ? WHERE id = ?",
                (int(time.time() * 1000), b"\xa0", goal_id),
            )
            connection.execute("DELETE FROM target_locks WHERE goal_id = ?", (goal_id,))

    def test_04_mrtr_input_required_and_accept_use_existing_approval_control(self):
        self.seed_approval_goal()
        self.node.send_response(
            {
                "intent_id": SIBLING_INTENT_ID,
                "status": "result",
                "result": encode_cbor({"ok": True}),
            }
        )
        self.wait_for_sql(
            "SELECT status FROM intent_responses WHERE intent_id = ?",
            (SIBLING_INTENT_ID,),
            "result",
        )
        self.node.send_response(
            {
                "intent_id": ORIGINAL_INTENT_ID,
                "status": "failure",
                "error": {
                    "code": "human_approval_required",
                    "message": "concurrent data write detected",
                },
            }
        )
        self.wait_for_sql(
            "SELECT status FROM goal_approvals WHERE goal_id = ?",
            (GOAL_ID,),
            "awaiting-approval",
        )
        task_id = f"goal:{GOAL_ID}"
        task = self.mcp.call("tasks/get", {"taskId": task_id})
        self.assertEqual(task["status"], "input_required")
        request = task["inputRequests"]["rollback-approval"]
        self.assertEqual(request["method"], "elicitation/create")
        self.assertIn("4000000000000", request["params"]["message"])
        intent_task_id = f"intent:{ORIGINAL_INTENT_ID.hex()}"
        intent_task = self.mcp.call("tasks/get", {"taskId": intent_task_id})
        self.assertEqual(intent_task["status"], "input_required")
        intent_request = intent_task["inputRequests"]["rollback-approval"]
        self.assertIn("4000000000000", intent_request["params"]["message"])
        sibling_task_id = f"intent:{SIBLING_INTENT_ID.hex()}"
        sibling = self.mcp.call("tasks/get", {"taskId": sibling_task_id})
        self.assertEqual(sibling["status"], "completed")
        sibling_approval = self.raw_call(
            "tasks/update",
            {
                "taskId": sibling_task_id,
                "inputResponses": {"rollback-approval": {"action": "accept"}},
            },
        )
        self.assertIn("error", sibling_approval)
        self.assertEqual(self.approval_status(), "awaiting-approval")

        declined = self.raw_call(
            "tasks/update",
            {
                "taskId": task_id,
                "inputResponses": {"rollback-approval": {"action": "decline"}},
            },
        )
        self.assertIn("error", declined)
        self.assertEqual(self.approval_status(), "awaiting-approval")
        accepted = self.mcp.call(
            "tasks/update",
            {
                "taskId": intent_task_id,
                "inputResponses": {"rollback-approval": {"action": "accept"}},
            },
        )
        self.assertEqual(accepted, {"resultType": "complete"})
        self.wait_for_sql(
            "SELECT status FROM goal_approvals WHERE goal_id = ?",
            (GOAL_ID,),
            "completed",
        )

    def test_05_unlisted_control_write_rejects_without_journal_or_budget_entries(self):
        accounting = (
            "SELECT (SELECT COUNT(*) FROM twrite_journal), "
            "(SELECT COUNT(*) FROM goal_budget_reservations)"
        )
        with open_database(self.database_path) as connection:
            before = connection.execute(accounting).fetchone()
        response = self.raw_call(
            "tools/call",
            {
                "name": "write",
                "arguments": {
                    "path": f"/svc/{NODE_NAME}/ctl/not-listed",
                    "body": {},
                },
                "_meta": TASKS_META,
            },
        )
        self.assertIn("error", response)
        with open_database(self.database_path) as connection:
            self.assertEqual(connection.execute(accounting).fetchone(), before)

    def raw_call(self, method, params):
        identifier = self.mcp.next_id
        self.mcp.next_id += 1
        self.bridge.stdin.write(
            json.dumps(
                {"jsonrpc": "2.0", "id": identifier, "method": method, "params": params}
            )
            + "\n"
        )
        self.bridge.stdin.flush()
        selector = selectors.DefaultSelector()
        selector.register(self.bridge.stdout, selectors.EVENT_READ)
        self.assertTrue(selector.select(timeout=10))
        return json.loads(self.bridge.stdout.readline())

    def wait_for_task(self, task_id, expected):
        deadline = time.monotonic() + 10
        while True:
            task = self.mcp.call("tasks/get", {"taskId": task_id})
            if task["status"] in expected:
                if task["status"] == "working" and "completed" in expected:
                    time.sleep(0.02)
                else:
                    return task
            if time.monotonic() >= deadline:
                self.fail(f"task did not reach {expected}: {task}")

    def wait_for_sql(self, sql, parameters, expected):
        deadline = time.monotonic() + 10
        while True:
            with open_database(self.database_path) as connection:
                row = connection.execute(sql, parameters).fetchone()
            if row and row[0] == expected:
                return
            if time.monotonic() >= deadline:
                with open_database(self.database_path) as connection:
                    responses = connection.execute(
                        "SELECT intent_id, goal_id, status FROM intent_responses"
                    ).fetchall()
                    goals = connection.execute(
                        "SELECT id, status FROM goals"
                    ).fetchall()
                    approvals = connection.execute(
                        "SELECT goal_id, original_intent_id, status FROM goal_approvals"
                    ).fetchall()
                os.set_blocking(self.hub.stdout.fileno(), False)
                hub_log = self.hub.stdout.read()
                self.fail(
                    f"SQL value did not reach {expected}: {row}; goals: {goals}; "
                    f"responses: {responses}; approvals: {approvals}; Hub log: {hub_log}"
                )
            time.sleep(0.02)

    def approval_status(self):
        with open_database(self.database_path) as connection:
            return connection.execute(
                "SELECT status FROM goal_approvals WHERE goal_id = ?", (GOAL_ID,)
            ).fetchone()[0]

    def seed_approval_goal(self):
        now = int(time.time() * 1000)
        work_order = {
            "intent_id": ORIGINAL_INTENT_ID,
            "goal_id": GOAL_ID,
            "fencing_token": 1,
            "idempotency_key": "mcp-e2e-original-rollback",
            "idempotent": True,
            "touches_data": False,
            "verb": "snapshot-replace",
            "target": f"/svc/{NODE_NAME}",
            "args": encode_cbor(
                {
                    "service": NODE_NAME,
                    "snapshot_id": GOAL_ID,
                    "unit": "web.service",
                }
            ),
            "deadline": 4_000_000_000_000,
            "saga": {"step": 0, "compensation": ["service-start"]},
        }
        sibling_work_order = dict(
            work_order,
            intent_id=SIBLING_INTENT_ID,
            idempotency_key="mcp-e2e-completed-sibling",
            verb="svc.stop",
            args=encode_cbor({}),
        )
        event = {
            "action": "goal.accepted",
            "detail": b"\xa0",
            "goal_id": GOAL_ID,
            "occurred_at": "2026-11-29T00:00:00.000Z",
            "sequence": 1,
            "status": "accepted",
        }
        with open_database(self.database_path) as connection:
            connection.execute(
                "INSERT INTO goals VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, NULL)",
                (
                    GOAL_ID,
                    "operations-key",
                    "deploy",
                    NODE_NAME,
                    NODE_NAME,
                    b"\xa0",
                    "0" * 64,
                    "accepted",
                    now,
                ),
            )
            connection.execute(
                "INSERT INTO target_locks VALUES (?, ?, ?)",
                (GOAL_ID, NODE_NAME, NODE_NAME),
            )
            connection.execute(
                "INSERT INTO goal_budgets (goal_id, max_actions, max_replans, deadline_ms, deadline_at, replan_cooldown, plan_commit_window, actions_reserved, actions_settled, replans_used, last_replan_step, plan_started_step) VALUES (?, 8, 2, 4000000000000, 4000000000000, 3, 5, 2, 0, 0, 0, 0)",
                (GOAL_ID,),
            )
            connection.execute(
                "INSERT INTO goal_events VALUES (?, 1, ?, ?)",
                (GOAL_ID, "2026-11-29T00:00:00.000Z", encode_cbor(event)),
            )
            connection.execute(
                "INSERT INTO twrite_journal VALUES (?, ?, ?, ?, ?, ?, ?)",
                (
                    ORIGINAL_INTENT_ID,
                    "mcp-e2e-original-rollback",
                    "operations-key",
                    f"/svc/{NODE_NAME}/ctl/snapshot-replace",
                    b"\xa0",
                    encode_cbor(work_order),
                    now,
                ),
            )
            connection.execute(
                "INSERT INTO goal_budget_reservations (intent_id, goal_id, settlement, settled_at) VALUES (?, ?, 'in_flight', NULL)",
                (ORIGINAL_INTENT_ID, GOAL_ID),
            )
            connection.execute(
                "INSERT INTO twrite_journal VALUES (?, ?, ?, ?, ?, ?, ?)",
                (
                    SIBLING_INTENT_ID,
                    "mcp-e2e-completed-sibling",
                    "operations-key",
                    f"/svc/{NODE_NAME}/ctl/svc.stop",
                    b"\xa0",
                    encode_cbor(sibling_work_order),
                    now,
                ),
            )
            connection.execute(
                "INSERT INTO goal_budget_reservations (intent_id, goal_id, settlement, settled_at) VALUES (?, ?, 'in_flight', NULL)",
                (SIBLING_INTENT_ID, GOAL_ID),
            )


if __name__ == "__main__":
    unittest.main()
