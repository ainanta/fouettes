//// Verb registry: the single source of truth for verbs; registration only.
//// 动词注册表：动词的唯一事实源，只提供注册。
////
//// NOTE: verbs are immutable; changing a verb means registering a new name.
//// No UPDATE/DELETE is exposed by design, mirroring the audit discipline.
//// 动词不可变：变更 = 以新名注册；本模块刻意不提供 UPDATE/DELETE。
//// NOTE: inverse NOT NULL lives in the DDL (migration 0002) only; this module
//// never adds an application-level fallback for a NULL inverse.
//// 可逆性约束只活在 DDL（迁移 0002），应用层不对 inverse 为空做任何兜底。

import cbor_gleam as cbor
import gleam/bit_array
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import qid
import security/reviewer
import sqlight.{type Connection}
import store/audit
import store/connection.{type Store}

/// Summary: one verb registration request; fields map 1:1 to the verbs columns.
/// 一条动词注册请求；字段与 verbs 表列一一对应。
/// Invariants: `snapshot_hook` is Some iff touches_data == 1 is required, but
/// the enforcement lives in `register`, not in this type.
/// 不变量：touches_data=1 时 snapshot_hook 必须有值；强制在 register 中。
pub type Verb {
  Verb(
    name: String,
    node_classes: String,
    applies_to: String,
    request_schema: BitArray,
    preconditions: String,
    inverse: String,
    touches_data: Int,
    snapshot_hook: Option(String),
    timeout_ms: Int,
    policy_default: String,
    idempotent: Int,
    signature: BitArray,
    reviewers: String,
    registered_at: Int,
  )
}

/// Summary: non-secret registry fields shared by namespace discovery and prompt cards.
/// 命名空间发现与提示词卡片共用的非机密注册表字段。
/// Invariants: rows are selected by one shared SQL resource and ordered by name.
/// 不变量：记录由同一共享 SQL 资源筛选，并按名称排序。
pub type VisibleVerb {
  VisibleVerb(
    name: String,
    applies_to: String,
    request_schema: BitArray,
    preconditions: String,
    inverse: String,
    timeout_ms: Int,
    policy_default: String,
    idempotent: Int,
  )
}

/// Summary: signature verification interface for the registration validation pipeline.
/// 注册校验管道使用的验签接口。
/// Params: verb is the full registration request (name, reviewers, signature).
/// 参数为完整注册请求（name、reviewers、signature）。
/// Returns: Ok(Nil) to accept, Error(Nil) to reject. 通过返回 Ok，拒绝返回 Error。
pub type Verifier =
  fn(Verb) -> Result(Nil, Nil)

/// Summary: failures while reading one registered verb. 读取单个注册动词的失败类别。
pub type LookupError {
  /// No registration exists under the requested immutable name.
  /// 请求的不可变名称没有注册项。
  VerbNotFound(name: String)
  /// Underlying SQLite error. 底层 SQLite 错误。
  LookupSqlError(error: sqlight.Error)
}

/// Summary: failures while reading the class-visible registry projection.
/// 读取 class 可见注册表投影的失败类别。
pub type VisibilityError {
  /// The shared SQL resource cannot be loaded as UTF-8.
  /// 共享 SQL 资源无法加载或不是 UTF-8。
  QueryUnavailable
  /// Underlying SQLite error. 底层 SQLite 错误。
  VisibilitySqlError(error: sqlight.Error)
}

/// Summary: reads one complete registration by name without caching it.
/// 按名称读取一个完整注册项，不做缓存。
/// Errors: VerbNotFound for an absent name; LookupSqlError for storage failures.
/// 名称不存在返回 VerbNotFound；存储失败返回 LookupSqlError。
pub fn lookup(
  store store: Store,
  name name: String,
) -> Result(Verb, LookupError) {
  use rows <- result.try(
    sqlight.query(
      "SELECT name, node_classes, applies_to, request_schema, preconditions, inverse, touches_data, snapshot_hook, timeout_ms, policy_default, idempotent, signature, reviewers, registered_at FROM verbs WHERE name = ?",
      on: connection.connection(store),
      with: [sqlight.text(name)],
      expecting: verb_decoder(),
    )
    |> result.map_error(LookupSqlError),
  )
  case rows {
    [verb] -> Ok(verb)
    [] -> Error(VerbNotFound(name:))
    _ ->
      Error(
        LookupSqlError(sqlight.SqlightError(
          code: sqlight.GenericError,
          message: "verb primary key returned multiple rows",
          offset: -1,
        )),
      )
  }
}

