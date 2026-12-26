"""Exit-criterion-four MCP, prompt-card, task and approval process scenarios.
出口标准四的 MCP、提示词卡片、任务与批准进程场景。
"""

import json
import os
import sys
import time

import cbor2
import pytest
from ninep_view import NinePView

pytestmark = pytest.mark.skipif(
    sys.platform != "linux"
    or os.geteuid() != 0
    or os.environ.get("FOUETTES_E2E_HARNESS_SANDBOX_READY") != "1",
    reason="real MCP access scenarios require a prepared privileged Linux orchestrator",
)

TASK_STOP_STATES = {"completed", "failed", "input_required"}


def start_sample(environment, *, invoke_delay_ms=0):
    environment.register_sample_verbs()
    environment.start_hub()
    environment.start_agent(invoke_delay_ms=invoke_delay_ms)
    return environment.start_mcp_bridge()


def discover_control(mcp, node_name, verb_name):
    services = mcp.tool("walk", {"path": "/svc"})["structuredContent"]
    assert node_name in {entry["name"] for entry in services["entries"]}
    service_path = f"/svc/{node_name}"
    service = mcp.tool("walk", {"path": service_path})["structuredContent"]
    assert "ctl" in {entry["name"] for entry in service["entries"]}
    ctl_path = f"{service_path}/ctl"
    listing = mcp.tool("walk", {"path": ctl_path})
    names = [entry["name"] for entry in listing["structuredContent"]["entries"]]
    assert verb_name in names
    return f"{ctl_path}/{verb_name}", listing


def goal_manifest(
    environment, *, probe_duration=None, deadline="10m", max_actions=None
):
    limits = f"deadline: {deadline}"
    if max_actions is not None:
        limits += f", max-actions: {max_actions}"
    success = (
        "success: []"
        if probe_duration is None
        else f"success: [ {{ probe: svc/{environment.node_name}.healthy, duration: {probe_duration} }} ]"
    )
    return (
        "goal: deploy\n"
        f"target: {{ svc: {environment.node_name}, nodes: {{ selector: {{}} }} }}\n"
        f"budget: {{ {limits} }}\n"
        f"{success}\n"
        "rollback: { scope: failed-stage, approval: human-if-data-written }\n"
    )


def submit_goal(mcp, environment, **options):
    created = mcp.tool(
        "write",
        {"path": "/goal/new", "body": goal_manifest(environment, **options)},
        tasks=True,
    )
    assert created["resultType"] == "task"
    assert created["status"] == "working"
    assert created["taskId"].startswith("goal:")
    return created["taskId"].removeprefix("goal:"), created


def read_live(mcp, path):
    result = mcp.tool("read", {"path": path})
    assert result["_meta"]["ttlMs"] == 0
    return result["structuredContent"]["value"]


def decode_request_schema(definition):
    encoded = definition["request_schema"]
    assert set(encoded) == {"$bytes"}
    return cbor2.loads(bytes.fromhex(encoded["$bytes"]))


def read_audit(mcp, goal_id):
    value = read_live(mcp, f"/goal/{goal_id}/audit-trail")
    if isinstance(value, dict):
        return [value]
    assert isinstance(value, list)
    return value


def wait_for_audit(mcp, goal_id, predicate, *, timeout=30):
    deadline = time.monotonic() + timeout
    latest = []
    while time.monotonic() < deadline:
        latest = read_audit(mcp, goal_id)
        if predicate(latest):
            return latest
        time.sleep(0.05)
    raise AssertionError(f"Goal audit condition did not arrive: {latest}")


def wait_for_task(mcp, task_id, expected, *, timeout=30, interval=0.02):
    deadline = time.monotonic() + timeout
    observed = []
    while time.monotonic() < deadline:
        task = mcp.call("tasks/get", {"taskId": task_id})
        status = task["status"]
        observed.append(status)
        if status == expected:
            return task, observed
        if status in TASK_STOP_STATES:
            raise AssertionError(f"unexpected task state {status}: {task}")
        time.sleep(interval)
    raise AssertionError(f"task did not reach {expected}: {observed}")


def test_mcp_deploy_when_polled_reaches_success_without_stale_status(
    process_environment,
):
    mcp = start_sample(process_environment, invoke_delay_ms=300)
    path, listing = discover_control(mcp, process_environment.node_name, "svc.deploy")
    assert listing["_meta"]["ttlMs"] == 30_000

    definition = read_live(mcp, path)
    assert definition["inverse"] == "svc.rollback-deploy"
    assert definition["preconditions"] == "true"
    assert decode_request_schema(definition) == {
        "message": "text",
        "port": "uint",
        "version": "text",
    }
    attributes = mcp.tool("stat", {"path": path})["structuredContent"]
    assert attributes["mode"] == 0o600
    assert attributes["size"] > 0

    created = mcp.tool(
        "write",
        {
            "path": path,
            "body": {"message": "mcp", "port": 0, "version": "candidate"},
        },
        tasks=True,
    )
    assert created["resultType"] == "task"
    assert created["status"] == "working"
    task_id = created["taskId"]
    assert task_id.startswith("intent:")
    intent_id = task_id.removeprefix("intent:")
    status_path = f"/intent/{intent_id}/status"
    initial_status = read_live(mcp, status_path)
    assert initial_status["state"] in {"accepted", "ack"}

    terminal, observed = wait_for_task(mcp, task_id, "completed")
    assert "working" in observed
    assert terminal["result"]["structuredContent"]["value"] == {}
    assert terminal["result"]["_meta"]["ttlMs"] == 0
    final_status = read_live(mcp, status_path)
    assert final_status["state"] == "result"
    assert final_status != initial_status


