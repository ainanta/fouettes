# NOTE: quality gate: `just ci` runs serial fast checks; `just e2e` is the separate process-level gate. 质量门：`just ci` 执行串行快速检查；`just e2e` 是独立进程级质量门。
# NOTE: run locally before every commit; CI mirrors both gates in separate jobs. 每次提交前本地运行；CI 以独立 job 镜像两类质量门。

set shell := ["sh", "-eu", "-c"]

ci: fmt lint m1-readiness test prompt-cards skill-context build
    @echo "ci: ok"

fmt:
    cargo fmt --all -- --check
    cd hub && gleam format --check src test
    cd executors/gleam-ref && gleam format --check src test
    cd sdks/python-executor && ruff format --check .
    ruff format --check e2e/harness.py e2e/conftest.py e2e/agent_intent_test.py e2e/test_harness.py e2e/exit_criterion_1_test.py e2e/exit_criterion_2_test.py e2e/exit_criterion_3_test.py e2e/exit_criterion_4_test.py e2e/exit_criterion_5_test.py e2e/exit_criterion_6_test.py e2e/exit_criterion_7_test.py e2e/ninep_view.py

lint:
    cargo clippy --workspace -- -D warnings
    cd hub && gleam check
    cd executors/gleam-ref && gleam check
    cd sdks/python-executor && ruff check .
    ruff check e2e/harness.py e2e/conftest.py e2e/agent_intent_test.py e2e/test_harness.py e2e/exit_criterion_1_test.py e2e/exit_criterion_2_test.py e2e/exit_criterion_3_test.py e2e/exit_criterion_4_test.py e2e/exit_criterion_5_test.py e2e/exit_criterion_6_test.py e2e/exit_criterion_7_test.py e2e/ninep_view.py
    scripts/check-key-material.sh
    scripts/check-builtins.sh

test:
    cargo test --workspace
    cd hub && gleam test
    cd executors/gleam-ref && gleam test
    cd sdks/python-executor && PYTHONPATH=src python3 -m unittest discover -s tests

build:
    cargo build --release
    scripts/check-crash-injection.sh target/release/fouettes-agent

e2e:
    cargo build -p fouettes -p fouettes-agent -p fouettes-pki -p fouettes-mcp-bridge
    cargo build -p fouettes-agent --profile e2e --features crash-injection
    scripts/check-crash-injection.sh target/debug/fouettes-agent target/e2e/fouettes-agent
    cd executors/gleam-ref && gleam export escript
    e2e/run.sh

build-cli-windows:
    cargo build -p fouettes --target x86_64-pc-windows-gnu

prompt-cards:
    scripts/check-prompt-cards.sh

skill-context:
    scripts/check-skill-context.sh

m1-readiness:
    python3 scripts/check-m1-readiness.py

test-sandbox:
    scripts/test-executor-sandbox.sh
