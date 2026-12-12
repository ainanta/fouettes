#!/bin/sh
# NOTE: production artifacts must not contain crash controls; the optional instrumented artifact is a positive control. 生产产物不得包含崩溃控制；可选插桩产物作为阳性对照。
set -eu

if test "$#" -lt 1 || test "$#" -gt 2; then
    printf 'usage: %s PRODUCTION_BINARY [INSTRUMENTED_BINARY]\n' "$0" >&2
    exit 2
fi

production=$1
instrumented=${2:-}
if test ! -f "$production"; then
    printf 'production binary is missing: %s\n' "$production" >&2
    exit 1
fi
if test -n "$instrumented" && test ! -f "$instrumented"; then
    printf 'instrumented binary is missing: %s\n' "$instrumented" >&2
    exit 1
fi

for marker in FOUETTES_AGENT_TEST_CRASH_AFTER agent.test.crash_after_commit; do
    if grep -a -q -- "$marker" "$production"; then
        printf 'production binary contains crash-injection marker: %s\n' "$marker" >&2
        exit 1
    fi
    if test -n "$instrumented" && ! grep -a -q -- "$marker" "$instrumented"; then
        printf 'instrumented binary lacks crash-injection marker: %s\n' "$marker" >&2
        exit 1
    fi
done
