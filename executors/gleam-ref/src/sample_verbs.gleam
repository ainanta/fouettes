//// Closed sample service verbs and fixed SQLite adapter operations.
//// 封闭的示例服务动词与固定 SQLite adapter 操作。

import cbor
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import protocol.{
  type DataWriteProof, type ExecutionError, type InvokeMessage,
  type ResultOutcome, DataWriteProof, ExecutionError, Success,
}

/// Summary: server-local paths used by the sample verbs.
/// 示例动词使用的服务端本地路径。
/// Invariants: no path is supplied by an Intent or its arguments.
/// 不变量：任何路径都不由 Intent 或其参数提供。
pub type Config {
  Config(root: String, runtime: String, server: String)
}

type HelperError {
  Failed
  TimedOut
}

/// Summary: reports whether a name belongs to the closed sample verb set.
/// 报告名称是否属于封闭的示例动词集。
pub fn is_sample_verb(verb: String) -> Bool {
  case verb {
    "svc.deploy"
    | "svc.rollback-deploy"
    | "svc.stop"
    | "svc.start"
    | "svc.healthy"
    | "db.write" -> True
    _ -> False
  }
}

/// Summary: invokes one sample verb with closed CBOR arguments.
/// 使用封闭 CBOR 参数调用一个示例动词。
/// Errors: malformed arguments, wrong targets and helper failures remain structured failures.
/// 参数畸形、目标错误及 helper 失败均保留为结构化失败。
pub fn invoke(
  config: Config,
  invocation: InvokeMessage,
) -> Result(ResultOutcome, ExecutionError) {
  case invocation.verb {
    "svc.deploy" | "svc.rollback-deploy" -> deploy(config, invocation)
    "svc.stop" -> empty_service_command(config, invocation, "web-stop")
    "svc.start" -> empty_service_command(config, invocation, "web-start")
    "svc.healthy" -> healthy(config, invocation)
    "db.write" -> write(config, invocation)
    _ -> Error(failure("verb_not_registered", "sample verb is not registered"))
  }
}

fn deploy(
  config: Config,
  invocation: InvokeMessage,
) -> Result(ResultOutcome, ExecutionError) {
  use Nil <- result.try(require_target(invocation.target, "/svc/web"))
  use fields <- result.try(
    decode_fields(invocation.args, ["message", "port", "version"]),
  )
  use message <- result.try(text(fields, "message"))
  use version <- result.try(text(fields, "version"))
  use port <- result.try(uint(fields, "port"))
  use Nil <- result.try(case port <= 65_535 {
    True -> Ok(Nil)
    False ->
      Error(failure("invalid_arguments", "port is outside the valid range"))
  })
  use _ <- result.try(run(
    config.runtime,
    [
      "web-deploy",
      config.root,
      config.server,
      version,
      int.to_string(port),
      message,
    ],
    invocation.deadline,
    "service_operation",
  ))
  empty_success()
}

fn empty_service_command(
  config: Config,
  invocation: InvokeMessage,
  command: String,
) -> Result(ResultOutcome, ExecutionError) {
  use Nil <- result.try(require_target(invocation.target, "/svc/web"))
  use _ <- result.try(decode_fields(invocation.args, []))
  let arguments = case command {
    "web-start" -> [command, config.root, config.server]
    _ -> [command, config.root]
  }
  let category = case command {
    "web-healthy" -> "probe"
    _ -> "service_operation"
  }
  use _ <- result.try(run(
    config.runtime,
    arguments,
    invocation.deadline,
    category,
  ))
  empty_success()
}

fn healthy(
  config: Config,
  invocation: InvokeMessage,
) -> Result(ResultOutcome, ExecutionError) {
  use _ <- result.try(decode_fields(invocation.args, []))
  let arguments = case invocation.target {
    "/svc/web" -> Ok(["web-healthy", config.root])
    "/svc/db" -> Ok(["db-healthy", config.root <> "/db.sqlite3"])
    _ -> Error(failure("invalid_target", "sample verb target is invalid"))
  }
  use arguments <- result.try(arguments)
  use _ <- result.try(run(
    config.runtime,
    arguments,
    invocation.deadline,
    "probe",
  ))
  empty_success()
}

fn write(
  config: Config,
  invocation: InvokeMessage,
) -> Result(ResultOutcome, ExecutionError) {
  use Nil <- result.try(require_target(invocation.target, "/svc/db"))
  use fields <- result.try(decode_fields(invocation.args, ["value"]))
  use value <- result.try(text(fields, "value"))
  use output <- result.try(run(
    config.runtime,
    [
      "db-write",
      config.root <> "/db.sqlite3",
      identifier_hex(invocation.intent_id),
      value,
    ],
    invocation.deadline,
    "db_write",
  ))
  use proof <- result.try(parse_proof(output))
  Ok(Success(output: cbor.encode(cbor.Map([])), data_write_proof: Some(proof)))
}

