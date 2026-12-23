#!/usr/bin/env bash
export PBO_TESTING=1   # the test hooks count (lib/config_schema.sh CS_TEST_HOOKS)
export PBO_NO_NOTIFY=1   # tests must never reach a real ntfy server
# tests/alarms.sh: what pbo tells the operator when something goes wrong
# without them, against two REAL local restic repos (cache + offsite):
#  - the freshness alert (a dead man's switch on the host): verify --scheduled
#    and catalog refresh --alert-stale alert when a guest has no backup newer
#    than DOCTOR_MAX_AGE, once a day for the same guests;
#  - a run stopped by SIGTERM (a unit's time limit, systemctl stop) exits 143
#    with an error and an alert, never as a clean run;
#  - a restic prune that fails after its forget: exit 69, reclaim_failed in
#    the JSON result, restic's output in STATE_DIR/jobs;
#  - stop mode: a guest that ran before its backup and is down after it is an
#    error and an alert;
#  - prune --if-owner: owner, other node, no owner, a PRUNE_OWNER no node has
#    (78, and a doctor warning);
#  - the per-run logs of STATE_DIR/jobs older than JOB_LOG_DAYS are removed;
#  - doctor: the DR key export (never, current, changed since), the keepalive
#    and BatchMode options of an sftp offsite's ssh command;
#  - stopping a run: pbo.service's time limits, a job unit's KillMode and
#    TimeoutStopSec, run_stream's reader draining a writer after SIGTERM.
# Alerts go to a fake curl (ntfy.invalid); pbo runs as a copy of the entry
# point that sources tests/fixtures/run_dir_guard.sh: every path it resolves
# lies in run-alarms/ (it stops with 99 otherwise); pct, qm, vzdump, pvesh,
# pvesm, systemctl and ssh are mocks.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
ROOT="$PWD"
pass=0; fail=0
ok()   { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }
command -v restic >/dev/null 2>&1 || { echo "restic not installed, skipping alarm tests"; exit 77; }
command -v jq >/dev/null 2>&1 || { echo "jq not installed, skipping alarm tests"; exit 77; }
# no terminal on stdin, also when started by hand from one: pbo sends no alert
# for a command a person runs on a terminal (lib/notify.sh _notify_attended)
exec </dev/null

printf 'pbo: alarm tests\n'
RUN="$ROOT/run-alarms"; rm -rf "$RUN"
W="$RUN/w"
mkdir -p "$RUN"/{bin,tree,tmp,none,sysd,units,status} "$W"/{pve/lxc,pve/qemu-server,state,log,lock}
for m in systemctl pvesh pvesm pct qm vzdump ssh; do install -m 0755 "tests/mocks/$m" "$RUN/bin/"; done
export HOME="$RUN/none" PATH="$RUN/bin:$PATH" MOCK_LOG="$RUN/calls" MOCK_CONF_DIR="$W/pve/lxc" MOCK_SYSTEMCTL_DIR="$RUN/sysd" \
    TMPDIR="$RUN/tmp" TZ=UTC MOCK_SYSTEMCTL_ENABLED="" TEST_INIT_TTY=0 MOCK_STATUS_DIR="$RUN/status"
export PBO_PVE_TEMPLATE_DIR="$RUN/none/templates" RESTIC_ENV_FILE="$RUN/none/restic.env" NTFY_CREDS_FILE="$RUN/none/ntfy.env" \
    TEST_GUARD_CACHE_DEFAULT="$W/dcache" MOCK_SPOOL="$W/cache/spool" PBO_STOPMODE_WAIT=0
