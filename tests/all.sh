#!/usr/bin/env bash
export PBO_TESTING=1   # the test hooks count (lib/config_schema.sh CS_TEST_HOOKS)
export PBO_NO_NOTIFY=1   # tests must never reach a real ntfy server
# Run all test suites. Use before commit.
#
# The suites are independent (each has its own run*/ directory, its own
# LOCK_DIR and mocks), so they run in parallel: PBO_TEST_JOBS (default: the
# number of CPUs) at a time, each into its own log, printed in the usual order
# afterwards. PBO_TEST_JOBS=1 runs them one after the other. Suites that assert
# a time budget run alone at the end, so the parallel load cannot make them
# flaky. Output keeps the "=== <suite> ===" headers CI turns into annotations.
# A suite that cannot run here (a tool missing, say) exits 77 after a line that
# says why: it is reported as skipped, never as passed, and with
# PBO_TEST_STRICT=1 (CI and packaging/release.sh) it fails the run.
cd "$(dirname "$0")/.." || exit 1
# pbo never runs zstd, so the package no longer pulls it in; the vzdump mock
# does (tar --zstd for a job set to compress with zstd). Say so up front
# instead of a failure in the middle of tests/features.sh.
if ! command -v zstd >/dev/null 2>&1; then
    echo "tests/all.sh: zstd is not installed: the vzdump mock needs it (tests/mocks/vzdump); pbo itself never runs it" >&2
    exit 1
fi
# the schema defaults of RESTIC_ENV_FILE, NTFY_CREDS_FILE, PBO_SYSTEMD_DIR (the
# timer drop-ins), PBO_PVE_CFS_DIR and PVE_STORAGE_CFG (pmxcfs: the derived
# PVE_STORAGE_ID reads its member list and storage.cfg on every start),
# VZDUMP_CONF (standalone doctor reads its `script:` lines to report an
# unfinished `integrate prepare`) and VZDUMP_LOCK (ingest and the cache move
# ask whether vzdump runs) are the machine's own files: point them into the
# checkout, at paths nothing creates (a config line still wins)
export RESTIC_ENV_FILE="$PWD/run-none/restic.env" NTFY_CREDS_FILE="$PWD/run-none/ntfy.env" PBO_SYSTEMD_DIR="$PWD/run-none/systemd" \
    PBO_PVE_CFS_DIR="$PWD/run-none/pve" PVE_STORAGE_CFG="$PWD/run-none/pve/storage.cfg" \
    VZDUMP_CONF="$PWD/run-none/vzdump.conf" VZDUMP_LOCK="$PWD/run-none/vzdump.lock"
# the guest config directories too: `pbo list` and the catalogue read a guest's
# current name there for a snapshot that records none (0.6.2), and a suite
# must never see the machine's guests
export PBO_PVE_LXC_DIR="$PWD/run-none/pve/lxc" PBO_PVE_QEMU_DIR="$PWD/run-none/pve/qemu-server"
# a config that names no password file must not fall back to the machine's own
export RESTIC_PASSWORD_FILE="$PWD/run-none/restic-pass"
# The config corpus (0.6 M2, M3, ADR 0009): the strict reader's verdict on every config a
# suite loads through load_config is logged, and for each file it accepts, the
# keys bash reads differently when it sources the file in a clean subshell
# (load_config's test hook, values never written). The last step proves the
# reader accepts each of them and agrees with bash on every key. A hook rather
# than a list of the tests' config bodies: suites write many configs, rewrite
# them in place and delete them, so only load time sees each version. Appends
# of one short line from several suites at once are atomic.
export PBO_TEST_CONFIG_LOG="$PWD/run-config-corpus/log"
rm -rf run-config-corpus; mkdir -p run-config-corpus; : > "$PBO_TEST_CONFIG_LOG"

