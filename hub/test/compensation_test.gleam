//// Snapshot inverse binding and rollback policy tests.
//// 快照逆操作绑定与回滚策略测试。

import cbor_gleam as cbor
import gleam/list
import goal/compensation
import intent

const snapshot_id = "01ARZ3NDEKTSV4RRFFQ69G5FAV"

pub fn effective_rollback_when_any_policy_is_not_rollback_rejects_widening_test() {
  assert compensation.effective_rollback(True, ["rollback", "rollback"])
  assert !compensation.effective_rollback(True, ["rollback", "abort"])
  assert !compensation.effective_rollback(True, ["unknown"])
  assert !compensation.effective_rollback(False, ["rollback"])
}

pub fn bind_snapshot_when_template_is_valid_returns_complete_inverse_test() {
  let original = work(True, "quarantine-restore")
  let template = inverse_template("web", [])
  let assert Ok(completed) =
    compensation.bind_snapshot(original, template, snapshot_id)
  let assert Ok(cbor.Map(entries)) = cbor.decode(completed)
  assert list.key_find(entries, cbor.Text("snapshot_id"))
    == Ok(cbor.Text(snapshot_id))
  let assert Ok(plan) = compensation.inverse_plan(original, completed)
  assert plan.name == "quarantine-restore"
  assert plan.kind == compensation.QuarantineRestore
}

pub fn bind_snapshot_when_reference_or_template_mismatches_rejects_test() {
  let original = work(True, "quarantine-restore")
  let valid = inverse_template("web", [])
  let wrong_service = inverse_template("db", [])
  let already_bound =
    inverse_template("web", [#("snapshot_id", cbor.Text(snapshot_id))])
  assert compensation.bind_snapshot(original, valid, "not-a-ulid")
    == Error(compensation.InvalidInverseArguments)
  assert compensation.bind_snapshot(original, wrong_service, snapshot_id)
    == Error(compensation.InvalidInverseArguments)
  assert compensation.bind_snapshot(original, already_bound, snapshot_id)
    == Error(compensation.InvalidInverseArguments)
  assert compensation.bind_snapshot(work(False, "svc.stop"), valid, snapshot_id)
    == Error(compensation.InvalidInverseArguments)
  assert compensation.bind_snapshot(
      work(True, "db.rollback"),
      valid,
      snapshot_id,
    )
    == Error(compensation.UnsafeDataInverse)
}

fn work(touches_data: Bool, inverse: String) -> intent.Intent {
  intent.Intent(
    intent_id: <<7, 0:120>>,
    goal_id: "01ARZ3NDEKTSV4RRFFQ69G5FAV",
    fencing_token: 1,
    idempotency_key: "key",
    idempotent: False,
    touches_data:,
    verb: "db.write",
    target: "/svc/web",
    args: <<0xa0>>,
    deadline: 1000,
    saga: intent.Saga(step: 0, compensation: [inverse]),
  )
}

fn inverse_template(
  service: String,
  extra: List(#(String, cbor.Value)),
) -> BitArray {
  let fields = [#("service", cbor.Text(service)), ..extra]
  cbor.encode(
    cbor.Map(list.map(fields, fn(field) { #(cbor.Text(field.0), field.1) })),
  )
}