export PBO_TEST_FSTAB="$RUN/fstab" PBO_TEST_MOUNTINFO="$RUN/mountinfo"
printf '%s\n' '# test fstab' > "$RUN/fstab"
printf '%s\n' '21 1 0:20 / / rw,relatime - ext4 /dev/vda1 rw' > "$RUN/mountinfo"
: > "$MOCK_LOG"
members() {   # members <node...>: pmxcfs' member list, this node is pve1
    local n j='{}' i=1
    for n in "$@"; do j="$(jq -c --arg n "$n" --argjson i "$i" '. + {($n): {id: $i, online: 1, ip: ("192.0.2.1" + ($i | tostring))}}' <<<"$j")"; i=$((i+1)); done
    jq -cn --argjson nl "$j" --argjson c "$#" '{nodename: "pve1", version: 3, cluster: {name: "lab", version: 1, nodes: $c, quorate: 1}, nodelist: $nl}' > "$W/pve/.members"
}
members pve1
printf 'testpass\n' > "$W/pass"; chmod 600 "$W/pass"
printf 'arch: amd64\nhostname: ct8001\nrootfs: teststore:8001/vm-8001-disk-0.raw,size=1G\nunprivileged: 0\n' > "$W/pve/lxc/8001.conf"
printf 'dir: local\n\tpath /var/lib/vz\n' > "$W/storage.cfg"
: > "$W/vzdump.conf"; : > "$W/vzdump.lock"
# restic: the real one; `prune` fails while $RUN/prunefail exists (a network
# error or a full disk on the repo's side after the forget worked)
cat > "$RUN/bin/restic-wrap" <<EOF
#!/usr/bin/env bash
if [[ -e "$RUN/prunefail" ]]; then for a in "\$@"; do [[ "\$a" == prune ]] && { echo "Fatal: unable to save pack (mock)" >&2; exit 1; }; done; fi
exec restic "\$@"
EOF
chmod 0755 "$RUN/bin/restic-wrap"
# curl: an alert is one line of argv in curl.log, what it reads on stdin
# (a -K config: the heartbeat URL, a token) goes to curl.stdin
cat > "$RUN/bin/curl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$RUN/curl.log"
[[ " \$* " != *" -K - "* ]] || cat >> "$RUN/curl.stdin"
exit 0
EOF
chmod 0755 "$RUN/bin/curl"
alerts() { grep -c 'Title: pbo: FAILURE' "$RUN/curl.log" 2>/dev/null || true; }
noalerts() { : > "$RUN/curl.log"; : > "$RUN/curl.stdin"; }

if [[ "$(tail -n 1 pbo)" != 'main "$@"' ]]; then
    bad "the entry point no longer ends in main \"\$@\": the harness needs a new hook"
    printf '\n%d passed, %d failed\n' "$pass" "$fail"; exit 1
fi
{ sed '$d' pbo; printf '%s\n' 'source "$SELF_DIR/../../tests/fixtures/run_dir_guard.sh"'; tail -n 1 pbo; } > "$RUN/tree/pbo"
chmod 755 "$RUN/tree/pbo"; ln -s "$ROOT/lib" "$RUN/tree/lib"
# the same without main: its functions, for the doctor checks that need no run
{ sed '$d' pbo; printf '%s\n' 'source "$SELF_DIR/../../tests/fixtures/run_dir_guard.sh"'; } > "$RUN/tree/pbo-lib"
export TEST_RUN="$RUN"
BIN="$RUN/tree/pbo"
# A <args>: pbo with alerts on (all.sh and this suite set PBO_NO_NOTIFY=1)
A() { env -u PBO_NO_NOTIFY "$BIN" "$@"; }

CFG="$RUN/config"
cfg() {
    printf '%s\n' "CACHE_DIR=$W/cache" "LOG_DIR=$W/log" "STATE_DIR=$W/state" "LOCK_DIR=$W/lock" "RESTIC_PASSWORD_FILE=$W/pass" \
        "RESTIC_CACHE_DIR=$W/rcache" "RESTIC_BIN=$RUN/bin/restic-wrap" "LOCAL_REPO=true" "OFFSITE_ENABLED=true" \
        "RESTIC_CACHE_REPO=$W/cache/repo" "RESTIC_OFFSITE_REPO=$W/offsite" "RESTIC_RETRY_LOCK=2s" "KEEP_LOCAL=1" \
        "BACKUP_ORDER=8001" "STORAGE_BOX_SNAPSHOTS_CONFIRMED=true" "NOTIFY_PVE=false" "INGEST_PENDING_MIN=1" \
        "NTFY_URL=https://ntfy.invalid" "NTFY_TOPIC=alarms" \
        "PBO_PVE_LXC_DIR=$W/pve/lxc" "PBO_PVE_QEMU_DIR=$W/pve/qemu-server" "PBO_PVE_CFS_DIR=$W/pve" \
        "PVE_STORAGE_CFG=$W/storage.cfg" "PBO_PVE_STORAGE_CFG=$W/storage.cfg" "VZDUMP_CONF=$W/vzdump.conf" \
        "VZDUMP_LOCK=$W/vzdump.lock" "PBO_CATALOG=$W/state/catalog/index.json" "PVE_CATALOG_MOUNT_DIR=$RUN/none/mnt" \
        "PVE_SPOOL_DIR=$W/cache/spool" "PVE_STAGING_DIR=$W/cache/staging" \
        "PBO_PERMS_PARENTS_TOP=$RUN" "PBO_PERMS_CONFIG_DIR=$RUN" "PBO_SYSTEMD_DIR=$RUN/units" "$@" > "$CFG"
    chmod 600 "$CFG"
}
cfg; export PBO_CONFIG="$CFG"
R() { local repo="$1"; shift; RESTIC_PASSWORD_FILE="$W/pass" RESTIC_CACHE_DIR="$W/rcache" restic -r "$repo" "$@"; }
nsnap() { R "$1" snapshots --json 2>/dev/null | jq 'length' 2>/dev/null || echo x; }

