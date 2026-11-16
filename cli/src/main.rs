use std::path::PathBuf;

use clap::{error::ErrorKind, CommandFactory, Parser, Subcommand};
use clap_complete::{generate, Shell};
use fouettes::output::CommandError;
use fouettes::remote::{RemoteError, RemoteOutput};
use fouettes::{goal_show, prompt, remote};
use fouettes_config::{load_cli_from_env, CliConfig};
use fouettes_proto::{Qid, QidType, Ulid};
use serde_json::json;

#[derive(Parser)]
#[command(
    name = "fouettes",
    version,
    about = "Inspect and operate Fouettes through offline reports or the Hub 9P namespace"
)]
struct Cli {
    /// Emit machine-readable JSON on stdout and structured JSON errors on stderr.
    /// 在 stdout 输出机读 JSON，在 stderr 输出结构化 JSON 错误。
    #[arg(long, global = true)]
    json: bool,
    #[command(subcommand)]
    command: Option<Command>,
}

#[derive(Subcommand)]
enum Command {
    /// Compute the deterministic offline QID triple for a canonical path.
    /// 计算规范路径的确定性离线 QID 三元组。
    Qid {
        /// Canonical absolute namespace path. 规范的绝对命名空间路径。
        path: String,
    },
    /// Inspect, submit or approve a Goal. 查看、提交或批准 Goal。
    Goal {
        #[command(subcommand)]
        command: GoalCommand,
    },
    /// Render prompt cards from the same registry projection used by the namespace.
    /// 从命名空间使用的同一注册表投影渲染提示词卡片。
    RenderPrompt {
        /// Node class whose complete-token verb visibility should be rendered.
        /// 按完整标记匹配要渲染动词可见性的节点类别。
        #[arg(long = "class", value_name = "NAME")]
        node_class: String,
    },
    /// Discover public verbs through the authenticated live service view.
    /// 通过已鉴权的实时服务视图发现公开动词。
    Verbs {
        #[command(subcommand)]
        command: VerbsCommand,
    },
    /// Generate a shell completion script. 生成 shell 补全脚本。
    Completions {
        /// Target shell. 目标 shell。
        #[arg(value_enum)]
        shell: Shell,
    },
}

#[derive(Subcommand)]
enum GoalCommand {
    /// Render the complete durable Goal audit report, including cold Goals.
    /// 渲染完整的持久 Goal 审计报告，包括冷 Goal。
    Show {
        /// Canonical ULID Goal identifier. 规范的 ULID Goal 标识。
        id: String,
    },
    /// Submit one complete YAML manifest to /goal/new without waiting for execution.
    /// 向 /goal/new 提交一份完整 YAML manifest，不等待执行完成。
    Submit {
        /// UTF-8 YAML manifest file, at most 64 KiB. 最大 64 KiB 的 UTF-8 YAML manifest 文件。
        manifest: PathBuf,
    },
    /// Approve the pending rollback with an operations certificate and stale-guard check.
    /// 使用运维证书与防过期校验批准待处理回滚。
    ApproveRollback {
        /// Canonical ULID Goal identifier. 规范的 ULID Goal 标识。
        id: String,
    },
}

#[derive(Subcommand)]
enum VerbsCommand {
    /// List all verbs visible in the authenticated service view.
    /// 列出鉴权服务视图中可见的全部动词。
    List,
    /// Read one public control definition and its live synthetic attributes.
    /// 读取一个公开控制定义及其实时合成属性。
    Show {
        /// Live service name. 实时服务名称。
        service: String,
        /// Verb name within that service's ctl directory. 该服务 ctl 目录中的动词名。
        verb: String,
    },
}

fn main() {
    std::process::exit(run());
}

fn run() -> i32 {
    let arguments = std::env::args_os().collect::<Vec<_>>();
    let json = arguments.iter().any(|argument| argument == "--json");
    let cli = match Cli::try_parse_from(arguments) {
        Ok(cli) => cli,
        Err(error)
            if matches!(
                error.kind(),
                ErrorKind::DisplayHelp | ErrorKind::DisplayVersion
            ) =>
        {
            return match error.print() {
                Ok(()) => 0,
                Err(print_error) => fail(
                    CommandError::failure(
                        "output_failed",
                        format!("could not write help output: {print_error}"),
                    ),
                    json,
                ),
            };
        }
        Err(error) => {
            return fail(
                CommandError::usage("invalid_arguments", error.to_string().trim_end()),
                json,
            );
        }
    };
    match execute(cli) {
        Ok(output) => {
            print!("{output}");
            if !output.ends_with('\n') {
                println!();
            }
            0
        }
        Err(error) => fail(error, json),
    }
}

fn execute(cli: Cli) -> Result<String, CommandError> {
    let json = cli.json;
    match cli.command {
        None if json => Err(CommandError::usage(
            "invalid_arguments",
            "a subcommand is required when --json is used",
        )),
        None => Ok(banner()),
        Some(Command::Qid { path }) => run_qid(&path, json),
        Some(Command::Goal { command }) => run_goal(command, json),
        Some(Command::RenderPrompt { node_class }) => run_render_prompt(&node_class, json),
        Some(Command::Verbs { command }) => {
            let config = load_cli_config()?;
            match command {
                VerbsCommand::List => render_remote(remote::list_verbs(&config), json),
                VerbsCommand::Show { service, verb } => {
                    render_remote(remote::show_verb(&config, &service, &verb), json)
                }
            }
        }
        Some(Command::Completions { shell: _ }) if json => Err(CommandError::usage(
            "invalid_arguments",
            "completions does not support --json",
        )),
        Some(Command::Completions { shell }) => {
            let mut output = Vec::new();
            generate(shell, &mut Cli::command(), "fouettes", &mut output);
            String::from_utf8(output).map_err(|_| {
                CommandError::failure(
                    "output_serialization_failed",
                    "completion generator produced non-UTF-8 output",
                )
            })
        }
    }
}

