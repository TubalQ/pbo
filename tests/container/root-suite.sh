#!/usr/bin/env bash
# tests/container/root-suite.sh: tests/all.sh as root, in a throwaway Debian
# container. CI runs the suites as a plain user, where every check that needs
# root (chown to another user, setpriv, runuser, the janitor's drop to
# JANITOR_USER, the permission fixes) is skipped; here they run, on every
# pull request:
#
#   docker run --rm -v "$PWD:/src:ro" debian:trixie bash /src/tests/container/root-suite.sh /src
#
# It installs what the suites use, restic (its sha256 pinned below), copies
# SRC to a directory root owns (the DR export refuses a path below a
# directory another user owns, and the checkout is mounted read-only), and
# runs the suites with PBO_TEST_STRICT=1: a suite that skips fails the run.
set -euo pipefail
src="${1:-}"
[[ -n "$src" && -f "$src/pbo" ]] || { echo "usage: $0 SRC (a pbo checkout)" >&2; exit 64; }
(( EUID == 0 )) || { echo "$0: run as root, in a throwaway container" >&2; exit 64; }
[[ -f /.dockerenv || -n "${container:-}" ]] || { echo "$0: refusing to run outside a container (it installs packages)" >&2; exit 64; }

RESTIC_VER=0.18.0
RESTIC_SHA=98f6dd8bf5b59058d04bfd8dab58e196cc2a680666ccee90275a3b722374438e

export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
# jq, zstd (the vzdump mock), acl (CACHE_DIR's ACL), util-linux and bsdutils
# (setpriv, runuser, script), perl (the plugin and the docs checks), groff-base
# (the manual pages), systemd (systemd-analyze for the units), python3,
# openssl, git, procps, bzip2 and curl (restic's download)
apt-get install -y -qq --no-install-recommends jq zstd acl util-linux bsdutils bsdextrautils perl groff-base systemd python3 \
    openssl git procps bzip2 curl ca-certificates openssh-client file >/dev/null
curl -fsSL -o /tmp/restic.bz2 "https://github.com/restic/restic/releases/download/v${RESTIC_VER}/restic_${RESTIC_VER}_linux_amd64.bz2"
printf '%s  %s\n' "$RESTIC_SHA" /tmp/restic.bz2 | sha256sum -c --quiet
bunzip2 -f /tmp/restic.bz2
install -m 0755 /tmp/restic /usr/local/bin/restic
restic version

w=/root/pbo-src
rm -rf "$w"; mkdir -p "$w"
# the tree without the run directories and builds of the host it came from
tar -C "$src" --exclude='./run*' --exclude='./dist' --exclude='./old*' -cf - . | tar -C "$w" -xf -
chown -R root:root "$w"
cd "$w"
git config --global --add safe.directory "$w" 2>/dev/null || true
PBO_TEST_STRICT=1 bash tests/all.sh
