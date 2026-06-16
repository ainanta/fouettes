#!/bin/sh
# NOTE: privileged sandbox tests compile as the caller and execute only the test binary through sudo or polkit. 特权沙箱测试以调用者身份编译，仅通过 sudo 或 polkit 执行测试二进制。
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo_root"
build_log="$repo_root/target/sandbox-test-build.json"
cargo build -p fouettes-agent
cargo test -p fouettes-agent --no-run --message-format=json >"$build_log"
find_test_binary() {
    python3 -I -c 'import json, sys
with open(sys.argv[1], encoding="utf-8") as source:
    messages = [json.loads(line) for line in source]
print(next(message["executable"] for message in messages if message.get("reason") == "compiler-artifact" and message.get("target", {}).get("name") == sys.argv[2] and message.get("executable") is not None and (sys.argv[2] != "fouettes-agent" or "/deps/" in message["executable"])))' "$build_log" "$1"
}
sandbox_binary=$(find_test_binary sandbox)
agent_binary=$(find_test_binary fouettes-agent)
run_privileged_tests() {
    binary=$1
    shift
    if test "$(id -u)" -eq 0; then
        "$binary" --ignored --test-threads=1 --nocapture "$@"
    elif sudo -n true 2>/dev/null; then
        sudo -- "$binary" --ignored --test-threads=1 --nocapture "$@"
    elif test -n "${SUDO_ASKPASS:-}"; then
        sudo --askpass -- "$binary" --ignored --test-threads=1 --nocapture "$@"
    elif command -v pkexec >/dev/null 2>&1 && test -n "${DISPLAY:-}"; then
        pkexec "$binary" --ignored --test-threads=1 --nocapture "$@"
    else
        sudo -- "$binary" --ignored --test-threads=1 --nocapture "$@"
    fi
}
run_privileged_tests "$sandbox_binary"
run_privileged_tests "$agent_binary"
