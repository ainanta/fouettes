//// Fouettes namespace, authorization and persistence behind the reusable 9P handler.
//// 在可复用 9P Handler 后接入 Fouettes 命名空间、鉴权与持久化。

import authz/identity
import authz/mode
import authz/rejection
import authz/view
import cbor_gleam as cbor
import gleam/bit_array
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import goal/approval as goal_approval
import goal/rejection as goal_rejection
import goal/runtime as goal_runtime
import goal/submission
import namespace/projection
import ninep/connection as protocol
import ninep/wire
import qid
import store/approval as approval_store
import store/connection as store_connection
import store/node_identity
import store/registry
import verb/pipeline

const e_perm = protocol.e_perm

const e_noent = protocol.e_noent

const e_io = protocol.e_io

const e_too_big = protocol.e_too_big

const e_busy = protocol.e_busy

const e_notdir = protocol.e_notdir

const e_inval = protocol.e_inval

/// Summary: application data bound to one fid for its entire lifetime.
/// 在 fid 整个生命周期内绑定的应用数据。
/// Invariants: path and visibility never change after attachment or walking.
/// 不变量：attach 或 walk 后 path 与 visibility 不再改变。
pub type Fid {
  Fid(path: String, visibility: view.View, open_mode: Option(Int))
}

type LastAccepted {
  LastAccepted(
    goal_id: Option(String),
    intent_id: Option(BitArray),
    path: String,
  )
}

/// Summary: application context retained by the protocol connection state.
/// 协议连接状态保留的应用上下文。
/// Invariants: the store is exclusively owned by the connection; protocol resets
/// clear receipts but retain dependencies and authenticated identity.
/// 不变量：存储句柄由连接独占；协议重置清除回执，但保留依赖与已认证身份。
pub opaque type Context {
  Context(
    store: store_connection.Store,
    services: projection.ServiceSource,
    identity: identity.Identity,
    write_pipeline: pipeline.Dependencies,
    last_accepted: Option(LastAccepted),
    last_rejection: Option(goal_rejection.Rejection),
  )
}

/// Summary: connection state implemented by the published 9P package.
/// 由已发布 9P 包实现的连接状态。
pub type State =
  protocol.State(Context, Fid)

/// Summary: one dispatch result and whether the connection must close.
/// 一次分派结果及是否必须关闭连接。
pub type Outcome {
  Outcome(state: State, response: wire.Response, close: Bool)
}

/// Summary: constructs unnegotiated state with no fids and an owned store.
/// 使用独占存储句柄构造无 fid 的未协商状态。
pub fn new_state(
  store: store_connection.Store,
  connection_identity: identity.Identity,
) -> State {
  new_state_with_services(store, projection.list_services, connection_identity)
}

/// Summary: construct state with an explicit live service source.
/// 使用显式实时服务来源构造状态。
/// Invariants: the source is invoked on demand and never used as a cached tree.
/// 不变量：来源按需调用，不得用作缓存树。
pub fn new_state_with_services(
  store: store_connection.Store,
  services: projection.ServiceSource,
  connection_identity: identity.Identity,
) -> State {
  new_state_with_identity(store, services, connection_identity)
}

/// Summary: constructs state with the identity supplied by connection setup.
/// 使用连接建立阶段提供的身份构造状态。
/// Invariants: attach derives views from this identity, never from request user
/// strings; negotiation resets retain the same identity.
/// 不变量：attach 从该身份派生视图，绝不使用请求中的用户名字符串；
/// 协商重置保留同一身份。
pub fn new_state_with_identity(
  store: store_connection.Store,
  services: projection.ServiceSource,
  connection_identity: identity.Identity,
) -> State {
  new_state_with_dependencies(
    store,
    services,
    connection_identity,
    pipeline.default_dependencies(),
  )
}

