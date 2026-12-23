#!/usr/bin/env bash
export PBO_TESTING=1   # the test hooks count (lib/config_schema.sh CS_TEST_HOOKS)
export PBO_NO_NOTIFY=1   # tests must never reach a real ntfy server
# tests/restore_tiers.sh: restore, fetch and test-restore against two REAL local
# restic repos (cache + offsite):
#  - the tier read: offsite first, --tier names the first, the other tier when
#    the first cannot be read, lacks the snapshot or fails the read, and which
#    one was used; test-restore and PBO_REPO read one tier only, and
#    test-restore --scheduled picks its guests from the tier it tests;
#  - a repo that does not open (69) is told apart from no snapshot (65), with
#    restic's own error;
#  - a failed restore, fetch or test-restore leaves no extracted archive below
#    CACHE_DIR, also a scheduled test stopped by SIGTERM; a dry-run fetch
#    removes nothing; fetch says where its archive is and how to remove it;
#    doctor names old ones.
# pbo runs as a copy of the entry point that sources
# tests/fixtures/run_dir_guard.sh: every path it resolves lies in
# run-restore-tiers/ (it stops with 99 otherwise); pct, qm, vzdump, pvesh,
# pvesm and systemctl are mocks.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
ROOT="$PWD"
pass=0; fail=0
ok()   { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }
command -v restic >/dev/null 2>&1 || { echo "restic not installed, skipping restore tier tests"; exit 77; }
command -v jq >/dev/null 2>&1 || { echo "jq not installed, skipping restore tier tests"; exit 77; }

printf 'pbo: restore tier tests\n'
RUN="$ROOT/run-restore-tiers"; rm -rf "$RUN"
W="$RUN/w"
mkdir -p "$RUN"/{bin,tree,tmp,none,sysd,units} "$W"/{pve/lxc,pve/qemu-server,state,log,lock,cache}
for m in systemctl pvesh pvesm pct qm vzdump; do install -m 0755 "tests/mocks/$m" "$RUN/bin/"; done
export HOME="$RUN/none" PATH="$RUN/bin:$PATH" MOCK_LOG="$RUN/calls" MOCK_CONF_DIR="$W/pve/lxc" MOCK_SYSTEMCTL_DIR="$RUN/sysd" \
    TMPDIR="$RUN/tmp" TZ=UTC MOCK_SYSTEMCTL_ENABLED="" TEST_INIT_TTY=0
export PBO_PVE_TEMPLATE_DIR="$RUN/none/templates" RESTIC_ENV_FILE="$RUN/none/restic.env" NTFY_CREDS_FILE="$RUN/none/ntfy.env" \
    TEST_GUARD_CACHE_DEFAULT="$W/dcache" MOCK_SPOOL="$W/cache/spool"
export PBO_TEST_FSTAB="$RUN/fstab" PBO_TEST_MOUNTINFO="$RUN/mountinfo"
printf '%s\n' '# test fstab' > "$RUN/fstab"
printf '%s\n' '21 1 0:20 / / rw,relatime - ext4 /dev/vda1 rw' > "$RUN/mountinfo"
: > "$MOCK_LOG"
printf '{"nodename":"pve1","version":3,"cluster":{"name":"lab","version":1,"nodes":1,"quorate":1},"nodelist":{"pve1":{"id":1,"online":1,"ip":"192.0.2.11"}}}\n' > "$W/pve/.members"
printf 'testpass\n' > "$W/pass"; chmod 600 "$W/pass"
printf 'arch: amd64\nhostname: ct8001\nrootfs: teststore:8001/vm-8001-disk-0.raw,size=1G\nunprivileged: 1\n' > "$W/pve/lxc/8001.conf"
printf 'dir: local\n\tpath /var/lib/vz\n' > "$W/storage.cfg"
: > "$W/vzdump.conf"; : > "$W/vzdump.lock"

if [[ "$(tail -n 1 pbo)" != 'main "$@"' ]]; then
    bad "the entry point no longer ends in main \"\$@\": the harness needs a new hook"
    printf '\n%d passed, %d failed\n' "$pass" "$fail"; exit 1
fi
{ sed '$d' pbo; printf '%s\n' 'source "$SELF_DIR/../../tests/fixtures/run_dir_guard.sh"'; tail -n 1 pbo; } > "$RUN/tree/pbo"
chmod 755 "$RUN/tree/pbo"; ln -s "$ROOT/lib" "$RUN/tree/lib"
export TEST_RUN="$RUN"
BIN="$RUN/tree/pbo"

