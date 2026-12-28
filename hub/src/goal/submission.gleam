//// Ordered goal submission validation, rejection audit and durable acceptance.
//// 有序 Goal 提交校验、拒绝审计与持久接受。
////
//// NOTE: validation order is schema -> registry -> selector -> M0 static table.
//// A rejected submission never allocates durable goal state.
//// 校验顺序为 schema → 注册表 → selector → M0 静态表；被拒提交绝不产生持久 Goal 状态。

import authz/identity.{type Identity}
import authz/view.{type View}
import cbor_gleam as cbor
import gleam/bit_array
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string
import goal/m0_rejection
import goal/playbook
import goal/rejection.{type Rejection, Rejection}
import goal/runtime
import manifest/cbor as manifest_cbor
import manifest/narrow
import manifest/parser
import manifest/types
import namespace/projection
import sqlight
import store/connection.{type Store}
import store/goal as goal_store
import store/registry

/// Summary: canonical goal submission control path.
/// 规范 Goal 提交控制路径。
pub const submission_path = "/goal/new"

/// Summary: maximum complete manifest body size (64 KiB).
/// 完整 Manifest body 上限（64 KiB）。
pub const max_body_size = 65_536

/// Summary: connection-bound goal submission input.
/// 绑定连接的 Goal 提交输入。
pub type Request {
  Request(visibility: View, connection_identity: Identity, body: BitArray)
}