/// Summary: constructs state with explicit write-pipeline side-effect boundaries.
/// 使用显式写入管道副作用边界构造状态。
/// Invariants: dependencies survive protocol negotiation resets exactly like identity.
/// 不变量：依赖与身份一样在协议协商重置后保留。
pub fn new_state_with_dependencies(
  store: store_connection.Store,
  services: projection.ServiceSource,
  connection_identity: identity.Identity,
  write_pipeline: pipeline.Dependencies,
) -> State {
  let context =
    Context(
      store:,
      services:,
      identity: connection_identity,
      write_pipeline:,
      last_accepted: None,
      last_rejection: None,
    )
  protocol.new_state(context, handler())
}

fn handler() -> protocol.Handler(Context, Fid) {
  protocol.Handler(
    on_reset: reset_context,
    on_write_begin: reset_context,
    on_close: close_context,
    attach: attach,
    authorize_walk_source: authorize_walk_source,
    resolve_walk_step: resolve_walk_step,
    read: read,
    getattr: getattr,
    write: write,
  )
}

fn reset_context(context: Context) -> Context {
  Context(..context, last_accepted: None, last_rejection: None)
}

fn close_context(context: Context) -> Nil {
  let _ = store_connection.close(context.store)
  Nil
}

/// Summary: close the store owned by this connection state.
/// 关闭此连接状态拥有的存储句柄。
/// Side effects: closes SQLite; the state must not be used afterwards.
/// 副作用：关闭 SQLite；此后不得再使用该状态。
pub fn close_state(state: State) -> Nil {
  protocol.close_state(state)
}

/// Summary: returns the current receive-size limit. 返回当前接收大小上限。
pub fn msize(state: State) -> Int {
  protocol.msize(state)
}

/// Summary: returns the number of live fids. 返回存活 fid 数量。
pub fn fid_count(state: State) -> Int {
  protocol.fid_count(state)
}

/// Summary: decodes and dispatches one frame through the protocol package.
/// 通过协议包解码并分派一帧。
pub fn handle_frame(state: State, frame: BitArray) -> Outcome {
  protocol.handle_frame(state, frame)
  |> map_outcome
}

/// Summary: dispatches a typed request through the protocol package.
/// 通过协议包分派类型化请求。
pub fn handle_request(state: State, request: wire.Request) -> Outcome {
  protocol.handle_request(state, request)
  |> map_outcome
}

fn map_outcome(outcome: protocol.Outcome(Context, Fid)) -> Outcome {
  Outcome(
    state: outcome.state,
    response: outcome.response,
    close: outcome.close,
  )
}

fn attach(
  context: Context,
  _fields: protocol.AttachFields,
) -> Result(#(qid.Qid, Fid), Int) {
  let attached_view = view.for_identity(context.identity)
  case view.authorize(attached_view, "/", view.Walk) {
    Error(error) -> Error(authz_errno(error))
    Ok(Nil) ->
      case
        projection.resolve_from(
          store: context.store,
          services: context.services,
          path: "/",
        )
      {
        Error(error) -> Error(projection_errno(error))
        Ok(root) ->
          Ok(#(
            root.qid,
            Fid(path: "/", visibility: attached_view, open_mode: None),
          ))
      }
  }
}

fn authorize_walk_source(
  _context: Context,
  _current_qid: qid.Qid,
  source: Fid,
) -> Result(Nil, Int) {
  view.authorize(source.visibility, source.path, view.Walk)
  |> result.map_error(authz_errno)
}

fn resolve_walk_step(
  context: Context,
  _current_qid: qid.Qid,
  current: Fid,
  name: String,
) -> Result(#(qid.Qid, Fid), Int) {
  let path = child_path(current.path, name)
  case view.authorize(current.visibility, path, view.Walk) {
    Error(error) ->
      Error(reject_view(
        context,
        path,
        case goal_approval.goal_id_from_path(path) {
          Some(_) -> qid.File
          None -> qid.Directory
        },
        "walk",
        error,
      ))
    Ok(Nil) ->
      case
        projection.resolve_from(
          store: context.store,
          services: context.services,
          path:,
        )
      {
        Error(error) -> Error(projection_errno(error))
        Ok(child) ->
          Ok(#(
            child.qid,
            Fid(path:, visibility: current.visibility, open_mode: None),
          ))
      }
  }
}

