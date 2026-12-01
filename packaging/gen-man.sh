#!/usr/bin/env bash
# packaging/gen-man.sh [--check]: the manual pages man/pbo.8 and
# man/pbo.conf.5, generated from this tree by `pbo _man 8|5` (lib/manpage.sh:
# the help text, the config schema, init's answer keys). Without --check it
# writes them; with --check it writes nothing and exits 1 when the committed
# copies differ from what this tree generates (CI and tests/complete.sh run it).
# Deterministic: no date, no version, no host detail; any user, no config.
set -euo pipefail
cd "$(dirname "$0")/.."
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
for p in 8:pbo.8 5:pbo.conf.5; do
    PBO_CONFIG=/nonexistent PBO_NO_NOTIFY=1 ./pbo _man "${p%%:*}" > "$tmp/${p#*:}"
done
if [[ "${1:-}" == --check ]]; then
    rc=0
    for f in pbo.8 pbo.conf.5; do
        diff -u "man/$f" "$tmp/$f" || { echo "man/$f is stale: run packaging/gen-man.sh" >&2; rc=1; }
    done
    exit "$rc"
fi
mkdir -p man
cp "$tmp/pbo.8" "$tmp/pbo.conf.5" man/
echo "man/pbo.8 man/pbo.conf.5 written"