/// Summary: one selector candidate with explicit non-secret labels.
/// 带显式非机密标签的一个 selector 候选节点。
pub type Node {
  Node(
    name: String,
    node_class: String,
    labels: List(#(String, types.SelectorValue)),
  )
}

/// Summary: live selector candidates supplied by the identity layer.
/// 身份层提供的实时 selector 候选节点。
pub type NodeSource =
  fn(Store) -> Result(List(Node), sqlight.Error)

/// Summary: clock source used only when appending a rejection audit.
/// 仅在追加拒绝审计时使用的时钟源。
pub type RejectionClock =
  fn() -> String

/// Summary: ULID and timestamp source invoked only after validation succeeds.
/// 仅在校验成功后调用的 ULID 与时间戳源。
pub type MetadataSource =
  fn() -> runtime.Metadata

/// Summary: internal playbook source; clients cannot supply or loosen these defaults.
/// 内部 playbook 来源；客户端不能提供或放宽这些默认值。
pub type PlaybookSource =
  fn() -> types.PlaybookDefaults

/// Summary: replaceable infrastructure boundaries for submission tests and production.
/// 提交测试与生产使用的可替换基础设施边界。
pub type Dependencies {
  Dependencies(
    nodes: NodeSource,
    rejection_clock: RejectionClock,
    metadata: MetadataSource,
    playbook: PlaybookSource,
  )
}

/// Summary: one accepted goal; Rwrite confirms acceptance, not execution completion.
/// 一个已接受 Goal；Rwrite 仅确认接受，不代表执行完成。
pub type Accepted {
  Accepted(goal_id: String, body_size: Int)
}

/// Summary: submission failures with structured client rejections kept separate from IO failures.
/// 提交失败；结构化客户端拒绝与 IO 失败分开表示。
pub type SubmissionError {
  BodyTooLarge(size: Int, limit: Int)
  AuthorizationFailed(error: view.AuthError)
  Rejected(rejection: Rejection)
  ProjectionFailed(error: projection.ProjectionError)
  RegistryFailed(error: registry.LookupError)
  NodesFailed(error: sqlight.Error)
  StoreFailed(error: goal_store.GoalError)
}

type ManifestHash {
  ManifestHash(value: String, source: String)
}

/// Summary: production dependencies backed by live leased nodes and infrastructure metadata.
/// 由实时租约节点与基础设施元数据支撑的生产依赖。
pub fn default_dependencies() -> Dependencies {
  Dependencies(
    nodes: live_nodes,
    rejection_clock: runtime.occurred_at,
    metadata: runtime.metadata,
    playbook: playbook.defaults,
  )
}

/// Summary: executes schema, registry, selector and M0 validation in that exact order.
/// 严格按 schema、注册表、selector、M0 的顺序执行校验。
/// Errors: every client rejection is audited before its error is returned; an audit
/// failure replaces the original error and never creates a goal.
/// 错误：每个客户端拒绝均先写审计再返回；审计失败会替代原错误且绝不创建 Goal。
/// Side effects: rejected submissions append one audit row; accepted submissions commit
/// one goal, its acceptance audit and the submission QID increment atomically.
/// 副作用：拒绝提交追加一条审计；接受提交原子写入 Goal、接受审计与提交 QID 增量。
pub fn execute(
  store store: Store,
  services services: projection.ServiceSource,
  request request: Request,
  dependencies dependencies: Dependencies,
) -> Result(Accepted, SubmissionError) {
  let body_size = bit_array.byte_size(request.body)
  case body_size > max_body_size {
    True ->
      reject_raw_with_error(
        store,
        request,
        dependencies,
        Rejection(
          code: "manifest_too_large",
          field: submission_path,
          reason: "manifest body exceeds the 64 KiB limit",
          reserved_until: None,
        ),
        BodyTooLarge(size: body_size, limit: max_body_size),
      )
    False ->
      case view.authorize(request.visibility, submission_path, view.Write) {
        Error(error) ->
          reject_raw_with_error(
            store,
            request,
            dependencies,
            Rejection(
              code: "submission_not_authorized",
              field: submission_path,
              reason: "authenticated identity cannot submit goals",
              reserved_until: None,
            ),
            AuthorizationFailed(error:),
          )
        Ok(Nil) -> parse_submission(store, services, request, dependencies)
      }
  }
}

fn parse_submission(
  store: Store,
  services: projection.ServiceSource,
  request: Request,
  dependencies: Dependencies,
) -> Result(Accepted, SubmissionError) {
  case bit_array.to_string(request.body) {
    Error(Nil) ->
      reject_raw(
        store,
        request,
        dependencies,
        Rejection(
          code: "manifest_not_utf8",
          field: "",
          reason: "manifest body must be UTF-8 YAML",
          reserved_until: None,
        ),
      )
    Ok(source) ->
      case parser.parse(source) {
        Error(error) ->
          reject_raw(store, request, dependencies, schema_rejection(error))
        Ok(manifest) ->
          execute_parsed(store, services, request, dependencies, manifest)
      }
  }
}

fn execute_parsed(
  store: Store,
  services: projection.ServiceSource,
  request: Request,
  dependencies: Dependencies,
  manifest: types.Manifest,
) -> Result(Accepted, SubmissionError) {
  let encoded = manifest_cbor.encode(manifest)
  let hash =
    ManifestHash(value: sha256_hex(encoded), source: "deterministic-cbor")
  case validate(store, services, dependencies.nodes, manifest) {
    Error(Rejected(rejection)) ->
      reject_parsed(store, request, dependencies, hash, rejection)
    Error(error) -> Error(error)
    Ok(node) ->
      accept(store, request, dependencies, manifest, encoded, hash, node)
  }
}

fn validate(
  store: Store,
  services: projection.ServiceSource,
  nodes: NodeSource,
  manifest: types.Manifest,
) -> Result(Node, SubmissionError) {
  use current_services <- result.try(
    services(store) |> result.map_error(ProjectionFailed),
  )
  use _service <- result.try(require_service(
    current_services,
    manifest.target.svc,
  ))
  use _ <- result.try(validate_probes(
    store,
    manifest.target.svc,
    manifest.success,
  ))
  use candidates <- result.try(nodes(store) |> result.map_error(NodesFailed))
  use selected <- result.try(select_exactly_one(
    candidates,
    manifest.target.nodes.selector,
  ))
  case m0_rejection.check(manifest) {
    option.Some(rejection) -> Error(Rejected(rejection:))
    None -> Ok(selected)
  }
}

fn require_service(
  services: List(projection.Service),
  name: String,
) -> Result(projection.Service, SubmissionError) {
  list.find(services, fn(service) { service.name == name })
  |> result.replace_error(
    Rejected(rejection: Rejection(
      code: "service_unregistered",
      field: "target.svc",
      reason: "target service is not registered in the live service registry: "
        <> name,
      reserved_until: None,
    )),
  )
}

fn validate_probes(
  store: Store,
  target_service: String,
  criteria: List(types.SuccessCriterion),
) -> Result(Nil, SubmissionError) {
  case criteria {
    [] -> Ok(Nil)
    [criterion, ..rest] -> {
      use verb_name <- result.try(parse_probe(criterion.probe, target_service))
      use _ <- result.try(require_probe_verb(store, verb_name))
      validate_probes(store, target_service, rest)
    }
  }
}

fn parse_probe(
  reference: String,
  target_service: String,
) -> Result(String, SubmissionError) {
  case string.starts_with(reference, "svc/") {
    False -> Error(invalid_probe(reference, target_service))
    True -> {
      let verb_name = string.drop_start(reference, 4)
      case string.split_once(verb_name, ".") {
        Ok(#(service, probe)) ->
          case service == target_service && service != "" && probe != "" {
            True -> Ok("svc." <> probe)
            False -> Error(invalid_probe(reference, target_service))
          }
        Error(Nil) -> Error(invalid_probe(reference, target_service))
      }
    }
  }
}

fn invalid_probe(reference: String, target_service: String) -> SubmissionError {
  Rejected(rejection: Rejection(
    code: "probe_reference_invalid",
    field: "success.probe",
    reason: "probe must name svc/"
      <> target_service
      <> ".<verb>; got: "
      <> reference,
    reserved_until: None,
  ))
}

fn require_probe_verb(
  store: Store,
  name: String,
) -> Result(Nil, SubmissionError) {
  case registry.lookup(store:, name:) {
    Error(registry.VerbNotFound(..)) ->
      Error(
        Rejected(rejection: Rejection(
          code: "verb_unknown",
          field: "success.probe",
          reason: "probe verb is not registered: " <> name,
          reserved_until: None,
        )),
      )
    Error(error) -> Error(RegistryFailed(error:))
    Ok(registered) ->
      case registered.applies_to == "svc" {
        True -> Ok(Nil)
        False ->
          Error(
            Rejected(rejection: Rejection(
              code: "verb_not_applicable",
              field: "success.probe",
              reason: "probe verb does not apply to services: " <> name,
              reserved_until: None,
            )),
          )
      }
  }
}

fn select_exactly_one(
  candidates: List(Node),
  selector: List(#(String, types.SelectorValue)),
) -> Result(Node, SubmissionError) {
  case list.filter(candidates, matches_selector(_, selector)) {
    [node] -> Ok(node)
    [] ->
      Error(
        Rejected(rejection: Rejection(
          code: "selector_no_match",
          field: "target.nodes.selector",
          reason: "node selector must match exactly one node; matched 0",
          reserved_until: None,
        )),
      )
    matches ->
      Error(
        Rejected(rejection: Rejection(
          code: "selector_multiple_match",
          field: "target.nodes.selector",
          reason: "node selector must match exactly one node; matched "
            <> int.to_string(list.length(matches)),
          reserved_until: None,
        )),
      )
  }
}

fn matches_selector(
  node: Node,
  selector: List(#(String, types.SelectorValue)),
) -> Bool {
  list.all(selector, fn(expected) {
    list.any(node.labels, fn(actual) { actual == expected })
  })
}

fn accept(
  store: Store,
  request: Request,
  dependencies: Dependencies,
  manifest: types.Manifest,
  encoded: BitArray,
  hash: ManifestHash,
  node: Node,
) -> Result(Accepted, SubmissionError) {
  let metadata = dependencies.metadata()
  let narrowed = narrow.merge_defaults(dependencies.playbook(), manifest)
  let actor = identity.fingerprint(request.connection_identity)
  let goal =
    goal_store.Goal(
      id: metadata.goal_id,
      actor:,
      goal_kind: goal_kind_text(manifest.goal),
      target_service: manifest.target.svc,
      target_node: node.name,
      manifest_cbor: encoded,
      manifest_hash: hash.value,
      budget: narrowed.budget,
      status: "accepted",
      created_at: metadata.created_at,
    )
  let detail =
    cbor.encode(
      cbor.Map([
        #(cbor.Text("goal_id"), cbor.Text(metadata.goal_id)),
        #(cbor.Text("manifest_hash"), cbor.Text(hash.value)),
        #(cbor.Text("manifest_hash_source"), cbor.Text(hash.source)),
        #(cbor.Text("target_node"), cbor.Text(node.name)),
        #(cbor.Text("target_service"), cbor.Text(manifest.target.svc)),
      ]),
    )
  case
    goal_store.record_accepted(
      store:,
      goal:,
      occurred_at: metadata.occurred_at,
      detail:,
    )
  {
    Ok(Nil) ->
      Ok(Accepted(
        goal_id: metadata.goal_id,
        body_size: bit_array.byte_size(request.body),
      ))
    // NOTE: M0 rejects conflicting submissions instead of queueing; queueing
    // arrives with delivery: queue in M1. 冲突提交在 M0 直接拒绝而非排队；
    // 排队语义随 M1 的 delivery: queue 到来。
    Error(goal_store.TargetLocked(target)) ->
      reject_parsed(
        store,
        request,
        dependencies,
        hash,
        Rejection(
          code: "target_locked",
          field: "target",
          reason: "target intersects a lock held by another live goal: "
            <> target,
          reserved_until: None,
        ),
      )
    Error(error) -> Error(StoreFailed(error: error))
  }
}

fn goal_kind_text(goal: types.Goal) -> String {
  case goal {
    types.Deploy -> "deploy"
    types.Heal -> "heal"
    types.Organize -> "organize"
  }
}

fn schema_rejection(error: parser.ParseError) -> Rejection {
  let field = case error.path {
    "" -> "<document>"
    path -> path
  }
  Rejection(
    code: "manifest_schema_invalid",
    field: error.path,
    reason: "manifest schema error at "
      <> field
      <> ":"
      <> int.to_string(error.line)
      <> ":"
      <> int.to_string(error.column)
      <> ": "
      <> error.message,
    reserved_until: None,
  )
}

fn reject_raw(
  store: Store,
  request: Request,
  dependencies: Dependencies,
  rejection: Rejection,
) -> Result(Accepted, SubmissionError) {
  reject_raw_with_error(
    store,
    request,
    dependencies,
    rejection,
    Rejected(rejection:),
  )
}

fn reject_raw_with_error(
  store: Store,
  request: Request,
  dependencies: Dependencies,
  rejection: Rejection,
  error: SubmissionError,
) -> Result(Accepted, SubmissionError) {
  let hash = ManifestHash(value: sha256_hex(request.body), source: "yaml-body")
  reject(store, request, dependencies, hash, rejection, error)
}

fn reject_parsed(
  store: Store,
  request: Request,
  dependencies: Dependencies,
  hash: ManifestHash,
  rejection: Rejection,
) -> Result(Accepted, SubmissionError) {
  reject(store, request, dependencies, hash, rejection, Rejected(rejection:))
}

fn reject(
  store: Store,
  request: Request,
  dependencies: Dependencies,
  hash: ManifestHash,
  rejection: Rejection,
  error: SubmissionError,
) -> Result(Accepted, SubmissionError) {
  let detail =
    cbor.encode(
      cbor.Map([
        #(cbor.Text("manifest_hash"), cbor.Text(hash.value)),
        #(cbor.Text("manifest_hash_source"), cbor.Text(hash.source)),
        #(cbor.Text("rejection"), rejection.to_value(rejection)),
      ]),
    )
  case
    goal_store.record_rejected(
      store:,
      actor: identity.fingerprint(request.connection_identity),
      occurred_at: dependencies.rejection_clock(),
      detail:,
    )
  {
    Ok(Nil) -> Error(error)
    Error(store_error) -> Error(StoreFailed(error: store_error))
  }
}

/// Summary: lists currently leased nodes with built-in name and node_class selector labels.
/// 列出当前持有租约的节点，并提供内置 name 与 node_class selector 标签。
/// Side effects: one fresh SQL query; no selector result is cached.
/// 副作用：执行一次新 SQL 查询；不缓存 selector 结果。
pub fn live_nodes(store: Store) -> Result(List(Node), sqlight.Error) {
  sqlight.query(
    "SELECT nodes.name, nodes.node_class FROM nodes JOIN leases ON leases.node_name = nodes.name ORDER BY nodes.name",
    on: connection.connection(store),
    with: [],
    expecting: node_decoder(),
  )
}

fn node_decoder() -> decode.Decoder(Node) {
  use name <- decode.subfield([0], decode.string)
  use node_class <- decode.subfield([1], decode.string)
  decode.success(
    Node(name:, node_class:, labels: [
      #("name", types.SelectorText(name)),
      #("node_class", types.SelectorText(node_class)),
    ]),
  )
}

@external(erlang, "store_ffi", "sha256_hex")
fn sha256_hex(data: BitArray) -> String
