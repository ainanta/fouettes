#!/bin/sh
# NOTE: package one skill with freshly rendered registry cards; never copy cards into the skill.
# 将一个 skill 与即时渲染的注册表卡片打包；绝不把卡片复制进 skill。
set -eu

if [ "$#" -ne 2 ] || [ -z "$1" ] || [ -z "$2" ]; then
    printf 'usage: %s <node-class> <output.tar.gz>\n' "$0" >&2
    exit 2
fi

repository=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
node_class=$1
output=$2
temporary=$(mktemp -d "${TMPDIR:-/tmp}/fouettes-skill-context.XXXXXX")
trap 'rm -rf "$temporary"' EXIT HUP INT TERM

mkdir -p "$temporary/fouettes-ops/references"
cp "$repository/skills/fouettes-ops/SKILL.md" "$temporary/fouettes-ops/SKILL.md"
(
    cd "$repository"
    cargo run --quiet -p fouettes -- render-prompt --class "$node_class"
) >"$temporary/fouettes-ops/references/verbs.md"

tar --sort=name --format=gnu --mtime='@0' --owner=0 --group=0 --numeric-owner \
    -cf "$temporary/context.tar" -C "$temporary" fouettes-ops
gzip -n -c "$temporary/context.tar" >"$temporary/context.tar.gz"
mv "$temporary/context.tar.gz" "$output"
