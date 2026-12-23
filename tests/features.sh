#!/usr/bin/env bash
export PBO_TESTING=1   # the test hooks count (lib/config_schema.sh CS_TEST_HOOKS)
export PBO_NO_NOTIFY=1   # tests must never reach a real ntfy server
# tests/features.sh: the opt-in features that close gaps in what pbo watches
# and when it runs:
#   - restic bandwidth limits (RESTIC_LIMIT_UPLOAD/_DOWNLOAD, remote repos
#     only) and the backup window (BACKUP_WINDOW_END: run-schedule starts no
#     guest after it and reports the ones it left as deferred; with
#     BACKUP_WINDOW_START a run that starts outside the window starts none),
#     in stream and in batch mode
#   - guests no backup covers (an explicit BACKUP_ORDER that leaves a guest of
#     this node out): a doctor warning, "NOT COVERED" in `pbo guests`
#   - pbo-host-backup.timer (`pbo backup-host --queue`), only by name, and
#     doctor's age check of the newest host snapshot once it is enabled
#   - TR_CHECK: per-guest checks inside the booted restore-test copy
#   - VZDUMP_CHAIN_HOOK: an operator's vzdump hook run by pbo's hook in every
#     phase, for pbo's own runs and for other storages, refused when it is not
#     a root-owned file nobody else can write
# A REAL local restic repo; Proxmox (pct, qm, vzdump, pvesh, pvesm) and
# systemctl are mocks. pbo runs as a copy of the entry point that sources
# tests/fixtures/run_dir_guard.sh: it stops (99) before any command when a
# path it resolved lies outside run-features/.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
ROOT="$PWD"
pass=0; fail=0
ok()   { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }
command -v restic >/dev/null 2>&1 || { echo "restic not installed, skipping feature tests"; exit 77; }
command -v jq >/dev/null 2>&1 || { echo "jq not installed, skipping feature tests"; exit 77; }

printf 'pbo: feature tests (limits, window, coverage, host-backup timer, restore-test checks, chained hook)\n'
RUN="$ROOT/run-features"; rm -rf "$RUN"
mkdir -p "$RUN"/{bin,cache,state,log,lock,sysd,units,tree,pve,lxc,qemu,tmp,none,mnt,hostetc,hooks,dump,other}
chmod 0755 "$RUN" "$RUN/hooks"
for m in systemctl pvesh pvesm pct qm vzdump dpkg-query pveum; do install -m 0755 "tests/mocks/$m" "$RUN/bin/"; done
export PATH="$RUN/bin:$PATH" MOCK_LOG="$RUN/calls" MOCK_CONF_DIR="$RUN/lxc" MOCK_SYSTEMCTL_DIR="$RUN/sysd" TMPDIR="$RUN/tmp"
export MOCK_SYSTEMCTL_ENABLED=""   # only the units a test enables are enabled
export PBO_PVE_TEMPLATE_DIR="$RUN/none/templates" RESTIC_ENV_FILE="$RUN/none/restic.env" NTFY_CREDS_FILE="$RUN/none/ntfy.env"
: > "$MOCK_LOG"; chmod 0700 "$RUN/mnt"
printf '{"nodename":"pve1","version":1}\n' > "$RUN/pve/.members"
printf 'testpass\n' > "$RUN/pass"; chmod 600 "$RUN/pass"
printf 'iface eth0 inet dhcp\n' > "$RUN/hostetc/interfaces"
for id in 101 102 103 104; do
    printf 'arch: amd64\nhostname: g%s\nrootfs: teststore:vm-%s-disk-0.raw,size=1G\nunprivileged: 1\n' "$id" "$id" > "$RUN/lxc/$id.conf"
done
printf 'tags: pbo-skip\n' >> "$RUN/lxc/104.conf"

if [[ "$(tail -n 1 pbo)" != 'main "$@"' ]]; then
    bad "the entry point no longer ends in main \"\$@\": the harness needs a new hook"
    printf '\n%d passed, %d failed\n' "$pass" "$fail"; exit 1
fi
{ sed '$d' pbo; printf '%s\n' 'source "$SELF_DIR/../../tests/fixtures/run_dir_guard.sh"'; tail -n 1 pbo; } > "$RUN/tree/pbo"
chmod 755 "$RUN/tree/pbo"; ln -s "$ROOT/lib" "$RUN/tree/lib"
export TEST_RUN="$RUN"
BIN="$RUN/tree/pbo"
HOOK="$RUN/tree/lib/vzdump-hook"   # what pbo names as its hook from a checkout

