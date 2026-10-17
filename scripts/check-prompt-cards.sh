#!/bin/sh
# NOTE: committed cards are build outputs; every registered class must have exactly one byte-identical file.
# 已提交卡片是构建产物；每个已注册类别必须恰好有一个逐字节一致的文件。
set -eu

repository=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
fixtures="$repository/pki/testdata"
temporary=$(mktemp -d "${TMPDIR:-/tmp}/fouettes-prompt-cards.XXXXXX")
trap 'rm -rf "$temporary"' EXIT HUP INT TERM

export FOUETTES_HUB_DB_PATH="$temporary/hub.db"
export FOUETTES_REVIEWER_PRIVATE_KEY="$fixtures/operations-key-key.pem"
export FOUETTES_HUB_REVIEWER_CERT_DIR="$fixtures"
export FOUETTES_HUB_TLS_CA_CERT="$fixtures/ca-cert.pem"
export FOUETTES_HUB_TLS_REVOCATIONS="$fixtures/revoked.txt"

"$repository/scripts/register-verbs.sh" "$repository/examples/verbs.json" >/dev/null
: >"$temporary/expected-files"
python3 - "$repository/examples/verbs.json" <<'PY' |
import json
from pathlib import Path
import sys

definitions = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
classes = sorted({
    node_class
    for verb in definitions["verbs"]
    for node_class in verb["node_classes"].split(",")
})
print("\n".join(classes))
PY
while IFS= read -r node_class; do
    [ -n "$node_class" ] || continue
    printf '%s.md\n' "$node_class" >>"$temporary/expected-files"
    actual="$temporary/$node_class.md"
    (
        cd "$repository"
        cargo run --quiet -p fouettes -- render-prompt --class "$node_class"
    ) >"$actual"
    diff -u "$repository/docs/prompts/$node_class.md" "$actual"
done
(
    cd "$repository"
    find docs/prompts -maxdepth 1 -type f -name '*.md' -printf '%f\n' | sort
) >"$temporary/committed-files"
sort -u "$temporary/expected-files" >"$temporary/expected-files.sorted"
diff -u "$temporary/expected-files.sorted" "$temporary/committed-files"