mkdir -p "$W/cache"
$BIN init >"$RUN/init.out" 2>&1; rc=$?
[[ $rc == 0 && -f "$W/cache/repo/config" && -f "$W/offsite/config" ]] && ok "setup: init creates both repos" || { bad "setup: init rc=$rc $(tail -3 "$RUN/init.out")"; printf '\n%d passed, %d failed\n' "$pass" "$fail"; exit 1; }
$BIN backup 8001 >"$RUN/b1.out" 2>&1; rc=$?
[[ $rc == 0 && "$(nsnap "$W/offsite")" == 1 ]] && ok "setup: a first backup" || bad "setup: backup rc=$rc $(tail -3 "$RUN/b1.out")"

# --- the freshness alert ------------------------------------------------------
# DOCTOR_MAX_AGE=1: the snapshot is older than that a second later
cfg "DOCTOR_MAX_AGE=1"; sleep 2; noalerts
A verify --scheduled >"$RUN/v1.out" 2>&1; rc=$?
[[ "$(alerts)" == 1 ]] && grep -q 'no backup newer than 0h for guest(s) 8001 (0h)' "$RUN/curl.log" \
    && grep -q 'WARN.*verify: no backup newer than DOCTOR_MAX_AGE' "$RUN/v1.out" && [[ "$(cat "$W/state/freshness-alert" 2>/dev/null)" == "$(date +%F) 8001" ]] \
    && ok "verify --scheduled: a guest without a backup newer than DOCTOR_MAX_AGE is a warning and one alert" || bad "verify stale: rc=$rc $(cat "$RUN/curl.log") $(tail -5 "$RUN/v1.out")"
[[ $rc == 0 ]] && ok "... the verify itself still succeeds (its exit code is about the repos)" || bad "verify stale rc=$rc"
noalerts
A verify --scheduled >"$RUN/v2.out" 2>&1
[[ "$(alerts)" == 0 ]] && grep -q 'WARN.*verify: no backup newer than DOCTOR_MAX_AGE' "$RUN/v2.out" \
    && ok "... the same guests the same day: logged again, no second alert" || bad "verify stale twice: $(cat "$RUN/curl.log")"
A catalog refresh --alert-stale >"$RUN/c1.out" 2>&1; rc=$?
[[ $rc == 0 && "$(alerts)" == 0 ]] && grep -q 'WARN.*catalog: no backup newer than DOCTOR_MAX_AGE' "$RUN/c1.out" \
    && ok "catalog refresh --alert-stale: the same check from the index, the same day's alert is not repeated" || bad "catalog stale same day: rc=$rc $(cat "$RUN/curl.log") $(tail -3 "$RUN/c1.out")"
rm -f "$W/state/freshness-alert"; noalerts
A catalog refresh --alert-stale >"$RUN/c2.out" 2>&1; rc=$?
[[ $rc == 0 && "$(alerts)" == 1 ]] && grep -q 'no backup newer than 0h for guest(s) 8001' "$RUN/curl.log" \
    && ok "catalog refresh --alert-stale: a stale guest alerts (the 15-minute catalogue timer)" || bad "catalog stale: rc=$rc $(cat "$RUN/curl.log") $(tail -3 "$RUN/c2.out")"
