//// Pure view, key-class and synthetic-mode contract tests.
//// 纯视图、密钥类别与合成 mode 契约测试。

import authz/identity
import authz/mode
import authz/view
import gleam/list
import namespace/projection
import qid

pub fn key_class_when_reserved_is_not_assignable_test() {
  list.each([identity.Audit], fn(key_class) {
    let assert Error(identity.KeyClassUnavailable(key_class: actual)) =
      identity.assign("reserved", key_class, "people", "reserved-fingerprint")
    assert actual == key_class
  })

  let assert Ok(operations) =
    identity.assign(
      "operations",
      identity.Operations,
      "people",
      "operations-fingerprint",
    )
  let assert Ok(development) =
    identity.assign(
      "development",
      identity.Development,
      "people",
      "development-fingerprint",
    )
  assert identity.key_class(operations) == identity.Operations
  assert identity.key_class(development) == identity.Development
}

pub fn view_when_identity_differs_isolates_node_without_prefix_leaks_test() {
  let assert Ok(operations) =
    identity.assign(
      "operations",
      identity.Operations,
      "people",
      "operations-fingerprint",
    )
  let assert Ok(development) =
    identity.assign(
      "development",
      identity.Development,
      "people",
      "development-fingerprint",
    )
  let operations_view = view.for_identity(operations)
  let development_view = view.for_identity(development)

  assert view.is_visible(operations_view, "/")
  assert view.is_visible(development_view, "/")
  assert view.is_visible(operations_view, "/node")
  assert view.is_visible(operations_view, "/node/node-1")
  assert !view.is_visible(development_view, "/node")
  assert !view.is_visible(development_view, "/node/node-1")
  assert !view.is_visible(operations_view, "/node-other")
  assert view.is_visible(development_view, "/svc/web/ctl/svc.deploy")
}

pub fn authorize_when_mode_differs_enforces_read_and_write_independently_test() {
  let assert Ok(development) =
    identity.assign(
      "development",
      identity.Development,
      "people",
      "development-fingerprint",
    )
  let current = view.for_identity(development)

  assert view.authorize(current, "/sys/status", view.Read) == Ok(Nil)
  assert view.authorize(current, "/sys/status", view.Write)
    == Error(view.OperationDenied)
  assert view.authorize(current, "/svc/web/ctl/svc.deploy", view.Write)
    == Ok(Nil)
  assert view.authorize(current, "/goal/new", view.Write) == Ok(Nil)
  assert view.authorize(current, "/goal/new", view.Read)
    == Error(view.OperationDenied)
  assert view.authorize(current, "/svc/web/ctl/svc.deploy", view.Read)
    == Ok(Nil)
  assert view.authorize(current, "/goal/goal-1/ctl/approve-rollback", view.Read)
    == Error(view.NotVisible)
  assert view.authorize(current, "/svc/web/ctl", view.Read) == Ok(Nil)
  assert view.authorize(current, "/node", view.Stat) == Error(view.NotVisible)
}

pub fn approve_rollback_when_key_class_differs_exposes_only_operations_and_emergency_test() {
  let assert Ok(operations) =
    identity.assign(
      "operations",
      identity.Operations,
      "people",
      "operations-fingerprint",
    )
  let assert Ok(development) =
    identity.assign(
      "development",
      identity.Development,
      "people",
      "development-fingerprint",
    )
  let assert Ok(emergency) =
    identity.assign(
      "emergency",
      identity.Emergency,
      "people",
      "emergency-fingerprint",
    )
  let path = "/goal/goal-1/ctl/approve-rollback"
  assert view.authorize(view.for_identity(operations), path, view.Write)
    == Ok(Nil)
  assert view.authorize(view.for_identity(operations), path, view.Read)
    == Error(view.OperationDenied)
  assert view.authorize(view.for_identity(emergency), path, view.Write)
    == Ok(Nil)
  assert view.authorize(view.for_identity(development), path, view.Write)
    == Error(view.NotVisible)
  assert !view.is_visible(view.for_identity(development), path)
  assert view.authorize(view.for_identity(emergency), "/goal/new", view.Write)
    == Error(view.NotVisible)
}

pub fn mode_when_entry_kind_differs_returns_only_synthetic_permissions_test() {
  assert mode.for_entry(entry("/", projection.Directory)) == 2_147_483_968
  assert mode.for_entry(entry("/config", projection.Directory)) == 2_147_484_096
  assert mode.for_entry(entry("/sys/status", projection.File)) == 256
  assert mode.for_entry(entry("/svc/web/ctl/svc.deploy", projection.File))
    == 384
  assert mode.for_entry(entry("/goal/new", projection.File)) == 128
}

fn entry(path: String, kind: projection.EntryKind) -> projection.Entry {
  let qid_type = case kind {
    projection.Directory -> qid.Directory
    projection.File -> qid.File
  }
  let assert Ok(entry_qid) = qid.from_path(path, qid_type, 0)
  projection.Entry(path:, kind:, qid: entry_qid, content: <<>>)
}
