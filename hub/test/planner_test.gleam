//// Server playbook parsing and deterministic example-plan validation.
//// 服务端 playbook 解析与确定性示例计划验证。

import goal/planner
import simplifile

pub fn example_playbook_when_parsed_accepts_all_exit_criterion_plans_test() {
  let assert Ok(source) = simplifile.read("../examples/playbook.json")
  let assert Ok(plans) = planner.parse(source)
  let assert Ok([deploy, start]) = planner.actions(plans, "deploy", "web")
  assert deploy.verb == "svc.deploy"
  assert start.verb == "svc.start"
  let assert Ok([_]) = planner.actions(plans, "heal", "web")
  let assert Ok([write]) = planner.actions(plans, "deploy", "db")
  assert write.verb == "db.write"
  assert planner.actions(plans, "heal", "db") == Error(Nil)
}

pub fn playbook_when_cbor_is_not_deterministic_rejects_test() {
  let source =
    "{\"plans\":[{\"goal\":\"deploy\",\"service\":\"web\",\"actions\":[{\"verb\":\"svc.start\",\"args_hex\":\"a203040102\",\"inverse_args_hex\":\"a0\"}]}]}"
  assert planner.parse(source) == Error("playbook CBOR is invalid")
}
