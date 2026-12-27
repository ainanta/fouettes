"""Exit-criterion-two complete and cold Goal audit rendering scenarios.
出口标准二的完整及冷态 Goal 审计渲染场景。
"""

import os
import sqlite3
import sys

import pytest
from ninep_view import NinePView

EIGHT_DAYS_MS = 8 * 24 * 60 * 60 * 1000

# NOTE: coverage is bidirectionally anchored with GoalReport in cli/src/goal_show.rs;
# every renderer field addition requires a matching explicit assertion in these sets.
# 覆盖清单与 cli/src/goal_show.rs 的 GoalReport 双向锚定；每新增一个渲染字段都须同步补充这些集合中的显式断言。
GOAL_REPORT_FIELDS = {
    "schema_version",
    "goal_id",
    "actor",
    "goal_kind",
    "target_service",
    "target_node",
    "status",
    "created_at",
    "finished_at",
    "manifest_hash",
    "spec",
    "result",
    "budget",
    "locks",
    "approval",
    "intents",
    "timeline",
}
BUDGET_FIELDS = {
    "max_actions",
    "max_replans",
    "deadline_ms",
    "deadline_at",
    "compensation_deadline_at",
    "replan_cooldown",
    "plan_commit_window",
    "actions_reserved",
    "actions_settled",
    "actions_consumed",
    "compensation_reserved",
    "compensation_settled",
    "compensation_consumed",
    "replans_used",
    "last_replan_step",
    "plan_started_step",
}
LOCK_FIELDS = {
    "target",
    "acquired_at",
    "released_at",
    "state",
    "current",
    "reconciliation_events",
}
INTENT_FIELDS = {
    "sequence",
    "role",
    "criterion_index",
    "source_intent_id",
    "intent_id",
    "goal_id",
    "actor",
    "path",
    "verb",
    "target",
    "args",
    "before_image",
    "inverse_args",
    "fencing_token",
    "idempotency_key",
    "idempotent",
    "touches_data",
    "deadline",
    "saga_step",
    "saga_compensation",
    "accepted_at",
    "dispatch_status",
    "dispatched_at",
    "outcome",
    "budget_settlement",
}
OUTCOME_FIELDS = {"status", "result", "reason", "received_at"}
SETTLEMENT_FIELDS = {"settlement", "settled_at"}
AUDIT_FIELDS = {
    "id",
    "occurred_at",
    "actor",
    "action",
    "path",
    "qid_path",
    "qid_type",
    "qid_version",
    "verb",
    "args_hash",
    "result_hash",
    "detail",
    "prev_hash",
    "severity",
    "goal_id",
}
DEPLOY_TIMELINE = [
    "goal.accepted",
    "verb.dispatch_accepted",
    "intent.result",
    "verb.dispatch_accepted",
    "intent.result",
    "goal.status_changed",
    "verb.dispatch_accepted",
    "intent.result",
    "goal.finished",
]