CFG="$RUN/config"
cfg() {   # cfg <extra lines...>: the suite's config, every path in $RUN
    { cat <<EOF
CACHE_DIR=$RUN/cache
LOG_DIR=$RUN/log
STATE_DIR=$RUN/state
LOCK_DIR=$RUN/lock
RESTIC_PASSWORD_FILE=$RUN/pass
RESTIC_CACHE_DIR=$RUN/rcache
RESTIC_CACHE_REPO=$RUN/repo
LOCAL_REPO=true
OFFSITE_ENABLED=false
NTFY_URL=
NOTIFY_PVE=false
TR_STORAGE=teststore
TR_WAIT_TRIES=1
TR_WAIT_SLEEP=0
HOST_BACKUP_PATHS=$RUN/hostetc
PBO_PVE_LXC_DIR=$RUN/lxc
PBO_PVE_QEMU_DIR=$RUN/qemu
PBO_PVE_CFS_DIR=$RUN/pve
PVE_STORAGE_CFG=$RUN/storage.cfg
PBO_PVE_STORAGE_CFG=$RUN/storage.cfg
VZDUMP_CONF=$RUN/vzdump.conf
VZDUMP_LOCK=$RUN/vzdump.lock
PBO_CATALOG=$RUN/state/catalog/index.json
PVE_CATALOG_MOUNT_DIR=$RUN/mnt/restic
PBO_PERMS_PARENTS_TOP=$RUN
PBO_PERMS_CONFIG_DIR=$RUN
PBO_SYSTEMD_DIR=$RUN/units
EOF
      printf '%s\n' "$@"; } > "$CFG"; chmod 600 "$CFG"
}
export PBO_CONFIG="$CFG"
P()  { out="$("$BIN" "$@" 2>"$RUN/err")"; rc=$?; }
PJ() { out="$("$BIN" --json "$@" 2>"$RUN/err")"; rc=$?; }
finding() {   # finding <name> <level> <regex>: doctor --json ($out) has it
    if jq -e --arg l "$2" --arg r "$3" 'any(.findings[]; .level == $l and (.message | test($r)))' >/dev/null 2>&1 <<<"$out"; then ok "$1"
    else bad "$1: $(jq -c '[.findings[] | select(.level != "ok") | .message]' <<<"$out" 2>/dev/null | head -c 900) $(tail -2 "$RUN/err")"; fi
}
nofinding() { # nofinding <name> <regex>: no doctor line of any level matches
    if jq -e --arg r "$2" 'any(.findings[]; .message | test($r)) | not' >/dev/null 2>&1 <<<"$out"; then ok "$1"
    else bad "$1: $(jq -c --arg r "$2" '[.findings[] | select(.message | test($r)) | .message]' <<<"$out" 2>/dev/null | head -c 600)"; fi
}
snaps() { RESTIC_PASSWORD_FILE="$RUN/pass" RESTIC_CACHE_DIR="$RUN/rcache" restic --repo "$RUN/repo" snapshots --json --tag "vmid=$1" 2>/dev/null | jq length; }

cfg "BACKUP_ORDER=101,102"
P init
[[ $rc == 0 ]] && ok "harness: init with every path in the run directory" || bad "init: rc=$rc $(tail -3 "$RUN/err")"

# --- bandwidth limits ---------------------------------------------------------------------------
lim="$(env -i PATH="$PATH" bash -c 'set -u; source lib/restic.sh
    RESTIC_LIMIT_UPLOAD=500 RESTIC_LIMIT_DOWNLOAD=2000
    for r in sftp:u@backup.example:/srv/r rest:https://backup.example/r s3:s3.example/b /srv/repo local:/srv/repo; do
        _restic_opts "$r"; printf "%s=[%s]\n" "$r" "${RESTIC_OPTS[*]}"
    done
    RESTIC_LIMIT_UPLOAD=0 RESTIC_LIMIT_DOWNLOAD=0; _restic_opts sftp:u@backup.example:/srv/r; printf "off=[%s]\n" "${RESTIC_OPTS[*]}"' 2>&1)"
[[ "$lim" == *"sftp:u@backup.example:/srv/r=[--limit-upload 500 --limit-download 2000]"* && "$lim" == *"rest:https://backup.example/r=[--limit-upload 500 --limit-download 2000]"* \
   && "$lim" == *"s3:s3.example/b=[--limit-upload 500 --limit-download 2000]"* ]] \
    && ok "limits: a remote repo (sftp, rest, s3) gets --limit-upload/--limit-download in KiB/s" || bad "limits remote: $lim"
[[ "$lim" == *"/srv/repo=[]"* && "$lim" == *"local:/srv/repo=[]"* && "$lim" == *"off=[]"* ]] \
    && ok "limits: never on a local repo (the cache disk), and 0 means none" || bad "limits local/off: $lim"
P config set RESTIC_LIMIT_UPLOAD -5
[[ $rc != 0 ]] && ok "limits: a negative limit is refused by the schema" || bad "negative limit accepted: rc=$rc"

