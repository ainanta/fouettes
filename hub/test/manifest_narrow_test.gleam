//// Narrowing merge invariants for constraints and all five budget dimensions.
//// constraints 与全部五个预算维度的收窄合并不变量。

import gleam/option.{None, Some}
import manifest/narrow
import manifest/types

pub fn merge_defaults_when_goal_omits_budget_inherits_playbook_test() {
  let defaults = playbook_defaults()
  assert narrow.merge_defaults(defaults, minimal_manifest())
    == types.Narrowed(
      constraints: defaults.constraints,
      budget: defaults.budget,
    )
}

pub fn merge_defaults_when_goal_is_stricter_uses_goal_for_every_dimension_test() {
  let manifest =
    types.Manifest(
      ..minimal_manifest(),
      budget: types.Budget(
        max_actions: Some(4),
        max_replans: Some(1),
        deadline: Some(types.Duration(milliseconds: 300_000)),
        replan_cooldown: Some(8),
        plan_commit_window: Some(9),
      ),
    )
  assert narrow.merge_defaults(playbook_defaults(), manifest).budget
    == types.BudgetLimits(
      max_actions: 4,
      max_replans: 1,
      deadline: types.Duration(milliseconds: 300_000),
      replan_cooldown: 8,
      plan_commit_window: 9,
    )
}

pub fn merge_defaults_when_goal_is_looser_clamps_every_dimension_test() {
  let defaults = playbook_defaults()
  let manifest =
    types.Manifest(
      ..minimal_manifest(),
      budget: types.Budget(
        max_actions: Some(20),
        max_replans: Some(9),
        deadline: Some(types.Duration(milliseconds: 3_600_000)),
        replan_cooldown: Some(2),
        plan_commit_window: Some(3),
      ),
    )
  assert narrow.merge_defaults(defaults, manifest).budget == defaults.budget
}

pub fn merge_defaults_when_constraints_overlap_preserves_union_and_order_test() {
  let manifest =
    types.Manifest(..minimal_manifest(), constraints: [
      types.NoTouch(path: "svc/db"),
      types.NoTouch(path: "svc/audit"),
    ])
  assert narrow.merge_defaults(playbook_defaults(), manifest).constraints
    == [
      types.NoTouch(path: "svc/db"),
      types.NoTouch(path: "svc/queue"),
      types.NoTouch(path: "svc/audit"),
    ]
}

fn playbook_defaults() -> types.PlaybookDefaults {
  types.PlaybookDefaults(
    constraints: [
      types.NoTouch(path: "svc/db"),
      types.NoTouch(path: "svc/queue"),
    ],
    budget: types.BudgetLimits(
      max_actions: 10,
      max_replans: 4,
      deadline: types.Duration(milliseconds: 600_000),
      replan_cooldown: 5,
      plan_commit_window: 6,
    ),
  )
}

fn minimal_manifest() -> types.Manifest {
  types.Manifest(
    goal: types.Deploy,
    target: types.Target(svc: "web", nodes: types.Nodes(selector: [])),
    constraints: [],
    budget: types.Budget(
      max_actions: None,
      max_replans: None,
      deadline: None,
      replan_cooldown: None,
      plan_commit_window: None,
    ),
    strategy: None,
    success: [],
    abort: None,
    delivery: None,
    rollback: None,
  )
}