def test_prompt_cards_when_compared_with_mcp_and_9p_match(process_environment):
    environment = process_environment
    mcp = start_sample(environment)
    ctl_path = f"/svc/{environment.node_name}/ctl"
    listing = mcp.tool("walk", {"path": ctl_path})
    mcp_names = [entry["name"] for entry in listing["structuredContent"]["entries"]]

    cert, key = environment.certificate("operations-key")
    assert environment.ninep_port is not None
    with NinePView(
        environment.ninep_port,
        environment.pki_dir / "ca-cert.pem",
        cert,
        key,
    ) as view:
        ninep_names = view.directory_names(ctl_path)

    rendered = environment.run_cli("render-prompt", "--class", "people", "--json")
    assert rendered.returncode == 0, rendered.stdout + rendered.stderr
    document = json.loads(rendered.stdout)
    assert document["node_class"] == "people"
    cards = document["cards"]
    card_names = [card["verb"] for card in cards]
    assert len(mcp_names) == len(set(mcp_names)) == 6
    assert len(ninep_names) == len(set(ninep_names))
    assert len(card_names) == len(set(card_names))
    assert set(mcp_names) == set(ninep_names) == set(card_names)

    for card in cards:
        definition = read_live(mcp, f"{ctl_path}/{card['verb']}")
        assert card["parameters"] == decode_request_schema(definition)
        assert card["preconditions"] == definition["preconditions"]
        assert card["inverse"] == definition["inverse"]
        assert card["ttlMs"] == listing["_meta"]["ttlMs"]


def test_unlisted_control_when_written_is_rejected_without_budget_consumption(
    process_environment,
):
    environment = process_environment
    mcp = start_sample(environment, invoke_delay_ms=300)
    before = mcp.tool("walk", {"path": "/intent"})["structuredContent"]["entries"]
    assert before == []

    rejected = mcp.tool_raw(
        "write",
        {"path": f"/svc/{environment.node_name}/ctl/not-listed", "body": {}},
        tasks=True,
    )
    assert rejected["error"] == {
        "code": -32_000,
        "message": "Hub could not resolve the complete 9P path",
    }
    assert "result" not in rejected
    after = mcp.tool("walk", {"path": "/intent"})["structuredContent"]["entries"]
    assert after == before

    goal_id, _ = submit_goal(mcp, environment, max_actions=2)
    terminal, _ = wait_for_task(mcp, f"goal:{goal_id}", "completed")
    assert terminal["result"]["structuredContent"]["value"]["state"] == "success"
    audit = read_audit(mcp, goal_id)
    assert not any(entry["action"] == "goal.budget_exceeded" for entry in audit)


def test_task_lifecycle_when_intent_fails_maps_working_and_failed(
    process_environment,
):
    environment = process_environment
    mcp = start_sample(environment, invoke_delay_ms=300)
    path, _ = discover_control(mcp, environment.node_name, "svc.healthy")

    created = mcp.tool("write", {"path": path, "body": {}}, tasks=True)
    assert created["status"] == "working"
    task_id = created["taskId"]
    terminal, observed = wait_for_task(mcp, task_id, "failed")
    assert "working" in observed
    assert terminal["error"]["data"]["state"] == "failure"
    assert terminal["error"]["data"]["reason"]
    assert "result" not in terminal

    intent_id = task_id.removeprefix("intent:")
    status = read_live(mcp, f"/intent/{intent_id}/status")
    assert status["state"] == "failure"
    assert status["reason"] == terminal["error"]["data"]["reason"]


@pytest.mark.parametrize("process_environment", ["db"], indirect=True)
def test_mrtr_when_data_rollback_needs_approval_accepts_and_completes(
    process_environment,
):
    environment = process_environment
    mcp = start_sample(environment)
    goal_id, _ = submit_goal(
        mcp,
        environment,
        probe_duration="70s",
        deadline="75s",
    )
    task_id = f"goal:{goal_id}"
    probe_path = f"/svc/{environment.node_name}/ctl/svc.healthy"
    wait_for_audit(
        mcp,
        goal_id,
        lambda audit: any(
            entry["action"] == "intent.result" and entry["path"] == probe_path
            for entry in audit
        ),
    )
    environment.simulate_human_database_write()

    waiting, observed = wait_for_task(
        mcp, task_id, "input_required", timeout=100, interval=0.2
    )
    assert "working" in observed
    request = waiting["inputRequests"]["rollback-approval"]
    assert request["method"] == "elicitation/create"
    assert goal_id in request["params"]["message"]
    assert request["params"]["requestedSchema"] == {
        "type": "object",
        "properties": {},
        "additionalProperties": False,
    }
    gate = read_live(mcp, f"/goal/{goal_id}/status")
    assert gate["state"] == "awaiting-approval"
    assert gate["awaiting_approval"] is True
    assert gate["approval_intent_id"]["$bytes"]

    accepted = mcp.call(
        "tasks/update",
        {
            "taskId": task_id,
            "inputResponses": {"rollback-approval": {"action": "accept"}},
        },
    )
    assert accepted == {"resultType": "complete"}
    terminal, _ = wait_for_task(mcp, task_id, "failed")
    assert terminal["error"]["data"]["state"] == "failed-rolled-back"
    final_gate = read_live(mcp, f"/goal/{goal_id}/status")
    assert final_gate["state"] == "failed-rolled-back"
    assert final_gate["awaiting_approval"] is False
    final_audit = read_audit(mcp, goal_id)
    assert "goal.rollback_approved" in {entry["action"] for entry in final_audit}
    assert final_audit[-1]["action"] == "goal.finished"
