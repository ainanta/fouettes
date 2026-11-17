#!/bin/sh
# NOTE: E2E privilege is limited to the fixed debug Agent helper; ordinary Agent execution is demoted. E2E 提权仅限固定 debug Agent helper；普通 Agent 始终降权运行。
# WARN: this installs system accounts and a sudoers rule; run only on disposable E2E hosts. 会安装系统账户与 sudoers 规则；仅在一次性 E2E 主机运行。
set -eu

if test "$(id -u)" -ne 0; then
    printf '%s\n' 'run the E2E sandbox preparation as root' >&2
    exit 1
fi

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
helper="$repo_root/target/debug/fouettes-agent"
case "$helper" in
    *[!A-Za-z0-9_./-]*)
        printf '%s\n' 'repository path contains characters unsafe for a sudoers command' >&2
        exit 1
        ;;
esac
if test ! -f "$helper" || test ! -x "$helper" || test -L "$helper"; then
    printf '%s\n' 'build a regular target/debug/fouettes-agent before sandbox preparation' >&2
    exit 1
fi
chown root:root "$helper"
chmod 0755 "$helper"
if test ! -w /sys/fs/cgroup/cgroup.subtree_control; then
    printf '%s\n' 'cgroup v2 controller delegation is required' >&2
    exit 1
fi

for account in fouettes-agent fouettes-exec; do
    if ! getent passwd "$account" >/dev/null; then
        useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$account"
    fi
    if test "$(id -u "$account")" -eq 0 || test "$(id -g "$account")" -eq 0; then
        printf '%s\n' "existing $account account must have non-root uid and gid" >&2
        exit 1
    fi
done

rule=/etc/sudoers.d/fouettes-e2e
printf '%s\n' \
    "fouettes-agent ALL=(root:root) NOPASSWD: $helper --sandbox-helper *" \
    "fouettes-agent ALL=(root:root) NOPASSWD: $helper --sandbox-cleanup *" \
    >"$rule"
chmod 0440 "$rule"
chown root:root "$rule"
visudo -cf "$rule" >/dev/null
printf '%s\n' 'E2E sandbox accounts and fixed helper policy are ready'