# --- the backup window ----------------------------------------------------------------------------
win="$(env -i PATH="$PATH" TZ=UTC bash -c 'set -u; source lib/schedule.sh
    t() { _window_deadline_r "$(date -d "$1" +%s)"; if [[ -n "$_WD_R" ]]; then date -u -d "@$_WD_R" "+%F %H:%M"; else echo none; fi; }
    BACKUP_WINDOW_END=07:00; t "2026-01-15 05:00"; t "2026-01-15 23:00"; t "2026-01-15 07:00"
    BACKUP_WINDOW_END=; t "2026-01-15 05:00"
    BACKUP_WINDOW_END=7:00; t "2026-01-15 05:00"' 2>&1 | paste -sd'|' -)"
[[ "$win" == "2026-01-15 07:00|2026-01-16 07:00|2026-01-16 07:00|none|none" ]] \
    && ok "window: the end is the first HH:MM after the run started (the same day, else the next); empty or not HH:MM: no window" || bad "window deadlines: $win"
# with a start bound: a start outside [START, END) is the deadline itself (closed at once)
win="$(env -i PATH="$PATH" TZ=UTC bash -c 'set -u; source lib/schedule.sh
    t() { _window_deadline_r "$(date -d "$1" +%s)"; printf "%s/%s\n" "$(date -u -d "@$_WD_R" "+%F %H:%M")" "$_WD_OUTSIDE"; }
    BACKUP_WINDOW_START=05:00 BACKUP_WINDOW_END=07:00; t "2026-01-15 08:30"; t "2026-01-15 05:30"; t "2026-01-15 04:59"
    BACKUP_WINDOW_START=22:00; t "2026-01-15 23:00"; t "2026-01-15 05:00"; t "2026-01-15 12:00"
    BACKUP_WINDOW_START=07:00; t "2026-01-15 12:00"' 2>&1 | paste -sd'|' -)"
[[ "$win" == "2026-01-15 08:30/1|2026-01-15 07:00/0|2026-01-15 04:59/1|2026-01-16 07:00/0|2026-01-15 07:00/0|2026-01-15 12:00/1|2026-01-16 07:00/0" ]] \
    && ok "window: with BACKUP_WINDOW_START a start outside the window (also wrapped past midnight) ends it at once; START equal to END: no start bound" || bad "window start bound: $win"
P config set BACKUP_WINDOW_END 25:00
[[ $rc != 0 ]] && ok "window: 25:00 is refused (clock type)" || bad "clock 25:00 accepted: rc=$rc"
# run-schedule starts each guest as `pbo backup --queue <id>` (PBO_SELF_BIN: a fake that logs it)
printf '#!/usr/bin/env bash\necho "$*" >> "%s"\nexit 0\n' "$RUN/self.calls" > "$RUN/bin/fakeself"; chmod 0755 "$RUN/bin/fakeself"
cfg "BACKUP_ORDER=101,102" "BACKUP_WINDOW_END=06:00"
: > "$RUN/self.calls"
out="$(PBO_SELF_BIN="$RUN/bin/fakeself" PBO_TEST_WINDOW_START="$(( $(date +%s) - 3*86400 ))" "$BIN" --json run-schedule 2>"$RUN/err")"; rc=$?
[[ $rc == 0 && ! -s "$RUN/self.calls" ]] && jq -e '.backups_deferred == 2 and .deferred_vmids == "101 102" and .backups_failed == 0' >/dev/null 2>&1 <<<"$out" \
    && ok "window: past BACKUP_WINDOW_END run-schedule starts no guest, reports both as deferred (a warning, exit 0)" || bad "window closed: rc=$rc $out $(cat "$RUN/self.calls") $(tail -2 "$RUN/err")"
grep -q 'deferred by the backup window (BACKUP_WINDOW_END=06:00): 101 102' "$RUN/err" && ok "window: the log names the deferred guests" || bad "window log: $(tail -3 "$RUN/err")"
grep -q '^pbo_run_schedule_last_deferred 2$' "$RUN/state/pbo.prom" 2>/dev/null && ok "window: metric pbo_run_schedule_last_deferred" || bad "window metric: $(grep -i defer "$RUN/state/pbo.prom" 2>&1)"
: > "$RUN/self.calls"
out="$(PBO_SELF_BIN="$RUN/bin/fakeself" "$BIN" --json run-schedule 2>"$RUN/err")"; rc=$?
[[ $rc == 0 && "$(cat "$RUN/self.calls")" == $'backup --queue 101\nbackup --queue 102' ]] && jq -e '.backups_deferred == 0' >/dev/null 2>&1 <<<"$out" \
    && ok "window: a run that starts inside the window backs up every guest" || bad "window open: rc=$rc $out $(cat "$RUN/self.calls")"
