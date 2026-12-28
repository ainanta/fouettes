//// Ordered Twrite pipeline: authorize, dispatch, journal with target-lock check,
//// encode, send. 有序 Twrite 管道：鉴权、调度、journal（内含目标锁检查）、编码、发送。
////
//// NOTE: returning Accepted never means the agent finished execution.
//// 返回 Accepted 绝不表示 agent 已完成执行。

import authz/identity.{type Identity}
import authz/view.{type View}
import bridge
import cbor_gleam as cbor
import gleam/bit_array
import gleam/list
import gleam/option
import gleam/result
import gleam/string
import goal/approval as goal_approval
import goal/budget
import goal/engine
import goal/runtime as goal_runtime
import intent
import namespace/projection
import qid
import sqlight
import store/audit
import store/budget as budget_store
import store/connection.{type Store}
import store/journal
import store/node_identity
import store/qid_versions
import store/registry
import store/target_lock
import verb/agent_channel
import verb/precondition
import verb/runtime
import verb/schema

/// Summary: maximum complete Twrite body size (64 KiB). Twrite 完整 body 上限（64 KiB）。
pub const max_body_size = 65_536

/// Summary: connection-bound input decoded from one Twrite operation.
/// 从一次 Twrite 操作解出的连接绑定输入。
pub type Request {
  Request(
    path: String,
    visibility: View,
    connection_identity: Identity,
    body: BitArray,
  )
}

/// Summary: read-only condition facts supplied without hiding IO in the evaluator.
/// 以显式注入方式提供只读条件事实，避免在求值器中隐藏 IO。
pub type ConditionSource =
  fn(Store, projection.ServiceSource) ->
    Result(precondition.Context, projection.ProjectionError)

/// Summary: replaceable side-effect boundaries in their required call order.
/// 必须按序调用的可替换副作用边界。
pub type Dependencies {
  Dependencies(
    conditions: ConditionSource,
    context: runtime.Source,
    fencing_token: node_identity.TokenSource,
    journal: journal.Writer,
    sender: agent_channel.Sender,
    occurred_at: fn() -> String,
  )
}

/// Summary: successful asynchronous acceptance after channel handoff.
/// body_size is the original external JSON size or internal CBOR size.
/// 通道交接成功后的异步受理结果；body_size 为原始外部 JSON 或内部 CBOR 字节数。
pub type Accepted {
  Accepted(intent: intent.Intent, before_image: BitArray, body_size: Int)
}

/// Summary: stage-specific pipeline failures suitable for deterministic Rerror mapping.
/// 适合确定性映射为 Rerror 的分阶段管道失败。
pub type PipelineError {
  BodyTooLarge(size: Int, limit: Int)
  AuthorizationFailed(error: view.AuthError)
  ApprovalFailed(error: goal_approval.ApprovalError)
  InvalidTarget(path: String)
  RegistryFailed(error: registry.LookupError)
  ProjectionFailed(error: projection.ProjectionError)
  VerbNotApplicable(verb: String, applies_to: String)
  ArgumentsMalformed(error: cbor.CborError)
  BridgeFailed(error: bridge.BridgeError)
  ArgumentsRejected(error: schema.SchemaError)
  ConditionsUnavailable(error: projection.ProjectionError)
  PreconditionMalformed(error: precondition.ParseError)
  PreconditionFailed(expression: String)
  TargetLockFailed(error: target_lock.LockError)
  FencingFailed(error: node_identity.IdentityError)
  JournalFailed(error: journal.JournalError)
  AuditFailed(error: audit.AuditError)
  BudgetExceeded(dimension: budget.Dimension)
  BudgetFailed(error: budget_store.BudgetError)
  InterventionFailed(error: engine.EngineError)
  IntentEncodingFailed(error: intent.IntentError)
  SendFailed(error: agent_channel.SendError)
}

type Route {
  Route(target: String, node_name: String, verb: String)
}

type BodyEncoding {
  Json
  Cbor
}

/// Summary: production dependencies with the target-lock check inside the
/// journal transaction. 生产依赖，目标锁检查位于 journal 事务内。
/// Side effects: journal and context sources perform storage/clock/entropy IO;
/// the sender stub does not create remote execution. The authoritative lock
/// check and the journal state change share one BEGIN IMMEDIATE transaction.
/// 副作用：journal 与上下文来源执行存储、时钟和熵 IO；发送桩不创建远端执行。
/// 权威锁检查与 journal 状态变更共享一个 BEGIN IMMEDIATE 事务。
pub fn default_dependencies() -> Dependencies {
  Dependencies(
    conditions: live_conditions,
    context: runtime.standalone,
    fencing_token: node_identity.next_fencing_token,
    journal: fn(store, entry) {
      journal.append_with_target_lock(
        store,
        entry,
        target_lock.check_ctl_in_transaction,
      )
    },
    sender: agent_channel.in_process_stub,
    occurred_at: goal_runtime.occurred_at,
  )
}