fn verb_decoder() -> decode.Decoder(Verb) {
  use name <- decode.subfield([0], decode.string)
  use node_classes <- decode.subfield([1], decode.string)
  use applies_to <- decode.subfield([2], decode.string)
  use request_schema <- decode.subfield([3], decode.bit_array)
  use preconditions <- decode.subfield([4], decode.string)
  use inverse <- decode.subfield([5], decode.string)
  use touches_data <- decode.subfield([6], decode.int)
  use snapshot_hook <- decode.subfield([7], decode.optional(decode.string))
  use timeout_ms <- decode.subfield([8], decode.int)
  use policy_default <- decode.subfield([9], decode.string)
  use idempotent <- decode.subfield([10], decode.int)
  use signature <- decode.subfield([11], decode.bit_array)
  use reviewers <- decode.subfield([12], decode.string)
  use registered_at <- decode.subfield([13], decode.int)
  decode.success(Verb(
    name:,
    node_classes:,
    applies_to:,
    request_schema:,
    preconditions:,
    inverse:,
    touches_data:,
    snapshot_hook:,
    timeout_ms:,
    policy_default:,
    idempotent:,
    signature:,
    reviewers:,
    registered_at:,
  ))
}

/// Summary: lists every non-secret registration visible to one node class.
/// 列出一个节点类别可见的全部非机密注册项。
/// Params: node_class is matched as one complete comma-separated class token.
/// node_class 按逗号分隔的完整类别标记匹配。
/// Returns: rows in stable ascending name order; no matches returns an empty list.
/// 按名称稳定升序返回记录；无匹配时返回空列表。
/// Errors: shared-query loading and SQLite failures remain typed.
/// 共享查询加载与 SQLite 失败均保留具体类型。
/// Invariants: this is the same SQL resource used by the CLI card renderer; no rows are cached.
/// 不变量：与 CLI 卡片渲染器使用同一 SQL 资源；不缓存任何记录。
/// Side effects: loads the packaged SQL resource and executes one fresh SQLite query.
/// 副作用：加载随包发布的 SQL 资源并执行一次新的 SQLite 查询。
pub fn list_visible_for_class(
  store store: Store,
  node_class node_class: String,
) -> Result(List(VisibleVerb), VisibilityError) {
  use encoded_query <- result.try(
    visible_verbs_query() |> result.replace_error(QueryUnavailable),
  )
  use query <- result.try(
    bit_array.to_string(encoded_query) |> result.replace_error(QueryUnavailable),
  )
  sqlight.query(
    query,
    on: connection.connection(store),
    with: [sqlight.text(node_class)],
    expecting: visible_verb_decoder(),
  )
  |> result.map_error(VisibilitySqlError)
}

fn visible_verb_decoder() -> decode.Decoder(VisibleVerb) {
  use name <- decode.subfield([0], decode.string)
  use applies_to <- decode.subfield([1], decode.string)
  use request_schema <- decode.subfield([2], decode.bit_array)
  use preconditions <- decode.subfield([3], decode.string)
  use inverse <- decode.subfield([4], decode.string)
  use timeout_ms <- decode.subfield([5], decode.int)
  use policy_default <- decode.subfield([6], decode.string)
  use idempotent <- decode.subfield([7], decode.int)
  decode.success(VisibleVerb(
    name:,
    applies_to:,
    request_schema:,
    preconditions:,
    inverse:,
    timeout_ms:,
    policy_default:,
    idempotent:,
  ))
}

@external(erlang, "registry_ffi", "visible_verbs_query")
fn visible_verbs_query() -> Result(BitArray, Nil)

/// Summary: constructs CA-backed reviewer verification with an explicit trust policy.
/// 使用显式信任策略构造基于 CA 的 reviewer 验签器。
/// Invariants: there is no accept-all verifier; every registration needs a trusted signature.
/// 不变量：不存在全通过验签器；每次注册都需要受信签名。
pub fn ca_verifier(config: reviewer.Config) -> Verifier {
  fn(verb: Verb) {
    reviewer.verify(
      config,
      verb.reviewers,
      signing_payload(verb),
      verb.signature,
    )
  }
}