cfg "BACKUP_ORDER=101,102"
: > "$RUN/self.calls"
out="$(PBO_SELF_BIN="$RUN/bin/fakeself" PBO_TEST_WINDOW_START=1 "$BIN" --json run-schedule 2>"$RUN/err")"; rc=$?
[[ $rc == 0 && "$(wc -l < "$RUN/self.calls")" == 2 ]] && ok "window: without BACKUP_WINDOW_END (the default) nothing is deferred" || bad "no window: rc=$rc $(cat "$RUN/self.calls")"
# BACKUP_WINDOW_START: a run at 08:30 (a timer catching up, a manual run) with the window 05:00-07:00 starts nothing
cfg "BACKUP_ORDER=101,102" "BACKUP_WINDOW_START=05:00" "BACKUP_WINDOW_END=07:00"
: > "$RUN/self.calls"
out="$(PBO_SELF_BIN="$RUN/bin/fakeself" PBO_TEST_WINDOW_START="$(date -d "$(date -d '3 days ago' +%F) 08:30" +%s)" "$BIN" --json run-schedule 2>"$RUN/err")"; rc=$?
[[ $rc == 0 && ! -s "$RUN/self.calls" ]] && jq -e '.backups_deferred == 2 and .deferred_vmids == "101 102" and .backups_failed == 0' >/dev/null 2>&1 <<<"$out" \
    && grep -q 'outside the backup window 05:00-07:00' "$RUN/err" \
    && ok "window: a run that starts at 08:30, outside 05:00-07:00, starts no guest and defers both (exit 0)" || bad "window start 08:30: rc=$rc $out $(cat "$RUN/self.calls") $(tail -3 "$RUN/err")"
# ... and one at 23:00 inside 22:00-07:00 has its window until 07:00 the next morning
cfg "BACKUP_ORDER=101,102" "BACKUP_WINDOW_START=22:00" "BACKUP_WINDOW_END=07:00"
: > "$RUN/self.calls"
d0="$(date -d tomorrow +%F)"
out="$(PBO_SELF_BIN="$RUN/bin/fakeself" PBO_TEST_WINDOW_START="$(date -d "$d0 23:00" +%s)" "$BIN" --json run-schedule 2>"$RUN/err")"; rc=$?
[[ $rc == 0 && "$(cat "$RUN/self.calls")" == $'backup --queue 101\nbackup --queue 102' ]] && jq -e '.backups_deferred == 0' >/dev/null 2>&1 <<<"$out" \
    && grep -q "backup window until $(date -d "$d0 + 1 day" +%F) 07:00" "$RUN/err" \
    && ok "window: a run that starts at 23:00 inside 22:00-07:00 runs every guest, its window until 07:00 the next day" || bad "window start 23:00: rc=$rc $out $(cat "$RUN/self.calls") $(grep -i window "$RUN/err")"
# batch mode has its own loop (lib/restic.sh rdo_run_batch phase 1): small guests, so the dumps fit and it runs
sed -i 's/size=1G/size=1M/' "$RUN/lxc/101.conf" "$RUN/lxc/102.conf"
cfg "BACKUP_ORDER=101,102" "BACKUP_MODE=batch" "BACKUP_WINDOW_END=06:00"
n1="$(snaps 101)"; n2="$(snaps 102)"
out="$(PBO_TEST_WINDOW_START="$(( $(date +%s) - 3*86400 ))" "$BIN" --json run-schedule 2>"$RUN/err")"; rc=$?
[[ $rc == 0 && "$(snaps 101)" == "$n1" && "$(snaps 102)" == "$n2" ]] && grep -q 'batch: PHASE 1' "$RUN/err" \
    && jq -e '.mode == "batch" and .backups_deferred == 2 and .deferred_vmids == "101 102" and .backups_failed == 0' >/dev/null 2>&1 <<<"$out" \
    && grep -q 'batch: 2 deferred by the backup window (BACKUP_WINDOW_END=06:00): 101 102' "$RUN/err" \
    && ok "window, batch: past BACKUP_WINDOW_END no guest is dumped, both deferred (not failed), exit 0" || bad "window batch closed: rc=$rc $out $(tail -3 "$RUN/err")"
cfg "BACKUP_ORDER=101,102" "BACKUP_MODE=batch" "BACKUP_WINDOW_END=06:00"
n1="$(snaps 101)"; n2="$(snaps 102)"
out="$("$BIN" --json run-schedule 2>"$RUN/err")"; rc=$?
[[ $rc == 0 && "$(snaps 101)" == $((n1+1)) && "$(snaps 102)" == $((n2+1)) ]] && grep -q "batch: PHASE 1" "$RUN/err" \
    && jq -e '.mode == "batch" and .backups_ok == 2 and .backups_deferred == 0' >/dev/null 2>&1 <<<"$out" \
    && ok "window, batch: inside the window both guests are dumped and uploaded" || bad "window batch open: rc=$rc $out $(tail -3 "$RUN/err")"
