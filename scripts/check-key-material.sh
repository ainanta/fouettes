#!/bin/sh
set -eu

repository=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repository"

if [ ! -d config ]; then
    printf '%s\n' 'config/ must exist with mode 0700' >&2
    exit 1
fi
mode=$(stat -c '%a' config)
if [ "$mode" != '700' ]; then
    printf 'config/ permissions must be 0700, found %s\n' "$mode" >&2
    exit 1
fi

# NOTE: only pki/testdata may contain committed private keys. 只有 pki/testdata 可以包含已提交的私钥。
if git ls-files | grep -E '(^|/)([^/]+\.key|[^/]+-key\.pem|[^/]+\.(p12|pfx))$' | grep -Ev '^pki/testdata/' | grep .; then
    printf '%s\n' 'private-key filenames are forbidden outside pki/testdata/' >&2
    exit 1
fi
if git grep -l -E 'BEGIN ([A-Z0-9]+ )?PRIVATE KEY' -- . ':!pki/testdata' | grep .; then
    printf '%s\n' 'PEM private keys are forbidden outside pki/testdata/' >&2
    exit 1
fi

printf '%s\n' 'key-material checks: ok'
