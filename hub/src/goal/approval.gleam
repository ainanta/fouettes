//// Authorized human approval and asynchronous rollback continuation dispatch.
//// 经鉴权的人工批准与异步回滚续作分发。

import authz/identity.{type Identity}
import cbor_gleam as cbor
import gleam/bit_array
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import goal/budget
import goal/engine
import intent
import qid
import store/approval as approval_store
import store/audit
import store/budget as budget_store
import store/connection.{type Store}
import store/journal
import store/node_identity
import store/orchestration as orchestration_store
import verb/agent_channel
import verb/runtime

/// Summary: replaceable infrastructure boundaries for approval writes.
/// 批准写入使用的可替换基础设施边界。
/// Invariants: fencing_token runs inside the approval BEGIN IMMEDIATE transaction and
/// must never begin, commit or roll back its own transaction.
/// 不变量：fencing_token 在批准的 BEGIN IMMEDIATE 事务内运行，绝不自行开启、提交或回滚事务。
pub type Dependencies {
  Dependencies(
    metadata: runtime.ApprovalSource,
    fencing_token: node_identity.TokenSource,
    sender: agent_channel.Sender,
  )
}

/// Summary: one accepted continuation; acceptance never means rollback completion.
/// 一个已受理续作；受理绝不表示回滚完成。
pub type Accepted {
  Accepted(intent: intent.Intent, node_name: String, body_size: Int)
}

/// Summary: approval validation, persistence and dispatch failures.
/// 批准校验、持久化与分发失败。
pub type ApprovalError {
  NotAuthorized
  InvalidBody
  GoalNotFound
  InvalidArguments
  InvalidControlPath
  StoreError(error: approval_store.ApprovalError)
  BudgetExceeded(dimension: budget.Dimension)
  BudgetFailed(error: budget_store.BudgetError)
  InterventionFailed(error: engine.EngineError)
  FencingFailed(error: node_identity.IdentityError)
  IntentEncodingFailed(error: intent.IntentError)
  SendFailed(error: agent_channel.SendError)
}

/// Summary: builds production approval dependencies with injected clock, entropy and transport.
/// 使用注入时钟、熵源与传输构造生产批准依赖。
pub fn dependencies(
  sender: agent_channel.Sender,
  fencing_token: node_identity.TokenSource,
) -> Dependencies {
  Dependencies(metadata: runtime.approval_metadata, fencing_token:, sender:)
}

/// Summary: returns a goal identifier only for the exact approve-rollback control path.
/// 仅对精确的 approve-rollback 控制路径返回 goal 标识。
pub fn goal_id_from_path(path: String) -> option.Option(String) {
  case string.split(path, "/") {
    ["", "goal", goal_id, "ctl", "approve-rollback"] if goal_id != "" ->
      Some(goal_id)
    _ -> None
  }
}

/// Summary: external approval schema with an optional stale-guard Intent identifier.
/// 外部批准 schema，可带防闸门换代的 Intent 标识。
/// Invariants: `{}` remains valid for existing callers; the guarded form is a closed map.
/// 不变量：`{}` 继续兼容既有调用方；带保护形式是封闭 map。
pub fn request_schema() -> BitArray {
  cbor.encode(
    cbor.Map([
      #(
        cbor.Text("choice"),
        cbor.Array([
          cbor.Map([]),
          cbor.Map([
            #(cbor.Text("expected_intent_id"), cbor.Text("bytes")),
          ]),
        ]),
      ),
    ]),
  )
}