sed -i 's/size=1M/size=1G/' "$RUN/lxc/101.conf" "$RUN/lxc/102.conf"
cfg "BACKUP_ORDER=101,102"

# --- guests no backup covers ------------------------------------------------------------------------
# the cluster view: 101-104 on this node; BACKUP_ORDER names 101 and 102, 104 is tagged pbo-skip
printf '[%s]\n' "$(for id in 101 102 103 104; do printf '{"vmid":%s,"node":"pve1","type":"lxc"%s},' "$id" "$( [[ $id == 104 ]] && printf ',"tags":"pbo-skip"')"; done | sed 's/,$//')" > "$RUN/resources.json"
export MOCK_PVESH_JSON="$RUN/resources.json"
P backup 101; P backup 102
PJ doctor
finding "coverage: doctor warns about a guest of this node outside BACKUP_ORDER" warn "guest\\(s\\) 103 NOT COVERED"
nofinding "coverage: ... not about the guest tagged pbo-skip" "104 NOT COVERED|103 104 NOT COVERED"
PJ guests
jq -e '(.guests[] | select(.vmid == "103") | .covered == false and .in_backup_set == false and .stale == false)
       and (.guests[] | select(.vmid == "101") | .covered == true) and ([.guests[].vmid] | index("104") == null)' >/dev/null 2>&1 <<<"$out" \
    && ok "coverage: pbo guests lists 103 as covered:false (not stale), 101 covered, the skipped 104 not at all" || bad "guests json: $(head -c 800 <<<"$out")"
P guests
grep -qE '^103 .*NOT COVERED' <<<"$out" && grep -q '103 NOT COVERED' "$RUN/err" && ok "coverage: the table says NOT COVERED and a warning names it" || bad "guests table: $out $(cat "$RUN/err")"
: > "$RUN/self.calls"
out="$(PBO_SELF_BIN="$RUN/bin/fakeself" "$BIN" --json run-schedule 2>"$RUN/err")"; rc=$?
[[ $rc == 0 ]] && grep -q 'guest(s) 103 NOT COVERED' "$RUN/err" && grep -q '^pbo_guests_not_covered 1$' "$RUN/state/pbo.prom" \
    && ok "coverage: run-schedule logs it (exit 0) and the metric pbo_guests_not_covered is 1" || bad "run-schedule coverage: rc=$rc $(tail -3 "$RUN/err") $(grep not_covered "$RUN/state/pbo.prom")"
cfg "BACKUP_ORDER=auto"
PJ doctor
nofinding "coverage: BACKUP_ORDER=auto covers every guest" "NOT COVERED"
unset MOCK_PVESH_JSON
cfg "BACKUP_ORDER=101,102"

# --- pbo-host-backup.timer and doctor's host-backup check ---------------------------------------------
P backup-host --bogus
[[ $rc == 64 ]] && ok "backup-host: an unknown argument is a usage error (64)" || bad "backup-host --bogus: rc=$rc"
PJ doctor
finding "host backup: not scheduled, no snapshot: an OK line that says how to schedule it" ok "host backup: none yet, by hand only"
P timers enable default
[[ $rc == 0 && ! -e "$RUN/sysd/pbo-host-backup.timer.enabled" ]] && ok "host backup: 'timers enable default' leaves pbo-host-backup.timer off" || bad "default set: rc=$rc $(ls "$RUN/sysd")"
P timers enable host-backup
[[ $rc == 0 && -e "$RUN/sysd/pbo-host-backup.timer.enabled" ]] && ok "host backup: 'timers enable host-backup' enables pbo-host-backup.timer" || bad "enable host-backup: rc=$rc $(tail -2 "$RUN/err")"
PJ doctor
finding "host backup: enabled without a snapshot: a warning" warn "pbo-host-backup.timer is enabled, but there is no host snapshot"
P backup-host --queue
[[ $rc == 0 ]] && ok "host backup: backup-host --queue (what the timer runs) succeeds" || bad "backup-host --queue: rc=$rc $(tail -3 "$RUN/err")"
PJ doctor
finding "host backup: a fresh host snapshot: OK" ok "host backup: newest host snapshot .* old \\(pbo-host-backup.timer\\)"
cfg "BACKUP_ORDER=101,102" "HOST_BACKUP_MAX_AGE=1"
sleep 2
PJ doctor
finding "host backup: older than HOST_BACKUP_MAX_AGE: a warning" warn "newest host snapshot .* HOST_BACKUP_MAX_AGE"
grep -q '^ExecStart=.* backup-host --queue$' systemd/pbo-host-backup.service && grep -q '^OnCalendar=' systemd/pbo-host-backup.timer \
    && ok "host backup: the unit runs backup-host --queue on a calendar" || bad "host backup units"
