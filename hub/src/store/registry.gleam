//// Verb registry: the single source of truth for verbs; registration only.
//// 动词注册表：动词的唯一事实源，只提供注册。
////
//// NOTE: verbs are immutable; changing a verb means registering a new name.
//// No UPDATE/DELETE is exposed by design, mirroring the audit discipline.
//// 动词不可变：变更 = 以新名注册；本模块刻意不提供 UPDATE/DELETE。
//// NOTE: inverse NOT NULL lives in the DDL (migration 0002) only; this module
//// never adds an application-level fallback for a NULL inverse.
//// 可逆性约束只活在 DDL（迁移 0002），应用层不对 inverse 为空做任何兜底。

import cbor
import gleam/bit_array
import gleam/dynamic/decode
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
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

/// Summary: signature verification interface; P14 replaces the stub with real
/// reviewer-key verification without changing this signature.
/// 验签接口：P14 用真验签替换桩实现，接口签名不变。
/// Params: verb is the full registration request (name, reviewers, signature).
/// 参数为完整注册请求（name、reviewers、signature）。
/// Returns: Ok(Nil) to accept, Error(Nil) to reject. 通过返回 Ok，拒绝返回 Error。
pub type Verifier =
  fn(Verb) -> Result(Nil, Nil)

/// Summary: stub verifier accepting every signature; used until P14 lands the
/// reviewer-key infrastructure. 桩验签：一律通过，待 P14 密钥体系落地后替换。
pub fn stub_verifier(_verb: Verb) -> Result(Nil, Nil) {
  Ok(Nil)
}

/// Summary: rejection modes of the registration flow. 注册流程的拒绝类别。
pub type RegisterError {
  /// request_schema is not one complete deterministic CBOR item.
  /// request_schema 不是一个完整的确定性 CBOR 项。
  SchemaUnparseable(name: String)
  /// inverse names a verb that neither exists nor is registered in this batch.
  /// inverse 指向的动词既不存在也不在本批注册中。
  DanglingInverse(name: String, inverse: String)
  /// touches_data is neither 0 nor 1. touches_data 不是 0 或 1。
  InvalidTouchesData(name: String)
  /// registered_at cannot be represented by the audit CBOR unsigned integer.
  /// registered_at 无法由审计 CBOR 无符号整数表示。
  InvalidRegisteredAt(name: String)
  /// touches_data = 1 but snapshot_hook is empty. touches_data=1 但 snapshot_hook 为空。
  MissingSnapshotHook(name: String)
  /// The verifier rejected the signature. 验签被拒绝。
  SignatureInvalid(name: String)
  /// Underlying SQLite error. 底层 SQLite 错误。
  SqlError(error: sqlight.Error)
}

const fnv_offset: Int = 0xcbf2_9ce4_8422_2325

const fnv_prime: Int = 0x0000_0100_0000_01b3

const mask64: Int = 0xFFFF_FFFF_FFFF_FFFF

const sign64: Int = 0x8000_0000_0000_0000

const two64: Int = 0x1_0000_0000_0000_0000

/// Summary: register a batch of verbs atomically; every accepted verb is
/// audited in the same transaction. 原子注册一批动词；每个通过的动词同事务写审计。
/// Params: `actor` is the registering identity; `occurred_at` is RFC 3339 UTC,
/// injected by the caller (no clock lives here). `verifier` decides signature
/// acceptance. actor 为注册身份；occurred_at 为 RFC 3339 UTC，由调用方注入时钟；
/// verifier 决定签名是否通过。
/// Returns: Nil when the whole batch committed. 整批提交成功返回 Nil。
/// Errors: any rejection aborts the batch and rolls back; nothing is persisted.
/// 任一拒绝即中止并回滚，不落任何数据。
/// Invariants: validation order is timestamp range -> schema parse -> data flag
/// and snapshot hook -> signature -> dangling inverse; no application-level
/// NULL-inverse fallback exists.
/// 校验顺序：时间戳范围 → schema 解析 → 数据标志与 snapshot hook → 验签 →
/// inverse 悬空；不存在 inverse 为空的兜底放行。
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
      case verb.registered_at >= 0 && verb.registered_at <= mask64 {
        True -> Ok(Nil)
        False -> Error(InvalidRegisteredAt(name: verb.name))
      }
    }),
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
      verifier(verb) |> result.replace_error(SignatureInvalid(name: verb.name))
    }),
  )
  Ok(Nil)
}

fn insert_batch(
  store: Store,
  actor: String,
  occurred_at: String,
  verbs: List(Verb),
) -> Result(Nil, RegisterError) {
  let conn = connection.connection(store)
  list.try_fold(verbs, Nil, fn(_, verb) {
    use _ <- result.try(insert_verb(conn, verb))
    use _ <- result.try(check_inverse(conn, verb, verbs))
    audit.insert(
      store:,
      entry: audit.Entry(
        occurred_at:,
        actor:,
        action: "register_verb",
        path: "/ctl/verbs/" <> verb.name,
        qid_path: fnv1a64_signed("/ctl/verbs/" <> verb.name),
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

/// NOTE: FNV-1a 64 over the canonical path, reinterpreted as signed INTEGER;
/// duplicated here until P09 lands the shared qid module, then converge there.
/// 路径的 FNV-1a 64（按有符号 INTEGER 解释）；P09 共享 qid 模块落地后收敛到彼处。
fn fnv1a64_signed(path: String) -> Int {
  let hash = fnv1a64_loop(bit_array.from_string(path), fnv_offset)
  case hash >= sign64 {
    True -> hash - two64
    False -> hash
  }
}

fn fnv1a64_loop(bytes: BitArray, acc: Int) -> Int {
  case bytes {
    <<byte:8, rest:bytes>> -> {
      let mixed = int.bitwise_exclusive_or(acc, byte)
      let multiplied = mixed * fnv_prime
      let truncated = int.bitwise_and(multiplied, mask64)
      fnv1a64_loop(rest, truncated)
    }
    _ -> acc
  }
}
