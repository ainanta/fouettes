//// Connection-local 9P negotiation, fid ownership and operation dispatch.
//// 连接本地的 9P 协商、fid 属主状态与操作分派。

import authz/identity
import authz/mode
import authz/rejection
import authz/view
import cbor
import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import goal/approval as goal_approval
import goal/rejection as goal_rejection
import goal/runtime as goal_runtime
import goal/submission
import namespace/projection
import ninep/wire
import qid
import store/approval as approval_store
import store/connection as store_connection
import store/node_identity
import store/registry
import verb/pipeline

const no_fid = 0xFFFF_FFFF

const e_perm = 1

const e_noent = 2

const e_io = 5

const e_too_big = 7

const e_badf = 9

const e_busy = 16

const e_exist = 17

const e_notdir = 20

const e_inval = 22

const e_proto = 71

const e_not_supported = 95

const getattr_all = 0x3FFF

/// Summary: fid state; open mode remains unset until a future open operation.
/// fid 状态；open mode 在未来的 open 操作出现前保持未设置。
/// Invariants: path and visibility stay bound for the fid's entire lifetime.
/// 不变量：path 与 visibility 在 fid 的整个生命周期内保持绑定。
pub type Fid {
  Fid(path: String, visibility: view.View, qid: qid.Qid, open_mode: Option(Int))
}

type LastAccepted {
  LastAccepted(
    goal_id: Option(String),
    intent_id: Option(BitArray),
    path: String,
  )
}

/// Summary: connection-local protocol state and its exclusively owned store.
/// 连接本地协议状态及其独占拥有的存储句柄。
/// Invariants: fids are never shared between connections; msize is bounded by
/// the negotiated value. fid 不跨连接共享；msize 不超过协商值。
pub opaque type State {
  State(
    store: store_connection.Store,
    services: projection.ServiceSource,
    identity: identity.Identity,
    fids: Dict(Int, Fid),
    write_pipeline: pipeline.Dependencies,
    negotiated: Bool,
    msize: Int,
    last_accepted: Option(LastAccepted),
    last_rejection: Option(goal_rejection.Rejection),
  )
}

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
/// Invariants: Tattach derives views from this identity, never from request user
/// strings; negotiation resets retain the same identity.
/// 不变量：Tattach 从该身份派生视图，绝不使用请求中的用户名字符串；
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
  State(
    store:,
    services:,
    identity: connection_identity,
    fids: dict.new(),
    write_pipeline:,
    negotiated: False,
    msize: wire.max_msize,
    last_accepted: None,
    last_rejection: None,
  )
}

/// Summary: close the store owned by this connection state.
/// 关闭此连接状态拥有的存储句柄。
/// Side effects: closes SQLite; the state must not be used afterwards.
/// 副作用：关闭 SQLite；此后不得再使用该状态。
pub fn close_state(state: State) -> Nil {
  let _ = store_connection.close(state.store)
  Nil
}

/// Summary: returns the current receive-size limit. 返回当前接收大小上限。
pub fn msize(state: State) -> Int {
  state.msize
}

/// Summary: returns the number of live fids. 返回存活 fid 数量。
pub fn fid_count(state: State) -> Int {
  dict.size(state.fids)
}

/// Summary: decodes and dispatches one frame; malformed requests get EINVAL.
/// 解码并分派一帧；畸形请求返回 EINVAL。
pub fn handle_frame(state: State, frame: BitArray) -> Outcome {
  case wire.decode_request(frame) {
    Ok(request) -> handle_request(state, request)
    Error(_) -> reply(state, wire.ErrorReply(wire.request_tag(frame), e_inval))
  }
}

/// Summary: dispatches a typed request against the live namespace projection.
/// 根据实时命名空间投影分派类型化请求。
pub fn handle_request(state: State, request: wire.Request) -> Outcome {
  case request {
    wire.Version(..) -> handle_version(state, request)
    _ ->
      case state.negotiated {
        False ->
          close_with(state, wire.ErrorReply(request_tag(request), e_proto))
        True -> handle_negotiated(state, request)
      }
  }
}