/// Summary: production dependencies with an explicit transport sender.
/// 使用显式传输 sender 的生产依赖。
/// Side effects: journal/context sources perform IO; sender waits only for channel acceptance.
/// 副作用：journal 与上下文来源执行 IO；sender 只等待通道接受。
pub fn dependencies_with_sender(sender: agent_channel.Sender) -> Dependencies {
  Dependencies(..default_dependencies(), sender:)
}

/// Summary: executes the external JSON Twrite stages in their semantic order.
/// 按语义顺序执行外部 JSON Twrite 的各个阶段。
/// Params: request.body is one complete JSON value; registry schema typing produces
/// the CBOR bytes used by every later stage. request.body 为一个完整 JSON 值；
/// 注册表 schema 定型产生后续所有阶段使用的 CBOR 字节。
/// Returns: Accepted only after durable commit, Intent encoding and channel handoff.
/// 仅在持久化提交、Intent 编码与通道交接成功后返回 Accepted。
/// Errors: any earlier failure prevents every later side effect; no agent result is awaited.
/// 任一前序失败都会阻止后续副作用；绝不等待 agent 执行结果。
pub fn execute(
  store store: Store,
  services services: projection.ServiceSource,
  request request: Request,
  dependencies dependencies: Dependencies,
) -> Result(Accepted, PipelineError) {
  let outcome = execute_request(store, services, request, dependencies)
  let goal_id = case goal_approval.goal_id_from_path(request.path) {
    option.Some(value) -> value
    option.None -> ""
  }
  finish_attempt(
    store,
    request.path,
    request.body,
    Json,
    identity.fingerprint(request.connection_identity),
    goal_id,
    dependencies,
    outcome,
  )
}

fn execute_request(
  store: Store,
  services: projection.ServiceSource,
  request: Request,
  dependencies: Dependencies,
) -> Result(Accepted, PipelineError) {
  let body_size = bit_array.byte_size(request.body)
  case body_size > max_body_size {
    True -> Error(BodyTooLarge(size: body_size, limit: max_body_size))
    False -> {
      use _ <- result.try(
        view.authorize(request.visibility, request.path, view.Write)
        |> result.map_error(AuthorizationFailed),
      )
      case goal_approval.goal_id_from_path(request.path) {
        option.Some(goal_id) -> {
          use body <- result.try(
            bridge.encode(
              body: request.body,
              schema_bytes: goal_approval.request_schema(),
            )
            |> result.map_error(BridgeFailed),
          )
          use accepted <- result.try(
            goal_approval.execute(
              store,
              goal_id,
              request.connection_identity,
              body,
              goal_approval.dependencies(
                dependencies.sender,
                node_identity.next_fencing_token_in_transaction,
              ),
            )
            |> result.map_error(ApprovalFailed),
          )
          Ok(Accepted(
            intent: accepted.intent,
            before_image: <<0xa0>>,
            body_size:,
          ))
        }
        option.None ->
          execute_service(
            store,
            services,
            request.path,
            request.body,
            Json,
            dependencies,
            identity.name(request.connection_identity),
            identity.fingerprint(request.connection_identity),
          )
      }
    }
  }
}

/// Summary: executes the ordinary registered-verb pipeline for a trusted Hub-internal goal.
/// 为受信 Hub 内部 Goal 执行普通注册动词管道。
/// Invariants: body is deterministic CBOR and never enters the JSON bridge; external view
/// authorization is replaced by the internal caller boundary; goal_id associates every
/// pre-acceptance rejection with the same goal audit trail.
/// 不变量：body 为确定性 CBOR，绝不进入 JSON 桥；外部视图鉴权由内部调用边界替代；
/// goal_id 将每次受理前拒绝关联到同一 Goal 审计轨迹。
pub fn execute_internal(
  store store: Store,
  services services: projection.ServiceSource,
  path path: String,
  body body: BitArray,
  actor actor: String,
  goal_id goal_id: String,
  dependencies dependencies: Dependencies,
) -> Result(Accepted, PipelineError) {
  let outcome =
    execute_internal_request(store, services, path, body, actor, dependencies)
  finish_attempt(store, path, body, Cbor, actor, goal_id, dependencies, outcome)
}