/// Summary: encodes every registration field except signature as deterministic CBOR.
/// 将除 signature 外的全部注册字段编码为确定性 CBOR。
/// Invariants: map keys are canonicalized by the CBOR encoder; Null preserves an absent
/// snapshot hook, and negative integers remain representable for total validation behavior.
/// 不变量：map 键由 CBOR 编码器规范化；Null 保留缺失的 snapshot hook，
/// 负整数也可表示，以保证校验行为的全函数性。
pub fn signing_payload(verb: Verb) -> BitArray {
  cbor.encode(
    cbor.Map([
      #(cbor.Text("name"), cbor.Text(verb.name)),
      #(cbor.Text("node_classes"), cbor.Text(verb.node_classes)),
      #(cbor.Text("applies_to"), cbor.Text(verb.applies_to)),
      #(cbor.Text("request_schema"), cbor.Bytes(verb.request_schema)),
      #(cbor.Text("preconditions"), cbor.Text(verb.preconditions)),
      #(cbor.Text("inverse"), cbor.Text(verb.inverse)),
      #(cbor.Text("touches_data"), signed_integer(verb.touches_data)),
      #(cbor.Text("snapshot_hook"), case verb.snapshot_hook {
        Some(hook) -> cbor.Text(hook)
        None -> cbor.Null
      }),
      #(cbor.Text("timeout_ms"), signed_integer(verb.timeout_ms)),
      #(cbor.Text("policy_default"), cbor.Text(verb.policy_default)),
      #(cbor.Text("idempotent"), signed_integer(verb.idempotent)),
      #(cbor.Text("reviewers"), cbor.Text(verb.reviewers)),
      #(cbor.Text("registered_at"), signed_integer(verb.registered_at)),
    ]),
  )
}

fn signed_integer(value: Int) -> cbor.Value {
  case value >= 0 {
    True -> cbor.Uint(value)
    False -> cbor.Nint(-1 - value)
  }
}

/// Summary: rejection modes of the registration flow. 注册流程的拒绝类别。
pub type RegisterError {
  /// A compiled Agent rollback name cannot be registered or overridden.
  /// 编译进 Agent 的回滚名称不得注册或覆盖。
  BuiltinNameReserved(name: String)
  /// request_schema is not one complete deterministic CBOR item.
  /// request_schema 不是一个完整的确定性 CBOR 项。
  SchemaUnparseable(name: String)
  /// inverse names a verb that neither exists nor is registered in this batch.
  /// inverse 指向的动词既不存在也不在本批注册中。
  DanglingInverse(name: String, inverse: String)
  /// touches_data is neither 0 nor 1. touches_data 不是 0 或 1。
  InvalidTouchesData(name: String)
  /// policy_default is outside the closed abort/rollback set.
  /// policy_default 不在封闭的 abort/rollback 集合内。
  InvalidPolicyDefault(name: String)
  /// registered_at cannot be represented by the audit CBOR unsigned integer.
  /// registered_at 无法由审计 CBOR 无符号整数表示。
  InvalidRegisteredAt(name: String)
  /// A numeric registration field cannot be represented as a CBOR unsigned integer.
  /// 数值注册字段无法由 CBOR 无符号整数表示。
  NumericOutOfRange(name: String, field: String)
  /// Audit path derived from the verb name is not canonical.
  /// 由动词名派生的审计路径不符合规范形式。
  InvalidAuditPath(name: String, reason: qid.PathError)
  /// touches_data = 1 but snapshot_hook is empty. touches_data=1 但 snapshot_hook 为空。
  MissingSnapshotHook(name: String)
  /// The verifier rejected the signature. 验签被拒绝。
  SignatureInvalid(name: String)
  /// Underlying SQLite error. 底层 SQLite 错误。
  SqlError(error: sqlight.Error)
}

const mask64: Int = 0xFFFF_FFFF_FFFF_FFFF