fn run_goal(command: GoalCommand, json: bool) -> Result<String, CommandError> {
    match command {
        GoalCommand::Show { id } => {
            let goal_id = parse_goal_id(&id)?;
            let database_path = hub_database_path()?;
            let report = goal_show::load(&database_path, &goal_id).map_err(|error| {
                let code = match &error {
                    goal_show::ShowError::GoalNotFound(_) => "goal_not_found",
                    goal_show::ShowError::Sql(_) => "store_read_failed",
                    goal_show::ShowError::Cbor { .. }
                    | goal_show::ShowError::Intent { .. }
                    | goal_show::ShowError::InvalidData(_) => "invalid_stored_data",
                    goal_show::ShowError::Json(_) => "output_serialization_failed",
                };
                CommandError::failure(code, error.to_string())
            })?;
            if json {
                goal_show::render_json(&report).map_err(|error| {
                    CommandError::failure("output_serialization_failed", error.to_string())
                })
            } else {
                goal_show::render_human(&report).map_err(|error| {
                    CommandError::failure("output_serialization_failed", error.to_string())
                })
            }
        }
        GoalCommand::Submit { manifest } => {
            let config = load_cli_config()?;
            render_remote(remote::submit_goal(&config, &manifest), json)
        }
        GoalCommand::ApproveRollback { id } => {
            let goal_id = parse_goal_id(&id)?;
            let config = load_cli_config()?;
            render_remote(remote::approve_rollback(&config, &goal_id), json)
        }
    }
}

fn run_render_prompt(node_class: &str, json: bool) -> Result<String, CommandError> {
    if node_class.is_empty() {
        return Err(CommandError::usage(
            "invalid_node_class",
            "render-prompt requires a non-empty --class value",
        ));
    }
    let database_path = hub_database_path()?;
    let cards = prompt::load(&database_path, node_class)
        .map_err(|error| CommandError::failure("registry_read_failed", error.to_string()))?;
    if json {
        prompt::render_json(node_class, &cards)
    } else {
        prompt::render(node_class, &cards)
    }
    .map_err(|error| CommandError::failure("prompt_render_failed", error.to_string()))
}

fn run_qid(path: &str, json: bool) -> Result<String, CommandError> {
    let qid = Qid::from_path(path, QidType::File, 0)
        .map_err(|error| CommandError::usage("invalid_path", error.to_string()))?;
    if json {
        serde_json::to_string_pretty(&json!({
            "canonical_path": path,
            "qid": {
                "path": qid.path,
                "type": qid.qid_type as u8,
                "version": qid.version,
            },
        }))
        .map_err(|error| CommandError::failure("output_serialization_failed", error.to_string()))
    } else {
        Ok(format!(
            "path=0x{:016x} type={} version={}\n",
            qid.path, qid.qid_type as u8, qid.version
        ))
    }
}

fn parse_goal_id(value: &str) -> Result<String, CommandError> {
    Ulid::parse(value)
        .map(|identifier| identifier.to_string())
        .map_err(|error| CommandError::usage("invalid_goal_id", error.to_string()))
}

fn load_cli_config() -> Result<CliConfig, CommandError> {
    load_cli_from_env()
        .map_err(|error| CommandError::failure("configuration_error", error.to_string()))
}

fn hub_database_path() -> Result<PathBuf, CommandError> {
    let path = std::env::var_os("FOUETTES_HUB_DB_PATH")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("fouettes-hub.db"));
    if path.as_os_str().is_empty() {
        Err(CommandError::usage(
            "configuration_error",
            "FOUETTES_HUB_DB_PATH must not be empty",
        ))
    } else {
        Ok(path)
    }
}

fn render_remote(
    result: Result<RemoteOutput, RemoteError>,
    json: bool,
) -> Result<String, CommandError> {
    let output = result.map_err(|error| {
        let code = error.code();
        let message = error.message().to_owned();
        if error.exit_code() == 2 {
            CommandError::usage(code, message)
        } else {
            CommandError::failure(code, message)
        }
    })?;
    if json {
        serde_json::to_string_pretty(&output.json).map_err(|error| {
            CommandError::failure("output_serialization_failed", error.to_string())
        })
    } else {
        Ok(output.human)
    }
}

fn fail(error: CommandError, json: bool) -> i32 {
    eprintln!("{}", error.render(json));
    error.exit_code()
}

fn banner() -> String {
    format!(
        "fouettes {}\nboundaries: {}\n",
        env!("CARGO_PKG_VERSION"),
        fouettes_proto::boundary_names().join(", ")
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn command_definition_when_debug_asserted_has_valid_help_and_value_names() {
        Cli::command().debug_assert();
    }

    #[test]
    fn parse_when_json_follows_nested_subcommand_enables_machine_output() {
        let cli = Cli::try_parse_from([
            "fouettes",
            "goal",
            "show",
            "01ARZ3NDEKTSV4RRFFQ69G5FAV",
            "--json",
        ])
        .expect("valid nested JSON flag");
        assert!(cli.json);
    }
}
