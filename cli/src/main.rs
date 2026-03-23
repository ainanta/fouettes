use std::ffi::OsString;

use fouettes_proto::{Qid, QidType};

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
        Some(command) if command == "--help" || command == "-h" => {
            println!("usage: fouettes [qid <path>]");
            0
        }
        Some(command) => {
            eprintln!("error: unknown command: {}", command.to_string_lossy());
            eprintln!("usage: fouettes [qid <path>]");
            2
        }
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

fn print_banner() {
    println!("fouettes {}", env!("CARGO_PKG_VERSION"));
    println!(
        "boundaries: {}",
        fouettes_proto::boundary_names().join(", ")
    );
}
