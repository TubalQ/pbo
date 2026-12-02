#!/usr/bin/env bash
# packaging/check-release-debs.sh DIR: every .deb in DIR against the hash in
# its own .sha256 (DIR/<file>.deb.sha256), by content. GitHub stores a "~" in
# an asset's name as ".", so the file a release candidate's .sha256 names
# (pbo_0.6.0~rc1_all.deb) is not the name its asset downloads as
# (pbo_0.6.0.rc1_all.deb), and `sha256sum -c` cannot find it. A package
# without its .sha256, a .sha256 without its package, a hash that differs or
# no package at all fails (exit 1). The apt workflow runs it on each
# release's downloads before they go into the repository.
set -uo pipefail
dir="${1:-}"
[[ -d "$dir" ]] || { echo "usage: $0 DIR" >&2; exit 64; }
rc=0 n=0
for f in "$dir"/*.deb; do
    [[ -e "$f" ]] || continue
    if [[ ! -f "$f.sha256" ]]; then echo "$f: no ${f##*/}.sha256" >&2; rc=1; continue; fi
    want="$(awk 'NR == 1 { print $1 }' "$f.sha256")"
    got="$(sha256sum < "$f" | awk '{ print $1 }')"
    if [[ "$want" =~ ^[0-9a-f]{64}$ && "$want" == "$got" ]]; then
        echo "${f##*/}: OK"; n=$((n + 1))
    else
        echo "$f: sha256 $got, its .sha256 says ${want:-nothing}" >&2; rc=1
    fi
done
for s in "$dir"/*.deb.sha256; do
    [[ -e "$s" ]] || continue
    [[ -f "${s%.sha256}" ]] || { echo "${s%.sha256}: missing, its .sha256 is there" >&2; rc=1; }
done
(( n > 0 )) || { echo "$dir: no package checked" >&2; rc=1; }
exit "$rc"
