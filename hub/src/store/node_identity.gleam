//// Durable node identities, current leases, and hub-assigned fencing epochs.
//// 持久节点身份、当前租约与 Hub 分配的 fencing epoch。
////
//// NOTE: every epoch change is an SQL increment under BEGIN IMMEDIATE; no
//// application-level read-modify-write is used. 所有 epoch 变更都在
//// BEGIN IMMEDIATE 下通过 SQL 自增完成，不使用应用层读-改-写。

import gleam/dynamic/decode
import gleam/result
import gleam/string
import sqlight.{type Connection}
import store/connection.{type Store}

const max_sqlite_integer = 9_223_372_036_854_775_807

/// Summary: one node's newly allocated durable epoch.
/// 一个节点新分配的持久 epoch。
pub type Epoch {
  Epoch(node_name: String, value: Int)
}

/// Summary: durable lease state returned to an authenticated connection.
/// 返回给已认证连接的持久租约状态。
pub type Lease {
  Lease(fencing_token: Int, expires_at: Int)
}

/// Summary: certificate-derived identity stored for a node.
/// 为节点存储的证书派生身份。
type StoredIdentity {
  StoredIdentity(fingerprint: String, node_class: String)
}

/// Summary: node identity and lease operation failures.
/// 节点身份与租约操作的失败类别。
pub type IdentityError {
  InvalidName(name: String)
  InvalidFingerprint
  InvalidNodeClass
  InvalidTime(now: Int)
  InvalidTtl(ttl_ms: Int)
  NodeNotFound(name: String)
  NodeUnavailable(name: String)
  NodeIdentityMismatch(name: String)
  SqlError(error: sqlight.Error)
}

/// Summary: callback that resolves the current token for an Intent target.
/// 为 Intent 目标解析当前 token 的回调。
pub type TokenSource =
  fn(Store, String, Int) -> Result(Int, IdentityError)

/// Summary: registers a node and its first lease with initial fencing epoch 1.
/// 注册节点及其首个租约，初始 fencing epoch 为 1。
/// Params: times are Unix milliseconds; ttl_ms must be positive and the
/// fingerprint must be a 64-character public certificate fingerprint.
/// 时间使用 Unix 毫秒；ttl_ms 必须为正，指纹须为 64 字符的公开证书指纹。
/// Side effects: inserts both rows in one durable transaction.
/// 副作用：在一个持久事务中插入两类记录。
pub fn register(
  store store: Store,
  name name: String,
  certificate_fingerprint certificate_fingerprint: String,
  node_class node_class: String,
  now now: Int,
  ttl_ms ttl_ms: Int,
) -> Result(Int, IdentityError) {
  use _ <- result.try(validate_registration(
    name,
    certificate_fingerprint,
    node_class,
    now,
    ttl_ms,
  ))
  let conn = connection.connection(store)
  use _ <- result.try(exec(conn, "BEGIN IMMEDIATE"))
  let outcome = {
    use epoch <- result.try(insert_node(
      conn,
      name,
      certificate_fingerprint,
      node_class,
    ))
    use _ <- result.try(insert_lease(conn, name, now + ttl_ms, ttl_ms))
    Ok(epoch)
  }
  finish(conn, outcome)
}

/// Summary: registers a missing node or verifies its certificate identity, then renews its lease.
/// 注册缺失节点或核验其证书身份，然后续租。
/// Invariants: name, fingerprint and node_class must match an existing row; an expired
/// lease is fenced exactly once before renewal. 已有记录的名称、指纹与 node_class 必须匹配；过期租约在续租前恰好 fencing 一次。
/// Side effects: identity verification, possible insertion, expiry and lease upsert share one transaction.
/// 副作用：身份核验、可能插入、过期处理与租约 upsert 共用一个事务。
pub fn establish_lease(
  store store: Store,
  name name: String,
  certificate_fingerprint certificate_fingerprint: String,
  node_class node_class: String,
  now now: Int,
  ttl_ms ttl_ms: Int,
) -> Result(Lease, IdentityError) {
  use _ <- result.try(validate_registration(
    name,
    certificate_fingerprint,
    node_class,
    now,
    ttl_ms,
  ))
  let conn = connection.connection(store)
  use _ <- result.try(exec(conn, "BEGIN IMMEDIATE"))
  let outcome = {
    use _ <- result.try(ensure_identity(
      conn,
      name,
      certificate_fingerprint,
      node_class,
    ))
    use _ <- result.try(expire_node(conn, name, now))
    use _ <- result.try(delete_expired_lease(conn, name, now))
    use _ <- result.try(insert_lease(conn, name, now + ttl_ms, ttl_ms))
    use epoch <- result.try(current_epoch(conn, name))
    Ok(Lease(fencing_token: epoch, expires_at: now + ttl_ms))
  }
  finish(conn, outcome)
}

