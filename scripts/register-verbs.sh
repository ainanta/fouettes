#!/bin/sh
# NOTE: registration signs on the server and calls the registry API; direct SQL insertion is forbidden. 注册在服务端签名并调用注册表 API；禁止直接 SQL 插入。
set -eu

repository=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
definitions=${1:-"$repository/examples/verbs.json"}

: "${FOUETTES_REVIEWER_PRIVATE_KEY:?set the server-side reviewer private key path}"
: "${FOUETTES_HUB_REVIEWER_CERT_DIR:?set the reviewer certificate directory}"
: "${FOUETTES_HUB_TLS_CA_CERT:?set the enrollment CA certificate path}"
: "${FOUETTES_HUB_TLS_REVOCATIONS:?set the static revocation list path}"
export FOUETTES_REVIEWER_PRIVATE_KEY FOUETTES_HUB_REVIEWER_CERT_DIR
export FOUETTES_HUB_TLS_CA_CERT FOUETTES_HUB_TLS_REVOCATIONS
export FOUETTES_HUB_DB_PATH="${FOUETTES_HUB_DB_PATH:-fouettes-hub.db}"

cd "$repository/hub"
gleam run -m register_verbs -- "$definitions"