fn read(
  context: Context,
  current_qid: qid.Qid,
  entry: Fid,
  offset: Int,
  count: Int,
) -> Result(BitArray, Int) {
  case view.authorize(entry.visibility, entry.path, view.Read) {
    Error(error) ->
      Error(reject_view(
        context,
        entry.path,
        qid.qid_type(current_qid),
        "read",
        error,
      ))
    Ok(Nil) ->
      case
        projection.resolve_from(
          store: context.store,
          services: context.services,
          path: entry.path,
        )
      {
        Error(error) -> Error(projection_errno(error))
        Ok(current) ->
          case current.kind {
            projection.File -> {
              let content = case current.path {
                "/sys/last-accepted" ->
                  encode_last_accepted(context.last_accepted)
                "/sys/last-rejection" ->
                  encode_last_rejection(context.last_rejection)
                _ -> current.content
              }
              Ok(slice_bytes(content, offset, count))
            }
            projection.Directory ->
              case
                projection.read_directory_from(
                  store: context.store,
                  services: context.services,
                  path: current.path,
                )
              {
                Error(error) -> Error(projection_errno(error))
                Ok(children) -> {
                  let visible_children =
                    list.filter(children, fn(child) {
                      view.is_visible(entry.visibility, child.entry.path)
                    })
                  Ok(encode_directory_page(visible_children, offset, count))
                }
              }
          }
      }
  }
}

fn encode_directory_page(
  children: List(projection.Child),
  offset: Int,
  count: Int,
) -> BitArray {
  list.drop(children, offset)
  |> encode_directory_entries(offset, count, <<>>)
}

fn encode_directory_entries(
  children: List(projection.Child),
  offset: Int,
  count: Int,
  encoded: BitArray,
) -> BitArray {
  case children {
    [] -> encoded
    [child, ..rest] -> {
      let is_directory = case child.entry.kind {
        projection.Directory -> True
        projection.File -> False
      }
      let next =
        wire.encode_directory_entry(
          name: child.name,
          qid: child.entry.qid,
          offset: offset + 1,
          is_directory:,
        )
      case bit_array.byte_size(encoded) + bit_array.byte_size(next) <= count {
        True ->
          encode_directory_entries(rest, offset + 1, count, <<
            encoded:bits,
            next:bits,
          >>)
        False -> encoded
      }
    }
  }
}

fn slice_bytes(data: BitArray, offset: Int, count: Int) -> BitArray {
  case data {
    <<_skipped:bytes-size(offset), rest:bytes>> -> take_bytes(rest, count)
    _ -> <<>>
  }
}

fn take_bytes(data: BitArray, count: Int) -> BitArray {
  case data {
    <<requested:bytes-size(count), _rest:bytes>> -> requested
    _ -> data
  }
}

fn getattr(
  context: Context,
  current_qid: qid.Qid,
  entry: Fid,
) -> Result(#(qid.Qid, Int, Int), Int) {
  case view.authorize(entry.visibility, entry.path, view.Stat) {
    Error(error) ->
      Error(reject_view(
        context,
        entry.path,
        qid.qid_type(current_qid),
        "stat",
        error,
      ))
    Ok(Nil) ->
      case
        projection.resolve_from(
          store: context.store,
          services: context.services,
          path: entry.path,
        )
      {
        Error(error) -> Error(projection_errno(error))
        Ok(current) ->
          Ok(
            #(current.qid, mode.for_entry(current), case current.path {
              "/sys/last-accepted" ->
                bit_array.byte_size(encode_last_accepted(context.last_accepted))
              "/sys/last-rejection" ->
                bit_array.byte_size(encode_last_rejection(
                  context.last_rejection,
                ))
              _ -> projection.size(current)
            }),
          )
      }
  }
}

