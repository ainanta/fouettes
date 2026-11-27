"""Exit-criterion-one process scenarios for deploy, heal, rollback and approval.
出口标准一的 deploy、heal、回滚与批准进程场景。
"""

import os
import sys

import pytest

pytestmark = pytest.mark.skipif(
    sys.platform != "linux"
    or os.geteuid() != 0
    or os.environ.get("FOUETTES_E2E_HARNESS_SANDBOX_READY") != "1",
    reason="real exit-criterion scenarios require a prepared privileged Linux orchestrator",
)


def start_sample(environment):
    environment.register_sample_verbs()
    environment.start_hub()
    environment.start_agent()


def assert_audit(report, expected):
    actual = [entry["action"] for entry in report["timeline"]]
    assert actual == expected
    assert [entry["id"] for entry in report["timeline"]] == sorted(
        entry["id"] for entry in report["timeline"]
    )


def assert_work(report, expected):
    actual = [
        (
            intent["role"],
            intent["verb"],
            (intent.get("outcome") or {}).get("status"),
        )
        for intent in report["intents"]
    ]
    assert actual == expected


def successful_deploy_prefix():
    return [
        "goal.accepted",
        "verb.dispatch_accepted",
        "intent.result",
        "verb.dispatch_accepted",
        "intent.result",
        "goal.status_changed",
        "verb.dispatch_accepted",
        "intent.result",
    ]


def test_deploy_when_probe_passes_completes_goal_and_audit_chain(process_environment):
    environment = process_environment
    start_sample(environment)

    goal_id = environment.submit_goal()
    report = environment.wait_for_goal(goal_id, "success", timeout=30)

    assert report["result"] == {"reason": "probes_passed", "state": "success"}
    assert environment.sample_web_payload()["version"] == "candidate"
    assert_work(
        report,
        [
            ("action", "svc.deploy", "result"),
            ("action", "svc.start", "result"),
            ("probe", "svc.healthy", "result"),
        ],
    )
    assert_audit(report, successful_deploy_prefix() + ["goal.finished"])
    human = environment.run_cli("goal", "show", goal_id)
    assert human.returncode == 0
    assert f"Goal {goal_id}" in human.stdout
    assert "svc.deploy" in human.stdout
    assert "svc.healthy" in human.stdout


def test_deploy_when_killed_after_first_probe_rolls_back_in_reverse_order(
    process_environment,
):
    environment = process_environment
    start_sample(environment)

    goal_id = environment.submit_goal(probe_duration="70s")
    environment.wait_for_successful_probe(goal_id)
    environment.kill_sample_web()
    report = environment.wait_for_goal(goal_id, "failed-rolled-back", timeout=90)

    assert environment.sample_web_payload()["version"] == "baseline"
    assert_work(
        report,
        [
            ("action", "svc.deploy", "result"),
            ("action", "svc.start", "result"),
            ("probe", "svc.healthy", "result"),
            ("probe", "svc.healthy", "failure"),
            ("compensation", "svc.stop", "result"),
            ("compensation", "svc.rollback-deploy", "result"),
        ],
    )
    assert_audit(
        report,
        successful_deploy_prefix()
        + [
            "verb.dispatch_accepted",
            "intent.failure",
            "goal.status_changed",
            "verb.dispatch_accepted",
            "intent.result",
            "verb.dispatch_accepted",
            "intent.result",
            "goal.finished",
        ],
    )


def test_heal_when_service_is_killed_restarts_real_process_and_passes_probe(
    process_environment,
):
    environment = process_environment
    start_sample(environment)
    deployed = environment.submit_goal()
    environment.wait_for_goal(deployed, "success", timeout=30)
    environment.kill_sample_web()

    goal_id = environment.submit_goal(goal_kind="heal")
    report = environment.wait_for_goal(goal_id, "success", timeout=30)

    assert environment.sample_web_payload()["version"] == "candidate"
    assert_work(
        report,
        [
            ("action", "svc.start", "result"),
            ("probe", "svc.healthy", "result"),
        ],
    )
    assert_audit(
        report,
        [
            "goal.accepted",
            "verb.dispatch_accepted",
            "intent.result",
            "goal.status_changed",
            "verb.dispatch_accepted",
            "intent.result",
            "goal.finished",
        ],
    )


def data_gate_report(environment, approve):
    start_sample(environment)
    goal_id = environment.submit_goal(probe_duration="70s", deadline="75s")
    environment.wait_for_successful_probe(goal_id)
    environment.simulate_human_database_write()
    waiting = environment.wait_for_goal(goal_id, "awaiting-approval", timeout=90)
    rollback = waiting["intents"][-1]
    assert rollback["verb"] == "quarantine-restore"
    assert "suspected human write" in rollback["outcome"]["reason"]
    assert waiting["approval"]["status"] == "awaiting-approval"
    if approve:
        environment.approve_rollback(goal_id)
        report = environment.wait_for_goal(goal_id, "failed-rolled-back", timeout=30)
        assert report["approval"]["status"] == "completed"
        assert_audit(
            report,
            data_gate_prefix()
            + [
                "verb.dispatch_accepted",
                "goal.status_changed",
                "goal.rollback_approved",
                "intent.result",
                "goal.finished",
            ],
        )
    else:
        report = environment.wait_for_goal(goal_id, "failed-unresolved", timeout=30)
        assert report["approval"]["status"] == "failed-unresolved"
        assert_audit(report, data_gate_prefix() + ["goal.finished"])
    return report


def data_gate_prefix():
    return [
        "goal.accepted",
        "verb.dispatch_accepted",
        "intent.result",
        "goal.status_changed",
        "verb.dispatch_accepted",
        "intent.result",
        "verb.dispatch_accepted",
        "intent.failure",
        "goal.status_changed",
        "verb.dispatch_accepted",
        "goal.status_changed",
        "intent.failure",
    ]


@pytest.mark.parametrize("process_environment", ["db"], indirect=True)
def test_data_rollback_when_operator_approves_restores_and_completes_gate(
    process_environment,
):
    report = data_gate_report(process_environment, approve=True)
    assert [intent["verb"] for intent in report["intents"][-2:]] == [
        "quarantine-restore",
        "quarantine-restore",
    ]


@pytest.mark.parametrize("process_environment", ["db"], indirect=True)
def test_data_rollback_when_approval_times_out_never_overwrites_human_write(
    process_environment,
):
    report = data_gate_report(process_environment, approve=False)
    assert len(report["intents"]) == 4
    assert report["result"]["state"] == "failed-unresolved"
