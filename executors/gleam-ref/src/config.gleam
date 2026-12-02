//// Literal command-line configuration with bounded timing defaults.
//// 字面命令行配置与有界定时的默认值。

import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set
import gleam/string
import sample_verbs

const default_executor = "gleam-ref"

const default_verbs = "demo.echo,demo.undo"

const default_health_interval_ms = 500

const default_reload_interval_ms = 200

const max_invoke_delay_ms = 10_000

/// Summary: executor implementation version reported during registration.
/// register 握手上报的 executor 实现版本。
pub const executor_version = "1.0.0"

/// Summary: validated process configuration without environment or shell expansion.
/// 经校验的进程配置，不展开环境变量或 shell。
pub type Config {
  Config(
    executor: String,
    verbs: List(String),
    hot_reload_directory: Option(String),
    health_interval_ms: Int,
    reload_interval_ms: Int,
    invoke_delay_ms: Int,
    sample_root: Option(String),
    sample_runtime: Option(String),
    sample_server: Option(String),
  )
}

/// Summary: parses literal executor arguments and rejects duplicates or unknown flags.
/// 解析 executor 字面参数，拒绝重复项与未知选项。
/// Errors: returns a stable non-secret configuration diagnostic.
/// 返回稳定的非机密配置诊断。
pub fn parse(arguments: List(String)) -> Result(Config, String) {
  let defaults =
    Config(
      executor: default_executor,
      verbs: string.split(default_verbs, ","),
      hot_reload_directory: None,
      health_interval_ms: default_health_interval_ms,
      reload_interval_ms: default_reload_interval_ms,
      invoke_delay_ms: 0,
      sample_root: None,
      sample_runtime: None,
      sample_server: None,
    )
  use config <- result.try(parse_flags(arguments, defaults))
  use Nil <- result.try(case config.executor == "" {
    True -> Error("executor name must not be empty")
    False -> Ok(Nil)
  })
  use Nil <- result.try(case config.verbs {
    [] -> Error("verb allowlist must not be empty")
    _ -> Ok(Nil)
  })
  use Nil <- result.try(
    list.try_each(config.verbs, fn(verb) {
      case verb == "" {
        True -> Error("verb allowlist contains an empty verb")
        False -> Ok(Nil)
      }
    }),
  )
  use Nil <- result.try(
    case set.size(set.from_list(config.verbs)) == list.length(config.verbs) {
      True -> Ok(Nil)
      False -> Error("verb allowlist contains duplicates")
    },
  )
  use Nil <- result.try(validate_sample(config))
  Ok(config)
}

fn validate_sample(config: Config) -> Result(Nil, String) {
  case
    list.any(config.verbs, sample_verbs.is_sample_verb),
    config.sample_root,
    config.sample_runtime,
    config.sample_server
  {
    False, None, None, None -> Ok(Nil)
    True, Some(root), Some(runtime), Some(server) ->
      case
        is_absolute(root)
        && is_absolute(runtime)
        && is_absolute(server)
        && root != "/"
      {
        True -> Ok(Nil)
        False ->
          Error("sample paths must be absolute and the root must not be /")
      }
    _, _, _, _ ->
      Error(
        "sample verbs and --sample-root/--sample-runtime/--sample-server must be configured together",
      )
  }
}

fn is_absolute(path: String) -> Bool {
  string.starts_with(path, "/") && string.length(path) > 1
}

fn parse_flags(
  arguments: List(String),
  config: Config,
) -> Result(Config, String) {
  case arguments {
    [] -> Ok(config)
    ["--executor", value, ..rest] ->
      parse_flags(rest, Config(..config, executor: value))
    ["--verbs", value, ..rest] ->
      parse_flags(rest, Config(..config, verbs: string.split(value, ",")))
    ["--hot-reload-dir", value, ..rest] if value != "" ->
      parse_flags(rest, Config(..config, hot_reload_directory: Some(value)))
    ["--sample-root", value, ..rest] ->
      parse_flags(rest, Config(..config, sample_root: Some(value)))
    ["--sample-runtime", value, ..rest] ->
      parse_flags(rest, Config(..config, sample_runtime: Some(value)))
    ["--sample-server", value, ..rest] ->
      parse_flags(rest, Config(..config, sample_server: Some(value)))
    ["--health-interval-ms", value, ..rest] -> {
      use parsed <- result.try(positive_duration(value))
      parse_flags(rest, Config(..config, health_interval_ms: parsed))
    }
    ["--reload-interval-ms", value, ..rest] -> {
      use parsed <- result.try(positive_duration(value))
      parse_flags(rest, Config(..config, reload_interval_ms: parsed))
    }
    ["--invoke-delay-ms", value, ..rest] -> {
      use parsed <- result.try(nonnegative_duration(value))
      parse_flags(rest, Config(..config, invoke_delay_ms: parsed))
    }
    [flag, ..] -> Error("unknown or incomplete executor argument: " <> flag)
  }
}

fn nonnegative_duration(value: String) -> Result(Int, String) {
  case int.parse(value) {
    Ok(duration) if duration >= 0 && duration <= max_invoke_delay_ms ->
      Ok(duration)
    _ -> Error("invoke delay must be within 0..10000 milliseconds")
  }
}

fn positive_duration(value: String) -> Result(Int, String) {
  case int.parse(value) {
    Ok(duration) if duration > 0 -> Ok(duration)
    _ -> Error("timing intervals must be positive integer milliseconds")
  }
}
