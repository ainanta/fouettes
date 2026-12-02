"""Five independent budget-exit scenarios over the real process topology.
真实进程拓扑上五个相互独立的预算出口场景。
"""

import os
import sys

import pytest

pytestmark = pytest.mark.skipif(
    sys.platform != "linux"
    or os.geteuid() != 0
    or os.environ.get("FOUETTES_E2E_HARNESS_SANDBOX_READY") != "1",
    reason="real budget scenarios require a prepared privileged Linux orchestrator",
)


def start_budget_sample(
    environment,
    action_count,
    invoke_delay_ms=0,
    executor_max_restarts=0,
):
    playbook = environment.write_playbook(action_count)
    environment.register_sample_verbs()
    environment.start_hub(playbook_path=playbook)
    environment.start_agent(
        invoke_delay_ms=invoke_delay_ms,
        executor_max_restarts=executor_max_restarts,
    )


def has_budget_event(report, dimension):
    return any(
        entry["action"] == "goal.budget_exceeded"
        and entry["detail"]["dimension"] == dimension
        for entry in report["timeline"]
    )


def wait_for_budget_event(environment, goal_id, dimension):
    return environment.wait_for_goal_report(
        goal_id,
        lambda report: has_budget_event(report, dimension),
        15,
    )


def assert_compensated_and_balanced(report, dimension):
    assert report["status"] == "failed-rolled-back"
    assert report["result"] == {
        "reason": "compensation_completed",
        "state": "failed-rolled-back",
    }
    events = [
        entry
        for entry in report["timeline"]
        if entry["action"] == "goal.budget_exceeded"
    ]
    assert len(events) == 1
    assert events[0]["detail"]["dimension"] == dimension
    assert events[0]["detail"]["compensation_required"] is True

    compensations = [
        intent for intent in report["intents"] if intent["role"] == "compensation"
    ]
    assert compensations
    assert all(intent["outcome"]["status"] == "result" for intent in compensations)
    assert all(
        intent["budget_settlement"] is not None
        and intent["budget_settlement"]["settled_at"] is not None
        for intent in report["intents"]
    )

    budget = report["budget"]
    assert budget["actions_reserved"] == 0
    assert budget["compensation_reserved"] == 0
    assert 0 <= budget["actions_consumed"] <= budget["max_actions"]
    assert 0 <= budget["compensation_consumed"] <= budget["max_actions"]
    assert budget["actions_consumed"] + budget["compensation_consumed"] == len(
        report["intents"]
    )
    assert report["locks"]["state"] == "released"


def run_replan_budget(environment, dimension, steps, action_count, budget):
    start_budget_sample(environment, action_count, invoke_delay_ms=1000)
    goal_id = environment.submit_goal(probe_duration=None, budget=budget)
    environment.wait_for_action_steps(goal_id, steps)
    environment.pause_agent()
    try:
        environment.request_replan(goal_id)
        wait_for_budget_event(environment, goal_id, dimension)
    finally:
        environment.resume_agent()
    report = environment.wait_for_goal(goal_id, "failed-rolled-back", timeout=45)
    assert_compensated_and_balanced(report, dimension)
    return report


def test_max_actions_when_plan_exceeds_limit_compensates_and_settles(
    process_environment,
):
    environment = process_environment
    start_budget_sample(environment, action_count=2)

    goal_id = environment.submit_goal(
        probe_duration=None,
        budget={"max-actions": 1},
    )
    report = environment.wait_for_goal(goal_id, "failed-rolled-back", timeout=30)

    assert_compensated_and_balanced(report, "max-actions")
    assert report["budget"]["actions_consumed"] == 1
    assert (
        len([intent for intent in report["intents"] if intent["role"] == "action"]) == 1
    )


def test_max_replans_when_no_allowance_remains_compensates_and_settles(
    process_environment,
):
    report = run_replan_budget(
        process_environment,
        "max-replans",
        steps=1,
        action_count=2,
        budget={"max-replans": 0},
    )
    assert report["budget"]["replans_used"] == 0


def test_deadline_when_slow_action_is_inflight_compensates_and_settles(
    process_environment,
):
    environment = process_environment
    start_budget_sample(
        environment,
        action_count=2,
        invoke_delay_ms=2000,
        executor_max_restarts=1,
    )
    goal_id = environment.submit_goal(
        probe_duration=None,
        deadline="3s",
    )
    environment.wait_for_action_steps(goal_id, 1)
    environment.pause_agent()
    try:
        intervention = wait_for_budget_event(environment, goal_id, "deadline")
        assert intervention["budget"]["compensation_deadline_at"] is not None
    finally:
        environment.resume_agent()
    report = environment.wait_for_goal_report(
        goal_id,
        lambda current: (
            current["status"] in {"failed-rolled-back", "failed-unresolved"}
        ),
        15,
    )
    assert_compensated_and_balanced(report, "deadline")


def test_replan_cooldown_when_steps_are_too_close_compensates_and_settles(
    process_environment,
):
    run_replan_budget(
        process_environment,
        "replan-cooldown",
        steps=1,
        action_count=2,
        budget={"max-replans": 1},
    )


def test_plan_commit_window_when_plan_is_too_young_compensates_and_settles(
    process_environment,
):
    report = run_replan_budget(
        process_environment,
        "plan-commit-window",
        steps=3,
        action_count=4,
        budget={"max-replans": 1},
    )
    assert report["budget"]["last_replan_step"] == 0
    assert report["budget"]["plan_started_step"] == 0
