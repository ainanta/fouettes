# NOTE: quality gate: `just ci` is the single serial gate for every sub-project. 质量门：`just ci` 串行覆盖所有子工程，是唯一合并闸门。
# NOTE: run locally before every commit; mirrors .github/workflows/ci.yml. 每次提交前本地运行；与 CI 工作流保持一致。

set shell := ["sh", "-eu", "-c"]

ci: fmt lint m1-readiness test prompt-cards skill-context build
    @echo "ci: ok"

fmt:
    cargo fmt --all -- --check
    cd hub && gleam format --check src test
    cd executors/gleam-ref && gleam format --check src test
    cd sdks/python-executor && ruff format --check .

lint:
    cargo clippy --workspace -- -D warnings
    cd hub && gleam check
    cd executors/gleam-ref && gleam check
    cd sdks/python-executor && ruff check .
    scripts/check-key-material.sh
    scripts/check-builtins.sh

test:
    cargo test --workspace
    cd hub && gleam test
    cd executors/gleam-ref && gleam test
    cd sdks/python-executor && PYTHONPATH=src python3 -m unittest discover -s tests
    e2e/run.sh

build:
    cargo build --release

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
