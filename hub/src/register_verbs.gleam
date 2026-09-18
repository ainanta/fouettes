//// Server-side signing and atomic registration of the versioned sample verb set.
//// 对版本化示例动词集进行服务端签名与原子注册。

import gleam/bit_array
import gleam/dynamic/decode
import gleam/int
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option}
import gleam/result
import gleam/string
import goal/runtime as goal_runtime
import security/reviewer
import store/connection
import store/migrate
import store/registry

const default_database_path = "fouettes-hub.db"

type Definition {
  Definition(
    name: String,
    node_classes: String,
    applies_to: String,
    request_schema_hex: String,
    preconditions: String,
    inverse: String,
    touches_data: Int,
    snapshot_hook: Option(String),
    timeout_ms: Int,
    policy_default: String,
    idempotent: Int,
  )
}

type Definitions {
  Definitions(reviewers: String, registered_at: Int, verbs: List(Definition))
}

/// Summary: signs and registers the sample definitions, skipping only identical existing rows.
/// 签名并注册示例定义，仅跳过完全相同的既有记录。
/// Errors: invalid input, unavailable trust policy, signature failure and changed names are rejected.
/// 非法输入、信任策略不可用、签名失败及同名变更均拒绝。
/// Side effects: reads the server-local signing key and writes only missing registrations and audit rows.
/// 读取服务端本地签名密钥，只写入缺失的注册与审计记录。
pub fn run(path: String) -> Result(Nil, String) {
  use contents <- result.try(read_file(path))
  use text <- result.try(
    bit_array.to_string(contents)
    |> result.replace_error("registration definitions must be UTF-8"),
  )
  use definitions <- result.try(
    json.parse(text, definitions_decoder())
    |> result.replace_error("registration definitions are invalid"),
  )
  use private_key <- result.try(required_env("FOUETTES_REVIEWER_PRIVATE_KEY"))
  use reviewer_directory <- result.try(required_env(
    "FOUETTES_HUB_REVIEWER_CERT_DIR",
  ))
  use ca_certificate <- result.try(required_env("FOUETTES_HUB_TLS_CA_CERT"))
  use revocations <- result.try(required_env("FOUETTES_HUB_TLS_REVOCATIONS"))
  use verbs <- result.try(sign_definitions(definitions, private_key))
  let database_path = case optional_env("FOUETTES_HUB_DB_PATH") {
    Ok(value) -> value
    Error(Nil) -> default_database_path
  }
  use store <- result.try(
    connection.open(database_path)
    |> result.replace_error("registration store cannot be opened"),
  )
  let outcome = {
    use Nil <- result.try(migrate_store(store))
    let verifier =
      registry.ca_verifier(reviewer.Config(
        reviewer_certificate_directory: reviewer_directory,
        ca_certificate_file: ca_certificate,
        revocation_file: revocations,
      ))
    use missing <- result.try(missing_verbs(store, verbs, []))
    case missing {
      [] -> {
        io.println("sample verb registrations are unchanged")
        Ok(Nil)
      }
      _ -> {
        use Nil <- result.try(
          registry.register(
            store:,
            actor: definitions.reviewers,
            occurred_at: goal_runtime.occurred_at(),
            verbs: missing,
            verifier:,
          )
          |> result.replace_error("sample verb registration was rejected"),
        )
        io.println("sample verb registrations committed")
        Ok(Nil)
      }
    }
  }
  let _ = connection.close(store)
  outcome
}

/// Summary: command entry point with a stable non-secret failure diagnostic.
/// 命令入口，提供稳定的非机密失败诊断。
pub fn main() -> Nil {
  case plain_arguments() {
    [path] ->
      case run(path) {
        Ok(Nil) -> Nil
        Error(message) -> {
          io.println_error("error: " <> message)
          halt(1)
        }
      }
    _ -> {
      io.println_error("usage: register_verbs DEFINITIONS_JSON")
      halt(2)
    }
  }
}

fn definitions_decoder() -> decode.Decoder(Definitions) {
  use reviewers <- decode.field("reviewers", decode.string)
  use registered_at <- decode.field("registered_at", decode.int)
  use verbs <- decode.field("verbs", decode.list(definition_decoder()))
  decode.success(Definitions(reviewers:, registered_at:, verbs:))
}