noalerts
A catalog refresh >"$RUN/c3.out" 2>&1
[[ "$(alerts)" == 0 ]] && ! grep -q 'no backup newer' "$RUN/c3.out" && ok "catalog refresh without --alert-stale: no freshness check" || bad "catalog plain: $(cat "$RUN/curl.log")"
cfg "DOCTOR_MAX_AGE=1" "FRESHNESS_ALERT=false"; rm -f "$W/state/freshness-alert"; noalerts
A verify --scheduled >"$RUN/v3.out" 2>&1
[[ "$(alerts)" == 0 ]] && ! grep -q 'no backup newer' "$RUN/v3.out" && ok "FRESHNESS_ALERT=false: no freshness check" || bad "freshness off: $(cat "$RUN/curl.log")"
cfg "DOCTOR_MAX_AGE=1"; noalerts
A verify >"$RUN/v4.out" 2>&1
[[ "$(alerts)" == 0 ]] && ! grep -q 'no backup newer' "$RUN/v4.out" && ok "verify run by hand (no --scheduled): no freshness check" || bad "verify by hand: $(cat "$RUN/curl.log")"
# fresh again: the record goes, the next stale guest alerts at once
printf '%s 8001\n' "$(date +%F)" > "$W/state/freshness-alert"
cfg; noalerts
A verify --scheduled >"$RUN/v5.out" 2>&1
[[ "$(alerts)" == 0 && ! -e "$W/state/freshness-alert" ]] && ok "all guests fresh: no alert, the record of the last alert is removed" || bad "fresh: $(cat "$RUN/curl.log") $(ls "$W/state")"
# a guest in the backup set with no snapshot at all
printf 'arch: amd64\nhostname: ct8002\nrootfs: teststore:8002/vm-8002-disk-0.raw,size=1G\nunprivileged: 0\n' > "$W/pve/lxc/8002.conf"
cfg "BACKUP_ORDER=8001,8002"; noalerts
A verify --scheduled >"$RUN/v6.out" 2>&1
if [[ "$(alerts)" == 1 ]]; then
    grep -q 'guest(s) 8002 (no snapshot)' "$RUN/curl.log" && ok "a guest of the backup set without any snapshot alerts" || bad "no snapshot: $(cat "$RUN/curl.log")"
else
    # a new setup's grace period (_doctor_grace_r) may hold it back: then doctor says so
    grep -q 'not due yet\|grace' "$RUN/v6.out" && ok "a guest without any snapshot: within the grace period of a new setup" || bad "no snapshot: $(cat "$RUN/curl.log") $(tail -5 "$RUN/v6.out")"
fi
rm -f "$W/pve/lxc/8002.conf" "$W/state/freshness-alert"; cfg

# --- SIGTERM: a stopped run is an error and an alert, exit 143 -----------------
# run-schedule with a backup that hangs (PBO_SELF_BIN: the per-guest children)
cat > "$RUN/hang" <<'EOF'
#!/usr/bin/env bash
sleep 60
EOF
chmod 755 "$RUN/hang"
noalerts; : > "$W/log/pbo.log"
PBO_SELF_BIN="$RUN/hang" setsid env -u PBO_NO_NOTIFY "$BIN" run-schedule >"$RUN/t.out" 2>&1 &
tpid=$!
for _ in $(seq 1 50); do pgrep -f "$RUN/hang" >/dev/null && break; sleep 0.1; done
kill -TERM -- "-$tpid" 2>/dev/null
wait "$tpid"; rc=$?
[[ $rc == 143 ]] && grep -q 'ERROR.*stopped by SIGTERM' "$W/log/pbo.log" && [[ "$(alerts)" == 1 ]] \
    && ok "run-schedule stopped by SIGTERM (TimeoutStartSec, systemctl stop): exit 143, an error and one alert" \
    || bad "SIGTERM: rc=$rc alerts=$(alerts) $(tail -5 "$W/log/pbo.log")"
pkill -f "$RUN/hang" 2>/dev/null

# --- a restic prune that fails after its forget ----------------------------------
$BIN backup 8001 >"$RUN/b2.out" 2>&1 || bad "second backup: $(tail -3 "$RUN/b2.out")"
touch "$RUN/prunefail"; noalerts
out="$(A --json prune 2>"$RUN/p1.err")"; rc=$?
[[ $rc == 69 ]] && jq -e '.ok == false and (.reclaim_failed | index("cache")) and (.failed_tiers | index("cache"))' >/dev/null 2>&1 <<<"$out" \
    && ok "restic prune fails after its forget: exit 69, the tier in failed_tiers and reclaim_failed" || bad "prune fail: rc=$rc $out $(tail -5 "$RUN/p1.err")"