/// Summary: renews a node's lease and returns its current fencing epoch.
/// 续租节点租约并返回当前 fencing epoch。
/// Invariants: an already expired lease is fenced exactly once before the new
/// lease is inserted; renewal of a live lease never changes the epoch.
/// 不变量：已过期租约在插入新租约前恰好 fencing 一次；有效租约续期不改变 epoch。
/// Side effects: one write transaction; expires_at becomes now + ttl_ms.
/// 副作用：一个写事务；expires_at 变为 now + ttl_ms。
pub fn renew(
  store store: Store,
  name name: String,
  now now: Int,
  ttl_ms ttl_ms: Int,
) -> Result(Int, IdentityError) {
  use _ <- result.try(validate_lease(now, ttl_ms))
  let conn = connection.connection(store)
  use _ <- result.try(exec(conn, "BEGIN IMMEDIATE"))
  let outcome = {
    use _ <- result.try(require_node(conn, name))
    use _ <- result.try(expire_node(conn, name, now))
    use _ <- result.try(delete_expired_lease(conn, name, now))
    use _ <- result.try(insert_lease(conn, name, now + ttl_ms, ttl_ms))
    current_epoch(conn, name)
  }
  finish(conn, outcome)
}

/// Summary: allocates the next epoch for one node durably and monotonically.
/// 持久、单调地为一个节点分配下一个 epoch。
/// Errors: NodeNotFound for an unregistered name; SQLite failures abort the update.
/// 未注册名称返回 NodeNotFound；SQLite 失败会中止更新。
/// Side effects: a committed SQL increment completes before the value is returned.
/// 副作用：SQL 自增提交完成后才返回值。
pub fn allocate_epoch(
  store store: Store,
  name name: String,
) -> Result(Int, IdentityError) {
  let conn = connection.connection(store)
  use _ <- result.try(exec(conn, "BEGIN IMMEDIATE"))
  let outcome = {
    use rows <- result.try(
      sqlight.query(
        "UPDATE nodes SET fencing_epoch = fencing_epoch + 1 WHERE name = ? RETURNING fencing_epoch",
        on: conn,
        with: [sqlight.text(name)],
        expecting: decode.at([0], decode.int),
      )
      |> result.map_error(SqlError),
    )
    case rows {
      [epoch] -> Ok(epoch)
      [] -> Error(NodeNotFound(name:))
      _ -> Error(unexpected_rows("epoch allocation returned multiple rows"))
    }
  }
  finish(conn, outcome)
}

/// Summary: fences every expired lease and removes it from the live projection.
/// fencing 所有过期租约，并将其从在线投影中移除。
/// Params: now is injected Unix milliseconds; expiry includes expires_at == now.
/// now 为注入的 Unix 毫秒；expires_at == now 也视为过期。
/// Returns: each expired node and its newly committed epoch.
/// 返回每个过期节点及其新提交的 epoch。
pub fn expire_leases(
  store store: Store,
  now now: Int,
) -> Result(List(Epoch), IdentityError) {
  use _ <- result.try(validate_now(now))
  let conn = connection.connection(store)
  use _ <- result.try(exec(conn, "BEGIN IMMEDIATE"))
  let outcome = {
    use epochs <- result.try(
      sqlight.query(
        "UPDATE nodes SET fencing_epoch = fencing_epoch + 1 WHERE name IN (SELECT node_name FROM leases WHERE expires_at <= ?) RETURNING name, fencing_epoch",
        on: conn,
        with: [sqlight.int(now)],
        expecting: epoch_decoder(),
      )
      |> result.map_error(SqlError),
    )
    use _ <- result.try(
      sqlight.query(
        "DELETE FROM leases WHERE expires_at <= ?",
        on: conn,
        with: [sqlight.int(now)],
        expecting: decode.success(Nil),
      )
      |> result.map_error(SqlError)
      |> result.replace(Nil),
    )
    Ok(epochs)
  }
  finish(conn, outcome)
}

