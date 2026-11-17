//// Central M0 availability rejection table for fully parsed Manifest v2 values.
//// 面向完整解析 Manifest v2 值的集中 M0 可用性拒绝表。

import gleam/option.{type Option, None, Some}
import goal/rejection.{type Rejection}
import manifest/types

/// Summary: one data-driven availability rule evaluated after registry and selector checks.
/// 在注册表与 selector 检查后求值的一条数据驱动可用性规则。
/// Invariants: field, capability and M1 prerequisite are non-empty readiness metadata;
/// rejection.field duplicates field for the structured client error.
/// 不变量：字段路径、绑定能力和 M1 前置条件均为非空 readiness 元数据；
/// rejection.field 为结构化客户端错误重复记录相同字段路径。
pub type Rule {
  Rule(
    field: String,
    capability: String,
    m1_prerequisite: String,
    rejection: Rejection,
    matches: fn(types.Manifest) -> Bool,
  )
}

/// Summary: returns the complete M0 static rejection table in evaluation order.
/// 按求值顺序返回完整 M0 静态拒绝表。
/// Invariants: schema-only modules never import this table; M1 enables a capability
/// by deleting its row rather than changing Manifest parsing.
/// 不变量：schema 模块不导入此表；M1 通过删除对应行启用能力，不修改 Manifest 解析。
pub fn rules() -> List(Rule) {
  [
    // NOTE: M1 switch: delete this row when multi-node saga orchestration lands.
    // M1 切换：多节点 saga 编排落地时删除此行。
    Rule(
      field: "strategy.canary",
      capability: "multi-node saga orchestration",
      m1_prerequisite: "durable saga state, multi-node planning, compensation, recovery, and exactly-once intent settlement are implemented",
      rejection: rejection.Rejection(
        code: "reserved_strategy_canary",
        field: "strategy.canary",
        reason: "strategy.canary is reserved until M1",
        reserved_until: Some("M1"),
      ),
      matches: fn(manifest) { manifest.strategy != None },
    ),
    // NOTE: M1 switch: delete this row when offline queued delivery lands.
    // M1 切换：离线排队投递落地时删除此行。
    Rule(
      field: "delivery.queue",
      capability: "offline node queue and intent delivery",
      m1_prerequisite: "durable offline queue, TTL expiry, target-lock queueing, retry, and fenced intent delivery are implemented",
      rejection: rejection.Rejection(
        code: "reserved_delivery_queue",
        field: "delivery.queue",
        reason: "delivery.queue is reserved until M1; only immediate is available in M0",
        reserved_until: Some("M1"),
      ),
      matches: fn(manifest) {
        case manifest.delivery {
          Some(types.Queue(..)) -> True
          Some(types.Immediate) | None -> False
        }
      },
    ),
    // NOTE: M1 switch: delete this row when canary batches make failure rates meaningful;
    // M0 probe handling always treats any failed probe as the abort trigger.
    // M1 切换：canary 批次使失败率具备语义时删除此行；M0 探活以任一失败作为中止触发。
    Rule(
      field: "abort.probe-fail-rate",
      capability: "canary-batch probe failure-rate aborts",
      m1_prerequisite: "canary batches and per-batch probe accounting define and test the percentage trigger",
      rejection: rejection.Rejection(
        code: "reserved_abort_probe_fail_rate",
        field: "abort.probe-fail-rate",
        reason: "abort.probe-fail-rate percentages are reserved until M1; M0 aborts on any probe failure",
        reserved_until: Some("M1"),
      ),
      matches: fn(manifest) { manifest.abort != None },
    ),
  ]
}

/// Summary: returns the first matching M0 rejection, or None when the manifest is available.
/// 返回首条匹配的 M0 拒绝；Manifest 在 M0 可用时返回 None。
pub fn check(manifest: types.Manifest) -> Option(Rejection) {
  find_rejection(rules(), manifest)
}

fn find_rejection(
  remaining: List(Rule),
  manifest: types.Manifest,
) -> Option(Rejection) {
  case remaining {
    [] -> None
    [rule, ..rest] ->
      case rule.matches(manifest) {
        True -> Some(rule.rejection)
        False -> find_rejection(rest, manifest)
      }
  }
}