[[ "$(alerts)" == 1 ]] && grep -q 'restic prune failed on .*space of the forgotten snapshots was not reclaimed' "$RUN/curl.log" \
    && ok "... one alert that says the space was not reclaimed" || bad "prune fail alert: $(cat "$RUN/curl.log")"
pl="$(ls -t "$W/state/jobs"/prune-*.log 2>/dev/null | head -1)"
[[ -n "$pl" ]] && grep -q 'unable to save pack (mock)' "$pl" && grep -q "FAILED (see $pl)" "$RUN/p1.err" \
    && ok "... restic's own output is kept in STATE_DIR/jobs, the warning names the file" || bad "prune log: $pl $(tail -3 "$RUN/p1.err")"
rm -f "$RUN/prunefail"
$BIN backup 8001 >/dev/null 2>&1
out="$(A --json prune 2>/dev/null)"; rc=$?
[[ $rc == 0 ]] && jq -e '.ok == true and .reclaim_failed == []' >/dev/null 2>&1 <<<"$out" && ok "prune that works: exit 0, reclaim_failed empty" || bad "prune ok: rc=$rc $out"

# --- stop mode: the guest must run again ----------------------------------------
cfg "VZDUMP_MODE=stop"
echo running > "$RUN/status/8001"; noalerts; : > "$W/log/pbo.log"
MOCK_VZDUMP_LEAVE_STOPPED=8001 A backup 8001 >"$RUN/s1.out" 2>&1; rc=$?
grep -q 'ERROR.*backup 8001: the guest was running before its stop-mode backup and is not running now: start it (pct start 8001)' "$W/log/pbo.log" \
    && [[ "$(alerts)" == 1 ]] && ok "stop mode: a guest left down after its backup is an error and one alert" || bad "stop mode down: rc=$rc alerts=$(alerts) $(tail -5 "$RUN/s1.out")"
[[ $rc == 0 && "$(nsnap "$W/offsite")" -ge 1 ]] && ok "... the backup itself is kept (it worked)" || bad "stop mode down backup: rc=$rc"
echo running > "$RUN/status/8001"; noalerts
A backup 8001 >"$RUN/s2.out" 2>&1; rc=$?
[[ $rc == 0 && "$(alerts)" == 0 ]] && ! grep -q 'not running now' "$RUN/s2.out" && ok "stop mode: the guest runs again: nothing to say" || bad "stop mode up: rc=$rc $(cat "$RUN/curl.log")"
echo stopped > "$RUN/status/8001"; noalerts
A backup 8001 >"$RUN/s3.out" 2>&1; rc=$?
[[ $rc == 0 && "$(alerts)" == 0 ]] && ! grep -q 'not running now' "$RUN/s3.out" && ok "stop mode: a guest that was stopped before stays stopped: nothing to say" || bad "stop mode stopped: rc=$rc $(cat "$RUN/curl.log")"
cfg "VZDUMP_MODE=snapshot"; echo running > "$RUN/status/8001"; noalerts
MOCK_VZDUMP_LEAVE_STOPPED=8001 A backup 8001 >"$RUN/s4.out" 2>&1
[[ "$(alerts)" == 0 ]] && ! grep -q 'not running now' "$RUN/s4.out" && ok "snapshot mode: no check" || bad "snapshot mode: $(cat "$RUN/curl.log")"
rm -f "$RUN/status/8001"; cfg

# --- prune --if-owner --------------------------------------------------------------
members pve1 pve2
cfg "PRUNE_OWNER=pve2"
out="$($BIN --json prune --if-owner 2>/dev/null)"; rc=$?
[[ $rc == 0 ]] && jq -e '.status == "skipped" and .reason == "not_prune_owner"' >/dev/null 2>&1 <<<"$out" \
    && ok "prune --if-owner on a node that is not PRUNE_OWNER: skipped, exit 0" || bad "if-owner other: rc=$rc $out"