P timers disable host-backup
cfg "BACKUP_ORDER=101,102"

# --- TR_CHECK: checks inside the restore-test copy ----------------------------------------------------------
# the guest's /proc/net/tcp: port 22 (0x0016) listens, port 80 (0x0050) is only connected
printf '  sl  local_address rem_address   st\n   0: 00000000:0016 00000000:0000 0A\n   1: 0100007F:0050 0100007F:9C40 01\n' > "$RUN/guest-tcp"
export MOCK_GUEST_TCP="$RUN/guest-tcp" MOCK_GUEST_UNITS="db.service" MOCK_GUEST_EXEC_OK="/usr/local/bin/probe"
rec() { jq -cR 'fromjson? // empty' "$RUN/state/restore-tests.jsonl" | tail -n 1; }
cfg "BACKUP_ORDER=101,102" 'TR_CHECK="101=port:22 101=unit:db.service 101=exec:/usr/local/bin/probe"'
P test-restore 101
r="$(rec)"
[[ $rc == 0 ]] && jq -e '.ok and ([.stages[].name] == ["fetch","restore","isolate","start","respond","check","cleanup"])
    and ([.checks[] | select(.ok) | .check] == ["port:22","unit:db.service","exec:/usr/local/bin/probe"])' >/dev/null 2>&1 <<<"$r" \
    && ok "checks: port, unit and exec pass; stage check between respond and cleanup; results in the record" || bad "checks pass: rc=$rc $r $(tail -3 "$RUN/err")"
grep -q 'checks: ' "$RUN/state/restore-report.txt" && ok "checks: the text report lists them" || bad "checks report: $(cat "$RUN/state/restore-report.txt")"
cfg "BACKUP_ORDER=101,102" 'TR_CHECK="101=port:80 101=unit:web.service"'
P test-restore 101
r="$(rec)"
[[ $rc != 0 ]] && jq -e '(.ok | not) and .failed_stage == "check" and .cleanup_ok
    and (.checks | map({(.check): .ok}) | add) == {"port:80": false, "unit:web.service": false}
    and (.checks[0].detail | test("nothing listens on TCP port 80"))' >/dev/null 2>&1 <<<"$r" \
    && ok "checks: a port that is not LISTEN and an inactive unit fail the test at stage check, the copy still cleaned up" || bad "checks fail: rc=$rc $r"
grep -q "step 'check' for vmid 101" "$RUN/err" && ok "checks: the error (and so the alert) names the step" || bad "checks error: $(tail -2 "$RUN/err")"
# a check that hangs in a container is cut off after TR_CHECK_TIMEOUT and reads as a timeout
cfg "BACKUP_ORDER=101,102" 'TR_CHECK="101=exec:/usr/local/bin/dbcheck"' "TR_CHECK_TIMEOUT=1"
t0="$(date +%s)"
MOCK_GUEST_EXEC_HANG=/usr/local/bin/dbcheck P test-restore 101
t1="$(date +%s)"
r="$(rec)"
[[ $rc != 0 ]] && (( t1 - t0 < 60 )) && jq -e '(.ok | not) and .failed_stage == "check" and .cleanup_ok
    and (.checks[0].detail | test("dbcheck timed out after 1s"))' >/dev/null 2>&1 <<<"$r" \
    && ok "checks: a hanging exec check is stopped after TR_CHECK_TIMEOUT, fails as timed out, the copy cleaned up" || bad "checks timeout: rc=$rc $((t1-t0))s $r $(tail -2 "$RUN/err")"
PJ doctor
finding "checks: doctor reports the failed test at check" fail "restore test of vmid 101 FAILED at check"
cfg "BACKUP_ORDER=101,102" 'TR_CHECK="101=port:99999 102=ping:1"'
PJ doctor
finding "checks: doctor warns about entries that are no check" warn "TR_CHECK.*101=port:99999.*102=ping:1"
# an entry that is no check fails the test without any part of it being run:
# a port goes through bash arithmetic, where EUID[$(...)] would run a command
cfg "BACKUP_ORDER=101,102" "TR_CHECK='101=port:1+EUID[\$(:>$RUN/pwned)]'"
rm -f "$RUN/pwned"
P test-restore 101
r="$(rec)"
[[ $rc != 0 && ! -e "$RUN/pwned" ]] && jq -e '(.ok | not) and .failed_stage == "check" and (.checks[0].detail | test("is not a check"))' >/dev/null 2>&1 <<<"$r" \
    && ok "checks: an entry that is no check fails at check and nothing in it runs" || bad "checks injection: rc=$rc pwned=$([[ -e "$RUN/pwned" ]] && echo yes || echo no) $r"
