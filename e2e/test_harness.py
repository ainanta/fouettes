"""Self-check for the real single-Hub, single-Agent process harness.
真实单 Hub、单 Agent 进程 harness 的自检。
"""

import json
import os
import sys

import pytest
from harness import SAMPLE_VERBS

pytestmark = pytest.mark.skipif(
    sys.platform != "linux"
    or os.geteuid() != 0
    or os.environ.get("FOUETTES_E2E_HARNESS_SANDBOX_READY") != "1",
    reason="real sandbox self-check requires a prepared privileged Linux orchestrator",
)


def test_process_harness_when_started_lists_verbs_and_cleans_all_processes(
    process_environment,
):
    environment = process_environment
    environment.register_sample_verbs()
    environment.start_hub()
    rows = environment.start_agent()
    web_port = environment.start_sample_web()

    assert 0 < web_port <= 65_535
    assert {row["name"] for row in rows} == set(SAMPLE_VERBS)
    assert all(row["service"] == environment.node_name for row in rows)
    assert all(
        row["path"] == f"/svc/{environment.node_name}/ctl/{row['name']}" for row in rows
    )
    development = environment.run_cli(
        "verbs", "list", "--json", certificate="development"
    )
    assert development.returncode == 0, development.stdout + development.stderr
    development_rows = json.loads(development.stdout)["verbs"]
    assert {row["name"] for row in development_rows} == set(SAMPLE_VERBS)

    environment.close()
    environment.assert_no_residual_processes()
    assert not environment.cgroup_root.exists()
