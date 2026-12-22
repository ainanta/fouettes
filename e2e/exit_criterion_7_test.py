"""Exit-criterion-seven reserved Manifest rejection and audit scenarios.
出口标准七的预留 Manifest 拒绝与审计场景。
"""

import hashlib
import json
import os
import sqlite3
import ssl
import sys

import cbor2
import pytest
from ninep_view import NinePView

pytestmark = pytest.mark.skipif(
    sys.platform != "linux"
    or os.geteuid() != 0
    or os.environ.get("FOUETTES_E2E_HARNESS_SANDBOX_READY") != "1",
    reason="real reserved-rejection scenarios require a prepared privileged Linux orchestrator",
)


def open_operations(environment) -> NinePView:
    certificate, key = environment.certificate("operations-key")
    assert environment.ninep_port is not None
    return NinePView(
        environment.ninep_port,
        environment.pki_dir / "ca-cert.pem",
        certificate,
        key,
    )


def start_rejection_environment(environment) -> None:
    environment.register_sample_verbs()
    environment.start_hub()
    environment.start_agent()


def manifest_source(environment, reserved_line: str) -> str:
    return (
        f"goal: deploy\n"
        f"target: {{ svc: {environment.node_name}, nodes: {{ selector: {{}} }} }}\n"
        "success: []\n"
        f"{reserved_line}"
    )


def manifest_value(environment, reserved: dict) -> dict:
    return {
        "goal": "deploy",
        "target": {
            "svc": environment.node_name,
            "nodes": {"selector": {}},
        },
        "constraints": [],
        "budget": {},
        "success": [],
        **reserved,
    }


def assert_reserved_rejection(
    environment,
    reserved_line: str,
    reserved: dict,
    expected: dict,
) -> None:
    start_rejection_environment(environment)
    source = manifest_source(environment, reserved_line)
    with open_operations(environment) as operations:
        rejected = operations.write("/goal/new", source.encode("utf-8"))
        assert operations.error_number(rejected) == 22
        receipt = cbor2.loads(operations.read("/sys/last-rejection"))
        assert receipt == expected
        assert operations.directory_names("/goal") == ["new"]

    encoded_manifest = cbor2.dumps(
        manifest_value(environment, reserved), canonical=True
    )
    expected_hash = hashlib.sha256(encoded_manifest).hexdigest()
    certificate, _ = environment.certificate("operations-key")
    certificate_der = ssl.PEM_cert_to_DER_cert(certificate.read_text(encoding="utf-8"))
    expected_actor = hashlib.sha256(certificate_der).hexdigest()
    with sqlite3.connect(
        f"file:{environment.hub_database_path}?mode=ro", uri=True
    ) as connection:
        rows = connection.execute(
            "SELECT actor, path, detail FROM audit WHERE action = 'goal.rejected'"
        ).fetchall()
        goal_count = connection.execute("SELECT COUNT(*) FROM goals").fetchone()[0]

    assert goal_count == 0
    assert len(rows) == 1
    actor, path, detail = rows[0]
    assert actor == expected_actor
    assert path == "/goal/new"
    assert cbor2.loads(detail) == {
        "manifest_hash": expected_hash,
        "manifest_hash_source": "deterministic-cbor",
        "rejection": expected,
    }


def test_canary_when_submitted_in_m0_returns_rerror_and_audits_rejection(
    process_environment,
):
    assert_reserved_rejection(
        process_environment,
        "strategy: { canary: [{ count: 1 }] }\n",
        {"strategy": {"canary": [{"count": 1}]}},
        {
            "code": "reserved_strategy_canary",
            "field": "strategy.canary",
            "reason": "strategy.canary is reserved until M1",
            "reserved_until": "M1",
        },
    )


def test_queued_delivery_when_submitted_in_m0_returns_rerror_and_audits_rejection(
    process_environment,
):
    assert_reserved_rejection(
        process_environment,
        "delivery: { queue: { ttl: 24h } }\n",
        {"delivery": {"queue": {"ttl": 86_400_000}}},
        {
            "code": "reserved_delivery_queue",
            "field": "delivery.queue",
            "reason": "delivery.queue is reserved until M1; only immediate is available in M0",
            "reserved_until": "M1",
        },
    )


def test_percentage_abort_when_submitted_in_m0_returns_rerror_and_audits_rejection(
    process_environment,
):
    assert_reserved_rejection(
        process_environment,
        "abort: { probe-fail-rate: 2% }\n",
        {"abort": {"probe-fail-rate": 0.02}},
        {
            "code": "reserved_abort_probe_fail_rate",
            "field": "abort.probe-fail-rate",
            "reason": "abort.probe-fail-rate percentages are reserved until M1; M0 aborts on any probe failure",
            "reserved_until": "M1",
        },
    )


def test_reserved_rejection_when_submitted_through_cli_renders_safe_reason(
    process_environment,
):
    environment = process_environment
    start_rejection_environment(environment)
    source = manifest_source(environment, "strategy: { canary: [{ count: 1 }] }\n")
    manifest = environment.root / "reserved-cli.yaml"
    manifest.write_text(source, encoding="utf-8")

    rejected = environment.run_cli("goal", "submit", str(manifest), "--json")

    assert rejected.returncode == 1
    assert rejected.stdout == ""
    error = json.loads(rejected.stderr)["error"]
    assert error == {
        "code": "reserved_strategy_canary",
        "message": "strategy.canary is reserved until M1",
    }
