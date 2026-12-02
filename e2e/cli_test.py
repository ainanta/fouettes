"""Real Hub integration tests for the complete human CLI surface.
完整人员 CLI 命令面的真实 Hub 集成测试。
"""

import json
import os
from pathlib import Path
import signal
import socket
import subprocess
import tempfile
import time
import unittest

from ninep_server_test import FIXTURES, HUB, ROOT, open_tls_connection
from mcp_bridge_test import FakeNode, encode_cbor, open_database


NODE_NAME = "development-key"
GOAL_ID = "01ARZ3NDEKTSV4RRFFQ69G5FAV"
ORIGINAL_INTENT_ID = bytes(range(16))
SIBLING_INTENT_ID = bytes(range(16, 32))


class CliCommandTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        subprocess.run(
            ["cargo", "build", "-p", "fouettes"],
            cwd=ROOT,
            check=True,
            stdout=subprocess.DEVNULL,
        )
        cls.binary = ROOT / "target" / "debug" / "fouettes"
        with socket.socket() as ninep_probe, socket.socket() as intent_probe:
            ninep_probe.bind(("127.0.0.1", 0))
            intent_probe.bind(("127.0.0.1", 0))
            cls.ninep_port = ninep_probe.getsockname()[1]
            cls.intent_port = intent_probe.getsockname()[1]
        cls.temp_dir = tempfile.TemporaryDirectory(prefix="fouettes-cli-e2e-")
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
            for name, inverse in (
                ("svc.deploy", "svc.stop"),
                ("svc.stop", "svc.deploy"),
            ):
                connection.execute(
                    "INSERT INTO verbs VALUES (?, 'people', 'svc', ?, 'true', ?, 0, NULL, 5000, 'abort', 1, ?, '', 1)",
                    (name, b"\xa0", inverse, b""),
                )
        cls.node = FakeNode(cls.intent_port)
        cls.environment = os.environ.copy()
        cls.environment.update(
            {
                "FOUETTES_CLI_HUB_ADDR": f"localhost:{cls.ninep_port}",
                "FOUETTES_CLI_TLS_CA_CERT": str(FIXTURES / "ca-cert.pem"),
                "FOUETTES_CLI_TLS_CERT": str(FIXTURES / "operations-key-cert.pem"),
                "FOUETTES_CLI_TLS_KEY": str(FIXTURES / "operations-key-key.pem"),
                "FOUETTES_CLI_IO_TIMEOUT_MS": "2000",
                "FOUETTES_HUB_DB_PATH": str(cls.database_path),
            }
        )

    @classmethod
    def tearDownClass(cls):
        if hasattr(cls, "node"):
            cls.node.close()
        if hasattr(cls, "hub"):
            os.killpg(cls.hub.pid, signal.SIGTERM)
            cls.hub.wait(timeout=5)
        if hasattr(cls, "temp_dir"):
            cls.temp_dir.cleanup()

    @classmethod
    def run_cli(cls, arguments, environment=None):
        return subprocess.run(
            [str(cls.binary), *arguments],
            cwd=ROOT,
            env=environment or cls.environment,
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )

    def assert_success(self, result):
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(result.stderr, "")
        return result.stdout

    def assert_json_success(self, arguments):
        result = self.run_cli([*arguments, "--json"])
        return json.loads(self.assert_success(result))

    def test_01_qid_and_structured_errors_use_real_hub_test_environment(self):
        report = self.assert_json_success(["qid", "/svc/web/ctl/deploy"])
        self.assertEqual(report["canonical_path"], "/svc/web/ctl/deploy")
        self.assertEqual(report["qid"]["path"], 0xF199CC21531ECA4F)
        self.assertEqual(report["qid"]["type"], 0)
        self.assertEqual(report["qid"]["version"], 0)

        rejected = self.run_cli(["qid", "/svc//web", "--json"])
        self.assertEqual(rejected.returncode, 2)
        self.assertEqual(rejected.stdout, "")
        error = json.loads(rejected.stderr)
        self.assertEqual(error["error"]["code"], "invalid_path")
        self.assertIn("empty segment", error["error"]["message"])

    def test_02_verbs_list_and_show_round_trip_through_live_namespace(self):
        listing = self.assert_json_success(["verbs", "list"])
        self.assertEqual(
            [(row["service"], row["name"]) for row in listing["verbs"]],
            [(NODE_NAME, "svc.deploy"), (NODE_NAME, "svc.stop")],
        )
        path = f"/svc/{NODE_NAME}/ctl/svc.deploy"
        self.assertEqual(listing["verbs"][0]["path"], path)
        human = self.assert_success(self.run_cli(["verbs", "list"]))
        self.assertIn(f"{NODE_NAME}\tsvc.deploy\t{path}", human)

        shown = self.assert_json_success(["verbs", "show", NODE_NAME, "svc.deploy"])
        self.assertEqual(shown["path"], path)
        self.assertEqual(shown["mode"], 0o600)
        self.assertEqual(shown["definition"]["inverse"], "svc.stop")
        self.assertEqual(shown["definition"]["preconditions"], "true")
        self.assertEqual(shown["definition"]["request_schema"], {})
        human = self.assert_success(
            self.run_cli(["verbs", "show", NODE_NAME, "svc.deploy"])
        )
        self.assertIn("mode=0o600", human)
        self.assertIn("request_schema={}", human)

        missing = self.run_cli(["verbs", "show", NODE_NAME, "missing", "--json"])
        self.assertEqual(missing.returncode, 1)
        self.assertEqual(json.loads(missing.stderr)["error"]["code"], "path_not_found")

    def test_03_render_prompt_uses_real_registry_for_markdown_and_json(self):
        cards = self.assert_json_success(["render-prompt", "--class", "people"])
        self.assertEqual(cards["node_class"], "people")
        self.assertEqual(
            [card["verb"] for card in cards["cards"]], ["svc.deploy", "svc.stop"]
        )
        self.assertEqual(cards["cards"][0]["parameters"], {})
        self.assertEqual(cards["cards"][0]["ttlMs"], 30_000)
        markdown = self.assert_success(
            self.run_cli(["render-prompt", "--class", "people"])
        )
        self.assertTrue(markdown.startswith('# Verb cards for "people"\n'))
        self.assertIn('## "svc.deploy"', markdown)

    def test_04_goal_submit_and_show_return_acceptance_then_durable_audit(self):
        manifest = Path(self.temp_dir.name) / "goal.yaml"
        manifest.write_text(
            "goal: deploy\n"
            f"target: {{ svc: {NODE_NAME}, nodes: {{ selector: {{}} }} }}\n"
            "success: []\n",
            encoding="utf-8",
        )
        accepted = self.assert_json_success(["goal", "submit", str(manifest)])
        goal_id = accepted["goal_id"]
        self.assertEqual(len(goal_id), 26)
        self.assertEqual(accepted["path"], "/goal/new")
        self.assertIsNone(accepted["intent_id"])
        self.assertEqual(accepted["accepted_bytes"], manifest.stat().st_size)
        with open_database(self.database_path) as connection:
            stored = connection.execute(
                "SELECT id, target_service, target_node FROM goals WHERE id = ?",
                (goal_id,),
            ).fetchone()
        self.assertEqual(stored, (goal_id, NODE_NAME, NODE_NAME))

        report = self.assert_json_success(["goal", "show", goal_id])
        self.assertEqual(report["goal_id"], goal_id)
        self.assertEqual(report["spec"]["goal"], "deploy")
        self.assertEqual(report["spec"]["target"]["svc"], NODE_NAME)
        self.assertIsNotNone(report["budget"])
        self.assertIn("locks", report)
        self.assertIn("timeline", report)
        human = self.assert_success(self.run_cli(["goal", "show", goal_id]))
        self.assertIn(f"Goal {goal_id}", human)
        self.assertIn("Timeline:", human)
        with open_database(self.database_path) as connection:
            connection.execute(
                "UPDATE goals SET finished_at = ?, result = ? WHERE id = ?",
                (int(time.time() * 1000), b"\xa0", goal_id),
            )
            connection.execute("DELETE FROM target_locks WHERE goal_id = ?", (goal_id,))

    def test_05_goal_approve_rollback_requires_operations_and_uses_stale_guard(self):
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

        development = self.environment.copy()
        development.update(
            {
                "FOUETTES_CLI_TLS_CERT": str(FIXTURES / "development-key-cert.pem"),
                "FOUETTES_CLI_TLS_KEY": str(FIXTURES / "development-key-key.pem"),
            }
        )
        rejected = self.run_cli(
            ["goal", "approve-rollback", GOAL_ID, "--json"], environment=development
        )
        self.assertEqual(rejected.returncode, 1)
        self.assertEqual(rejected.stdout, "")
        self.assertEqual(
            json.loads(rejected.stderr)["error"]["code"],
            "operations_certificate_required",
        )
        self.assertEqual(self.approval_status(), "awaiting-approval")

        accepted = self.assert_json_success(["goal", "approve-rollback", GOAL_ID])
        self.assertEqual(accepted["goal_id"], GOAL_ID)
        self.assertEqual(accepted["path"], f"/goal/{GOAL_ID}/ctl/approve-rollback")
        self.assertEqual(len(accepted["intent_id"]), 32)
        self.assertNotEqual(accepted["intent_id"], ORIGINAL_INTENT_ID.hex())
        self.wait_for_sql(
            "SELECT status FROM goal_approvals WHERE goal_id = ?",
            (GOAL_ID,),
            "completed",
        )

    def test_06_help_and_shell_completions_describe_the_full_surface(self):
        for arguments in (
            ["--help"],
            ["goal", "--help"],
            ["goal", "submit", "--help"],
            ["goal", "approve-rollback", "--help"],
            ["verbs", "show", "--help"],
            ["render-prompt", "--help"],
        ):
            output = self.assert_success(self.run_cli(list(arguments)))
            self.assertIn("Usage:", output)
        for shell in ("bash", "elvish", "fish", "powershell", "zsh"):
            output = self.assert_success(self.run_cli(["completions", shell]))
            self.assertTrue(output.strip(), shell)
            self.assertIn("fouettes", output)

    def wait_for_sql(self, sql, parameters, expected):
        deadline = time.monotonic() + 10
        while True:
            with open_database(self.database_path) as connection:
                row = connection.execute(sql, parameters).fetchone()
            if row and row[0] == expected:
                return
            if time.monotonic() >= deadline:
                self.fail(f"SQL value did not reach {expected}: {row}")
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
            "idempotency_key": "cli-e2e-original-rollback",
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
            idempotency_key="cli-e2e-completed-sibling",
            verb="svc.stop",
            args=encode_cbor({}),
        )
        event = {
            "action": "goal.accepted",
            "detail": b"\xa0",
            "goal_id": GOAL_ID,
            "occurred_at": "2026-11-30T00:00:00.000Z",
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
                (GOAL_ID, "2026-11-30T00:00:00.000Z", encode_cbor(event)),
            )
            for identifier, key, path, order in (
                (
                    ORIGINAL_INTENT_ID,
                    "cli-e2e-original-rollback",
                    "snapshot-replace",
                    work_order,
                ),
                (
                    SIBLING_INTENT_ID,
                    "cli-e2e-completed-sibling",
                    "svc.stop",
                    sibling_work_order,
                ),
            ):
                connection.execute(
                    "INSERT INTO twrite_journal VALUES (?, ?, ?, ?, ?, ?, ?)",
                    (
                        identifier,
                        key,
                        "operations-key",
                        f"/svc/{NODE_NAME}/ctl/{path}",
                        b"\xa0",
                        encode_cbor(order),
                        now,
                    ),
                )
                connection.execute(
                    "INSERT INTO goal_budget_reservations (intent_id, goal_id, settlement, settled_at) VALUES (?, ?, 'in_flight', NULL)",
                    (identifier, GOAL_ID),
                )


if __name__ == "__main__":
    unittest.main()