cfg "BACKUP_ORDER=101,102"
P test-restore 102
r="$(rec)"
[[ $rc == 0 ]] && jq -e '([.stages[].name] | index("check")) == null and (.checks // [] | length) == 0' >/dev/null 2>&1 <<<"$r" \
    && ok "checks: without TR_CHECK (the default) no stage check" || bad "no checks: rc=$rc $r"
unset MOCK_GUEST_TCP MOCK_GUEST_UNITS MOCK_GUEST_EXEC_OK

# --- VZDUMP_CHAIN_HOOK ------------------------------------------------------------------------------------
hk="$RUN/hooks/site-hook"
mkhook() {   # mkhook: a hook that logs "<phase> <mode> <vmid> STOREID=<..> TARGET=<set|->" and fails where told
    printf '%s\n' '#!/bin/sh' \
        "echo \"\$1 \${2:-} \${3:-} STOREID=\${STOREID:-} TARGET=\${TARGET:+set}\" >> $RUN/chain.log" \
        "[ -e $RUN/chain.fail ] && [ \"\$1\" = \"\$(cat $RUN/chain.fail)\" ] && exit 7" \
        'exit 0' > "$hk"
    chmod 0755 "$hk"
}
mkhook
phases() { cut -d' ' -f1 "$RUN/chain.log" | paste -sd' ' -; }
export PBO_HOOK_BIN="$BIN" MOCK_VZDUMP_HOOK_ENV="PBO_CONFIG PBO_HOOK_BIN PBO_PVE_STORAGE_CFG PBO_NO_NOTIFY MOCK_CONF_DIR MOCK_LOG TEST_RUN TMPDIR RESTIC_ENV_FILE NTFY_CREDS_FILE PBO_PVE_TEMPLATE_DIR"
printf 'dir: local\n\tpath %s\n\tcontent backup\n' "$RUN/other" > "$RUN/storage.cfg"
# pbo's own backup: vzdump gets --script <pbo's hook>, which runs the chained hook in every phase
cfg "BACKUP_ORDER=101,102" "VZDUMP_CHAIN_HOOK=$hk"
: > "$RUN/chain.log"; : > "$MOCK_LOG"; n0="$(snaps 101)"
P backup 101
[[ $rc == 0 && "$(snaps 101)" == $((n0+1)) ]] && grep -qxF "vzdump --script $HOOK" "$MOCK_LOG" \
    && ok "chain: pbo's own backup passes --script <pbo's hook> to vzdump and succeeds" || bad "chain own run: rc=$rc $(grep vzdump "$MOCK_LOG") $(tail -3 "$RUN/err")"
[[ "$(phases)" == "job-init job-start backup-start pre-stop pre-restart post-restart backup-end log-end job-end" ]] \
    && grep -q '^backup-start snapshot 101 STOREID= TARGET=set$' "$RUN/chain.log" \
    && ok "chain: the chained hook saw every phase, with mode, vmid and vzdump's TARGET" || bad "chain own phases: $(cat "$RUN/chain.log")"
# another storage, as a PVE job writes it: pbo's hook (vzdump.conf's script:) runs only the chain
: > "$RUN/chain.log"
MOCK_SPOOL="$RUN/other" MOCK_VZDUMP_HOOK=1 MOCK_VZDUMP_SCRIPT="$HOOK" vzdump 102 --storage local --compress zstd --mode snapshot >"$RUN/v.out" 2>&1; rc=$?
[[ $rc == 0 && "$(phases)" == "job-init job-start backup-start pre-stop pre-restart post-restart backup-end log-end job-end" ]] \
    && grep -q '^backup-end snapshot 102 STOREID=local TARGET=set$' "$RUN/chain.log" \
    && ok "chain: a backup to another storage runs the chained hook in every phase (STOREID passed on)" || bad "chain foreign: rc=$rc $(cat "$RUN/chain.log") $(tail -3 "$RUN/v.out")"
# its exit status counts as vzdump counts a hook's
: > "$RUN/chain.log"; echo backup-start > "$RUN/chain.fail"
MOCK_SPOOL="$RUN/other" MOCK_VZDUMP_HOOK=1 MOCK_VZDUMP_SCRIPT="$HOOK" vzdump 102 --storage local --compress zstd --mode snapshot >"$RUN/v.out" 2>&1; rc=$?
[[ $rc != 0 ]] && grep -q '^backup-abort ' "$RUN/chain.log" && ! grep -q '^backup-end ' "$RUN/chain.log" \
    && ok "chain: the chained hook failing at backup-start fails the guest (backup-abort, vzdump exit 1)" || bad "chain fail foreign: rc=$rc $(phases)"