CFG="$RUN/config"
# cfg [KEY=value ...]: the suite's config, extra lines appended (a later line wins)
cfg() {
    printf '%s\n' "CACHE_DIR=$W/cache" "LOG_DIR=$W/log" "STATE_DIR=$W/state" "LOCK_DIR=$W/lock" "RESTIC_PASSWORD_FILE=$W/pass" \
        "RESTIC_CACHE_DIR=$W/rcache" "LOCAL_REPO=true" "OFFSITE_ENABLED=true" \
        "RESTIC_CACHE_REPO=$W/cache/repo" "RESTIC_OFFSITE_REPO=$W/offsite" "RESTIC_RETRY_LOCK=2s" "KEEP_LOCAL=3" \
        "BACKUP_ORDER=8001" "STORAGE_BOX_SNAPSHOTS_CONFIRMED=true" "NOTIFY_PVE=false" \
        "TR_STORAGE=teststore" "TR_WAIT_TRIES=1" "TR_WAIT_SLEEP=0" \
        "PBO_PVE_LXC_DIR=$W/pve/lxc" "PBO_PVE_QEMU_DIR=$W/pve/qemu-server" "PBO_PVE_CFS_DIR=$W/pve" \
        "PVE_STORAGE_CFG=$W/storage.cfg" "PBO_PVE_STORAGE_CFG=$W/storage.cfg" "VZDUMP_CONF=$W/vzdump.conf" \
        "VZDUMP_LOCK=$W/vzdump.lock" "PBO_CATALOG=$W/state/catalog/index.json" "PVE_CATALOG_MOUNT_DIR=$RUN/none/mnt" \
        "PVE_SPOOL_DIR=$W/cache/spool" "PVE_STAGING_DIR=$W/cache/staging" \
        "PBO_PERMS_PARENTS_TOP=$RUN" "PBO_PERMS_CONFIG_DIR=$RUN" "PBO_SYSTEMD_DIR=$RUN/units" "$@" > "$CFG"
    chmod 600 "$CFG"
}
cfg; export PBO_CONFIG="$CFG"
R() { local repo="$1"; shift; RESTIC_PASSWORD_FILE="$W/pass" RESTIC_CACHE_DIR="$W/rcache" restic -r "$repo" "$@"; }
# scratch: the extracted archive directories left below CACHE_DIR
scratch() { find "$W/cache" -mindepth 1 -maxdepth 1 -type d \( -name 'restore-*' -o -name 'testrestore-*' -o -name 'fetch-*' \) -printf '%f ' 2>/dev/null; }
away()  { mv "$W/offsite" "$W/offsite.away"; }
back()  { mv "$W/offsite.away" "$W/offsite"; }

$BIN init >"$RUN/init.out" 2>&1; rc=$?
[[ $rc == 0 && -f "$W/cache/repo/config" && -f "$W/offsite/config" ]] && ok "init creates both repos" || bad "init: rc=$rc $(tail -3 "$RUN/init.out")"
$BIN backup 8001 >"$RUN/b1.out" 2>&1; rc=$?
ts="$(R "$W/offsite" snapshots --json --tag vmid=8001 2>/dev/null | jq -r '.[0].tags[] | select(startswith("ts=")) | sub("ts=";"")')"
[[ $rc == 0 && -n "$ts" && "$(R "$W/cache/repo" snapshots --json 2>/dev/null | jq length)" == 1 ]] \
    && ok "backup 8001 into both tiers" || bad "backup: rc=$rc ts=$ts $(tail -3 "$RUN/b1.out")"

# --- the default: offsite first --------------------------------------------
out="$($BIN --json restore 8001 "$ts" --to 9101 --storage teststore --yes 2>"$RUN/e1")"; rc=$?
[[ $rc == 0 ]] && jq -e '.tier == "offsite" and .target_vmid == "9101"' >/dev/null <<<"$out" && [[ -z "$(scratch)" ]] \
    && ok "restore reads the offsite tier first and removes its extraction directory" || bad "default restore: rc=$rc $out $(tail -3 "$RUN/e1")"

# --- offsite cannot be read: the cache tier, with restic's error -----------
away
out="$($BIN --json restore 8001 "$ts" --to 9102 --storage teststore --yes 2>"$RUN/e2")"; rc=$?
[[ $rc == 0 ]] && jq -e '.tier == "cache"' >/dev/null <<<"$out" \
    && grep -q 'the offsite tier .* could not be read: Fatal: repository does not exist: .*; trying the cache tier' "$RUN/e2" \
    && grep -q 'read from the cache tier .*, not the offsite tier' "$RUN/e2" \
    && ok "offsite unreachable: restore falls back to the cache tier, warns with restic's error and says which tier" \
    || bad "fallback to cache: rc=$rc $out $(cat "$RUN/e2")"