fn write(
  context: Context,
  _current_qid: qid.Qid,
  entry: Fid,
  offset: Int,
  data: BitArray,
) -> #(Context, Result(Int, Int)) {
  case offset == 0 {
    False -> #(context, Error(e_inval))
    True ->
      case entry.path {
        "/goal/new" -> write_goal(context, entry, data)
        _ -> write_intent(context, entry, data)
      }
  }
}

fn write_goal(
  context: Context,
  entry: Fid,
  data: BitArray,
) -> #(Context, Result(Int, Int)) {
  let request =
    submission.Request(
      visibility: entry.visibility,
      connection_identity: context.identity,
      body: data,
    )
  case
    submission.execute(
      store: context.store,
      services: context.services,
      request:,
      dependencies: submission.default_dependencies(),
    )
  {
    Ok(accepted) -> {
      let last_accepted =
        Some(LastAccepted(
          goal_id: Some(accepted.goal_id),
          intent_id: None,
          path: "/goal/new",
        ))
      #(Context(..context, last_accepted:), Ok(accepted.body_size))
    }
    Error(error) -> {
      let context = case error {
        submission.Rejected(rejection:) ->
          Context(..context, last_rejection: Some(rejection))
        _ -> context
      }
      #(context, Error(submission_errno(error)))
    }
  }
}

fn write_intent(
  context: Context,
  entry: Fid,
  data: BitArray,
) -> #(Context, Result(Int, Int)) {
  let request =
    pipeline.Request(
      path: entry.path,
      visibility: entry.visibility,
      connection_identity: context.identity,
      body: data,
    )
  case
    pipeline.execute(
      store: context.store,
      services: context.services,
      request:,
      dependencies: context.write_pipeline,
    )
  {
    Ok(accepted) -> {
      let goal_id = case accepted.intent.goal_id {
        "" -> None
        value -> Some(value)
      }
      let last_accepted =
        Some(LastAccepted(
          goal_id:,
          intent_id: Some(accepted.intent.intent_id),
          path: entry.path,
        ))
      #(Context(..context, last_accepted:), Ok(accepted.body_size))
    }
    Error(error) -> #(context, Error(pipeline_errno(error)))
  }
}

fn encode_last_accepted(last_accepted: Option(LastAccepted)) -> BitArray {
  case last_accepted {
    Some(accepted) ->
      cbor.encode(
        cbor.Map([
          #(cbor.Text("goal_id"), case accepted.goal_id {
            Some(value) -> cbor.Text(value)
            None -> cbor.Null
          }),
          #(cbor.Text("intent_id"), case accepted.intent_id {
            Some(value) -> cbor.Bytes(value)
            None -> cbor.Null
          }),
          #(cbor.Text("path"), cbor.Text(accepted.path)),
        ]),
      )
    None ->
      cbor.encode(
        cbor.Map([
          #(cbor.Text("goal_id"), cbor.Null),
          #(cbor.Text("intent_id"), cbor.Null),
          #(cbor.Text("path"), cbor.Null),
        ]),
      )
  }
}

fn encode_last_rejection(
  last_rejection: Option(goal_rejection.Rejection),
) -> BitArray {
  case last_rejection {
    Some(rejection) -> cbor.encode(goal_rejection.to_value(rejection))
    None -> cbor.encode(cbor.Null)
  }
}

fn reject_view(
  context: Context,
  path: String,
  kind: qid.QidType,
  operation: String,
  error: view.AuthError,
) -> Int {
  case
    rejection.record(
      context.store,
      context.identity,
      path,
      kind,
      operation,
      error,
      goal_runtime.occurred_at(),
    )
  {
    Ok(Nil) -> authz_errno(error)
    Error(_) -> e_io
  }
}

fn child_path(parent: String, name: String) -> String {
  case parent {
    "/" -> "/" <> name
    _ -> parent <> "/" <> name
  }
}

