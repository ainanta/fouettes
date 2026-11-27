"""Real signed registration and repeatability tests for the sample verb set.
示例动词集的真实签名注册与可重复执行测试。
"""

import json
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import unittest

from ninep_server_test import FIXTURES, ROOT


class RegisterVerbsTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="fouettes-registration-")
        self.database = Path(self.temporary.name) / "hub.db"
        self.environment = os.environ.copy()
        self.environment.update(
            {
                "FOUETTES_HUB_DB_PATH": str(self.database),
                "FOUETTES_HUB_REVIEWER_CERT_DIR": str(FIXTURES),
                "FOUETTES_HUB_TLS_CA_CERT": str(FIXTURES / "ca-cert.pem"),
                "FOUETTES_HUB_TLS_REVOCATIONS": str(FIXTURES / "revoked.txt"),
                "FOUETTES_REVIEWER_PRIVATE_KEY": str(
                    FIXTURES / "operations-key-key.pem"
                ),
            }
        )

    def tearDown(self):
        self.temporary.cleanup()

    def register(self, definitions=None, succeeds=True):
        command = [str(ROOT / "scripts" / "register-verbs.sh")]
        if definitions is not None:
            command.append(str(definitions))
        result = subprocess.run(
            command,
            cwd=ROOT,
            env=self.environment,
            capture_output=True,
            text=True,
            timeout=120,
            check=False,
        )
        if succeeds:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def snapshot(self):
        with sqlite3.connect(self.database) as connection:
            verbs = connection.execute(
                "SELECT name, inverse, touches_data, snapshot_hook, signature "
                "FROM verbs ORDER BY name"
            ).fetchall()
            audits = connection.execute(
                "SELECT path FROM audit WHERE action = 'register_verb' ORDER BY path"
            ).fetchall()
        return verbs, audits

    def test_registration_when_repeated_skips_identical_rows_and_audit(self):
        self.register()
        first = self.snapshot()
        self.assertEqual(len(first[0]), 6)
        self.assertEqual(len(first[1]), 6)
        self.assertEqual(
            first[0][0][:4],
            ("db.write", "quarantine-restore", 1, "sqlite.snapshot"),
        )
        self.assertTrue(all(len(row[4]) == 64 for row in first[0]))

        second_run = self.register()
        self.assertIn("unchanged", second_run.stdout)
        self.assertEqual(self.snapshot(), first)

    def test_registration_when_existing_name_changes_rejects_without_update(self):
        self.register()
        before = self.snapshot()
        definitions = json.loads(
            (ROOT / "examples" / "verbs.json").read_text(encoding="utf-8")
        )
        definitions["verbs"][0]["timeout_ms"] += 1
        changed = Path(self.temporary.name) / "changed.json"
        changed.write_text(json.dumps(definitions), encoding="utf-8")
        self.register(changed, succeeds=False)
        self.assertEqual(self.snapshot(), before)


if __name__ == "__main__":
    unittest.main()
