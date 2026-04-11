//// Connection-local 9P negotiation, fid ownership and operation dispatch.
//// 连接本地的 9P 协商、fid 属主状态与操作分派。

import gleam/bit_array
import gleam/dict.{type Dict}
import gleam/option.{type Option, None}
import ninep/wire
import qid

const no_fid = 0xFFFF_FFFF

const e_noent = 2

const e_io = 5

const e_badf = 9

const e_exist = 17

const e_inval = 22

const e_proto = 71

const e_not_supported = 95

const max_write_body = 65_536

/// Summary: fid state; open mode remains unset until a future open operation.
/// fid 状态；open mode 在未来的 open 操作出现前保持未设置。
pub type Fid {
  Fid(path: String, qid: qid.Qid, open_mode: Option(Int))
}

/// Summary: connection-local protocol state. 连接本地协议状态。
/// Invariants: fids are never shared between connections; msize is bounded by
/// the negotiated value. fid 不跨连接共享；msize 不超过协商值。
pub opaque type State {
  State(fids: Dict(Int, Fid), negotiated: Bool, msize: Int)
}

/// Summary: one dispatch result and whether the connection must close.
/// 一次分派结果及是否必须关闭连接。
pub type Outcome {
  Outcome(state: State, response: wire.Response, close: Bool)
}

/// Summary: constructs unnegotiated state with no fids.
/// 构造无 fid 的未协商状态。
pub fn new_state() -> State {
  State(fids: dict.new(), negotiated: False, msize: wire.max_msize)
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

/// Summary: dispatches a typed request without performing namespace I/O.
/// 分派类型化请求，不执行命名空间 IO。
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
            new_state(),
            wire.VersionReply(
              tag:,
              msize: wire.min_msize,
              version: wire.unknown_version,
            ),
          )
        True ->
          case requested < wire.min_msize {
            True ->
              close_with(new_state(), wire.ErrorReply(tag:, errno: e_inval))
            False -> {
              let negotiated = case requested < wire.max_msize {
                True -> requested
                False -> wire.max_msize
              }
              Outcome(
                state: State(
                  fids: dict.new(),
                  negotiated: True,
                  msize: negotiated,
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
    wire.Walk(tag:, ..) | wire.Read(tag:, ..) | wire.Getattr(tag:, ..) ->
      reply(state, wire.ErrorReply(tag:, errno: e_noent))
    wire.Write(tag:, data:, ..) ->
      case bit_array.byte_size(data) > max_write_body {
        True -> reply(state, wire.ErrorReply(tag:, errno: e_inval))
        False -> reply(state, wire.ErrorReply(tag:, errno: e_noent))
      }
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
        False ->
          case qid.from_path("/", qid.Directory, 0) {
            Error(_) -> reply(state, wire.ErrorReply(tag:, errno: e_io))
            Ok(root_qid) -> {
              let entry = Fid(path: "/", qid: root_qid, open_mode: None)
              let fids = dict.insert(state.fids, fid, entry)
              Outcome(
                state: State(..state, fids:),
                response: wire.AttachReply(tag:, qid: root_qid),
                close: False,
              )
            }
          }
      }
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