# restic keeps a cache per repo in its default directory unless a run names
# another (RESTIC_CACHE_DIR, --cache-dir) or none (--no-cache): that is
# $HOME/.cache/restic, or XDG_CACHE_HOME's restic when that is set. A suite
# writes inside its run directory only, so every restic it runs, itself or
# through pbo, has its cache there. The entries of the default directory are
# listed before the run, and a new one afterwards fails the run (restic run
# as this user by anything else meanwhile shows up too: the message says
# so). Not checked when HOME is not a writable directory: restic could not
# make one there either.
rc_dir='' rc_before=''
if [[ -n "${HOME:-}" && -d "$HOME" && -w "$HOME" ]]; then
    rc_dir="${XDG_CACHE_HOME:-}"; [[ "$rc_dir" == /* ]] || rc_dir="$HOME/.cache"; rc_dir+=/restic
    rc_before="$(find "$rc_dir" -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null | LC_ALL=C sort)"
fi

par_suites=(run harness units deadcode restic backup_paths init init_flow init_blocks timers_enable schedule ownership catalog ingest integrate install perl menu host appendonly verify policy retention notify metrics restoretest json jobs regressions perms config_write cachemove portability hardcode schedule_config docs names names_retention key_export complete alarms restore_tiers features fileio)
serial_suites=(config config_parse)   # time-budget assertions: run without other load
jobs="${PBO_TEST_JOBS:-$(nproc 2>/dev/null || echo 2)}"
[[ "$jobs" =~ ^[1-9][0-9]*$ ]] || jobs=2

logs="$PWD/run-testlogs"; rm -rf "$logs"; mkdir -p "$logs"
export PBO_TEST_LOGS="$logs"
# A suite that hangs must not hang the whole run: each one gets
# PBO_TEST_SUITE_TIMEOUT seconds (default 1200), and a progress line on stderr
# names every suite as it finishes, so a stuck run shows which one is left.
_one() {   # _one <suite>: run it into $PBO_TEST_LOGS/<suite>.{log,rc,sec}
    local s="$1" t0=$SECONDS rc=0 lim="${PBO_TEST_SUITE_TIMEOUT:-1200}"
    timeout --kill-after=30 "$lim" bash "tests/$s.sh" > "$PBO_TEST_LOGS/$s.log" 2>&1 || rc=$?
    if [[ "$rc" == 124 || "$rc" == 137 ]]; then
        printf '  \033[31mFAIL\033[0m suite %s timed out after %ss (PBO_TEST_SUITE_TIMEOUT)\n' "$s" "$lim" >> "$PBO_TEST_LOGS/$s.log"
    fi
    printf '%s\n' "$rc" > "$PBO_TEST_LOGS/$s.rc"
    printf '%s\n' "$(( SECONDS - t0 ))" > "$PBO_TEST_LOGS/$s.sec"
    printf 'tests: %s done (exit %s, %ss)\n' "$s" "$rc" "$(( SECONDS - t0 ))" >&2
}
export -f _one

t_start=$SECONDS
printf '%s\n' "${par_suites[@]}" | xargs -P "$jobs" -I{} bash -c '_one "$1"' _ {}
for s in "${serial_suites[@]}"; do _one "$s"; done

# each suite's log, then what was skipped: a suite that exits 77 did not run
# here and is named, never counted as a pass; with PBO_TEST_STRICT=1 (CI,
# packaging/release.sh) it fails the run (tests/fixtures/suite_report.sh)
# shellcheck source=tests/fixtures/suite_report.sh
source tests/fixtures/suite_report.sh
fail=0
suite_report "$logs" "${PBO_TEST_STRICT:-0}" "${par_suites[@]}" "${serial_suites[@]}" || fail=1
printf '\n=== config corpus ===\n'
bash tests/config_parse.sh --corpus "$PBO_TEST_CONFIG_LOG" || fail=1

printf '\n=== restic cache outside the run directories ===\n'
if [[ -z "$rc_dir" ]]; then
    printf '  SKIP HOME (%s) is not a writable directory: no restic cache can appear there\n' "${HOME:-unset}"
else
    rc_new="$(LC_ALL=C comm -13 <(printf '%s\n' "$rc_before") \
        <(find "$rc_dir" -mindepth 1 -maxdepth 1 -printf '%f\n' 2>/dev/null | LC_ALL=C sort) | grep -v '^$')"
    if [[ -n "$rc_new" ]]; then
        fail=1
        printf '  \033[31mFAIL\033[0m new entries in %s during the run: %s. A suite ran restic without RESTIC_CACHE_DIR (or --no-cache) below its run directory (or another restic of this user ran meanwhile)\n' \
            "$rc_dir" "$(printf '%s' "$rc_new" | paste -sd' ' -)"
    else
        printf '  \033[32mPASS\033[0m no new entry in %s\n' "$rc_dir"
    fi
fi

printf '\n=== timing (%s parallel) ===\n' "$jobs"
for s in "${par_suites[@]}" "${serial_suites[@]}"; do printf '%s %ss\n' "$s" "$(cat "$logs/$s.sec" 2>/dev/null || echo ?)"; done | sort -k2 -t' ' -rn | head -5 | sed 's/^/  slowest: /'
printf '  total: %ss\n' "$(( SECONDS - t_start ))"
exit "$fail"
