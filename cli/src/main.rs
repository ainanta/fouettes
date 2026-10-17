use std::ffi::OsString;
use std::path::PathBuf;

use fouettes::{goal_show, prompt};
use fouettes_proto::{Qid, QidType, Ulid};

fn main() {
    std::process::exit(run());
}

fn run() -> i32 {
    let mut args = std::env::args_os();
    let _ = args.next();
    match args.next() {
        None => {
            print_banner();
            0
        }
        Some(command) if command == "qid" => run_qid(args.next(), args.next()),
        Some(command) if command == "goal" => run_goal(args.collect()),
        Some(command) if command == "render-prompt" => run_render_prompt(args.collect()),
        Some(command) if command == "--help" || command == "-h" => {
            println!("usage: fouettes [qid <path> | goal show <id> [--json] | render-prompt --class <name>]");
            0
        }
        Some(command) => {
            eprintln!("error: unknown command: {}", command.to_string_lossy());
            print_usage();
            2
        }
    }
}

fn run_goal(args: Vec<OsString>) -> i32 {
    let args = match args
        .into_iter()
        .map(OsString::into_string)
        .collect::<Result<Vec<_>, _>>()
    {
        Ok(args) => args,
        Err(_) => {
            eprintln!("error: goal arguments must be valid UTF-8");
            return 2;
        }
    };
    let (goal_id, json) = match args.as_slice() {
        [command, goal_id] if command == "show" => (goal_id, false),
        [command, goal_id, flag] if command == "show" && flag == "--json" => (goal_id, true),
        _ => {
            eprintln!("error: goal accepts show <id> [--json]");
            print_usage();
            return 2;
        }
    };
    let goal_id = match Ulid::parse(goal_id) {
        Ok(parsed) => parsed.to_string(),
        Err(error) => {
            eprintln!("error: invalid goal id: {error}");
            return 2;
        }
    };
    let database_path = match hub_database_path() {
        Ok(path) => path,
        Err(()) => return 2,
    };
    let report = match goal_show::load(&database_path, &goal_id) {
        Ok(report) => report,
        Err(error) => {
            eprintln!("error: {error}");
            return 1;
        }
    };
    let rendered = if json {
        goal_show::render_json(&report)
    } else {
        goal_show::render_human(&report)
    };
    match rendered {
        Ok(rendered) if json => {
            println!("{rendered}");
            0
        }
        Ok(rendered) => {
            print!("{rendered}");
            0
        }
        Err(error) => {
            eprintln!("error: {error}");
            1
        }
    }
}

fn run_render_prompt(args: Vec<OsString>) -> i32 {
    let args = match args
        .into_iter()
        .map(OsString::into_string)
        .collect::<Result<Vec<_>, _>>()
    {
        Ok(args) => args,
        Err(_) => {
            eprintln!("error: render-prompt arguments must be valid UTF-8");
            return 2;
        }
    };
    let node_class = match args.as_slice() {
        [flag, node_class] if flag == "--class" && !node_class.is_empty() => node_class,
        _ => {
            eprintln!("error: render-prompt accepts --class <non-empty-name>");
            print_usage();
            return 2;
        }
    };
    let database_path = match hub_database_path() {
        Ok(path) => path,
        Err(()) => return 2,
    };
    let rendered = prompt::load(&database_path, node_class)
        .and_then(|cards| prompt::render(node_class, &cards));
    match rendered {
        Ok(rendered) => {
            print!("{rendered}");
            0
        }
        Err(error) => {
            eprintln!("error: {error}");
            1
        }
    }
}

fn hub_database_path() -> Result<PathBuf, ()> {
    let path = std::env::var_os("FOUETTES_HUB_DB_PATH")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("fouettes-hub.db"));
    if path.as_os_str().is_empty() {
        eprintln!("error: FOUETTES_HUB_DB_PATH must not be empty");
        Err(())
    } else {
        Ok(path)
    }
}

fn run_qid(path: Option<OsString>, extra: Option<OsString>) -> i32 {
    if extra.is_some() {
        eprintln!("error: qid accepts exactly one path");
        return 2;
    }
    let Some(path) = path else {
        eprintln!("error: qid requires one path");
        return 2;
    };
    let path = match path.into_string() {
        Ok(path) => path,
        Err(_) => {
            eprintln!("error: path must be valid UTF-8");
            return 2;
        }
    };
    match Qid::from_path(&path, QidType::File, 0) {
        Ok(qid) => {
            println!(
                "path=0x{:016x} type={} version={}",
                qid.path, qid.qid_type as u8, qid.version
            );
            0
        }
        Err(error) => {
            eprintln!("error: {error}");
            2
        }
    }
}

fn print_usage() {
    eprintln!(
        "usage: fouettes [qid <path> | goal show <id> [--json] | render-prompt --class <name>]"
    );
}

fn print_banner() {
    println!("fouettes {}", env!("CARGO_PKG_VERSION"));
    println!(
        "boundaries: {}",
        fouettes_proto::boundary_names().join(", ")
    );
}