fn empty_success() -> Result(ResultOutcome, ExecutionError) {
  Ok(Success(output: cbor.encode(cbor.Map([])), data_write_proof: None))
}

fn require_target(
  actual: String,
  expected: String,
) -> Result(Nil, ExecutionError) {
  case actual == expected {
    True -> Ok(Nil)
    False -> Error(failure("invalid_target", "sample verb target is invalid"))
  }
}

fn decode_fields(
  input: BitArray,
  names: List(String),
) -> Result(Dict(String, cbor.Value), ExecutionError) {
  use value <- result.try(
    cbor.decode(input)
    |> result.replace_error(failure(
      "invalid_arguments",
      "arguments must be CBOR",
    )),
  )
  case value {
    cbor.Map(entries) -> {
      use fields <- result.try(
        list.try_fold(entries, dict.new(), fn(acc, entry) {
          case entry {
            #(cbor.Text(name), item) -> Ok(dict.insert(acc, name, item))
            _ ->
              Error(failure("invalid_arguments", "argument names must be text"))
          }
        }),
      )
      case
        dict.size(fields) == list.length(names)
        && list.all(names, dict.has_key(fields, _))
      {
        True -> Ok(fields)
        False ->
          Error(failure("invalid_arguments", "argument fields are not closed"))
      }
    }
    _ -> Error(failure("invalid_arguments", "arguments must be a map"))
  }
}

fn text(
  fields: Dict(String, cbor.Value),
  name: String,
) -> Result(String, ExecutionError) {
  case dict.get(fields, name) {
    Ok(cbor.Text(value)) -> Ok(value)
    _ -> Error(failure("invalid_arguments", "argument must be text"))
  }
}

fn uint(
  fields: Dict(String, cbor.Value),
  name: String,
) -> Result(Int, ExecutionError) {
  case dict.get(fields, name) {
    Ok(cbor.Uint(value)) -> Ok(value)
    _ ->
      Error(failure("invalid_arguments", "argument must be an unsigned integer"))
  }
}

fn parse_proof(output: String) -> Result(DataWriteProof, ExecutionError) {
  let parsed =
    output
    |> string.trim
    |> string.split("\n")
    |> list.try_map(fn(value) {
      int.parse(value)
      |> result.replace_error(failure(
        "db_write_failed",
        "write proof is invalid",
      ))
    })
  use numbers <- result.try(parsed)
  case numbers {
    [before_size, 0, before_data_version, after_size, 0, after_data_version]
      if before_size >= 0
      && after_size >= 0
      && before_data_version > 0
      && after_data_version > 0
    ->
      Ok(DataWriteProof(
        before_size:,
        before_wal_frames: 0,
        before_data_version:,
        after_size:,
        after_wal_frames: 0,
        after_data_version:,
      ))
    _ -> Error(failure("db_write_failed", "write proof is incomplete"))
  }
}

fn run(
  runtime: String,
  arguments: List(String),
  deadline: Int,
  category: String,
) -> Result(String, ExecutionError) {
  run_helper(runtime, arguments, deadline)
  |> result.map_error(fn(error) {
    case error, category {
      TimedOut, "probe" -> failure("probe_timeout", "health probe timed out")
      TimedOut, "db_write" ->
        failure("db_write_timeout", "data write timed out")
      TimedOut, _ ->
        failure("service_operation_timeout", "service operation timed out")
      Failed, "probe" -> failure("probe_failed", "health probe failed")
      Failed, "db_write" -> failure("db_write_failed", "data write failed")
      Failed, _ ->
        failure("service_operation_failed", "service operation failed")
    }
  })
}

fn failure(code: String, message: String) -> ExecutionError {
  ExecutionError(code:, message:)
}

fn identifier_hex(identifier: BitArray) -> String {
  case identifier {
    <<byte, rest:bits>> ->
      hex_digit(byte / 16) <> hex_digit(byte % 16) <> identifier_hex(rest)
    <<>> -> ""
    _ -> ""
  }
}

fn hex_digit(value: Int) -> String {
  case value {
    0 -> "0"
    1 -> "1"
    2 -> "2"
    3 -> "3"
    4 -> "4"
    5 -> "5"
    6 -> "6"
    7 -> "7"
    8 -> "8"
    9 -> "9"
    10 -> "a"
    11 -> "b"
    12 -> "c"
    13 -> "d"
    14 -> "e"
    _ -> "f"
  }
}

@external(erlang, "sample_verbs_ffi", "run")
fn run_helper(
  runtime: String,
  arguments: List(String),
  deadline: Int,
) -> Result(String, HelperError)