# test-restore proves the tier it reads: no fallback, the repo error (69)
: > "$MOCK_LOG"
out="$($BIN test-restore 8001 2>&1)"; rc=$?
[[ $rc == 69 ]] && grep -q 'test-restore: the offsite tier .* could not be read: ' <<<"$out" && ! grep -q 'cache tier' <<<"$out" \
    && ! grep -q ' restore 9' "$MOCK_LOG" \
    && ok "test-restore with offsite unreachable: 69 with restic's error, no fallback to the cache" || bad "test-restore no fallback: rc=$rc $out"
# PBO_REPO reads its tier alone, as it always did: 69, restic's error, never "no snapshot"
out="$(PBO_REPO=offsite $BIN restore 8001 "$ts" --to 9103 --storage teststore --yes 2>&1)"; rc=$?
[[ $rc == 69 && -z "$(scratch)" ]] && grep -q 'the offsite tier .* could not be read: .*[a-z]' <<<"$out" && ! grep -q 'no snapshot' <<<"$out" \
    && ! grep -q 'trying the cache tier' <<<"$out" \
    && ok "PBO_REPO=offsite, unreachable: 69 with restic's error (not 'no snapshot'), no fallback, nothing left in the cache" \
    || bad "PBO_REPO unreachable: rc=$rc scratch=$(scratch) $out"
# --tier offsite is a preference: the cache still serves
out="$($BIN --json fetch 8001 "$ts" --tier offsite 2>/dev/null)"; rc=$?
[[ $rc == 0 ]] && jq -e '.tier == "cache"' >/dev/null <<<"$out" && ok "fetch --tier offsite, unreachable: read from the cache tier" || bad "fetch tier offsite: rc=$rc $out"
rm -rf "$W/cache/fetch-8001"
back

