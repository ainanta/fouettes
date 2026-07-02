#!/bin/sh
# NOTE: installation creates two distinct system identities and grants only fixed helper entry points through sudo. 安装创建两个独立系统身份，仅通过 sudo 授权固定 helper 入口。
set -eu

if test "$(id -u)" -ne 0; then
    printf '%s\n' 'run this installer as root' >&2
    exit 1
fi
repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)

if ! getent passwd fouettes-agent >/dev/null; then
    useradd --system --user-group --home-dir /var/lib/fouettes/agent --shell /usr/sbin/nologin fouettes-agent
fi
if ! getent passwd fouettes-exec >/dev/null; then
    useradd --system --user-group --home-dir /var/lib/fouettes/executor --shell /usr/sbin/nologin fouettes-exec
fi
for account in fouettes-agent fouettes-exec; do
    if test "$(id -u "$account")" -eq 0 || test "$(id -g "$account")" -eq 0; then
        printf '%s\n' "existing $account account must have non-root uid and gid" >&2
        exit 1
    fi
done

install -d -m 0755 /etc/fouettes /var/lib/fouettes /var/lib/fouettes/executor /var/lib/fouettes/quarantine
install -d -o fouettes-agent -g fouettes-agent -m 0700 /var/lib/fouettes/agent /var/lib/fouettes/quarantine/snapshots
install -o root -g root -m 0755 "$repo_root/target/release/fouettes-agent" /usr/local/bin/fouettes-agent
if test ! -e /etc/fouettes/agent.env; then
    install -o root -g fouettes-agent -m 0640 "$repo_root/config/agent.env.example" /etc/fouettes/agent.env
fi
install -o root -g root -m 0440 "$repo_root/scripts/fouettes-agent.sudoers" /etc/sudoers.d/fouettes-agent
visudo -cf /etc/sudoers.d/fouettes-agent >/dev/null
install -o root -g root -m 0644 "$repo_root/scripts/fouettes-agent.service" /etc/systemd/system/fouettes-agent.service
systemctl daemon-reload
printf '%s\n' 'installed; configure certificates and FOUETTES_AGENT_EXECUTORS before enabling the service'