cfg "PRUNE_OWNER=pve1"
out="$($BIN --json prune --if-owner 2>/dev/null)"; rc=$?
[[ $rc == 0 ]] && jq -e '.ok == true and has("cache_deleted")' >/dev/null 2>&1 <<<"$out" && ok "prune --if-owner on PRUNE_OWNER: retention runs" || bad "if-owner owner: rc=$rc $out"
cfg
out="$($BIN --json prune --if-owner 2>/dev/null)"; rc=$?
[[ $rc == 0 ]] && jq -e '.ok == true' >/dev/null 2>&1 <<<"$out" && ok "prune --if-owner with PRUNE_OWNER empty: every node runs it" || bad "if-owner empty: rc=$rc $out"
cfg "PRUNE_OWNER=pve9"; noalerts
A prune --if-owner >"$RUN/o1.out" 2>&1; rc=$?
[[ $rc == 78 && "$(alerts)" == 1 ]] && grep -q 'PRUNE_OWNER=pve9 is not a node of this cluster (nodes: pve1 pve2): no node applies retention' "$RUN/o1.out" \
    && ok "PRUNE_OWNER that no node has: prune --if-owner fails with 78 and alerts (no node would prune)" || bad "if-owner unknown: rc=$rc $(cat "$RUN/o1.out")"
out="$($BIN doctor 2>&1)"
grep -q 'WARN  PRUNE_OWNER=pve9 is not a node of this cluster (nodes: pve1 pve2)' <<<"$out" && ok "doctor: PRUNE_OWNER that no node has is a WARN" || bad "doctor unknown owner: $(grep -i owner <<<"$out")"
cfg "PRUNE_OWNER=pve2"
out="$($BIN doctor 2>&1)"
grep -q 'OK  PRUNE_OWNER=pve2: that node applies retention' <<<"$out" && ok "doctor: PRUNE_OWNER another node: OK, says who prunes" || bad "doctor other owner: $(grep -i owner <<<"$out")"
members pve1; cfg

# --- the per-run logs of STATE_DIR/jobs -----------------------------------------------
mkdir -p "$W/state/jobs"
touch -d '100 days ago' "$W/state/jobs/backup-8001-old.log" "$W/state/jobs/prune-old.log"
touch -d '10 days ago' "$W/state/jobs/backup-8001-new.log"
touch -d '100 days ago' "$W/state/jobs/keep.json"
$BIN prune >/dev/null 2>&1
[[ ! -e "$W/state/jobs/backup-8001-old.log" && ! -e "$W/state/jobs/prune-old.log" && -e "$W/state/jobs/backup-8001-new.log" && -e "$W/state/jobs/keep.json" ]] \
    && ok "prune removes the run logs of STATE_DIR/jobs older than JOB_LOG_DAYS (90), keeps newer ones and other files" || bad "job logs: $(ls "$W/state/jobs")"
touch -d '100 days ago' "$W/state/jobs/backup-8001-old.log"
cfg "JOB_LOG_DAYS=0"; $BIN prune >/dev/null 2>&1
[[ -e "$W/state/jobs/backup-8001-old.log" ]] && ok "JOB_LOG_DAYS=0 keeps them all" || bad "job logs 0: $(ls "$W/state/jobs")"
cfg "JOB_LOG_DAYS=5"; $BIN --dry-run prune >/dev/null 2>&1
[[ -e "$W/state/jobs/backup-8001-new.log" ]] && ok "... a dry run removes none" || bad "job logs dry: $(ls "$W/state/jobs")"
$BIN prune >/dev/null 2>&1
[[ ! -e "$W/state/jobs/backup-8001-new.log" ]] && ok "... JOB_LOG_DAYS=5 removes a 10 days old one" || bad "job logs 5: $(ls "$W/state/jobs")"
cfg

# --- doctor: the DR key export ------------------------------------------------------
out="$($BIN doctor 2>&1)"
grep -q 'WARN  the DR key was never exported' <<<"$out" && ok "doctor: a DR key never exported is a WARN" || bad "doctor never exported: $(grep -i 'DR key' <<<"$out")"
mkdir -p "$RUN/export"; chmod 700 "$RUN/export"
$BIN key export --to "$RUN/export/dr.txt" >"$RUN/k1.out" 2>&1; rc=$?
if [[ $rc == 0 ]]; then
    jq -e --arg to "$RUN/export/dr.txt" '.to == $to and (.epoch | type == "number") and (.key_mtime | length > 0)' "$W/state/key-export.json" >/dev/null 2>&1 \
        && ! grep -q testpass "$W/state/key-export.json" \
        && ok "key export records when and where to in STATE_DIR/key-export.json (no secret in it)" || bad "export stamp: $(cat "$W/state/key-export.json" 2>&1)"
    out="$($BIN doctor 2>&1)"
    grep -q "OK  DR key exported .* (to $RUN/export/dr.txt)" <<<"$out" && ok "doctor: after an export, OK with when and where" || bad "doctor exported: $(grep -i 'DR key' <<<"$out")"
    touch -d '+1 minute' "$W/pass"
    out="$($BIN doctor 2>&1)"
    grep -q "WARN  the DR key file $W/pass changed after its last export" <<<"$out" && ok "doctor: the DR key file changed since (rotate-key): WARN, export again" || bad "doctor changed: $(grep -i 'DR key' <<<"$out")"
    $BIN --dry-run key export --to "$RUN/export/dr2.txt" >/dev/null 2>&1
    out="$($BIN doctor 2>&1)"
    grep -q "WARN  the DR key file $W/pass changed after its last export" <<<"$out" && ok "... a dry-run export records nothing" || bad "dry-run export recorded: $(cat "$W/state/key-export.json")"
