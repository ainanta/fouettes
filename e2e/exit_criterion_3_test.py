"""Exit-criterion-three view isolation and durable audit rendering.
出口标准三的视图隔离与持久审计渲染。
"""

import os
import sys

import pytest
from harness import E2EEnvironment
from ninep_view import NinePView

pytestmark = pytest.mark.skipif(
    sys.platform != "linux"
    or os.geteuid() != 0
    or os.environ.get("FOUETTES_E2E_HARNESS_SANDBOX_READY") != "1",
    reason="real key-isolation scenarios require a prepared privileged Linux orchestrator",
)


def open_view(environment: E2EEnvironment, certificate: str) -> NinePView:
    identity = (
        "operations-key" if certificate == "operations" else environment.node_name
    )
    cert, key = environment.certificate(identity)
    assert environment.ninep_port is not None
    return NinePView(
        environment.ninep_port,
        environment.pki_dir / "ca-cert.pem",
        cert,
        key,
    )


def test_key_views_when_crossing_operations_boundary_reject_and_render_audit(
    process_environment,
):
    environment = process_environment
    environment.register_sample_verbs()
    environment.start_hub()
    environment.start_agent()

    with open_view(environment, "operations") as operations:
        assert operations.root_names() == [
            "config",
            "goal",
            "intent",
            "node",
            "svc",
            "sys",
        ]
        assert operations.stat("/config") == 0x80000000 | 0o700
        assert operations.stat("/node") == 0x80000000 | 0o500

    with open_view(environment, "development") as development:
        assert development.root_names() == ["goal", "intent", "svc", "sys"]
        assert development.error_number(development.walk("/config")[1]) == 2
        assert development.error_number(development.walk("/node")[1]) == 2

    for certificate in ("operations", "development"):
        listed = environment.run_cli("verbs", "list", "--json", certificate=certificate)
        assert listed.returncode == 0, listed.stdout + listed.stderr

    goal_id = environment.submit_goal(
        probe_duration=None,
        certificate="development",
    )
    environment.wait_for_goal(goal_id, "success", timeout=30)
    with open_view(environment, "development") as development:
        rejected = development.write(
            f"/goal/{goal_id}/ctl/approve-rollback",
            b"{}",
        )
        assert development.error_number(rejected) == 2

    denied = environment.run_cli(
        "goal",
        "approve-rollback",
        goal_id,
        "--json",
        certificate="development",
    )
    assert denied.returncode == 1
    assert "operations_certificate_required" in denied.stderr

    report = environment.goal_show(goal_id)
    accepted = next(
        entry for entry in report["timeline"] if entry["action"] == "goal.accepted"
    )
    rejections = [
        entry
        for entry in report["timeline"]
        if entry["action"] == "namespace.access_rejected"
    ]
    assert len(rejections) == 1
    rejection = rejections[0]
    assert rejection["actor"] == accepted["actor"]
    assert rejection["path"] == f"/goal/{goal_id}/ctl/approve-rollback"
    assert rejection["severity"] == "warning"
    assert rejection["detail"] == {
        "goal_id": goal_id,
        "operation": "walk",
        "reason": "not_visible",
    }

    human = environment.run_cli("goal", "show", goal_id, certificate="development")
    assert human.returncode == 0, human.stdout + human.stderr
    assert "namespace.access_rejected" in human.stdout
    assert f"/goal/{goal_id}/ctl/approve-rollback" in human.stdout
    assert '"reason": "not_visible"' in human.stdout