fn submission_errno(error: submission.SubmissionError) -> Int {
  case error {
    submission.BodyTooLarge(..) -> e_too_big
    submission.AuthorizationFailed(error:) -> authz_errno(error)
    submission.Rejected(rejection:) ->
      case rejection.code {
        "service_unregistered" | "verb_unknown" -> e_noent
        "target_locked" -> e_busy
        _ -> e_inval
      }
    submission.ProjectionFailed(error:) -> projection_errno(error)
    submission.RegistryFailed(registry.VerbNotFound(..)) -> e_noent
    submission.RegistryFailed(registry.LookupSqlError(..)) -> e_io
    submission.NodesFailed(..) | submission.StoreFailed(..) -> e_io
  }
}

fn pipeline_errno(error: pipeline.PipelineError) -> Int {
  case error {
    pipeline.BodyTooLarge(..) -> e_too_big
    pipeline.AuthorizationFailed(error:) -> authz_errno(error)
    pipeline.ApprovalFailed(error:) -> approval_errno(error)
    pipeline.InvalidTarget(..) -> e_noent
    pipeline.RegistryFailed(registry.VerbNotFound(..)) -> e_noent
    pipeline.RegistryFailed(registry.LookupSqlError(..)) -> e_io
    pipeline.ProjectionFailed(error:) -> projection_errno(error)
    pipeline.VerbNotApplicable(..) -> e_inval
    pipeline.ArgumentsMalformed(..)
    | pipeline.BridgeFailed(..)
    | pipeline.ArgumentsRejected(..) -> e_inval
    pipeline.ConditionsUnavailable(..) -> e_io
    pipeline.PreconditionMalformed(..) -> e_inval
    pipeline.PreconditionFailed(..) -> e_perm
    pipeline.TargetLockFailed(..) -> e_busy
    pipeline.BudgetExceeded(..) -> e_perm
    pipeline.BudgetFailed(..) | pipeline.InterventionFailed(..) -> e_io
    pipeline.FencingFailed(node_identity.NodeNotFound(..))
    | pipeline.FencingFailed(node_identity.NodeUnavailable(..))
    | pipeline.FencingFailed(node_identity.NodeIdentityMismatch(..)) -> e_noent
    pipeline.FencingFailed(node_identity.InvalidName(..))
    | pipeline.FencingFailed(node_identity.InvalidFingerprint)
    | pipeline.FencingFailed(node_identity.InvalidNodeClass)
    | pipeline.FencingFailed(node_identity.InvalidTime(..))
    | pipeline.FencingFailed(node_identity.InvalidTtl(..)) -> e_inval
    pipeline.FencingFailed(node_identity.SqlError(..)) -> e_io
    pipeline.JournalFailed(..)
    | pipeline.AuditFailed(..)
    | pipeline.IntentEncodingFailed(..)
    | pipeline.SendFailed(..) -> e_io
  }
}

fn approval_errno(error: goal_approval.ApprovalError) -> Int {
  case error {
    goal_approval.NotAuthorized | goal_approval.GoalNotFound -> e_noent
    goal_approval.InvalidBody
    | goal_approval.InvalidArguments
    | goal_approval.InvalidControlPath
    | goal_approval.IntentEncodingFailed(..) -> e_inval
    goal_approval.StoreError(approval_store.NotAwaiting)
    | goal_approval.StoreError(approval_store.DeadlineExceeded) -> e_perm
    goal_approval.StoreError(..) | goal_approval.SendFailed(..) -> e_io
    goal_approval.BudgetExceeded(..) -> e_perm
    goal_approval.BudgetFailed(..) | goal_approval.InterventionFailed(..) ->
      e_io
    goal_approval.FencingFailed(..) -> e_noent
  }
}

fn authz_errno(error: view.AuthError) -> Int {
  case error {
    view.NotVisible -> e_noent
    view.OperationDenied -> e_perm
  }
}

fn projection_errno(error: projection.ProjectionError) -> Int {
  case error {
    projection.NotFound | projection.InvalidPath(..) -> e_noent
    projection.NotDirectory -> e_notdir
    projection.SqlError(..)
    | projection.QidError(..)
    | projection.VersionError(..)
    | projection.RegistryError(..)
    | projection.IntentProjectionError(..) -> e_io
  }
}