# --- a damaged offsite pack: restic's error, the cache tier, nothing left ---
cp -a "$W/offsite" "$W/bad"
for f in "$W"/bad/data/*/*; do
    sz="$(stat -c %s "$f")"; chmod u+w "$f"
    dd if=/dev/zero of="$f" bs=1 seek=$((sz / 3)) count=$((sz / 3)) conv=notrunc 2>/dev/null
done
cfg "RESTIC_OFFSITE_REPO=$W/bad"
out="$(PBO_REPO=offsite $BIN restore 8001 "$ts" --to 9104 --storage teststore --yes 2>&1)"; rc=$?
[[ $rc == 65 && -z "$(scratch)" ]] && grep -q 'restic restore of snapshot [0-9a-f]* from the offsite tier failed: .*[a-z]' <<<"$out" \
    && ! grep -q 'failed: restic exited' <<<"$out" \
    && ok "a damaged pack: 65 with restic's own error lines, the partial extraction is removed" || bad "damaged pack: rc=$rc scratch=$(scratch) $out"
out="$($BIN --json restore 8001 "$ts" --to 9105 --storage teststore --yes 2>"$RUN/e5")"; rc=$?
[[ $rc == 0 ]] && jq -e '.tier == "cache"' >/dev/null <<<"$out" && grep -q 'from the offsite tier failed: .*; trying the cache tier' "$RUN/e5" \
    && ok "a damaged pack offsite: the restore reads the cache tier instead" || bad "damaged fallback: rc=$rc $out $(cat "$RUN/e5")"
cfg

# --- pct restore fails: the extraction directory goes too ------------------
out="$(MOCK_RESTORE_OK=0 $BIN restore 8001 "$ts" --to 9106 --storage teststore --yes 2>&1)"; rc=$?
[[ $rc != 0 && ! -e "$W/cache/restore-9106" && -z "$(scratch)" ]] \
    && ok "pct restore fails: CACHE_DIR/restore-<vmid> is removed" || bad "pct fail: rc=$rc scratch=$(scratch) $out"
# the plan only (no --yes) and a usage error after the extraction leave nothing either
$BIN restore 8001 "$ts" --to 9107 --storage teststore >/dev/null 2>&1; rc=$?
[[ $rc == 0 && -z "$(scratch)" ]] && ok "restore preview: nothing left in the cache" || bad "preview: rc=$rc $(scratch)"

# --- --tier cache: the local repo first, offsite when it lacks the snapshot -
out="$($BIN --json fetch 8001 "$ts" --tier cache 2>/dev/null)"; rc=$?
[[ $rc == 0 ]] && jq -e '.tier == "cache"' >/dev/null <<<"$out" && ok "fetch --tier cache reads the cache tier" || bad "fetch tier cache: rc=$rc $out"
rm -rf "$W/cache/fetch-8001"
sid="$(R "$W/cache/repo" snapshots --json 2>/dev/null | jq -r '.[0].id')"
R "$W/cache/repo" forget "$sid" >/dev/null 2>&1
out="$($BIN --json restore 8001 "$ts" --to 9108 --storage teststore --yes --tier cache 2>"$RUN/e8")"; rc=$?
[[ $rc == 0 ]] && jq -e '.tier == "offsite"' >/dev/null <<<"$out" && grep -q "no snapshot vmid=8001 ts=$ts in the cache tier .*; trying the offsite tier" "$RUN/e8" \
    && ok "--tier cache without the snapshot in the cache: restore reads it from offsite and says so" || bad "tier cache fallback: rc=$rc $out $(cat "$RUN/e8")"
out="$(PBO_REPO=cache $BIN restore 8001 "$ts" --to 9109 --storage teststore --yes 2>&1)"; rc=$?
[[ $rc == 65 ]] && grep -q "no snapshot vmid=8001 ts=$ts in the cache tier" <<<"$out" && ok "PBO_REPO=cache, no such snapshot: 65" || bad "PBO_REPO cache: rc=$rc $out"
# neither tier: offsite down, the cache without it: 65 (the cache answered), both causes named
away
out="$($BIN restore 8001 "$ts" --to 9110 --storage teststore --yes 2>&1)"; rc=$?
[[ $rc == 65 && -z "$(scratch)" ]] && grep -q 'the offsite tier .* could not be read: .*; no snapshot vmid=8001' <<<"$out" \
    && ok "offsite down and no snapshot in the cache: 65, both causes in the message" || bad "both fail: rc=$rc $out"
back

# --- test-restore --tier: the tier it reads, in the evidence ---------------
$BIN backup 8001 >/dev/null 2>&1
$BIN test-restore 8001 --tier cache >"$RUN/tr.out" 2>&1; rc=$?
[[ $rc == 0 ]] && [[ "$(jq -r '.repo.tier' <(tail -n 1 "$W/state/restore-tests.jsonl"))" == cache ]] && [[ -z "$(scratch)" ]] \
    && ok "test-restore --tier cache reads the cache tier and records it" || bad "test-restore tier cache: rc=$rc $(tail -3 "$RUN/tr.out")"
# --scheduled picks its guests from the tier it tests: offsite down, --tier cache still runs
away
n0="$(wc -l < "$W/state/restore-tests.jsonl")"
$BIN test-restore --scheduled --tier cache >"$RUN/trs.out" 2>&1; rc=$?
last="$(tail -n 1 "$W/state/restore-tests.jsonl")"
[[ $rc == 0 && "$(wc -l < "$W/state/restore-tests.jsonl")" == $((n0 + 1)) ]] \
    && jq -e '.vmid == "8001" and .ok == true and .trigger == "scheduled" and .repo.tier == "cache"' >/dev/null <<<"$last" && [[ -z "$(scratch)" ]] \
    && ok "test-restore --scheduled --tier cache, offsite unreachable: the candidates and the test come from the cache tier" \
    || bad "scheduled tier cache: rc=$rc $last $(tail -3 "$RUN/trs.out")"
out="$($BIN test-restore --scheduled 2>&1)"; rc=$?
[[ $rc == 69 ]] && grep -q 'test-restore --scheduled: the offsite tier .* is not readable' <<<"$out" \
    && ok "test-restore --scheduled, offsite unreachable: 69 naming the offsite tier" || bad "scheduled offsite down: rc=$rc $out"
back

# --- a scheduled test cut off by SIGTERM leaves no extraction directory ----
# Each scheduled test runs in a subshell; systemd's SIGTERM (the unit's time
# limit, a shutdown) reaches every process of the unit. pct restore stands
# still until the signal comes, with the archive already extracted.
mv "$RUN/bin/pct" "$RUN/bin/pct.mock"
printf '%s\n' '#!/bin/sh' \
    'if [ "$1" = restore ] && [ -n "${pct_hold:-}" ]; then : > "$pct_hold"; sleep 60; exit 1; fi' \
    'exec "$(dirname "$0")/pct.mock" "$@"' > "$RUN/bin/pct"
chmod 755 "$RUN/bin/pct"
rm -f "$RUN/held"
pct_hold="$RUN/held" setsid "$BIN" test-restore --scheduled >"$RUN/term.out" 2>&1 &
tpid=$!
for _ in $(seq 1 300); do [[ -e "$RUN/held" ]] && break; sleep 0.1; done
held="$(scratch)"
kill -TERM -- "-$tpid" 2>/dev/null
wait "$tpid"; rc=$?
[[ -e "$RUN/held" && "$held" == testrestore-* && $rc == 143 && -z "$(scratch)" ]] \
    && ok "test-restore --scheduled stopped by SIGTERM mid-test: 143, its testrestore-* directory is removed" \
    || bad "scheduled SIGTERM: rc=$rc held=$held left=$(scratch) $(tail -3 "$RUN/term.out")"
mv -f "$RUN/bin/pct.mock" "$RUN/bin/pct"

# --- fetch: a dry run removes nothing; the archive is named; doctor ---------
mkdir -p "$W/cache/fetch-8001"; : > "$W/cache/fetch-8001/earlier"
out="$($BIN --dry-run fetch 8001 "$ts" 2>&1)"; rc=$?
[[ $rc == 0 && -e "$W/cache/fetch-8001/earlier" ]] && grep -q 'replacing the archive fetched there before' <<<"$out" \
    && ok "--dry-run fetch leaves an earlier fetch in place" || bad "dry-run fetch: rc=$rc $(ls "$W/cache/fetch-8001") $out"
out="$($BIN fetch 8001 "$ts" 2>&1)"; rc=$?
[[ $rc == 0 && ! -e "$W/cache/fetch-8001/earlier" ]] && grep -q "in $W/cache/fetch-8001 stays in the cache until you remove it: rm -rf $W/cache/fetch-8001" <<<"$out" \
    && ok "fetch replaces the earlier one and says where its archive is and how to remove it" || bad "fetch text: rc=$rc $out"
out="$($BIN --json fetch 8001 "$ts" 2>/dev/null)"
jq -e --arg d "$W/cache/fetch-8001" '.dir == $d and .bytes > 0 and (.archive | startswith($d))' >/dev/null <<<"$out" \
    && ok "fetch JSON: dir and bytes" || bad "fetch json: $out"
out="$($BIN doctor 2>&1)"
! grep -q 'extracted archive' <<<"$out" && ok "doctor: a fresh fetch is no warning" || bad "doctor fresh: $(grep extracted <<<"$out")"
touch -d '2 days ago' "$W/cache/fetch-8001"; mkdir -p "$W/cache/restore-9999"; touch -d '2 days ago' "$W/cache/restore-9999"
out="$($BIN doctor 2>&1)"
grep -q "WARN  CACHE_DIR $W/cache holds 2 extracted archive directories older than a day (.*): fetch-8001 restore-9999" <<<"$out" \
    && ok "doctor warns about fetch-* and restore-* older than a day" || bad "doctor old: $(grep -i 'extracted\|CACHE_DIR' <<<"$out")"
rm -rf "$W/cache/fetch-8001" "$W/cache/restore-9999"
# a failed fetch leaves nothing
out="$($BIN fetch 8001 1999_01_01-00_00_00 2>&1)"; rc=$?
[[ $rc == 65 && -z "$(scratch)" ]] && grep -q 'no snapshot vmid=8001 ts=1999_01_01-00_00_00' <<<"$out" \
    && ok "a fetch of a snapshot that is not there: 65, no fetch directory" || bad "failed fetch: rc=$rc scratch=$(scratch) $out"

# --- --tier: a usage error for no tier, or one this setup does not have ----
$BIN restore 8001 "$ts" --to 9111 --tier nearline >/dev/null 2>&1; rc=$?
[[ $rc == 64 ]] && ok "--tier with an unknown value: 64" || bad "--tier bogus: rc=$rc"
cfg "OFFSITE_ENABLED=false"
out="$($BIN fetch 8001 "$ts" --tier offsite 2>&1)"; rc=$?
[[ $rc == 64 ]] && grep -q 'there is no offsite tier' <<<"$out" && ok "--tier offsite without an offsite tier: 64" || bad "--tier offsite disabled: rc=$rc $out"
out="$($BIN test-restore --scheduled --tier cache --x 2>&1)"; rc=$?
[[ $rc == 64 ]] && ok "test-restore --scheduled: only --tier is accepted" || bad "scheduled flags: rc=$rc $out"
cfg

[[ -n "${KEEP_RUN:-}" ]] || rm -rf "$RUN"
printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" == 0 ]]