fn execute_internal_request(
  store: Store,
  services: projection.ServiceSource,
  path: String,
  body: BitArray,
  actor: String,
  dependencies: Dependencies,
) -> Result(Accepted, PipelineError) {
  let body_size = bit_array.byte_size(body)
  case body_size > max_body_size {
    True -> Error(BodyTooLarge(size: body_size, limit: max_body_size))
    False ->
      case goal_approval.goal_id_from_path(path) {
        option.Some(_) -> Error(InvalidTarget(path:))
        option.None ->
          execute_service(
            store,
            services,
            path,
            body,
            Cbor,
            dependencies,
            actor,
            actor,
          )
      }
  }
}

fn finish_attempt(
  store: Store,
  path: String,
  body: BitArray,
  encoding: BodyEncoding,
  actor_fingerprint: String,
  goal_id: String,
  dependencies: Dependencies,
  outcome: Result(Accepted, PipelineError),
) -> Result(Accepted, PipelineError) {
  case outcome {
    Ok(accepted) -> Ok(accepted)
    Error(JournalFailed(journal.AuditFailed(error))) ->
      Error(AuditFailed(error))
    Error(AuditFailed(error)) -> Error(AuditFailed(error))
    Error(error) ->
      case should_audit_rejection(error) {
        False -> Error(error)
        True ->
          case
            append_rejection(
              store,
              path,
              body,
              encoding,
              actor_fingerprint,
              goal_id,
              dependencies.occurred_at(),
              error,
            )
          {
            Ok(Nil) -> Error(error)
            Error(audit_error) -> Error(AuditFailed(audit_error))
          }
      }
  }
}

fn should_audit_rejection(error: PipelineError) -> Bool {
  case error {
    IntentEncodingFailed(_)
    | SendFailed(_)
    | BudgetFailed(_)
    | ApprovalFailed(goal_approval.IntentEncodingFailed(_))
    | ApprovalFailed(goal_approval.SendFailed(_))
    | ApprovalFailed(goal_approval.BudgetFailed(_)) -> False
    _ -> True
  }
}

fn append_rejection(
  store: Store,
  path: String,
  body: BitArray,
  encoding: BodyEncoding,
  actor: String,
  goal_id: String,
  occurred_at: String,
  error: PipelineError,
) -> Result(Nil, audit.AuditError) {
  case qid.validate_canonical_path(path) {
    Error(_) -> Ok(Nil)
    Ok(_) -> {
      let args_hash = rejected_args_hash(store, path, body, encoding)
      let verb = rejected_verb(path)
      let detail =
        cbor.encode(
          cbor.Map([
            #(cbor.Text("body_size"), cbor.Uint(bit_array.byte_size(body))),
            #(cbor.Text("goal_id"), cbor.Text(goal_id)),
            #(cbor.Text("reason"), cbor.Text(rejection_reason(error))),
          ]),
        )
      let conn = connection.connection(store)
      use _ <- result.try(exec_audit(conn, "BEGIN IMMEDIATE"))
      let outcome = {
        use hash <- result.try(
          qid.hash_path(path)
          |> result.map_error(fn(reason) {
            audit.VersionError(qid_versions.InvalidPath(reason))
          }),
        )
        use qid_version <- result.try(
          qid_versions.current_version(store:, path:)
          |> result.map_error(audit.VersionError),
        )
        let entry =
          audit.Entry(
            occurred_at:,
            actor:,
            action: "verb.dispatch_rejected",
            path:,
            qid_path: qid.path_hash_to_signed(hash),
            qid_type: qid.File,
            qid_version:,
            verb:,
            args_hash:,
            result_hash: option.None,
            detail:,
          )
        case goal_id {
          "" ->
            audit.insert_with_severity(store:, entry:, severity: audit.Warning)
            |> result.map_error(audit.SqlError)
          goal_id ->
            audit.insert_for_goal(
              store:,
              entry:,
              goal_id:,
              severity: audit.Warning,
            )
        }
      }
      case outcome {
        Ok(Nil) ->
          case exec_audit(conn, "COMMIT") {
            Ok(Nil) -> Ok(Nil)
            Error(error) -> {
              let _ = sqlight.exec("ROLLBACK", on: conn)
              Error(error)
            }
          }
        Error(error) -> {
          let _ = sqlight.exec("ROLLBACK", on: conn)
          Error(error)
        }
      }
    }
  }
}