else
    printf '  SKIP key export: it refused this run directory (%s)\n' "$(tail -1 "$RUN/k1.out")"
fi

# --- doctor: keepalive and BatchMode on the sftp offsite -------------------------------
# the check alone, from pbo's functions (no repo to reach); ssh -G is the mock:
# the real ssh with -F /dev/null, never this machine's ssh config
sk() {   # sk <sftp repo> <RESTIC_SFTP_COMMAND> → "<warn>|<line>"
    OFFSITE_ENABLED=true RESTIC_OFFSITE_REPO="$1" RESTIC_SFTP_COMMAND="$2" \
        bash -c 'source "$0"; _doctor_sftp_keepalive OK WARN; printf "%s|%s" "$DSK_WARN" "$DSK_LINE"' "$RUN/tree/pbo-lib" 2>&1
}
o="$(sk sftp:u1@backup.example:pbo 'ssh u1@backup.example -p 23 -i /root/.ssh/id_pbo -o StrictHostKeyChecking=yes -s sftp')"
[[ "$o" == "1|WARN  the sftp connection to the offsite repo has no keepalive (ServerAliveInterval)"*"Add -o ServerAliveInterval=30 -o ServerAliveCountMax=4 -o BatchMode=yes to RESTIC_SFTP_COMMAND" ]] \
    && ok "doctor: an sftp command without keepalive and BatchMode: WARN with the options to add" || bad "sftp none: $o"
o="$(sk sftp:u1@backup.example:pbo 'ssh u1@backup.example -p 23 -o ServerAliveInterval=30 -o ServerAliveCountMax=4 -o BatchMode=yes -s sftp')"
[[ "$o" == "0|OK  the sftp connection has keepalives and BatchMode" ]] && ok "doctor: an sftp command with both: OK" || bad "sftp both: $o"
o="$(sk sftp:u1@backup.example:pbo 'ssh -o serveraliveinterval=15 u1@backup.example -s sftp')"
[[ "$o" == "1|WARN  the sftp connection to the offsite repo has keepalives but no BatchMode"*"Add -o BatchMode=yes to"* ]] && ok "doctor: keepalive without BatchMode: WARN for BatchMode only" || bad "sftp keepalive only: $o"
o="$(sk sftp:u1@backup.example:pbo '')"
[[ "$o" == "1|WARN"*"(none is set and restic runs plain ssh: set one, or the options for this host in root's ~/.ssh/config)" ]] && ok "doctor: no RESTIC_SFTP_COMMAND: WARN, names root's ssh config too" || bad "sftp no command: $o"
o="$(sk "$W/offsite" '')"
[[ "$o" == "0|" ]] && ok "doctor: no sftp offsite: no line" || bad "no sftp: $o"
# the wizard's command line has both
o="$(bash -c 'source "$0"; _pbo_sftp_command u1 backup.example 23 /root/.ssh/id_pbo' "$RUN/tree/pbo-lib" 2>&1)"
[[ "$o" == *" -o ServerAliveInterval=30 -o ServerAliveCountMax=4 -o BatchMode=yes -s sftp" ]] && ok "the command pbo init writes has keepalives and BatchMode" || bad "wizard command: $o"
o="$(bash -c 'source "$0"; _pbo_sftp_command u1 backup.example 23 /root/.ssh/id_pbo "" -o ServerAliveInterval=10' "$RUN/tree/pbo-lib" 2>&1)"
[[ "$o" == *"-o ServerAliveInterval=10 -o ServerAliveCountMax=4 -o BatchMode=yes -s sftp" && "$o" != *ServerAliveInterval=30* ]] \
    && ok "... an option the operator set is kept, never doubled" || bad "wizard command extras: $o"

