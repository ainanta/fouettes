#!/bin/sh
# NOTE: built-in rollback remains line-auditable; every capability module and its dispatcher have a hard ceiling. 内置回滚必须保持逐行可审；每个能力模块及分发器均有硬上限。
set -eu

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
module_root="$repo_root/agent/fouettes-agent/src/builtins"
budget=300

for module in mod config_restore service_stop service_start quarantine_restore snapshot_replace; do
    file="$module_root/$module.rs"
    lines=$(wc -l < "$file")
    if test "$lines" -gt "$budget"; then
        printf '%s\n' "$module.rs has $lines lines; built-in budget is $budget" >&2
        exit 1
    fi
done
printf '%s\n' 'built-in rollback line budgets: ok'