fn rejected_args_hash(
  store: Store,
  path: String,
  body: BitArray,
  encoding: BodyEncoding,
) -> option.Option(BitArray) {
  case bit_array.byte_size(body) > max_body_size {
    True -> option.None
    False ->
      case encoding {
        Cbor ->
          case cbor.decode(body) {
            Ok(_) -> option.Some(audit.hash_cbor(body))
            Error(_) -> option.None
          }
        Json -> {
          let schema = case goal_approval.goal_id_from_path(path) {
            option.Some(_) -> Ok(goal_approval.request_schema())
            option.None ->
              case parse_route(path) {
                Ok(route) ->
                  registry.lookup(store:, name: route.verb)
                  |> result.map(fn(registered) { registered.request_schema })
                  |> result.replace_error(Nil)
                Error(_) -> Error(Nil)
              }
          }
          case schema {
            Ok(schema_bytes) ->
              case bridge.encode(body:, schema_bytes:) {
                Ok(encoded) -> option.Some(audit.hash_cbor(encoded))
                Error(_) -> option.None
              }
            Error(Nil) -> option.None
          }
        }
      }
  }
}

fn rejected_verb(path: String) -> option.Option(String) {
  case goal_approval.goal_id_from_path(path) {
    option.Some(_) -> option.Some("approve-rollback")
    option.None ->
      case parse_route(path) {
        Ok(route) -> option.Some(route.verb)
        Error(_) -> option.None
      }
  }
}

fn rejection_reason(error: PipelineError) -> String {
  case error {
    BodyTooLarge(..) -> "body_too_large"
    AuthorizationFailed(_) -> "authorization_failed"
    ApprovalFailed(_) -> "approval_failed"
    InvalidTarget(_) -> "invalid_target"
    RegistryFailed(_) -> "registry_failed"
    ProjectionFailed(_) -> "projection_failed"
    VerbNotApplicable(..) -> "verb_not_applicable"
    ArgumentsMalformed(_) -> "arguments_malformed"
    BridgeFailed(_) -> "bridge_failed"
    ArgumentsRejected(_) -> "arguments_rejected"
    ConditionsUnavailable(_) -> "conditions_unavailable"
    PreconditionMalformed(_) -> "precondition_malformed"
    PreconditionFailed(_) -> "precondition_failed"
    TargetLockFailed(_) -> "target_lock_failed"
    FencingFailed(_) -> "fencing_failed"
    JournalFailed(_) -> "journal_failed"
    AuditFailed(_) -> "audit_failed"
    BudgetExceeded(_) -> "budget_exceeded"
    BudgetFailed(_) -> "budget_failed"
    InterventionFailed(_) -> "intervention_failed"
    IntentEncodingFailed(_) -> "intent_encoding_failed"
    SendFailed(_) -> "send_failed"
  }
}

fn exec_audit(
  conn: sqlight.Connection,
  sql: String,
) -> Result(Nil, audit.AuditError) {
  sqlight.exec(sql, on: conn) |> result.map_error(audit.SqlError)
}