/// Summary: register a batch of verbs atomically; every accepted verb is
/// audited in the same transaction. 原子注册一批动词；每个通过的动词同事务写审计。
/// Params: `actor` is the registering identity; `occurred_at` is RFC 3339 UTC,
/// injected by the caller (no clock lives here). `verifier` decides signature
/// acceptance. actor 为注册身份；occurred_at 为 RFC 3339 UTC，由调用方注入时钟；
/// verifier 决定签名是否通过。
/// Returns: Nil when the whole batch committed. 整批提交成功返回 Nil。
/// Errors: any rejection aborts the batch and rolls back; nothing is persisted.
/// 任一拒绝即中止并回滚，不落任何数据。
/// Invariants: validation order is reserved-name rejection -> timestamp and unsigned-numeric
/// ranges -> schema parse -> data flag and snapshot hook -> rollback policy -> signature ->
/// dangling inverse; numeric range checks always precede CBOR signing and no NULL-inverse fallback exists.
/// 校验顺序：保留名拒绝 → 时间戳与无符号数值范围 → schema 解析 → 数据标志与 snapshot hook →
/// 回滚策略 → 验签 → inverse 悬空；数值范围校验先于 CBOR 签名，不存在 inverse 为空的兜底放行。
/// Side effects: one transaction with verb INSERTs and audit INSERTs.
/// 副作用：单事务内执行动词与审计的 INSERT。
pub fn register(
  store store: Store,
  actor actor: String,
  occurred_at occurred_at: String,
  verbs verbs: List(Verb),
  verifier verifier: Verifier,
) -> Result(Nil, RegisterError) {
  use _ <- result.try(validate_batch(verbs, verifier))
  let conn = connection.connection(store)
  use _ <- result.try(exec(conn, "BEGIN IMMEDIATE"))
  let outcome = insert_batch(store, actor, occurred_at, verbs)
  case outcome {
    Ok(Nil) -> exec(conn, "COMMIT")
    Error(error) -> {
      let _ = sqlight.exec("ROLLBACK", on: conn)
      Error(error)
    }
  }
}

fn validate_batch(
  verbs: List(Verb),
  verifier: Verifier,
) -> Result(Nil, RegisterError) {
  use _ <- result.try(
    list.try_fold(verbs, Nil, fn(_, verb) {
      case is_builtin_name(verb.name) {
        True -> Error(BuiltinNameReserved(name: verb.name))
        False -> Ok(Nil)
      }
    }),
  )
  use _ <- result.try(
    list.try_fold(verbs, Nil, fn(_, verb) {
      case verb.registered_at >= 0 && verb.registered_at <= mask64 {
        True -> Ok(Nil)
        False -> Error(InvalidRegisteredAt(name: verb.name))
      }
    }),
  )
  use _ <- result.try(
    list.try_fold(verbs, Nil, fn(_, verb) { validate_unsigned_fields(verb) }),
  )
  use _ <- result.try(
    list.try_fold(verbs, Nil, fn(_, verb) {
      case cbor.decode(verb.request_schema) {
        Ok(_) -> Ok(Nil)
        Error(_) -> Error(SchemaUnparseable(name: verb.name))
      }
    }),
  )
  use _ <- result.try(
    list.try_fold(verbs, Nil, fn(_, verb) {
      case verb.touches_data {
        0 -> Ok(Nil)
        1 ->
          case verb.snapshot_hook {
            Some(hook) ->
              case string.trim(hook) {
                "" -> Error(MissingSnapshotHook(name: verb.name))
                _ -> Ok(Nil)
              }
            _ -> Error(MissingSnapshotHook(name: verb.name))
          }
        _ -> Error(InvalidTouchesData(name: verb.name))
      }
    }),
  )
  use _ <- result.try(
    list.try_fold(verbs, Nil, fn(_, verb) {
      case verb.policy_default {
        "abort" | "rollback" -> Ok(Nil)
        _ -> Error(InvalidPolicyDefault(name: verb.name))
      }
    }),
  )
  use _ <- result.try(
    list.try_fold(verbs, Nil, fn(_, verb) {
      verifier(verb) |> result.replace_error(SignatureInvalid(name: verb.name))
    }),
  )
  Ok(Nil)
}

fn is_builtin_name(name: String) -> Bool {
  case name {
    "config-restore"
    | "service-stop"
    | "service-start"
    | "quarantine-restore"
    | "snapshot-replace" -> True
    _ -> False
  }
}

