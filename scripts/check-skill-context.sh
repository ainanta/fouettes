#!/bin/sh
# NOTE: validate provenance links, registry-data separation and deterministic package contents.
# 校验出处链接、注册表数据隔离与确定性发布包内容。
set -eu

repository=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
fixtures="$repository/pki/testdata"
temporary=$(mktemp -d "${TMPDIR:-/tmp}/fouettes-skill-check.XXXXXX")
trap 'rm -rf "$temporary"' EXIT HUP INT TERM

export FOUETTES_HUB_DB_PATH="$temporary/hub.db"
export FOUETTES_REVIEWER_PRIVATE_KEY="$fixtures/operations-key-key.pem"
export FOUETTES_HUB_REVIEWER_CERT_DIR="$fixtures"
export FOUETTES_HUB_TLS_CA_CERT="$fixtures/ca-cert.pem"
export FOUETTES_HUB_TLS_REVOCATIONS="$fixtures/revoked.txt"

"$repository/scripts/register-verbs.sh" "$repository/examples/verbs.json" >/dev/null

python3 - "$repository" <<'PY'
from pathlib import Path
import json
import re
import sys

repository = Path(sys.argv[1]).resolve()
skill = repository / "skills/fouettes-ops/SKILL.md"
text = skill.read_text(encoding="utf-8")
links = re.findall(r"\]\(([^)]+)\)", text)
assert links, "skill has no verification links"
for link in links:
    assert not link.startswith(("/", "#")) and "://" not in link, link
    target = (skill.parent / link).resolve()
    target.relative_to(repository)
    assert target.is_file(), f"missing verification target: {link}"

verification_lines = [line for line in text.splitlines() if "验证：" in line]
assert verification_lines, "skill has no verified behavior references"
for line in verification_lines:
    line_links = re.findall(r"\]\(([^)]+)\)", line)
    assert line_links, f"verification has no file link: {line}"
    sources = "\n".join(
        (skill.parent / link).resolve().read_text(encoding="utf-8")
        for link in line_links
    )
    for name in re.findall(r"`([^`]+)`", line):
        if "/" in name or name.endswith((".gleam", ".py", ".rs")):
            continue
        assert name in sources, f"missing test {name} in {line_links}"

for card in (repository / "docs/prompts").glob("*.md"):
    for line in card.read_text(encoding="utf-8").splitlines():
        if line.startswith(("- verb: ", "- inverse: ", "- parameters: ")):
            value = line.split(": ", 1)[1]
            if value == "{}":
                continue
            assert value not in text, f"registry value copied into skill: {value}"

definitions = json.loads((repository / "examples/verbs.json").read_text(encoding="utf-8"))
for verb in definitions["verbs"]:
    assert verb["name"] not in text, f"registered verb copied into skill: {verb['name']}"
PY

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
    first="$temporary/$node_class.first.tar.gz"
    second="$temporary/$node_class.second.tar.gz"
    "$repository/scripts/package-skill-context.sh" "$node_class" "$first"
    "$repository/scripts/package-skill-context.sh" "$node_class" "$second"
    cmp "$first" "$second"
    python3 - "$repository" "$first" "$node_class" <<'PY'
from pathlib import Path
import sys
import tarfile

repository = Path(sys.argv[1])
package = Path(sys.argv[2])
node_class = sys.argv[3]
with tarfile.open(package, "r:gz") as archive:
    members = archive.getmembers()
    files = {member.name: member for member in members if member.isfile()}
    assert set(files) == {
        "fouettes-ops/SKILL.md",
        "fouettes-ops/references/verbs.md",
    }
    for member in members:
        assert not member.issym() and not member.islnk(), member.name
        assert not member.name.startswith("/") and ".." not in Path(member.name).parts
        assert member.mtime == 0 and member.uid == 0 and member.gid == 0
    skill = archive.extractfile(files["fouettes-ops/SKILL.md"]).read()
    verbs = archive.extractfile(files["fouettes-ops/references/verbs.md"]).read()
assert skill == (repository / "skills/fouettes-ops/SKILL.md").read_bytes()
assert verbs == (repository / f"docs/prompts/{node_class}.md").read_bytes()
PY
done