/// Summary: authorizes an operations or emergency key, persists one continuation and dispatches it.
/// 鉴权运维或紧急密钥，持久化一个续作并分发。
/// Invariants: an optional expected original is rechecked in the approval transaction;
/// repeated approval reuses the durable continuation and no Agent result is awaited.
/// 可选 expected original 在批准事务内复核；重复批准复用持久续作且不等待 Agent 结果。
pub fn execute(
  store: Store,
  goal_id: String,
  actor: Identity,
  body: BitArray,
  dependencies: Dependencies,
) -> Result(Accepted, ApprovalError) {
  use _ <- result.try(require_authorized(actor))
  use expected_original <- result.try(parse_expected_original(body))
  use gate <- result.try(
    approval_store.get(store, goal_id)
    |> result.map_error(fn(error) { StoreError(approval_store.SqlError(error)) })
    |> result.try(fn(gate) {
      case gate {
        Some(gate) -> Ok(gate)
        None -> Error(GoalNotFound)
      }
    }),
  )
  use original <- result.try(
    approval_store.load_intent(store, gate.original_intent_id)
    |> result.map_error(StoreError),
  )
  use node_name <- result.try(node_name(original))
  let metadata = dependencies.metadata()
  use args <- result.try(approved_args(original.args, goal_id))
  let continuation = fn(fencing_token) {
    intent.Intent(
      ..original,
      intent_id: metadata.intent_id,
      idempotency_key: metadata.idempotency_key,
      fencing_token:,
      args:,
    )
  }
  let severity = case identity.key_class(actor) {
    identity.Emergency -> audit.Emergency
    _ -> audit.Info
  }
  use approved <- result.try(
    case
      approval_store.approve(
        store,
        goal_id,
        expected_original,
        continuation,
        dependencies.fencing_token,
        node_name,
        identity.fingerprint(actor),
        metadata.occurred_at,
        severity,
        metadata.accepted_at,
      )
    {
      Ok(approved) -> Ok(approved)
      Error(approval_store.JournalError(journal.BudgetFailed(budget_store.LimitExceeded(
        dimension,
      )))) ->
        case
          engine.intervene(
            store,
            goal_id,
            dimension,
            identity.fingerprint(actor),
            metadata.occurred_at,
            metadata.accepted_at,
          )
        {
          Ok(_) -> Error(BudgetExceeded(dimension:))
          Error(error) -> Error(InterventionFailed(error:))
        }
      Error(error) ->
        Error(case error {
          approval_store.FencingFailed(error) -> FencingFailed(error)
          _ -> StoreError(error)
        })
    },
  )
  use encoded <- result.try(
    intent.encode(approved) |> result.map_error(IntentEncodingFailed),
  )
  let send_result = dependencies.sender(node_name, encoded)
  let dispatch_status = case send_result {
    Ok(Nil) -> orchestration_store.Sent
    Error(_) -> orchestration_store.Failed
  }
  let _ =
    orchestration_store.mark_dispatch(
      store,
      approved.intent_id,
      dispatch_status,
      metadata.accepted_at,
    )
  use _ <- result.try(case send_result {
    Ok(Nil) -> Ok(Nil)
    Error(send_error) ->
      case
        budget_store.settle(
          store,
          approved.intent_id,
          goal_id,
          budget.DispatchFailed,
          metadata.accepted_at,
        )
      {
        Ok(_) -> Error(SendFailed(error: send_error))
        Error(error) -> Error(BudgetFailed(error:))
      }
  })
  Ok(Accepted(
    intent: approved,
    node_name:,
    body_size: bit_array.byte_size(body),
  ))
}

fn require_authorized(actor: Identity) -> Result(Nil, ApprovalError) {
  case identity.key_class(actor) {
    identity.Operations | identity.Emergency -> Ok(Nil)
    identity.Audit | identity.Development -> Error(NotAuthorized)
  }
}

fn parse_expected_original(
  body: BitArray,
) -> Result(option.Option(BitArray), ApprovalError) {
  case cbor.decode(body) {
    Ok(cbor.Map([])) -> Ok(None)
    Ok(cbor.Map([
      #(
        cbor.Text("expected_intent_id"),
        cbor.Bytes(<<identifier:bytes-size(16)>>),
      ),
    ])) -> Ok(Some(identifier))
    _ -> Error(InvalidBody)
  }
}

fn node_name(work_order: intent.Intent) -> Result(String, ApprovalError) {
  case string.starts_with(work_order.target, "/svc/") {
    True -> {
      let name = string.drop_start(work_order.target, 5)
      case name != "" && !string.contains(name, "/") {
        True -> Ok(name)
        False -> Error(InvalidArguments)
      }
    }
    False -> Error(InvalidArguments)
  }
}

fn approved_args(
  original: BitArray,
  goal_id: String,
) -> Result(BitArray, ApprovalError) {
  use decoded <- result.try(
    cbor.decode(original) |> result.replace_error(InvalidArguments),
  )
  case decoded {
    cbor.Map(entries) -> {
      let base_entries =
        list.filter(entries, fn(entry) { entry.0 != cbor.Text("approval") })
      use _ <- result.try(case valid_snapshot_fields(base_entries) {
        True -> Ok(Nil)
        False -> Error(InvalidArguments)
      })
      use qid_path <- result.try(
        qid.hash_path(approval_store.control_path(goal_id))
        |> result.replace_error(InvalidControlPath),
      )
      let approval =
        cbor.Map([
          #(cbor.Text("goal_id"), cbor.Text(goal_id)),
          #(cbor.Text("qid_path"), cbor.Uint(qid_path)),
        ])
      Ok(
        cbor.encode(
          cbor.Map([#(cbor.Text("approval"), approval), ..base_entries]),
        ),
      )
    }
    _ -> Error(InvalidArguments)
  }
}

fn valid_snapshot_fields(entries: List(#(cbor.Value, cbor.Value))) -> Bool {
  has_text_field(entries, "service")
  && has_text_field(entries, "snapshot_id")
  && case list.length(entries) {
    2 -> True
    3 -> has_text_field(entries, "unit")
    _ -> False
  }
}

fn has_text_field(
  entries: List(#(cbor.Value, cbor.Value)),
  name: String,
) -> Bool {
  case list.key_find(entries, cbor.Text(name)) {
    Ok(cbor.Text(_)) -> True
    _ -> False
  }
}
