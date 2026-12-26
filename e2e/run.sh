#!/bin/sh
# NOTE: process-level scenarios run only through the explicit e2e gate; privileged self-checks cannot silently skip in CI. 进程级场景只经显式 e2e 质量门运行；CI 中特权自检不得静默跳过。
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
report=$(mktemp)
trap 'rm -f "$report"' EXIT HUP INT TERM
python3 -m pytest -q --junitxml="$report" "$repo_root/e2e/test_harness.py" "$repo_root/e2e/exit_criterion_1_test.py" "$repo_root/e2e/exit_criterion_2_test.py" "$repo_root/e2e/exit_criterion_3_test.py" "$repo_root/e2e/exit_criterion_4_test.py" "$repo_root/e2e/exit_criterion_5_test.py" "$repo_root/e2e/exit_criterion_6_test.py" "$repo_root/e2e/exit_criterion_7_test.py"
if test "${FOUETTES_E2E_REQUIRE_SANDBOX:-0}" = 1; then
    python3 -I -c 'import sys
import xml.etree.ElementTree as ET
root = ET.parse(sys.argv[1]).getroot()
suite = root if root.tag == "testsuite" else root.find("testsuite")
if suite is None or int(suite.attrib.get("tests", "0")) == 0:
    raise SystemExit("harness self-check was not collected")
if int(suite.attrib.get("skipped", "0")) != 0:
    raise SystemExit("required sandbox self-check was skipped")' "$report"
fi
python3 "$repo_root/e2e/ninep_server_test.py"
python3 "$repo_root/e2e/cli_test.py"
python3 "$repo_root/e2e/register_verbs_test.py"
python3 "$repo_root/e2e/agent_intent_test.py"
python3 "$repo_root/e2e/mcp_bridge_test.py"
