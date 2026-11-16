#!/bin/sh
# NOTE: real-byte scenarios run through the same serial gate as unit tests. 真实字节场景与单元测试进入同一串行质量门。
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
python3 "$repo_root/e2e/ninep_server_test.py"
python3 "$repo_root/e2e/cli_test.py"
python3 "$repo_root/e2e/register_verbs_test.py"
python3 "$repo_root/e2e/agent_intent_test.py"
python3 "$repo_root/e2e/mcp_bridge_test.py"