fn validate_unsigned_fields(verb: Verb) -> Result(Nil, RegisterError) {
  validate_unsigned_field(verb.name, [
    #("timeout_ms", verb.timeout_ms),
    #("idempotent", verb.idempotent),
  ])
}

fn validate_unsigned_field(
  name: String,
  fields: List(#(String, Int)),
) -> Result(Nil, RegisterError) {
  case fields {
    [] -> Ok(Nil)
    [#(field, value), ..rest] ->
      case value >= 0 && value <= mask64 {
        True -> validate_unsigned_field(name, rest)
        False -> Error(NumericOutOfRange(name:, field:))
      }
  }
}

fn insert_batch(
  store: Store,
  actor: String,
  occurred_at: String,
  verbs: List(Verb),
) -> Result(Nil, RegisterError) {
  let conn = connection.connection(store)
  list.try_fold(verbs, Nil, fn(_, verb) {
    let path = "/ctl/verbs/" <> verb.name
    use hash <- result.try(
      qid.hash_path(path)
      |> result.map_error(fn(reason) {
        InvalidAuditPath(name: verb.name, reason:)
      }),
    )
    use _ <- result.try(insert_verb(conn, verb))
    use _ <- result.try(check_inverse(conn, verb, verbs))
    audit.insert(
      store:,
      entry: audit.Entry(
        occurred_at:,
        actor:,
        action: "register_verb",
        path:,
        qid_path: qid.path_hash_to_signed(hash),
        qid_type: qid.File,
        qid_version: 0,
        verb: None,
        args_hash: Some(audit.hash_cbor(signing_payload(verb))),
        result_hash: None,
        detail: encode_detail(verb),
      ),
    )
    |> result.map_error(SqlError)
  })
}

fn insert_verb(conn: Connection, verb: Verb) -> Result(Nil, RegisterError) {
  sqlight.query(
    "INSERT INTO verbs (name, node_classes, applies_to, request_schema, preconditions, inverse, touches_data, snapshot_hook, timeout_ms, policy_default, idempotent, signature, reviewers, registered_at) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
    on: conn,
    with: [
      sqlight.text(verb.name),
      sqlight.text(verb.node_classes),
      sqlight.text(verb.applies_to),
      sqlight.blob(verb.request_schema),
      sqlight.text(verb.preconditions),
      sqlight.text(verb.inverse),
      sqlight.int(verb.touches_data),
      case verb.snapshot_hook {
        Some(hook) -> sqlight.text(hook)
        None -> sqlight.null()
      },
      sqlight.int(verb.timeout_ms),
      sqlight.text(verb.policy_default),
      sqlight.int(verb.idempotent),
      sqlight.blob(verb.signature),
      sqlight.text(verb.reviewers),
      sqlight.int(verb.registered_at),
    ],
    expecting: decode.success(Nil),
  )
  |> result.map_error(SqlError)
  |> result.map(fn(_) { Nil })
}

fn check_inverse(
  conn: Connection,
  verb: Verb,
  batch: List(Verb),
) -> Result(Nil, RegisterError) {
  case is_builtin_name(verb.inverse) {
    True -> Ok(Nil)
    False ->
      case list.any(batch, fn(v) { v.name == verb.inverse }) {
        True -> Ok(Nil)
        False -> {
          use rows <- result.try(
            sqlight.query(
              "SELECT name FROM verbs WHERE name = ?",
              on: conn,
              with: [sqlight.text(verb.inverse)],
              expecting: decode.at([0], decode.string),
            )
            |> result.map_error(SqlError),
          )
          case rows {
            [_] -> Ok(Nil)
            _ -> Error(DanglingInverse(name: verb.name, inverse: verb.inverse))
          }
        }
      }
  }
}

fn encode_detail(verb: Verb) -> BitArray {
  cbor.encode(
    cbor.Map([
      #(cbor.Text("name"), cbor.Text(verb.name)),
      #(cbor.Text("inverse"), cbor.Text(verb.inverse)),
      #(cbor.Text("touches_data"), cbor.Uint(verb.touches_data)),
      #(cbor.Text("registered_at"), cbor.Uint(verb.registered_at)),
    ]),
  )
}

fn exec(conn: Connection, sql: String) -> Result(Nil, RegisterError) {
  sqlight.exec(sql, on: conn) |> result.map_error(SqlError)
}