: > "$RUN/chain.log"; n0="$(snaps 101)"
P backup 101
[[ $rc != 0 && "$(snaps 101)" == "$n0" ]] && grep -q "^backup-abort snapshot 101 " "$RUN/chain.log" && ok "chain: ... and fails pbo's own backup of the guest (no snapshot)" || bad "chain fail own: rc=$rc $(tail -2 "$RUN/err")"
echo job-end > "$RUN/chain.fail"
MOCK_SPOOL="$RUN/other" MOCK_VZDUMP_HOOK=1 MOCK_VZDUMP_SCRIPT="$HOOK" vzdump 102 --storage local --compress zstd --mode snapshot >"$RUN/v.out" 2>&1; rc=$?
[[ $rc != 0 ]] && grep -q 'hook job-end failed' "$RUN/v.out" && ok "chain: failing at job-end fails the job" || bad "chain job-end: rc=$rc"
rm -f "$RUN/chain.fail"
# without VZDUMP_CHAIN_HOOK another storage never starts pbo (as before)
cfg "BACKUP_ORDER=101,102"
: > "$RUN/chain.log"; : > "$MOCK_LOG"
MOCK_SPOOL="$RUN/other" MOCK_VZDUMP_HOOK=1 MOCK_VZDUMP_SCRIPT="$HOOK" vzdump 102 --storage local --compress zstd --mode snapshot >"$RUN/v.out" 2>&1; rc=$?
[[ $rc == 0 && ! -s "$RUN/chain.log" ]] && ok "chain: unset (the default), nothing runs it" || bad "chain unset: rc=$rc $(cat "$RUN/chain.log")"
P backup 101
[[ $rc == 0 ]] && ! grep -q 'vzdump --script' "$MOCK_LOG" && ok "chain: unset, pbo's own vzdump gets no --script" || bad "chain unset own: rc=$rc $(grep vzdump "$MOCK_LOG")"
# refusals: what is not a root-owned program nobody else can write never runs
refused() {   # refused <name> <VZDUMP_CHAIN_HOOK value> <why regex>
    cfg "BACKUP_ORDER=101,102" "VZDUMP_CHAIN_HOOK=$2"
    : > "$RUN/chain.log"; : > "$MOCK_LOG"
    P backup 101
    if [[ $rc != 0 ]] && grep -qE "VZDUMP_CHAIN_HOOK refused: .*$3" "$RUN/err" && ! grep -q '^vzdump' "$MOCK_LOG" && [[ ! -s "$RUN/chain.log" ]]; then
        PJ doctor
        if jq -e --arg r "VZDUMP_CHAIN_HOOK refused: .*$3" 'any(.findings[]; .level == "fail" and (.message | test($r)))' >/dev/null 2>&1 <<<"$out"; then
            ok "chain refused, $1: the guest fails before vzdump runs, doctor FAIL"
        else bad "chain refused, $1: no doctor FAIL: $(jq -c '[.findings[] | select(.level != "ok") | .message]' <<<"$out" | head -c 600)"; fi
    else bad "chain refused, $1: rc=$rc $(tail -2 "$RUN/err") $(cat "$MOCK_LOG")"; fi
}
chmod 0775 "$hk"; refused "group-writable file" "$hk" "writable by group or others"; chmod 0755 "$hk"
chmod 0644 "$hk"; refused "not executable" "$hk" "not executable"; chmod 0755 "$hk"
mkdir -p "$RUN/hooks/open"; cp "$hk" "$RUN/hooks/open/h"; chmod 0777 "$RUN/hooks/open"
refused "in a world-writable directory" "$RUN/hooks/open/h" "the directory .*/hooks/open is writable by group or others"
chmod 0755 "$RUN/hooks/open"
refused "a command line" "\"$hk --flag\"" "not an absolute path"
refused "missing" "$RUN/hooks/nope" "does not exist"
refused "pbo's own hook" "$HOOK" "own vzdump hook"
ln -s "$RUN/hooks/open/h" "$RUN/hooks/link"; chmod 0777 "$RUN/hooks/open"
refused "a symlink to a file in a writable directory" "$RUN/hooks/link" "the directory .*/hooks/open is writable"
chmod 0755 "$RUN/hooks/open"
cfg "BACKUP_ORDER=101,102" "VZDUMP_CHAIN_HOOK=$hk"
PJ doctor
finding "chain: doctor OK names the chained hook" ok "chained vzdump hook $hk"
unset PBO_HOOK_BIN MOCK_VZDUMP_HOOK_ENV

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" == 0 ]]