/// Summary: returns a token only for a currently leased node.
/// 仅为当前持有有效租约的节点返回 token。
/// Invariants: observing an expired lease durably fences it before returning
/// NodeUnavailable; a missing or expired lease never yields placeholder zero.
/// 不变量：发现过期租约后先持久 fencing，再返回 NodeUnavailable；
/// 缺失或过期租约绝不产生占位值 0。
/// Side effects: may commit the target node's expiry in the same transaction.
/// 副作用：可能在同一事务中提交目标节点的过期处理。
pub fn fencing_token(
  store store: Store,
  name name: String,
  now now: Int,
) -> Result(Int, IdentityError) {
  use _ <- result.try(validate_now(now))
  let conn = connection.connection(store)
  use _ <- result.try(exec(conn, "BEGIN IMMEDIATE"))
  let outcome = {
    use _ <- result.try(expire_node(conn, name, now))
    use _ <- result.try(delete_expired_lease(conn, name, now))
    use rows <- result.try(
      sqlight.query(
        "SELECT nodes.fencing_epoch FROM nodes JOIN leases ON leases.node_name = nodes.name WHERE nodes.name = ? AND leases.expires_at > ?",
        on: conn,
        with: [sqlight.text(name), sqlight.int(now)],
        expecting: decode.at([0], decode.int),
      )
      |> result.map_error(SqlError),
    )
    Ok(case rows {
      [epoch] -> Ok(epoch)
      [] -> Error(NodeUnavailable(name:))
      _ -> Error(unexpected_rows("node primary key returned multiple tokens"))
    })
  }
  case outcome {
    Ok(answer) ->
      case exec(conn, "COMMIT") {
        Ok(Nil) -> answer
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

/// Summary: atomically verifies a live lease and allocates the next token for a continuation.
/// 原子核验有效租约并为续作分配下一个 token。
/// Invariants: token allocation is strictly increasing and shares one transaction with lease expiry.
/// token 分配严格递增，并与租约过期处理共用一个事务。
/// Errors: missing or expired leases return NodeUnavailable without allocating a token.
/// 缺失或过期租约返回 NodeUnavailable，不分配 token。
pub fn next_fencing_token(
  store store: Store,
  name name: String,
  now now: Int,
) -> Result(Int, IdentityError) {
  let conn = connection.connection(store)
  use _ <- result.try(exec(conn, "BEGIN IMMEDIATE"))
  let outcome = next_fencing_token_in_transaction(store, name, now)
  case outcome {
    Error(NodeUnavailable(_)) ->
      case exec(conn, "COMMIT") {
        Ok(Nil) -> outcome
        Error(error) -> {
          let _ = sqlight.exec("ROLLBACK", on: conn)
          Error(error)
        }
      }
    _ -> finish(conn, outcome)
  }
}

/// Summary: allocates the next token inside a transaction owned by the caller.
/// 在调用方持有的事务内分配下一个 token。
/// Invariants: the caller must provide BEGIN IMMEDIATE and finish the transaction;
/// this function never begins, commits or rolls back a transaction.
/// 不变量：调用方必须提供 BEGIN IMMEDIATE 并结束事务；本函数绝不开启、提交或回滚事务。
/// Side effects: lease expiry and token allocation remain atomic with the caller's writes.
/// 副作用：租约过期与 token 分配和调用方写入保持原子性。
pub fn next_fencing_token_in_transaction(
  store store: Store,
  name name: String,
  now now: Int,
) -> Result(Int, IdentityError) {
  use _ <- result.try(validate_now(now))
  let conn = connection.connection(store)
  use _ <- result.try(expire_node(conn, name, now))
  use _ <- result.try(delete_expired_lease(conn, name, now))
  use rows <- result.try(
    sqlight.query(
      "UPDATE nodes SET fencing_epoch = fencing_epoch + 1
       WHERE name = ? AND EXISTS (
         SELECT 1 FROM leases WHERE leases.node_name = nodes.name AND leases.expires_at > ?
       ) RETURNING fencing_epoch",
      on: conn,
      with: [sqlight.text(name), sqlight.int(now)],
      expecting: decode.at([0], decode.int),
    )
    |> result.map_error(SqlError),
  )
  case rows {
    [epoch] -> Ok(epoch)
    [] -> Error(NodeUnavailable(name:))
    _ ->
      Error(unexpected_rows(
        "continuation token allocation returned multiple rows",
      ))
  }
}

fn validate_registration(
  name: String,
  certificate_fingerprint: String,
  node_class: String,
  now: Int,
  ttl_ms: Int,
) -> Result(Nil, IdentityError) {
  use _ <- result.try(
    case
      name != ""
      && string.trim(name) == name
      && name != "."
      && name != ".."
      && !string.contains(name, "/")
    {
      True -> Ok(Nil)
      False -> Error(InvalidName(name:))
    },
  )
  use _ <- result.try(case string.length(certificate_fingerprint) {
    64 -> Ok(Nil)
    _ -> Error(InvalidFingerprint)
  })
  use _ <- result.try(
    case node_class != "" && string.trim(node_class) == node_class {
      True -> Ok(Nil)
      False -> Error(InvalidNodeClass)
    },
  )
  validate_lease(now, ttl_ms)
}

fn validate_lease(now: Int, ttl_ms: Int) -> Result(Nil, IdentityError) {
  use _ <- result.try(validate_now(now))
  case ttl_ms > 0 && ttl_ms <= max_sqlite_integer - now {
    True -> Ok(Nil)
    False -> Error(InvalidTtl(ttl_ms:))
  }
}

fn validate_now(now: Int) -> Result(Nil, IdentityError) {
  case now >= 0 && now <= max_sqlite_integer {
    True -> Ok(Nil)
    False -> Error(InvalidTime(now:))
  }
}

fn insert_node(
  conn: Connection,
  name: String,
  certificate_fingerprint: String,
  node_class: String,
) -> Result(Int, IdentityError) {
  use rows <- result.try(
    sqlight.query(
      "INSERT INTO nodes (name, certificate_fingerprint, node_class, fencing_epoch) VALUES (?, ?, ?, 1) RETURNING fencing_epoch",
      on: conn,
      with: [
        sqlight.text(name),
        sqlight.text(certificate_fingerprint),
        sqlight.text(node_class),
      ],
      expecting: decode.at([0], decode.int),
    )
    |> result.map_error(SqlError),
  )
  case rows {
    [epoch] -> Ok(epoch)
    _ -> Error(unexpected_rows("node insert did not return one epoch"))
  }
}

fn insert_lease(
  conn: Connection,
  name: String,
  expires_at: Int,
  ttl_ms: Int,
) -> Result(Nil, IdentityError) {
  sqlight.query(
    "INSERT INTO leases (node_name, expires_at, ttl_ms) VALUES (?, ?, ?) ON CONFLICT(node_name) DO UPDATE SET expires_at = excluded.expires_at, ttl_ms = excluded.ttl_ms",
    on: conn,
    with: [
      sqlight.text(name),
      sqlight.int(expires_at),
      sqlight.int(ttl_ms),
    ],
    expecting: decode.success(Nil),
  )
  |> result.map_error(SqlError)
  |> result.replace(Nil)
}

fn ensure_identity(
  conn: Connection,
  name: String,
  fingerprint: String,
  node_class: String,
) -> Result(Nil, IdentityError) {
  use rows <- result.try(
    sqlight.query(
      "SELECT certificate_fingerprint, node_class FROM nodes WHERE name = ?",
      on: conn,
      with: [sqlight.text(name)],
      expecting: stored_identity_decoder(),
    )
    |> result.map_error(SqlError),
  )
  case rows {
    [] ->
      insert_node(conn, name, fingerprint, node_class) |> result.replace(Nil)
    [StoredIdentity(fingerprint: stored, node_class: stored_class)] ->
      case stored == fingerprint && stored_class == node_class {
        True -> Ok(Nil)
        False -> Error(NodeIdentityMismatch(name:))
      }
    _ -> Error(unexpected_rows("node primary key returned multiple identities"))
  }
}

fn stored_identity_decoder() -> decode.Decoder(StoredIdentity) {
  use fingerprint <- decode.subfield([0], decode.string)
  use node_class <- decode.subfield([1], decode.string)
  decode.success(StoredIdentity(fingerprint:, node_class:))
}

fn require_node(conn: Connection, name: String) -> Result(Nil, IdentityError) {
  use rows <- result.try(
    sqlight.query(
      "SELECT name FROM nodes WHERE name = ?",
      on: conn,
      with: [sqlight.text(name)],
      expecting: decode.at([0], decode.string),
    )
    |> result.map_error(SqlError),
  )
  case rows {
    [_] -> Ok(Nil)
    [] -> Error(NodeNotFound(name:))
    _ -> Error(unexpected_rows("node primary key returned multiple rows"))
  }
}

fn expire_node(
  conn: Connection,
  name: String,
  now: Int,
) -> Result(Nil, IdentityError) {
  sqlight.query(
    "UPDATE nodes SET fencing_epoch = fencing_epoch + 1 WHERE name = ? AND EXISTS (SELECT 1 FROM leases WHERE node_name = ? AND expires_at <= ?)",
    on: conn,
    with: [sqlight.text(name), sqlight.text(name), sqlight.int(now)],
    expecting: decode.success(Nil),
  )
  |> result.map_error(SqlError)
  |> result.replace(Nil)
}

fn delete_expired_lease(
  conn: Connection,
  name: String,
  now: Int,
) -> Result(Nil, IdentityError) {
  sqlight.query(
    "DELETE FROM leases WHERE node_name = ? AND expires_at <= ?",
    on: conn,
    with: [sqlight.text(name), sqlight.int(now)],
    expecting: decode.success(Nil),
  )
  |> result.map_error(SqlError)
  |> result.replace(Nil)
}

fn current_epoch(conn: Connection, name: String) -> Result(Int, IdentityError) {
  use rows <- result.try(
    sqlight.query(
      "SELECT fencing_epoch FROM nodes WHERE name = ?",
      on: conn,
      with: [sqlight.text(name)],
      expecting: decode.at([0], decode.int),
    )
    |> result.map_error(SqlError),
  )
  case rows {
    [epoch] -> Ok(epoch)
    [] -> Error(NodeNotFound(name:))
    _ -> Error(unexpected_rows("node primary key returned multiple epochs"))
  }
}

fn epoch_decoder() -> decode.Decoder(Epoch) {
  use name <- decode.subfield([0], decode.string)
  use value <- decode.subfield([1], decode.int)
  decode.success(Epoch(node_name: name, value:))
}

fn finish(
  conn: Connection,
  outcome: Result(a, IdentityError),
) -> Result(a, IdentityError) {
  case outcome {
    Ok(value) ->
      case exec(conn, "COMMIT") {
        Ok(Nil) -> Ok(value)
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

fn exec(conn: Connection, sql: String) -> Result(Nil, IdentityError) {
  sqlight.exec(sql, on: conn) |> result.map_error(SqlError)
}

fn unexpected_rows(message: String) -> IdentityError {
  SqlError(sqlight.SqlightError(
    code: sqlight.GenericError,
    message:,
    offset: -1,
  ))
}