# --- stopping a run: the units' limits and what a stopped unit's processes do ---
# pbo.service keeps no start limit by default (a first upload can take days;
# 23h is an opt-in drop-in) and gives vzdump's cleanup time after SIGTERM
u="$(grep -E '^(TimeoutStartSec|TimeoutStopSec)=' systemd/pbo.service | tr '\n' ' ')"
[[ "$u" == "TimeoutStartSec=infinity TimeoutStopSec=10min " ]] && ok "pbo.service: TimeoutStartSec=infinity (as before), TimeoutStopSec=10min" || bad "pbo.service limits: $u"
# a job's transient unit: the whole control group gets SIGTERM, with
# TimeoutStopSec before SIGKILL (systemd-run records, starts nothing)
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\nexit 0\n' "$RUN/systemd-run.log" > "$RUN/bin/systemd-run"; chmod 0755 "$RUN/bin/systemd-run"
: > "$RUN/systemd-run.log"
JOB_RUNNER=systemd $BIN job start verify >"$RUN/js.out" 2>&1; rc=$?
o="$(cat "$RUN/systemd-run.log")"
[[ $rc == 0 && "$o" == *"--property=KillMode=control-group --property=TimeoutStopSec=10min "*"_job-run "* ]] \
    && ok "job start: the unit has KillMode=control-group and TimeoutStopSec=10min" || bad "job unit: rc=$rc $o $(tail -3 "$RUN/js.out")"
rm -f "$RUN/bin/systemd-run"
# run_stream's reader outlives SIGTERM to the whole group: a writer that
# answers SIGTERM with cleanup output (vzdump in stop mode starting the guest
# again) must not meet a broken pipe
cat > "$RUN/bin/cleanup-writer" <<'EOF'
#!/usr/bin/env bash
trap 'sleep 0.5; if echo "cleanup: guest started again"; then echo ok > "$1"; else echo epipe > "$1"; fi; exit 0' TERM
echo started
while :; do sleep 0.1; done
EOF
chmod 0755 "$RUN/bin/cleanup-writer"
: > "$RUN/rs.job"; rm -f "$RUN/rs.res"
setsid bash -c 'trap "exit 143" TERM; source "$0"; run_stream "$1" writer -- "$2" "$3"' \
    "$RUN/tree/pbo-lib" "$RUN/rs.job" "$RUN/bin/cleanup-writer" "$RUN/rs.res" >/dev/null 2>&1 &
pg=$!
for _ in $(seq 50); do grep -q started "$RUN/rs.job" && break; sleep 0.1; done
kill -TERM -- "-$pg" 2>/dev/null
for _ in $(seq 50); do [[ -s "$RUN/rs.res" ]] && break; sleep 0.1; done
wait "$pg" 2>/dev/null
[[ "$(cat "$RUN/rs.res" 2>/dev/null)" == ok ]] && grep -q 'cleanup: guest started again' "$RUN/rs.job" \
    && ok "run_stream: after SIGTERM to the group the reader still drains the writer's cleanup output" \
    || bad "run_stream reader under SIGTERM: res=$(cat "$RUN/rs.res" 2>/dev/null) job=$(cat "$RUN/rs.job")"

# an alert leaves the host: credentials in a repository URL are masked in it,
# as they are in the log line (also the first error kept for a run-schedule)
m="$(env -i PATH="$PATH" bash -c 'set -u; source lib/common.sh; notify_failure() { printf "%s|" "$1"; }
    PBO_ALERT_SKIP=0 PBO_ALERT_ONCE=0; _alert_error "failed: rest:https://u:s3cr3t@backup.example/r sftp:u1@backup.example:/x"
    PBO_ALERT_ONCE=1 PBO_ALERT_FIRST_ERROR=""; _alert_error "rest:https://u:s3cr3t@backup.example/"; printf "%s" "$PBO_ALERT_FIRST_ERROR"' 2>&1)"
[[ "$m" != *s3cr3t* && "$m" != *u1@* && "$m" == *'https://***@backup.example/r'*'https://***@backup.example/' ]] \
    && ok "an alert masks credentials in a repository URL" || bad "alert masking: $m"

rm -rf "$RUN"
printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