fn handle_version(state: State, request: wire.Request) -> Outcome {
  case request {
    wire.Version(tag:, msize: requested, version:) ->
      case version == wire.protocol_version {
        False ->
          close_with(
            new_state_with_dependencies(
              state.store,
              state.services,
              state.identity,
              state.write_pipeline,
            ),
            wire.VersionReply(
              tag:,
              msize: wire.min_msize,
              version: wire.unknown_version,
            ),
          )
        True ->
          case requested < wire.min_msize {
            True ->
              close_with(
                new_state_with_dependencies(
                  state.store,
                  state.services,
                  state.identity,
                  state.write_pipeline,
                ),
                wire.ErrorReply(tag:, errno: e_inval),
              )
            False -> {
              let negotiated = case requested < wire.max_msize {
                True -> requested
                False -> wire.max_msize
              }
              Outcome(
                state: State(
                  store: state.store,
                  services: state.services,
                  identity: state.identity,
                  fids: dict.new(),
                  write_pipeline: state.write_pipeline,
                  negotiated: True,
                  msize: negotiated,
                  last_accepted: None,
                  last_rejection: None,
                ),
                response: wire.VersionReply(
                  tag:,
                  msize: negotiated,
                  version: wire.protocol_version,
                ),
                close: False,
              )
            }
          }
      }
    _ -> reply(state, wire.ErrorReply(wire.no_tag, e_inval))
  }
}

fn handle_negotiated(state: State, request: wire.Request) -> Outcome {
  case request {
    wire.Attach(tag:, fid:, auth_fid:, root:, ..) ->
      handle_attach(state, tag, fid, auth_fid, root)
    wire.Clunk(tag:, fid:) -> handle_clunk(state, tag, fid)
    wire.Walk(tag:, fid:, new_fid:, names:) ->
      handle_walk(state, tag, fid, new_fid, names)
    wire.Read(tag:, fid:, offset:, count:) ->
      handle_read(state, tag, fid, offset, count)
    wire.Getattr(tag:, fid:, request_mask:) ->
      handle_getattr(state, tag, fid, request_mask)
    wire.Write(tag:, fid:, offset:, data:) ->
      handle_write(state, tag, fid, offset, data)
    wire.Unsupported(tag:, ..) ->
      reply(state, wire.ErrorReply(tag:, errno: e_not_supported))
    wire.Version(..) -> handle_version(state, request)
  }
}

fn handle_attach(
  state: State,
  tag: Int,
  fid: Int,
  auth_fid: Int,
  root: String,
) -> Outcome {
  case auth_fid == no_fid && { root == "" || root == "/" } {
    False -> reply(state, wire.ErrorReply(tag:, errno: e_inval))
    True ->
      case dict.has_key(state.fids, fid) {
        True -> reply(state, wire.ErrorReply(tag:, errno: e_exist))
        False -> {
          let attached_view = view.for_identity(state.identity)
          case view.authorize(attached_view, "/", view.Walk) {
            Error(error) ->
              reply(state, wire.ErrorReply(tag:, errno: authz_errno(error)))
            Ok(Nil) ->
              case
                projection.resolve_from(
                  store: state.store,
                  services: state.services,
                  path: "/",
                )
              {
                Error(_) -> reply(state, wire.ErrorReply(tag:, errno: e_io))
                Ok(root) -> {
                  let entry =
                    Fid(
                      path: "/",
                      visibility: attached_view,
                      qid: root.qid,
                      open_mode: None,
                    )
                  let fids = dict.insert(state.fids, fid, entry)
                  Outcome(
                    state: State(..state, fids:),
                    response: wire.AttachReply(tag:, qid: root.qid),
                    close: False,
                  )
                }
              }
          }
        }
      }
  }
}

fn handle_walk(
  state: State,
  tag: Int,
  fid: Int,
  new_fid: Int,
  names: List(String),
) -> Outcome {
  case dict.get(state.fids, fid) {
    Error(Nil) -> reply(state, wire.ErrorReply(tag:, errno: e_badf))
    Ok(source) ->
      case view.authorize(source.visibility, source.path, view.Walk) {
        Error(error) ->
          reply(state, wire.ErrorReply(tag:, errno: authz_errno(error)))
        Ok(Nil) ->
          case dict.has_key(state.fids, new_fid) {
            True -> reply(state, wire.ErrorReply(tag:, errno: e_exist))
            False -> walk_names(state, tag, new_fid, source, names, [])
          }
      }
  }
}

