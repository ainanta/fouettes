"""Exit-criterion-six crash injection and durable recovery scenarios.
出口标准六的崩溃注入与持久恢复场景。
"""

import io
import os
import sys

import cbor2
import pytest
from harness import E2EEnvironment
from ninep_view import NinePView

pytestmark = pytest.mark.skipif(
    sys.platform != "linux"
    or os.geteuid() != 0
    or os.environ.get("FOUETTES_E2E_HARNESS_SANDBOX_READY") != "1",
    reason="real crash-injection scenarios require a prepared privileged Linux orchestrator",
)

CROCKFORD = "0123456789ABCDEFGHJKMNPQRSTVWXYZ"


def open_view(environment: E2EEnvironment) -> NinePView:
    cert, key = environment.certificate("operations-key")
    assert environment.ninep_port is not None
    return NinePView(
        environment.ninep_port,
        environment.pki_dir / "ca-cert.pem",
        cert,
        key,
    )


def start_crash_sample(environment, crash_after):
    environment.register_sample_verbs()
    environment.start_hub()
    environment.start_agent(crash_after=crash_after)


def action_intent(report, verb):
    return next(
        intent
        for intent in report["intents"]
        if intent["role"] == "action" and intent["verb"] == verb
    )


def intent_hex(intent_id):
    value = 0
    for character in intent_id:
        value = (value << 5) | CROCKFORD.index(character)
    return value.to_bytes(16, "big").hex()


def decode_events(data):
    stream = io.BytesIO(data)
    decoder = cbor2.CBORDecoder(stream)
    events = []
    while stream.tell() < len(data):
        events.append(decoder.decode())
    return events


def assert_terminal_projection(environment, goal_id, intent, expected_state):
    expected_hex = intent_hex(intent["intent_id"])
    with open_view(environment) as view:
        goal_status = cbor2.loads(view.read(f"/goal/{goal_id}/status"))
        goal_events = decode_events(view.read(f"/goal/{goal_id}/events"))
        intent_status = cbor2.loads(view.read(f"/intent/{expected_hex}/status"))
        intent_events = decode_events(view.read(f"/intent/{expected_hex}/events"))

    journal = environment.agent_journal_entry(intent["idempotency_key"])
    assert journal["state"] == expected_state
    assert intent_status["state"] == expected_state
    assert intent_status["intent_id"].hex() == expected_hex
    assert [event["action"] for event in intent_events] == [
        "intent.accepted",
        f"intent.{expected_state}",
    ]
    assert goal_events[-1]["status"] == goal_status["state"]
    if expected_state == "result":
        assert intent["outcome"]["status"] == "result"
        assert intent_status["result"] == journal["result"] == b"\xa0"
        assert intent_status["reason"] is None
        assert goal_status["uncertain"] is False
        assert goal_status["details"] == []
    else:
        assert intent["outcome"]["status"] == "uncertain"
        assert intent_status["result"] is None
        assert intent_status["reason"] == journal["uncertain_reason"]
        assert goal_status["uncertain"] is True
        assert goal_status["details"] == [
            {
                "intent_id": bytes.fromhex(expected_hex),
                "reason": journal["uncertain_reason"],
            }
        ]
    return journal


def test_idempotent_executed_crash_replays_once_then_serves_cached_result(
    process_environment,
):
    environment = process_environment
    start_crash_sample(environment, "executed")
    goal_id = environment.submit_goal(probe_duration=None)
    environment.wait_for_agent_crash()

    intent = action_intent(environment.goal_show(goal_id), "svc.deploy")
    interrupted = environment.agent_journal_entry(intent["idempotency_key"])
    assert interrupted["state"] == "executed"
    assert interrupted["result"] is None
    assert environment.execution_count("web-deploy") == 1

    environment.restart_agent()
    report = environment.wait_for_goal(goal_id, "success", timeout=30)
    intent = action_intent(report, "svc.deploy")
    assert environment.execution_count("web-deploy") == 2
    assert_terminal_projection(environment, goal_id, intent, "result")

    environment.kill_agent()
    environment.restart_agent()
    report = environment.wait_for_goal(goal_id, "success", timeout=30)
    intent = action_intent(report, "svc.deploy")
    assert environment.execution_count("web-deploy") == 2
    assert_terminal_projection(environment, goal_id, intent, "result")


@pytest.mark.parametrize("process_environment", ["db"], indirect=True)
def test_non_idempotent_executed_crash_becomes_uncertain_without_compensation(
    process_environment,
):
    environment = process_environment
    start_crash_sample(environment, "executed")
    goal_id = environment.submit_goal(probe_duration=None)
    environment.wait_for_agent_crash()

    intent = action_intent(environment.goal_show(goal_id), "db.write")
    interrupted = environment.agent_journal_entry(intent["idempotency_key"])
    assert interrupted["state"] == "executed"
    assert environment.execution_count("db-write") == 1

    environment.restart_agent()
    report = environment.wait_for_goal(goal_id, "failed-unresolved", timeout=30)
    intent = action_intent(report, "db.write")
    assert report["result"] == {"reason": "uncertain", "state": "failed-unresolved"}
    assert not [
        intent for intent in report["intents"] if intent["role"] == "compensation"
    ]
    assert environment.execution_count("db-write") == 1
    journal = assert_terminal_projection(environment, goal_id, intent, "uncertain")
    assert (
        journal["uncertain_reason"]
        == "non-idempotent execution outcome is unknown after interruption"
    )

    uncertain_audit = [
        entry for entry in report["timeline"] if entry["action"] == "intent.uncertain"
    ]
    assert len(uncertain_audit) == 1
    assert uncertain_audit[0]["severity"] == "emergency"
    assert uncertain_audit[0]["path"] == intent["path"]


@pytest.mark.parametrize("crash_after", ["received", "before-image"])
def test_pre_execution_crash_resumes_without_an_early_side_effect(
    process_environment, crash_after
):
    environment = process_environment
    start_crash_sample(environment, crash_after)
    goal_id = environment.submit_goal(probe_duration=None)
    environment.wait_for_agent_crash()

    intent = action_intent(environment.goal_show(goal_id), "svc.deploy")
    interrupted = environment.agent_journal_entry(intent["idempotency_key"])
    assert interrupted["state"] == crash_after
    assert (interrupted["before_image"] is not None) == (crash_after == "before-image")
    assert environment.execution_count("web-deploy") == 0

    environment.restart_agent()
    report = environment.wait_for_goal(goal_id, "success", timeout=30)
    intent = action_intent(report, "svc.deploy")
    assert not [
        intent for intent in report["intents"] if intent["role"] == "compensation"
    ]
    assert environment.execution_count("web-deploy") == 1
    assert_terminal_projection(environment, goal_id, intent, "result")