fn execute_service(
  store: Store,
  services: projection.ServiceSource,
  path: String,
  body: BitArray,
  encoding: BodyEncoding,
  dependencies: Dependencies,
  actor_name: String,
  actor_fingerprint: String,
) -> Result(Accepted, PipelineError) {
  let body_size = bit_array.byte_size(body)
  use route <- result.try(parse_route(path))
  use registered <- result.try(
    registry.lookup(store:, name: route.verb)
    |> result.map_error(RegistryFailed),
  )
  use current <- result.try(
    projection.resolve_from(store:, path:, services:)
    |> result.map_error(ProjectionFailed),
  )
  use _ <- result.try(require_applicable(registered))
  use body <- result.try(case encoding {
    Json ->
      bridge.encode(body:, schema_bytes: registered.request_schema)
      |> result.map_error(BridgeFailed)
    Cbor -> Ok(body)
  })
  use arguments <- result.try(
    cbor.decode(body) |> result.map_error(ArgumentsMalformed),
  )
  use _ <- result.try(
    schema.validate(
      schema_bytes: registered.request_schema,
      argument: arguments,
    )
    |> result.map_error(ArgumentsRejected),
  )
  use conditions <- result.try(
    dependencies.conditions(store, services)
    |> result.map_error(ConditionsUnavailable),
  )
  use expression <- result.try(
    precondition.parse(registered.preconditions)
    |> result.map_error(PreconditionMalformed),
  )
  use _ <- result.try(case precondition.evaluate(expression, conditions) {
    True -> Ok(Nil)
    False -> Error(PreconditionFailed(expression: registered.preconditions))
  })
  let context = dependencies.context(registered, route.target)
  use fencing_token <- result.try(
    dependencies.fencing_token(store, route.node_name, context.accepted_at)
    |> result.map_error(FencingFailed),
  )
  let work_order =
    to_intent(registered, route.target, body, context, fencing_token)
  let before_image = encode_before_image(current, route.target)
  let entry =
    journal.Entry(
      actor: actor_name,
      actor_fingerprint:,
      path:,
      before_image:,
      intent: work_order,
      accepted_at: context.accepted_at,
      occurred_at: dependencies.occurred_at(),
    )
  use _ <- result.try(case dependencies.journal(store, entry) {
    Ok(Nil) -> Ok(Nil)
    Error(journal.TargetLocked(error)) -> Error(TargetLockFailed(error))
    Error(journal.BudgetFailed(budget_store.LimitExceeded(dimension))) ->
      case
        engine.intervene(
          store,
          work_order.goal_id,
          dimension,
          actor_fingerprint,
          dependencies.occurred_at(),
          context.accepted_at,
        )
      {
        Ok(_) -> Error(BudgetExceeded(dimension:))
        Error(error) -> Error(InterventionFailed(error:))
      }
    Error(error) -> Error(JournalFailed(error:))
  })
  use encoded <- result.try(
    intent.encode(work_order) |> result.map_error(IntentEncodingFailed),
  )
  use _ <- result.try(case dependencies.sender(route.node_name, encoded) {
    Ok(Nil) -> Ok(Nil)
    Error(send_error) ->
      case
        budget_store.settle(
          store,
          work_order.intent_id,
          work_order.goal_id,
          budget.DispatchFailed,
          context.accepted_at,
        )
      {
        Ok(_) -> Error(SendFailed(error: send_error))
        Error(error) -> Error(BudgetFailed(error:))
      }
  })
  Ok(Accepted(intent: work_order, before_image:, body_size:))
}

fn live_conditions(
  store: Store,
  services: projection.ServiceSource,
) -> Result(precondition.Context, projection.ProjectionError) {
  use current <- result.try(services(store))
  Ok(precondition.Context(
    services: list.map(current, fn(service) { service.name }),
    states: [],
    online_nodes: list.map(current, fn(service) { service.name }),
  ))
}

fn parse_route(path: String) -> Result(Route, PipelineError) {
  case string.split(path, "/") {
    ["", "svc", service, "ctl", verb] if service != "" && verb != "" ->
      Ok(Route(target: "/svc/" <> service, node_name: service, verb:))
    _ -> Error(InvalidTarget(path:))
  }
}

fn require_applicable(registered: registry.Verb) -> Result(Nil, PipelineError) {
  case registered.applies_to == "svc" {
    True -> Ok(Nil)
    False ->
      Error(VerbNotApplicable(
        verb: registered.name,
        applies_to: registered.applies_to,
      ))
  }
}

fn to_intent(
  registered: registry.Verb,
  target: String,
  arguments: BitArray,
  context: runtime.IntentContext,
  fencing_token: Int,
) -> intent.Intent {
  intent.Intent(
    intent_id: context.intent_id,
    goal_id: context.goal_id,
    fencing_token:,
    idempotency_key: context.idempotency_key,
    idempotent: registered.idempotent == 1,
    touches_data: registered.touches_data == 1,
    verb: registered.name,
    target:,
    args: arguments,
    deadline: context.deadline,
    saga: context.saga,
  )
}

fn encode_before_image(current: projection.Entry, target: String) -> BitArray {
  let qid_type = case qid.qid_type(current.qid) {
    qid.Directory -> 0x80
    qid.File -> 0
  }
  cbor.encode(
    cbor.Map([
      #(cbor.Text("path"), cbor.Text(current.path)),
      #(cbor.Text("target"), cbor.Text(target)),
      #(
        cbor.Text("qid"),
        cbor.Map([
          #(cbor.Text("path"), cbor.Uint(qid.path(current.qid))),
          #(cbor.Text("type"), cbor.Uint(qid_type)),
          #(cbor.Text("version"), cbor.Uint(qid.version(current.qid))),
        ]),
      ),
    ]),
  )
}