fn walk_names(
  state: State,
  tag: Int,
  new_fid: Int,
  current: Fid,
  names: List(String),
  walked_qids: List(qid.Qid),
) -> Outcome {
  case names {
    [] -> {
      let entry = current
      let fids = dict.insert(state.fids, new_fid, entry)
      Outcome(
        state: State(..state, fids:),
        response: wire.WalkReply(tag:, qids: list.reverse(walked_qids)),
        close: False,
      )
    }
    [name, ..rest] -> {
      let valid_name =
        name != "" && name != "." && name != ".." && !string.contains(name, "/")
      case valid_name && qid.qid_type(current.qid) == qid.Directory {
        False -> {
          let errno = case qid.qid_type(current.qid) {
            qid.Directory -> e_noent
            qid.File -> e_notdir
          }
          walk_error(state, tag, walked_qids, errno)
        }
        True -> {
          let path = child_path(current.path, name)
          case view.authorize(current.visibility, path, view.Walk) {
            Error(error) ->
              reject_view(
                state,
                tag,
                path,
                case goal_approval.goal_id_from_path(path) {
                  Some(_) -> qid.File
                  None -> qid.Directory
                },
                "walk",
                error,
              )
            Ok(Nil) ->
              case
                projection.resolve_from(
                  store: state.store,
                  services: state.services,
                  path:,
                )
              {
                Error(error) ->
                  walk_error(state, tag, walked_qids, projection_errno(error))
                Ok(child) -> {
                  let next =
                    Fid(
                      path:,
                      visibility: current.visibility,
                      qid: child.qid,
                      open_mode: None,
                    )
                  walk_names(state, tag, new_fid, next, rest, [
                    child.qid,
                    ..walked_qids
                  ])
                }
              }
          }
        }
      }
    }
  }
}

fn reject_view(
  state: State,
  tag: Int,
  path: String,
  kind: qid.QidType,
  operation: String,
  error: view.AuthError,
) -> Outcome {
  case
    rejection.record(
      state.store,
      state.identity,
      path,
      kind,
      operation,
      error,
      goal_runtime.occurred_at(),
    )
  {
    Ok(Nil) -> reply(state, wire.ErrorReply(tag:, errno: authz_errno(error)))
    Error(_) -> reply(state, wire.ErrorReply(tag:, errno: e_io))
  }
}

fn walk_error(
  state: State,
  tag: Int,
  walked_qids: List(qid.Qid),
  errno: Int,
) -> Outcome {
  case walked_qids {
    [] -> reply(state, wire.ErrorReply(tag:, errno:))
    _ -> reply(state, wire.WalkReply(tag:, qids: list.reverse(walked_qids)))
  }
}