pytestmark = pytest.mark.skipif(
    sys.platform != "linux"
    or os.geteuid() != 0
    or os.environ.get("FOUETTES_E2E_HARNESS_SANDBOX_READY") != "1",
    reason="real audit-rendering scenarios require a prepared privileged Linux orchestrator",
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


def run_successful_deploy(environment) -> tuple[str, dict]:
    environment.register_sample_verbs()
    environment.start_hub()
    environment.start_agent()
    goal_id = environment.submit_goal()
    return goal_id, environment.wait_for_goal(goal_id, "success", timeout=30)


def assert_complete_deploy_report(environment, goal_id: str, report: dict) -> None:
    assert set(report) == GOAL_REPORT_FIELDS
    assert report["schema_version"] == 1
    assert report["goal_id"] == goal_id
    assert report["goal_kind"] == "deploy"
    assert report["target_service"] == environment.node_name
    assert report["target_node"] == environment.node_name
    assert report["status"] == "success"
    assert isinstance(report["created_at"], int)
    assert report["finished_at"] >= report["created_at"]
    assert len(report["manifest_hash"]) == 64
    assert report["spec"] == {
        "goal": "deploy",
        "target": {
            "svc": environment.node_name,
            "nodes": {"selector": {}},
        },
        "constraints": [],
        "budget": {"deadline": 600_000},
        "success": [
            {
                "probe": f"svc/{environment.node_name}.healthy",
                "duration": 1000,
            }
        ],
        "rollback": {
            "scope": "failed-stage",
            "approval": "human-if-data-written",
        },
    }
    assert report["result"] == {"reason": "probes_passed", "state": "success"}

    budget = report["budget"]
    assert set(budget) == BUDGET_FIELDS
    assert budget == {
        "max_actions": 8,
        "max_replans": 2,
        "deadline_ms": 600_000,
        "deadline_at": report["created_at"] + 600_000,
        "compensation_deadline_at": None,
        "replan_cooldown": 3,
        "plan_commit_window": 5,
        "actions_reserved": 0,
        "actions_settled": 3,
        "actions_consumed": 3,
        "compensation_reserved": 0,
        "compensation_settled": 0,
        "compensation_consumed": 0,
        "replans_used": 0,
        "last_replan_step": 0,
        "plan_started_step": 0,
    }

    timeline = report["timeline"]
    assert [entry["action"] for entry in timeline] == DEPLOY_TIMELINE
    assert [entry["id"] for entry in timeline] == sorted(
        entry["id"] for entry in timeline
    )
    for entry in timeline:
        assert set(entry) == AUDIT_FIELDS
        assert isinstance(entry["occurred_at"], str)
        assert isinstance(entry["actor"], str) and entry["actor"]
        assert entry["path"].startswith("/")
        assert isinstance(entry["qid_path"], int)
        assert isinstance(entry["qid_type"], int)
        assert isinstance(entry["qid_version"], int)
        assert entry["verb"] is None or isinstance(entry["verb"], str)
        for hash_field in ("args_hash", "result_hash"):
            assert entry[hash_field] is None or (
                isinstance(entry[hash_field], str) and len(entry[hash_field]) == 64
            )
        assert isinstance(entry["detail"], dict)
        assert entry["prev_hash"] is None
        assert entry["severity"] == "info"
        assert entry["goal_id"] == goal_id
    accepted = timeline[0]
    finished = timeline[-1]
    assert report["actor"] == accepted["actor"]
    assert accepted["verb"] is None
    assert accepted["args_hash"] == report["manifest_hash"]
    assert accepted["result_hash"] is None
    assert timeline[1]["verb"] == "svc.deploy"
    assert len(timeline[1]["args_hash"]) == 64
    assert timeline[1]["result_hash"] is None
    assert finished["verb"] is None
    assert finished["args_hash"] is None
    assert len(finished["result_hash"]) == 64
    assert accepted["detail"] == {
        "goal_id": goal_id,
        "manifest_hash": report["manifest_hash"],
        "manifest_hash_source": "deterministic-cbor",
        "target_node": environment.node_name,
        "target_service": environment.node_name,
    }
    assert finished["detail"] == {
        "finished_at": report["finished_at"],
        "goal_id": goal_id,
        "status": "success",
    }

    locks = report["locks"]
    assert set(locks) == LOCK_FIELDS
    assert locks == {
        "target": {
            "service": environment.node_name,
            "node": environment.node_name,
        },
        "acquired_at": accepted["occurred_at"],
        "released_at": finished["occurred_at"],
        "state": "released",
        "current": [],
        "reconciliation_events": [],
    }
    assert report["approval"] is None

    intents = report["intents"]
    assert len(intents) == 3
    expected_work = [
        (
            "action",
            "svc.deploy",
            {"message": "candidate", "port": 0, "version": "candidate"},
            {"message": "baseline", "port": 0, "version": "baseline"},
            None,
            "svc.rollback-deploy",
        ),
        ("action", "svc.start", {}, {}, None, "svc.stop"),
        ("probe", "svc.healthy", {}, None, 0, "svc.healthy"),
    ]
    for sequence, (intent, expected) in enumerate(
        zip(intents, expected_work, strict=True)
    ):
        role, verb, args, inverse_args, criterion_index, compensation = expected
        assert set(intent) == INTENT_FIELDS
        assert intent["sequence"] == sequence
        assert intent["role"] == role
        assert intent["criterion_index"] == criterion_index
        assert intent["source_intent_id"] is None
        assert intent["goal_id"] == goal_id
        assert intent["actor"] == "hub-goal-engine"
        assert intent["verb"] == verb
        assert intent["target"] == f"/svc/{environment.node_name}"
        assert intent["path"] == f"/svc/{environment.node_name}/ctl/{verb}"
        assert intent["args"] == args
        before_image = intent["before_image"]
        assert set(before_image) == {"path", "qid", "target"}
        assert before_image["path"] == intent["path"]
        assert before_image["target"] == intent["target"]
        assert set(before_image["qid"]) == {"path", "type", "version"}
        assert isinstance(before_image["qid"]["path"], int)
        assert before_image["qid"]["type"] == 0
        assert before_image["qid"]["version"] == 0
        assert intent["inverse_args"] == inverse_args
        assert intent["fencing_token"] > 0
        assert isinstance(intent["idempotency_key"], str)
        assert intent["idempotency_key"]
        assert intent["idempotent"] is True
        assert intent["touches_data"] is False
        assert intent["deadline"] >= intent["accepted_at"]
        assert intent["saga_step"] == 0
        assert intent["saga_compensation"] == [compensation]
        assert intent["dispatch_status"] == "sent"
        assert isinstance(intent["dispatched_at"], int)
        outcome = intent["outcome"]
        assert set(outcome) == OUTCOME_FIELDS
        assert outcome == {
            "status": "result",
            "result": {},
            "reason": None,
            "received_at": outcome["received_at"],
        }
        assert outcome["received_at"] >= intent["accepted_at"]
        settlement = intent["budget_settlement"]
        assert set(settlement) == SETTLEMENT_FIELDS
        assert settlement["settlement"] == "result"
        assert settlement["settled_at"] >= intent["accepted_at"]
    assert len({intent["intent_id"] for intent in intents}) == 3
    assert [intent["fencing_token"] for intent in intents] == sorted(
        intent["fencing_token"] for intent in intents
    )


def assert_human_report(environment, goal_id: str) -> None:
    human = environment.run_cli("goal", "show", goal_id)
    assert human.returncode == 0, human.stdout + human.stderr
    assert human.stderr == ""
    for expected in (
        f"Goal {goal_id}",
        "status: success",
        "Spec:",
        "Terminal result:",
        '"state": "success"',
        "Budget:",
        "actions: consumed=3 settled=3 in_flight=0 max=8",
        "Locks:",
        "state: released",
        "Intents:",
        "[0] action",
        "[1] action",
        "[2] probe",
        "criterion_index=0",
        "outcome: status=result",
        "Timeline:",
        "goal.accepted",
        "intent.result",
        "goal.finished",
    ):
        assert expected in human.stdout


def test_goal_show_when_deploy_finishes_renders_every_decision_and_work_field(
    process_environment,
):
    environment = process_environment
    goal_id, report = run_successful_deploy(environment)

    assert_complete_deploy_report(environment, goal_id, report)
    assert_human_report(environment, goal_id)


def test_goal_show_when_finished_goal_turns_cold_hides_namespace_but_preserves_report(
    process_environment,
):
    environment = process_environment
    goal_id, hot_report = run_successful_deploy(environment)
    with sqlite3.connect(environment.hub_database_path) as connection:
        audit_before = connection.execute("SELECT * FROM audit ORDER BY id").fetchall()
        connection.execute(
            "UPDATE goals SET finished_at = finished_at - ? WHERE id = ?",
            (EIGHT_DAYS_MS, goal_id),
        )

    with open_operations(environment) as operations:
        _, missing = operations.walk(f"/goal/{goal_id}")
        # NOTE: a missing final walk element returns a partial Rwalk containing only /goal.
        # 末级路径不存在时返回部分 Rwalk，其中只含 /goal。
        assert missing[0] == 111
        assert int.from_bytes(missing[3:5], "little") == 1
        assert operations.directory_names("/goal") == ["new"]

    cold_report = environment.goal_show(goal_id)
    expected_report = dict(hot_report)
    expected_report["finished_at"] -= EIGHT_DAYS_MS
    assert cold_report == expected_report
    assert_human_report(environment, goal_id)
    with sqlite3.connect(
        f"file:{environment.hub_database_path}?mode=ro", uri=True
    ) as connection:
        audit_after = connection.execute("SELECT * FROM audit ORDER BY id").fetchall()
    assert audit_after == audit_before