fn definition_decoder() -> decode.Decoder(Definition) {
  use name <- decode.field("name", decode.string)
  use node_classes <- decode.field("node_classes", decode.string)
  use applies_to <- decode.field("applies_to", decode.string)
  use request_schema_hex <- decode.field("request_schema_hex", decode.string)
  use preconditions <- decode.field("preconditions", decode.string)
  use inverse <- decode.field("inverse", decode.string)
  use touches_data <- decode.field("touches_data", decode.int)
  use snapshot_hook <- decode.field(
    "snapshot_hook",
    decode.optional(decode.string),
  )
  use timeout_ms <- decode.field("timeout_ms", decode.int)
  use policy_default <- decode.field("policy_default", decode.string)
  use idempotent <- decode.field("idempotent", decode.int)
  decode.success(Definition(
    name:,
    node_classes:,
    applies_to:,
    request_schema_hex:,
    preconditions:,
    inverse:,
    touches_data:,
    snapshot_hook:,
    timeout_ms:,
    policy_default:,
    idempotent:,
  ))
}

fn sign_definitions(
  definitions: Definitions,
  private_key: String,
) -> Result(List(registry.Verb), String) {
  list.try_map(definitions.verbs, fn(definition) {
    use request_schema <- result.try(decode_hex(definition.request_schema_hex))
    let unsigned =
      registry.Verb(
        name: definition.name,
        node_classes: definition.node_classes,
        applies_to: definition.applies_to,
        request_schema:,
        preconditions: definition.preconditions,
        inverse: definition.inverse,
        touches_data: definition.touches_data,
        snapshot_hook: definition.snapshot_hook,
        timeout_ms: definition.timeout_ms,
        policy_default: definition.policy_default,
        idempotent: definition.idempotent,
        signature: <<>>,
        reviewers: definitions.reviewers,
        registered_at: definitions.registered_at,
      )
    use signature <- result.try(
      sign(private_key, registry.signing_payload(unsigned))
      |> result.replace_error("reviewer signing key is invalid"),
    )
    Ok(registry.Verb(..unsigned, signature:))
  })
}

fn missing_verbs(
  store: connection.Store,
  verbs: List(registry.Verb),
  acc: List(registry.Verb),
) -> Result(List(registry.Verb), String) {
  case verbs {
    [] -> Ok(list.reverse(acc))
    [verb, ..rest] ->
      case registry.lookup(store, verb.name) {
        Ok(existing) if existing == verb -> missing_verbs(store, rest, acc)
        Ok(_) -> Error("an existing verb name has a different definition")
        Error(registry.VerbNotFound(_)) ->
          missing_verbs(store, rest, [verb, ..acc])
        Error(registry.LookupSqlError(_)) ->
          Error("existing verb registrations cannot be read")
      }
  }
}

fn decode_hex(value: String) -> Result(BitArray, String) {
  let characters = string.to_graphemes(value)
  case string.length(value) % 2 == 0 {
    False -> Error("request schema hex must contain byte pairs")
    True -> {
      use bytes <- result.try(
        characters
        |> list.sized_chunk(2)
        |> list.try_map(fn(pair) {
          case pair {
            [first, second] ->
              int.base_parse(first <> second, 16)
              |> result.replace_error("request schema hex is invalid")
            _ -> Error("request schema hex is invalid")
          }
        }),
      )
      Ok(list.fold(bytes, <<>>, fn(acc, byte) { <<acc:bits, byte>> }))
    }
  }
}

fn migrate_store(store: connection.Store) -> Result(Nil, String) {
  use dir <- result.try(priv_dir("hub"))
  migrate.migrate(store:, migrations_dir: dir <> "/migrations")
  |> result.replace_error("registration store migration failed")
}

@external(erlang, "registration_ffi", "plain_arguments")
fn plain_arguments() -> List(String)

@external(erlang, "registration_ffi", "read_file")
fn read_file(path: String) -> Result(BitArray, String)

@external(erlang, "registration_ffi", "required_env")
fn required_env(name: String) -> Result(String, String)

@external(erlang, "registration_ffi", "sign")
fn sign(private_key: String, payload: BitArray) -> Result(BitArray, Nil)

@external(erlang, "registration_ffi", "optional_env")
fn optional_env(name: String) -> Result(String, Nil)

@external(erlang, "store_ffi", "priv_dir")
fn priv_dir(app: String) -> Result(String, String)

@external(erlang, "erlang", "halt")
fn halt(status: Int) -> Nil