fn handle_read(
  state: State,
  tag: Int,
  fid: Int,
  offset: Int,
  requested_count: Int,
) -> Outcome {
  case dict.get(state.fids, fid) {
    Error(Nil) -> reply(state, wire.ErrorReply(tag:, errno: e_badf))
    Ok(fid_entry) ->
      case view.authorize(fid_entry.visibility, fid_entry.path, view.Read) {
        Error(error) ->
          reject_view(
            state,
            tag,
            fid_entry.path,
            qid.qid_type(fid_entry.qid),
            "read",
            error,
          )
        Ok(Nil) -> {
          let count = int.min(requested_count, state.msize - 11)
          case
            projection.resolve_from(
              store: state.store,
              services: state.services,
              path: fid_entry.path,
            )
          {
            Error(error) ->
              reply(
                state,
                wire.ErrorReply(tag:, errno: projection_errno(error)),
              )
            Ok(entry) ->
              case entry.kind {
                projection.File -> {
                  let content = case entry.path {
                    "/sys/last-accepted" ->
                      encode_last_accepted(state.last_accepted)
                    "/sys/last-rejection" ->
                      encode_last_rejection(state.last_rejection)
                    _ -> entry.content
                  }
                  reply(
                    state,
                    wire.ReadReply(
                      tag:,
                      data: slice_bytes(content, offset, count),
                    ),
                  )
                }
                projection.Directory ->
                  case
                    projection.read_directory_from(
                      store: state.store,
                      services: state.services,
                      path: entry.path,
                    )
                  {
                    Error(error) ->
                      reply(
                        state,
                        wire.ErrorReply(tag:, errno: projection_errno(error)),
                      )
                    Ok(children) -> {
                      let visible_children =
                        list.filter(children, fn(child) {
                          view.is_visible(
                            fid_entry.visibility,
                            child.entry.path,
                          )
                        })
                      let data =
                        encode_directory_page(visible_children, offset, count)
                      reply(state, wire.ReadReply(tag:, data:))
                    }
                  }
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

fn handle_getattr(
  state: State,
  tag: Int,
  fid: Int,
  request_mask: Int,
) -> Outcome {
  case dict.get(state.fids, fid) {
    Error(Nil) -> reply(state, wire.ErrorReply(tag:, errno: e_badf))
    Ok(entry) ->
      case view.authorize(entry.visibility, entry.path, view.Stat) {
        Error(error) ->
          reject_view(
            state,
            tag,
            entry.path,
            qid.qid_type(entry.qid),
            "stat",
            error,
          )
        Ok(Nil) ->
          case
            projection.resolve_from(
              store: state.store,
              services: state.services,
              path: entry.path,
            )
          {
            Error(error) ->
              reply(
                state,
                wire.ErrorReply(tag:, errno: projection_errno(error)),
              )
            Ok(current) ->
              reply(
                state,
                wire.GetattrReply(
                  tag:,
                  valid: int.bitwise_and(request_mask, getattr_all),
                  qid: current.qid,
                  mode: mode.for_entry(current),
                  size: case current.path {
                    "/sys/last-accepted" ->
                      bit_array.byte_size(encode_last_accepted(
                        state.last_accepted,
                      ))
                    "/sys/last-rejection" ->
                      bit_array.byte_size(encode_last_rejection(
                        state.last_rejection,
                      ))
                    _ -> projection.size(current)
                  },
                ),
              )
          }
      }
  }
}

fn handle_write(
  state: State,
  tag: Int,
  fid: Int,
  offset: Int,
  data: BitArray,
) -> Outcome {
  let state = State(..state, last_accepted: None, last_rejection: None)
  case dict.get(state.fids, fid) {
    Error(Nil) -> reply(state, wire.ErrorReply(tag:, errno: e_badf))
    Ok(entry) ->
      case offset == 0 {
        False -> reply(state, wire.ErrorReply(tag:, errno: e_inval))
        True ->
          case entry.path {
            "/goal/new" -> {
              let request =
                submission.Request(
                  visibility: entry.visibility,
                  connection_identity: state.identity,
                  body: data,
                )
              case
                submission.execute(
                  store: state.store,
                  services: state.services,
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
                  reply(
                    State(..state, last_accepted:),
                    wire.WriteReply(tag:, count: accepted.body_size),
                  )
                }
                Error(error) -> {
                  let state = case error {
                    submission.Rejected(rejection:) ->
                      State(..state, last_rejection: Some(rejection))
                    _ -> state
                  }
                  reply(
                    state,
                    wire.ErrorReply(tag:, errno: submission_errno(error)),
                  )
                }
              }
            }
            _ -> {
              let request =
                pipeline.Request(
                  path: entry.path,
                  visibility: entry.visibility,
                  connection_identity: state.identity,
                  body: data,
                )
              case
                pipeline.execute(
                  store: state.store,
                  services: state.services,
                  request:,
                  dependencies: state.write_pipeline,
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
                  reply(
                    State(..state, last_accepted:),
                    wire.WriteReply(tag:, count: accepted.body_size),
                  )
                }
                Error(error) ->
                  reply(
                    state,
                    wire.ErrorReply(tag:, errno: pipeline_errno(error)),
                  )
              }
            }
          }
      }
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

fn handle_clunk(state: State, tag: Int, fid: Int) -> Outcome {
  case dict.has_key(state.fids, fid) {
    False -> reply(state, wire.ErrorReply(tag:, errno: e_badf))
    True ->
      Outcome(
        state: State(..state, fids: dict.delete(state.fids, fid)),
        response: wire.ClunkReply(tag:),
        close: False,
      )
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

fn request_tag(request: wire.Request) -> Int {
  case request {
    wire.Version(tag:, ..)
    | wire.Attach(tag:, ..)
    | wire.Walk(tag:, ..)
    | wire.Read(tag:, ..)
    | wire.Write(tag:, ..)
    | wire.Getattr(tag:, ..)
    | wire.Clunk(tag:, ..)
    | wire.Unsupported(tag:, ..) -> tag
  }
}

fn reply(state: State, response: wire.Response) -> Outcome {
  Outcome(state:, response:, close: False)
}

fn close_with(state: State, response: wire.Response) -> Outcome {
  Outcome(state:, response:, close: True)
}
