use std::process::{Command, Output};

fn run(args: &[&str]) -> Output {
    Command::new(env!("CARGO_BIN_EXE_fouettes"))
        .args(args)
        .output()
        .expect("run fouettes")
}

#[test]
fn qid_command_when_path_is_canonical_prints_shared_hash_and_default_triple() {
    let output = run(&["qid", "/svc/web/ctl/deploy"]);
    assert!(output.status.success());
    assert_eq!(
        String::from_utf8(output.stdout).expect("stdout UTF-8"),
        "path=0xf199cc21531eca4f type=0 version=0\n"
    );
    assert!(output.stderr.is_empty());
}

#[test]
fn qid_command_when_path_is_not_canonical_exits_nonzero() {
    let output = run(&["qid", "/svc//web"]);
    assert_eq!(output.status.code(), Some(2));
    assert!(output.stdout.is_empty());
    assert!(String::from_utf8(output.stderr)
        .expect("stderr UTF-8")
        .contains("empty segment or repeated slash"));
}

#[test]
fn qid_command_when_arguments_are_missing_or_extra_exits_nonzero() {
    for args in [&["qid"][..], &["qid", "/svc", "/goal"][..]] {
        let output = run(args);
        assert_eq!(output.status.code(), Some(2));
        assert!(output.stdout.is_empty());
    }
}

#[test]
fn no_arguments_preserves_the_existing_banner() {
    let output = run(&[]);
    assert!(output.status.success());
    let stdout = String::from_utf8(output.stdout).expect("stdout UTF-8");
    assert!(stdout.starts_with("fouettes "));
    assert!(stdout.contains("boundaries: intent, executor-frame, 9p"));
}
