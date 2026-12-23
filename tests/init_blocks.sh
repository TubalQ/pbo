#!/usr/bin/env bash
export PBO_TESTING=1   # the test hooks count (lib/config_schema.sh CS_TEST_HOOKS)
export PBO_NO_NOTIFY=1   # tests must never reach a real ntfy server
# tests/init_blocks.sh: the pieces `pbo init` (0.7) is built from.
#  - CACHE_DIR is no longer made on every start (ensure_dirs): a command that
#    does not write below it (status, version, config, timers, doctor,
#    preflight, a dry run) leaves a missing one missing; doctor names it (the
#    default: 'pbo init'; one the config sets: a disk not mounted?); prune and
#    verify say why the cache repo is not there; init and backup make it with
#    the permission table's mode (audit-logged), init with LOCAL_REPO=false
#    does not; a CACHE_DIR that cannot be made stops the command (73) with the
#    commands that fix it;
#  - the completion stamp (_init_mark_completed: atomic, 0644, nothing in a
#    dry run, never through a symlink) and doctor's grace period: without the
#    stamp "guest N has NO snapshot" is a FAIL as in 0.6; with it a WARN "not
#    backed up yet (next run: <time>)" until pbo.timer's first scheduled run
#    after the stamp plus 12 h (with and without systemd-analyze), a FAIL
#    after; pbo.timer not enabled is said; in integrated mode a fixed window
#    (DOCTOR_MAX_AGE after the setup), said so; a stamp that is not a number
#    or lies in the future counts as none, and so does a symlink to a valid
#    stamp; "no verify / restore test yet" name the next run or the command
#    that enables the timer; the next run of a weekday calendar in a zone
#    at +0 named GMT (no "(in UTC)" line from systemd-analyze);
#  - `pbo _post-install`: on a host without a config (an empty run
#    directory) the unconfigured status block and exit 0; the config check,
#    the permission pass and timers apply skipped, each with its note (no
#    doctor or timers apply runs: an apply on the defaults would remove the
#    drop-ins of a node whose schedule is in the cluster-shared file while
#    pmxcfs is not mounted); nothing created in CACHE_DIR, no timer enabled;
#    --quiet prints only the status block; --json one object; on a
#    configured host the config check, the permission pass, the schedule
#    drop-ins when a config exists, "Next: pbo doctor" and the timers that
#    run; with only the cluster-shared config its schedule is applied; a
#    config pbo refuses or a schedule it refuses is reported and the exit
#    status stays 0; install.sh runs it with --layout source.
# pbo runs as a copy of the entry point that sources
# tests/fixtures/run_dir_guard.sh: every path it resolves lies in
# run-init-blocks/ (it stops with 99 otherwise); Proxmox and systemctl are
# mocks, restic is a fake script or (for init and backup) the real one.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
ROOT="$PWD"
pass=0; fail=0
ok()   { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }
skip() { printf '  SKIP %s\n' "$1"; }
command -v jq >/dev/null 2>&1 || { echo "jq not installed, skipping init blocks tests"; exit 77; }

printf 'pbo: init building blocks tests\n'
RUN="$ROOT/run-init-blocks"; rm -rf "$RUN"
W="$RUN/w"
mkdir -p "$RUN"/{bin,tree,tmp,none,sysd,units} "$W"/{pve/lxc,pve/qemu-server}
for m in systemctl pvesh pvesm pct qm vzdump dpkg-query pveum zfs zpool; do install -m 0755 "tests/mocks/$m" "$RUN/bin/"; done
export HOME="$RUN/none" PATH="$RUN/bin:$PATH" MOCK_LOG="$RUN/calls" MOCK_CONF_DIR="$W/pve/lxc" MOCK_SYSTEMCTL_DIR="$RUN/sysd" \
    TMPDIR="$RUN/tmp" TZ=UTC MOCK_SYSTEMCTL_ENABLED=""
export PBO_PVE_TEMPLATE_DIR="$RUN/none/templates" RESTIC_ENV_FILE="$RUN/none/restic.env" NTFY_CREDS_FILE="$RUN/none/ntfy.env" \
    TEST_GUARD_CACHE_DEFAULT="$W/dcache"
: > "$MOCK_LOG"
# sda_base: systemd-analyze works out a calendar from a given time (--base-time,
# systemd 250 or later). Without it pbo works out only plain daily calendars:
# the next run of a weekday one is unknown, and the checks that need one say so.
sda_base=0; systemd-analyze calendar --base-time=@0 --iterations=1 -- '*-*-* 00:00:00' >/dev/null 2>&1 && sda_base=1
printf '{"nodename":"pve1","version":3,"cluster":{"name":"lab","version":1,"nodes":1,"quorate":1},"nodelist":{"pve1":{"id":1,"online":1,"ip":"192.0.2.11"}}}\n' > "$W/pve/.members"
printf 'testpass\n' > "$W/pass"; chmod 600 "$W/pass"
# a privileged CT: the CACHE_DIR rule needs no ACL entry for it (0750)
printf 'arch: amd64\nhostname: ct8001\nrootfs: teststore:8001/vm-8001-disk-0.raw,size=1G\nunprivileged: 0\n' > "$W/pve/lxc/8001.conf"
# restic: a fake (an empty repo) unless a test asks for the real one
cat > "$RUN/bin/restic-fake" <<'EOF'
#!/usr/bin/env bash
for a; do case "$a" in version) echo "restic 0.18.0 compiled with go1.24 on linux/amd64"; exit 0 ;; --help) exit 0 ;; esac; done
case " $* " in *" snapshots "*|*" forget "*) echo '[]' ;; esac
exit 0
EOF
chmod 0755 "$RUN/bin/restic-fake"

if [[ "$(tail -n 1 pbo)" != 'main "$@"' ]]; then
    bad "the entry point no longer ends in main \"\$@\": the harness needs a new hook"
    printf '\n%d passed, %d failed\n' "$pass" "$fail"; exit 1
fi
{ sed '$d' pbo; printf '%s\n' 'source "$SELF_DIR/../../tests/fixtures/run_dir_guard.sh"'; tail -n 1 pbo; } > "$RUN/tree/pbo"
chmod 755 "$RUN/tree/pbo"; ln -s "$ROOT/lib" "$RUN/tree/lib"
export TEST_RUN="$RUN"
BIN="$RUN/tree/pbo"
ver="$(sed -n 's/^readonly VERSION="\(.*\)"$/\1/p' pbo)"

CFG="$RUN/config"
# cfg [--no-cache] <extra lines...>: every path in $RUN; --no-cache leaves
# CACHE_DIR at its (guarded) default
cfg() {
    local nc=0; [[ "${1:-}" == --no-cache ]] && { nc=1; shift; }
    { (( nc )) || printf 'CACHE_DIR=%s\n' "$W/cache"
      printf '%s\n' "LOG_DIR=$W/log" "STATE_DIR=$W/state" "LOCK_DIR=$W/lock" "RESTIC_PASSWORD_FILE=$W/pass" \
        "RESTIC_CACHE_DIR=$W/rcache" "RESTIC_BIN=$RUN/bin/restic-fake" "OFFSITE_ENABLED=false" "LOCAL_REPO=true" \
        "BACKUP_ORDER=8001" "STORAGE_BOX_SNAPSHOTS_CONFIRMED=true" "NOTIFY_PVE=false" \
        "PBO_PVE_LXC_DIR=$W/pve/lxc" "PBO_PVE_QEMU_DIR=$W/pve/qemu-server" "PBO_PVE_CFS_DIR=$W/pve" \
        "PVE_STORAGE_CFG=$W/storage.cfg" "PBO_PVE_STORAGE_CFG=$W/storage.cfg" "VZDUMP_CONF=$W/vzdump.conf" \
        "VZDUMP_LOCK=$W/vzdump.lock" "PBO_CATALOG=$W/state/catalog/index.json" "PVE_CATALOG_MOUNT_DIR=$RUN/none/mnt" \
        "PBO_PERMS_PARENTS_TOP=$RUN" "PBO_PERMS_CONFIG_DIR=$RUN" "PBO_SYSTEMD_DIR=$RUN/units"
      printf '%s\n' "$@"; } > "$CFG"
    chmod 600 "$CFG"
}
export PBO_CONFIG="$CFG"
P()  { out="$("$BIN" "$@" 2>"$RUN/err")"; rc=$?; }
PJ() { out="$("$BIN" --json "$@" 2>"$RUN/err")"; rc=$?; }
changes() { grep -E '^systemctl (enable|disable|start|stop|restart|daemon-reload|clean)( |$)' "$MOCK_LOG" || true; }
# gfind <vmid> → doctor --json's findings on that guest's snapshot (none, or not yet), compact
gfind() { jq -c --arg v "$1" '[.findings[] | select(.vmid == $v and (.message | test("^guest [0-9]+ (has NO snapshot|not backed up yet)")))]' <<<"$out" 2>/dev/null; }

# =============================================================================
# CACHE_DIR: not made on every start
# =============================================================================
cfg
rm -rf "$W/cache"
res=''
for a in "version" "status" "config get CACHE_DIR" "config list" "timers" "doctor" "--dry-run backup 8001" "preflight 8001" "guests" "metrics --no-write" "--dry-run init"; do
    # shellcheck disable=SC2086  # the words are the point
    P $a
    [[ $rc == 99 ]] && res+="[$a: guard $(head -c 200 "$RUN/err")] "
    [[ -e "$W/cache" ]] && { res+="[$a made $W/cache] "; rm -rf "$W/cache"; }
done
[[ -z "$res" && -d "$W/state" && -d "$W/log" && -d "$W/lock" ]] \
    && ok "a missing CACHE_DIR stays missing after version, status, config, timers, doctor, a dry-run backup, preflight, guests, metrics, a dry-run init (STATE, LOG, LOCK are made)" \
    || bad "cache made by an unrelated command: $res"
PJ doctor
jq -e --arg d "$W/cache" 'any(.findings[]; .level == "warn" and (.message | startswith("CACHE_DIR \($d) (set in the config) does not exist: if it is on a disk that is not mounted")))' >/dev/null 2>&1 <<<"$out" \
    && ok "doctor: a configured CACHE_DIR that is missing is a WARN (a disk not mounted?)" || bad "doctor cache: $(jq -c '[.findings[] | select(.message | test("CACHE_DIR"))]' <<<"$out" 2>&1)"
cfg --no-cache
PJ doctor
jq -e --arg d "$W/dcache" 'any(.findings[]; .level == "warn" and (.message | startswith("CACHE_DIR \($d) (the default) does not exist yet: '"'"'pbo init'"'"' sets up the cache")))' >/dev/null 2>&1 <<<"$out" \
    && [[ ! -e "$W/dcache" ]] && ok "doctor: the default CACHE_DIR not made yet: a WARN that names pbo init" || bad "doctor default cache: $(jq -c '[.findings[] | select(.message | test("CACHE_DIR"))]' <<<"$out" 2>&1)"
cfg
PJ preflight 8001
jq -e --arg d "$W/cache" 'any(.checks[]; .name == "cache_writable" and .ok and (.detail | startswith("\($d) does not exist yet: the backup creates it")))' >/dev/null 2>&1 <<<"$out" \
    && [[ ! -e "$W/cache" ]] && ok "preflight: a missing CACHE_DIR whose parent is writable passes (the backup makes it), and is not made" \
    || bad "preflight: $(jq -c '.checks' <<<"$out" 2>&1) $(cat "$RUN/err")"
P prune
[[ $rc == 69 && ! -e "$W/cache" ]] && grep -q "the cache repo $W/cache/repo cannot be there: CACHE_DIR $W/cache does not exist" "$RUN/err" && grep -q "'pbo init' sets up the cache" "$RUN/err" \
    && ok "prune: the cache repo below a missing CACHE_DIR: 69, says why and names pbo init / config set CACHE_DIR, makes nothing" || bad "prune: rc=$rc $(cat "$RUN/err")"
P verify
[[ $rc != 0 && ! -e "$W/cache" ]] && grep -q "verify: the cache repo $W/cache/repo cannot be there" "$RUN/err" \
    && ok "verify: the same reason, a failed verify, nothing made" || bad "verify: rc=$rc $(cat "$RUN/err")"
# a CACHE_DIR that cannot be made: 73, with the commands that fix it
: > "$W/afile"
cfg "CACHE_DIR=$W/afile/cache"
P fetch 8001 2026_01_15-05_00_00
[[ $rc == 73 ]] && grep -q "fetch: cannot create CACHE_DIR $W/afile/cache" "$RUN/err" && grep -q "run 'pbo init' to set up the cache, or choose another directory with 'pbo config set CACHE_DIR <dir>'" "$RUN/err" \
    && ok "a CACHE_DIR that cannot be made stops the command (73) and names pbo init and pbo config set CACHE_DIR" || bad "cannot make: rc=$rc $(cat "$RUN/err")"
rm -f "$W/afile"

if command -v restic >/dev/null 2>&1; then
    cfg "RESTIC_BIN=$(command -v restic)" "RESTIC_CACHE_REPO=$W/cache/repo"
    rm -rf "$W/cache"
    P init
    [[ $rc == 0 && -d "$W/cache" && -f "$W/cache/repo/config" && "$(stat -c %a "$W/cache")" == 750 ]] \
        && grep -q "cache: CACHE_DIR $W/cache created (init: it did not exist)" "$W/log/audit.log" \
        && ok "init: a cache repo below a missing CACHE_DIR: the directory first, with the permission table's mode (0750), audit-logged; then the repo" \
        || bad "init cache: rc=$rc mode=$(stat -c %a "$W/cache" 2>&1) $(cat "$RUN/err") $(grep cache: "$W/log/audit.log" 2>&1)"
    cfg "RESTIC_BIN=$(command -v restic)" "RESTIC_CACHE_REPO=$W/repo2"
    P init
    rm -rf "$W/cache"
    P backup 8001
    [[ $rc == 0 && -d "$W/cache" && "$(stat -c %a "$W/cache")" == 750 ]] && grep -q "cache: CACHE_DIR $W/cache created (backup: it did not exist)" "$W/log/audit.log" \
        && ok "backup: a missing CACHE_DIR is made (0750, audit-logged) before its preflight and dump" || bad "backup cache: rc=$rc $(stat -c %a "$W/cache" 2>&1) $(tail -5 "$RUN/err")"
    cfg "RESTIC_BIN=$(command -v restic)" "LOCAL_REPO=false" "OFFSITE_ENABLED=true" "RESTIC_OFFSITE_REPO=$W/offsite"
    rm -rf "$W/cache"
    P init
    [[ $rc == 0 && ! -e "$W/cache" && -f "$W/offsite/config" ]] && ok "init without a cache repo (LOCAL_REPO=false) does not make CACHE_DIR" || bad "init offsite only: rc=$rc $(ls "$W") $(cat "$RUN/err")"
else
    skip "init and backup make CACHE_DIR (restic is not installed)"
fi

# =============================================================================
# the completion stamp
# =============================================================================
S="$W/stampdir"; mkdir -p "$S"
L() { bash -c 'set -u; source lib/common.sh; source lib/init.sh; '"$1" 2>&1; }
t0="$(date +%s)"
out="$(L "STATE_DIR='$S'; _init_mark_completed; echo rc=\$?")"
v="$(cat "$S/init_completed_at" 2>/dev/null)"
[[ "$out" == rc=0 && "$v" =~ ^[0-9]+$ && "$v" -ge "$t0" && "$v" -le "$(date +%s)" && "$(stat -c %a "$S/init_completed_at")" == 644 ]] \
    && [[ -z "$(find "$S" -name '.init_completed_at.*')" ]] \
    && ok "_init_mark_completed: STATE_DIR/init_completed_at holds the time (epoch seconds), 0644, no temp file left" || bad "stamp: $out v=$v $(ls -la "$S")"
rm -f "$S/init_completed_at"
out="$(L "STATE_DIR='$S'; DRY_RUN=1; _init_mark_completed; echo rc=\$?")"
[[ "$out" == rc=0 && ! -e "$S/init_completed_at" ]] && ok "_init_mark_completed: a dry run writes nothing" || bad "stamp dry: $out"
ln -s "$W/elsewhere" "$S/init_completed_at"
out="$(L "STATE_DIR='$S'; _init_mark_completed; echo rc=\$?")"
[[ "$out" == rc=1 && ! -e "$W/elsewhere" ]] && ok "_init_mark_completed: never through a symlink (1)" || bad "stamp link: $out"
rm -f "$S/init_completed_at"
out="$(L "STATE_DIR='$W/nodir'; _init_mark_completed; echo rc=\$?")"
[[ "$out" == rc=1 ]] && ok "_init_mark_completed: no STATE_DIR: 1" || bad "stamp nodir: $out"

# =============================================================================
# doctor's grace period
# =============================================================================
stampf="$W/state/init_completed_at"
now="$(date +%s)"
hm()  { date -u -d "@$1" +%H:%M; }
day() { date -u -d "@$1" '+%Y-%m-%d %H:%M'; }
# first: the minute 2 h from now, the time pbo.timer runs in these tests
first=$(( now + 7200 )); first=$(( first - first % 60 ))
cfg "SCHEDULE_BACKUP=\"*-*-* $(hm "$first"):00\""
rm -f "$stampf"
PJ doctor
[[ "$(gfind 8001)" == '[{"level":"fail","message":"guest 8001 has NO snapshot in the repo","vmid":"8001"}]' ]] \
    && ok "no stamp: 'guest 8001 has NO snapshot in the repo' is a FAIL, as in 0.6" || bad "no stamp: $(gfind 8001)"
printf '%s\n' "$(( now - 3600 ))" > "$stampf"
: > "$RUN/sysd/pbo.timer.enabled"
for mode in analyze fallback; do
    tm=''; [[ "$mode" == fallback ]] && tm=systemd-analyze
    if [[ "$mode" == analyze ]] && ! command -v systemd-analyze >/dev/null 2>&1; then skip "grace with systemd-analyze (not installed)"; continue; fi
    out="$(PBO_TOOLS_MISSING="$tm" "$BIN" --json doctor 2>"$RUN/err")"
    [[ "$(gfind 8001)" == "[{\"level\":\"warn\",\"message\":\"guest 8001 not backed up yet (next run: $(day "$first"))\",\"vmid\":\"8001\"}]" ]] \
        && jq -e --arg e "$(day $(( first + 43200 )))" 'any(.findings[]; .level == "ok" and (.message | startswith("a new setup (finished ") and contains("a guest without a snapshot is a WARN, not a FAIL, until \($e) for pbo.timer'"'"'s guests")))' >/dev/null 2>&1 <<<"$out" \
        && ok "a stamp 1 h old, pbo.timer's first run 2 h ahead ($mode): WARN 'guest 8001 not backed up yet (next run: <time>)', and one line on the grace period (until that run plus 12 h)" \
        || bad "grace $mode: $(gfind 8001) $(jq -c '[.findings[] | select(.message | test("new setup"))]' <<<"$out" 2>&1)"
done
rm -f "$RUN/sysd/pbo.timer.enabled"
PJ doctor
gfind 8001 | jq -e '.[0].level == "warn" and (.[0].message == "guest 8001 not backed up yet (next run: none, pbo.timer is not enabled: '"'"'pbo timers enable default'"'"', or '"'"'pbo backup 8001'"'"' now)")' >/dev/null 2>&1 \
    && ok "pbo.timer not enabled: still a WARN in the window, and it says so (with the commands)" || bad "grace timer off: $(gfind 8001)"
: > "$RUN/sysd/pbo.timer.enabled"
# the first run has passed, its margin not yet
cfg "SCHEDULE_BACKUP=\"*-*-* $(hm $(( now - 7200 ))):00\""
printf '%s\n' "$(( now - 3 * 3600 ))" > "$stampf"
f2=$(( now - 7200 )); f2=$(( f2 - f2 % 60 ))
PJ doctor
[[ "$(gfind 8001)" == "[{\"level\":\"warn\",\"message\":\"guest 8001 not backed up yet (the first scheduled run, $(day "$f2"), has not stored it yet; a FAIL from $(day $(( f2 + 43200 ))))\",\"vmid\":\"8001\"}]" ]] \
    && ok "the first scheduled run passed 2 h ago: still a WARN (within 12 h), with the time it becomes a FAIL" || bad "grace after run: $(gfind 8001)"
# the window has passed
cfg "SCHEDULE_BACKUP=\"*-*-* $(hm "$first"):00\""
printf '%s\n' "$(( now - 48 * 3600 ))" > "$stampf"
PJ doctor
[[ "$(gfind 8001)" == '[{"level":"fail","message":"guest 8001 has NO snapshot in the repo","vmid":"8001"}]' ]] && ! jq -e 'any(.findings[]; .message | test("new setup"))' >/dev/null 2>&1 <<<"$out" \
    && ok "a stamp 2 days old (its first run plus 12 h long past): the FAIL as before, no grace line" || bad "grace over: $(gfind 8001)"
# a stamp pbo does not trust: none
res=''
for s in abc "$(( now + 3600 ))" '' '1e9'; do
    printf '%s\n' "$s" > "$stampf"
    PJ doctor
    [[ "$(gfind 8001 | jq -r '.[0].level')" == fail ]] || res+="[$s: $(gfind 8001)] "
done
# a symlink to a stamp that would be trusted as a file (1 h old, the first run
# 2 h ahead): only the link makes it none. The same value as a regular file
# first: a WARN, so the FAIL below is the symlink check's
printf '%s\n' "$(( now - 3600 ))" > "$W/stamp-target"
cp "$W/stamp-target" "$stampf"; PJ doctor; [[ "$(gfind 8001 | jq -r '.[0].level')" == warn ]] || res+="[control, a regular file: $(gfind 8001)] "
rm -f "$stampf"
ln -sf "$W/stamp-target" "$stampf"; PJ doctor; [[ "$(gfind 8001 | jq -r '.[0].level')" == fail ]] || res+="[symlink: $(gfind 8001)] "
rm -f "$stampf" "$W/stamp-target"
[[ -z "$res" ]] && ok "a stamp that is not a number, empty, in the future or a symlink (to a valid stamp: the same value in a file is a WARN) counts as none: FAIL" || bad "bad stamps: $res"
# a calendar pbo cannot work out without systemd-analyze: the fixed window, said so
cfg 'SCHEDULE_BACKUP="Mon *-*-* 05:00:00"' "DOCTOR_MAX_AGE=7200"
printf '%s\n' "$(( now - 3600 ))" > "$stampf"
out="$(PBO_TOOLS_MISSING=systemd-analyze "$BIN" --json doctor 2>"$RUN/err")"
[[ "$(gfind 8001)" == "[{\"level\":\"warn\",\"message\":\"guest 8001 not backed up yet (next run: not known here, pbo.timer's calendar 'Mon *-*-* 05:00:00' cannot be worked out without systemd-analyze; still no snapshot at $(day $(( now + 3600 ))), DOCTOR_MAX_AGE after the setup, is a FAIL)\",\"vmid\":\"8001\"}]" ]] \
    && ok "a weekday calendar without systemd-analyze: not guessed; the fixed window (DOCTOR_MAX_AGE after the setup), said so" || bad "grace unknown: $(gfind 8001)"
# the next run of a weekday calendar where the zone is at +0: systemd-analyze
# prints only a "Next elapse" line there, named GMT in a GMT zone (no "(in
# UTC)" line); London in winter prints both, GMT first. A Monday base, the
# following Sunday 05:00 (UTC) in each.
if (( sda_base )); then
    res='' zs=''
    mon="$(date -u -d '2026-01-12 00:00:00' +%s)"; want="$(date -u -d '2026-01-18 05:00:00' +%s)"
    for z in Etc/GMT Atlantic/Reykjavik Europe/London UTC; do
        if [[ "$z" != UTC && ! -e "/usr/share/zoneinfo/$z" ]]; then res+="[$z: not in the zoneinfo database here, not checked] "; continue; fi
        got="$(TZ="$z" bash -c 'set -u; source lib/common.sh; source lib/config_schema.sh; source lib/timers.sh; _sched_next_after_r "Sun 05:00" "$1"; printf %s "$_SNA_R"' _ "$mon" 2>&1)"
        if [[ "$got" == "$want" ]]; then zs+="${zs:+, }$z"; else res+="[$z: '$got', want $want] "; fi
    done
    [[ "$res" != *want* && -n "$zs" ]] && ok "the next run of 'Sun 05:00' after a Monday in a zone at +0 ($zs): the following Sunday 05:00 ${res:+($res)}" \
        || bad "next run at +0: $res"
else
    skip "the next run of a weekday calendar at +0 (systemd-analyze --base-time not available)"
fi
# integrated: PVE jobs back up the guests; pbo does not schedule them
cfg "SCHEDULE_BACKUP=\"*-*-* $(hm "$first"):00\"" "DOCTOR_MAX_AGE=7200" "PBO_INTEGRATION=integrated"
PJ doctor
[[ "$(gfind 8001)" == "[{\"level\":\"warn\",\"message\":\"guest 8001 not backed up yet (next run: its PVE backup job's, which pbo does not schedule; still no snapshot at $(day $(( now + 3600 ))), DOCTOR_MAX_AGE after the setup, is a FAIL)\",\"vmid\":\"8001\"}]" ]] \
    && ok "integrated: a fixed window from the stamp (DOCTOR_MAX_AGE), and the message says pbo does not schedule the PVE job" || bad "grace integrated: $(gfind 8001) $(cat "$RUN/err")"
printf '%s\n' "$(( now - 3 * 3600 ))" > "$stampf"
PJ doctor
[[ "$(gfind 8001 | jq -r '.[0].level')" == fail ]] && ok "integrated: after the window, the FAIL" || bad "grace integrated over: $(gfind 8001)"
rm -f "$stampf"
# no verify, no restore test yet: the next run, or how to enable the timer
cfg
rm -f "$RUN"/sysd/*.enabled "$RUN"/sysd/*.show "$W/state/verify.last"
PJ doctor
jq -e 'any(.findings[]; .level == "warn" and .message == "no verify recorded yet (pbo-verify.timer is not enabled: '"'"'pbo timers enable verify'"'"', or '"'"'pbo verify'"'"' now)")
       and any(.findings[]; .level == "warn" and .message == "no restore test recorded yet (pbo-test-restore.timer is not enabled: '"'"'pbo timers enable test-restore'"'"', or '"'"'pbo test-restore <vmid>'"'"' now)")' >/dev/null 2>&1 <<<"$out" \
    && ok "no verify / restore test yet, their timers off: a WARN that names 'pbo timers enable verify|test-restore'" || bad "next text off: $(jq -c '[.findings[] | select(.message | test("recorded yet"))]' <<<"$out" 2>&1)"
: > "$RUN/sysd/pbo-verify.timer.enabled"; : > "$RUN/sysd/pbo-test-restore.timer.enabled"
printf 'NextElapseUSecRealtime=Wed 2026-01-21 10:00:00 UTC\n' > "$RUN/sysd/pbo-verify.timer.show"
# the restore test's next run from its calendar (a weekday: systemd-analyze
# --base-time, systemd 250 or later); without that, systemd's own, as verify's
if (( sda_base )); then trn='[0-9-]{10} 10:00'; trw='from its calendar'
else printf 'NextElapseUSecRealtime=Sat 2026-01-24 10:00:00 UTC\n' > "$RUN/sysd/pbo-test-restore.timer.show"; trn='2026-01-24 10:00'; trw="systemd's own: no systemd-analyze --base-time here"; fi
PJ doctor
jq -e --arg trn "$trn" 'any(.findings[]; .level == "warn" and .message == "no verify recorded yet (next run: 2026-01-21 10:00 (pbo-verify.timer), or '"'"'pbo verify'"'"' now)")
       and any(.findings[]; .level == "warn" and (.message | test("^no restore test recorded yet \\(next run: " + $trn + " \\(pbo-test-restore.timer\\)")))' >/dev/null 2>&1 <<<"$out" \
    && ok "... enabled: the next run (verify: systemd's own; the restore test: $trw), still a WARN" || bad "next text on: $(jq -c '[.findings[] | select(.message | test("recorded yet"))]' <<<"$out" 2>&1)"
rm -f "$RUN"/sysd/*.enabled "$RUN"/sysd/*.show

# =============================================================================
# pbo _post-install
# =============================================================================
# a host without any config: PBO_CONFIG unset, the local and cluster-shared
# config below the run directory (the guard's TEST_GUARD_LOCAL), every
# default path the environment's, below it too
PI="$RUN/pi"
pienv() {   # pienv <cmd...>: run it the way a fresh host would, nothing outside $PI
    env -u PBO_CONFIG TEST_GUARD_LOCAL="$PI/etc/config" STATE_DIR="$PI/state" LOG_DIR="$PI/log" LOCK_DIR="$PI/lock" \
        CACHE_DIR="$PI/cache" RESTIC_CACHE_DIR="$PI/rcache" RESTIC_PASSWORD_FILE="$PI/etc/restic-pass" \
        PBO_PVE_CFS_DIR="$PI/pve" PVE_STORAGE_CFG="$PI/pve/storage.cfg" PBO_PVE_STORAGE_CFG="$PI/pve/storage.cfg" \
        VZDUMP_CONF="$PI/vzdump.conf" VZDUMP_LOCK="$PI/vzdump.lock" PBO_PVE_LXC_DIR="$PI/pve/lxc" PBO_PVE_QEMU_DIR="$PI/pve/qemu-server" \
        PBO_CATALOG="$PI/state/catalog/index.json" PVE_CATALOG_MOUNT_DIR="$PI/mnt/restic" PBO_PERMS_CONFIG_DIR="$PI/etc" \
        PBO_PERMS_PARENTS_TOP="$RUN" PBO_SYSTEMD_DIR="$PI/units" RESTIC_BIN="$RUN/bin/restic-fake" "$@"
}
pireset() {
    rm -rf "$PI"; mkdir -p "$PI"/{etc,units,mnt}; chmod 0700 "$PI/mnt"; rm -f "$RUN"/sysd/*; : > "$MOCK_LOG"
    printf 'k1\n' > "$PI/etc/restic-pass"; chmod 600 "$PI/etc/restic-pass"
}
PI_() { out="$(pienv "$BIN" "$@" 2>"$RUN/err")"; rc=$?; }
pireset
PI_ _post-install
blk="$(printf '%s\n' "pbo $ver installed (layout: source)." "Not configured. Timers: none active (pbo init enables them)." "Next: pbo init")"
[[ $rc == 0 && "$out" == *"$blk" ]] && ok "_post-install on an empty run directory: exit 0 and the status block 'pbo $ver installed (layout: source). Not configured. Timers: none active (pbo init enables them). Next: pbo init'" \
    || bad "post-install empty: rc=$rc $out $(cat "$RUN/err")"
# each skipped step names itself and its own note; doctor and timers apply
# did not run (no doctor section line, no timer listed by an apply)
grep -A1 '^==> Config check (pbo config check)$' <<<"$out" | grep -qx '    skipped: no config file yet (pbo init writes one)' \
    && grep -A1 '^==> Permissions (pbo doctor --fix --perms-only)$' <<<"$out" | grep -qx '    skipped: no config file yet, nothing to fix' \
    && grep -A1 '^==> Timer schedules (pbo timers apply)$' <<<"$out" | grep -qx '    skipped: no config file yet, the timers keep the schedules of their units' \
    && ! grep -q 'doctor (permissions)' <<<"$out" && ! grep -qE '^    pbo(-[a-z-]+)?\.timer: ' <<<"$out" \
    && ok "... each step's section: the config check, the permission pass and timers apply skipped without a config, each with its note (no doctor, no apply ran)" || bad "post-install sections: $out"
[[ ! -e "$PI/cache" && -z "$(changes)" && -z "$(ls -A "$PI/units")" && ! -e "$PI/etc/config" && ! -e "$PI/state/init_completed_at" ]] \
    && ok "... no CACHE_DIR made, no config written, no stamp, no drop-in, no timer enabled or started (no systemctl call that changes anything)" || bad "post-install side effects: $(ls "$PI") $(ls -A "$PI/units") $(changes)"
PI_ _post-install --layout deb --quiet
[[ $rc == 0 && "$out" == $'\n'"pbo $ver installed (layout: deb)."$'\n'"Not configured. Timers: none active (pbo init enables them)."$'\n'"Next: pbo init" ]] \
    && ok "--layout deb --quiet: only the status block (nothing to report)" || bad "post-install quiet: rc=$rc [$out]"
PI_ --json _post-install --layout deb
jq -e --arg v "$ver" '.schema == 1 and .command == "_post-install" and .ok and .version == $v and .layout == "deb" and (.configured | not) and .config == null
       and .next == "pbo init" and .timers_active == [] and ([.steps[].step] == ["config check","permissions","timers apply","templates"])
       and ((.steps[] | select(.step == "permissions")) | .exit == 0 and .output == "")
       and ((.steps[] | select(.step == "timers apply")) | .exit == 0 and .output == "")' >/dev/null 2>&1 <<<"$out" \
    && [[ $(grep -c '^{' <<<"$out") == 1 ]] && ok "--json: one object (version, layout, configured, the steps, the timers that run, next; the permission pass and timers apply without output: not run)" || bad "post-install json: $out"
PI_ _post-install --layout bogus --frobnicate
[[ $rc == 0 && "$out" == *"installed (layout: source)."* ]] && grep -q "unknown layout 'bogus'" "$RUN/err" && grep -q 'ignoring the unknown argument --frobnicate' "$RUN/err" \
    && ok "an unknown layout or argument: said on stderr, the layout taken from where pbo runs, exit 0" || bad "post-install bad args: rc=$rc $out $(cat "$RUN/err")"
: > "$RUN/sysd/pbo.timer.active"
PI_ _post-install --quiet
[[ $rc == 0 && "$out" == *$'\nNot configured. Timers active: pbo.timer.\nNext: pbo init' ]] && ok "timers that run on an unconfigured host are listed" || bad "post-install active: $out"
# a node whose schedule is in the cluster-shared file, while pmxcfs is not
# mounted: no config file at all, the drop-in its schedule left and the
# enabled, running timer stay as they are (no apply on the defaults)
mkdir -p "$PI/units/pbo.timer.d"; printf '[Timer]\nOnCalendar=\nOnCalendar=*-*-* 02:15:00\n' > "$PI/units/pbo.timer.d/schedule.conf"
: > "$RUN/sysd/pbo.timer.enabled"; : > "$MOCK_LOG"
PI_ _post-install --quiet
[[ $rc == 0 && "$(tail -1 "$PI/units/pbo.timer.d/schedule.conf" 2>/dev/null)" == 'OnCalendar=*-*-* 02:15:00' && -z "$(changes)" \
   && -e "$RUN/sysd/pbo.timer.enabled" && -e "$RUN/sysd/pbo.timer.active" ]] \
    && ok "no config file (pmxcfs not mounted): an existing schedule drop-in stays, the running timer is not stopped, reset or restarted" \
    || bad "post-install no config, drop-in: rc=$rc $(ls -R "$PI/units") $(changes) $out"
# a configured host
pireset
printf '%s\n' 'KEEP_LOCAL=3' 'SCHEDULE_BACKUP="*-*-* 02:15:00"' > "$PI/etc/config"; chmod 644 "$PI/etc/config"
PI_ _post-install
[[ $rc == 0 && "$(tail -1 "$PI/units/pbo.timer.d/schedule.conf" 2>/dev/null)" == 'OnCalendar=*-*-* 02:15:00' && "$(stat -c %a "$PI/etc/config")" == 600 ]] \
    && grep -q '^==> Permissions (pbo doctor --fix --perms-only)$' <<<"$out" && grep -q "FIXED $PI/etc/config: mode 0644 -> 0600" <<<"$out" \
    && [[ "$out" == *$'\n'"pbo $ver installed (layout: source)."$'\n'"Configured ($PI/etc/config). Timers: none active ('pbo timers enable default' enables the default set)."$'\n'"Next: pbo doctor" ]] \
    && ok "configured: the permission pass (the config 0644 → 0600), the schedule drop-in, 'Configured (<file>)', 'Next: pbo doctor'" || bad "post-install configured: rc=$rc $out $(cat "$RUN/err")"
[[ -z "$(changes | grep -vx 'systemctl daemon-reload')" ]] && ok "... no timer enabled or started (a reload for the new drop-in only)" || bad "post-install configured calls: $(changes)"
PI_ _post-install --quiet
[[ $rc == 0 && "$out" == $'\n'"pbo $ver installed (layout: source)."$'\n'"Configured ($PI/etc/config). Timers: none active ('pbo timers enable default' enables the default set)."$'\n'"Next: pbo doctor" ]] \
    && ok "configured, again with --quiet: nothing to report, the status block only" || bad "post-install configured quiet: [$out]"
# a schedule pbo refuses: timers apply fails (78), _post-install reports it and exits 0
printf '%s\n' 'SCHEDULE_PRUNE="Sun 06:30 %n"' >> "$PI/etc/config"
PI_ _post-install --quiet
[[ $rc == 0 ]] && grep -q '^==> Timer schedules (pbo timers apply)$' <<<"$out" && grep -q "the timer schedules could not all be applied (exit 78)" <<<"$out" && grep -q 'Next: pbo doctor' <<<"$out" \
    && ok "a schedule pbo refuses: timers apply's 78 is reported, _post-install exits 0" || bad "post-install bad sched: rc=$rc $out"
# a config line pbo refuses: every command stops on it; reported, exit 0. Not
# in the suite's config corpus (tests/all.sh): only tests/config_parse.sh's
# own fixtures may hold a line the reader refuses
printf 'this is no config line\n' >> "$PI/etc/config"
out="$(unset PBO_TEST_CONFIG_LOG; pienv "$BIN" _post-install --quiet 2>"$RUN/err")"; rc=$?
[[ $rc == 0 ]] && grep -q '^==> Config check (pbo config check)$' <<<"$out" && grep -q 'pbo refuses lines of the config (exit 78)' <<<"$out" \
    && grep -q "Configured ($PI/etc/config), but pbo cannot read the config (see the config check above)." <<<"$out" && grep -q '^Next: pbo config check$' <<<"$out" \
    && ok "a config line pbo refuses: the check's report, 'Next: pbo config check', exit 0" || bad "post-install refused: rc=$rc $out"
# only the cluster-shared config: its schedule is applied, the node is not configured
pireset
printf 'SCHEDULE_PRUNE="Sat *-*-* 03:00:00"\n' > "$PI/shared.config"; chmod 600 "$PI/shared.config"
out="$(pienv env TEST_GUARD_SHARED="$PI/shared.config" "$BIN" _post-install --quiet 2>"$RUN/err")"; rc=$?
[[ $rc == 0 && "$(tail -1 "$PI/units/pbo-prune.timer.d/schedule.conf" 2>/dev/null)" == 'OnCalendar=Sat *-*-* 03:00:00' ]] \
    && grep -qx "Not configured on this node (the cluster-shared config $PI/shared.config exists). Timers: none active (pbo init enables them)." <<<"$out" \
    && ok "only the cluster-shared config: timers apply writes its schedule's drop-in; the node is not configured ('Next: pbo init')" || bad "post-install shared: rc=$rc $out $(cat "$RUN/err")"
# the package's logrotate file (layout deb): written from the template the
# .deb ships when there is none, never over an existing one (no conffile any
# more: dpkg would stop an upgrade at its prompt once a janitor's doctor --fix
# changed it); the source layout and --dry-run write nothing
pireset
lrt="$PI/share/logrotate" lrc="$PI/logrotate.d/pbo"; mkdir -p "$PI/share"; cp etc/logrotate.d/pbo "$lrt"
PIL() { out="$(pienv env PBO_TEST_LOGROTATE_CONF="$lrc" PBO_TEST_LOGROTATE_TEMPLATE="$lrt" "$BIN" "$@" 2>"$RUN/err")"; rc=$?; }
PIL _post-install --layout source
[[ $rc == 0 && ! -e "$lrc" ]] && ok "logrotate: the source layout does not write the file (install.sh writes its own)" || bad "post-install source logrotate: rc=$rc $(ls -la "$PI/logrotate.d" 2>&1)"
PIL --dry-run _post-install --layout deb
[[ $rc == 0 && ! -e "$lrc" ]] && grep -A1 '^==> Logrotate$' <<<"$out" | grep -qx "    $lrc: would be written from $lrt" \
    && ok "logrotate: --dry-run says it would write the file, and writes nothing" || bad "post-install dry logrotate: rc=$rc $out"
PIL _post-install --layout deb
[[ $rc == 0 ]] && cmp -s "$lrc" etc/logrotate.d/pbo && [[ "$(stat -c %a "$lrc")" == 644 && -z "$(find "$PI/logrotate.d" -name '.pbo-logrotate.*')" ]] \
    && grep -A1 '^==> Logrotate$' <<<"$out" | grep -qx "    $lrc: written from $lrt" \
    && ok "logrotate: the deb layout writes the template when there is no file (0644, no temporary file left), and says so" || bad "post-install deb logrotate: rc=$rc $out $(cat "$RUN/err")"
printf '# the admin was here\n' >> "$lrc"; cp "$lrc" "$PI/lr-before"; printf '# a newer template\n' >> "$lrt"
PIL _post-install --layout deb
[[ $rc == 0 ]] && cmp -s "$lrc" "$PI/lr-before" && ! grep -q '^==> Logrotate$' <<<"$out" \
    && ok "logrotate: an existing file is never replaced (an admin's edit survives an upgrade that ships a new template)" || bad "post-install logrotate kept: $(diff "$PI/lr-before" "$lrc")"
rm -f "$lrc"; PIL --json _post-install --layout deb --quiet
[[ $rc == 0 ]] && cmp -s "$lrc" "$lrt" && jq -e '[.steps[].step] == ["config check","permissions","timers apply","templates"]' >/dev/null 2>&1 <<<"$out" \
    && ok "logrotate: written with --json too, and the JSON steps stay the same" || bad "post-install json logrotate: $out"
rm -f "$lrc" "$lrt"; PIL _post-install --layout deb --quiet
[[ $rc == 0 && ! -e "$lrc" ]] && grep -q "could not write $lrc from $lrt (no-template)" "$RUN/err" \
    && ok "logrotate: no template: said on stderr, nothing written, exit 0" || bad "post-install no template: rc=$rc $(cat "$RUN/err")"
out="$(pienv "$BIN" _post-install --layout deb 2>&1)"
! grep -q '^==> Logrotate$' <<<"$out" && ok "logrotate: under the test suite without PBO_TEST_LOGROTATE_CONF nothing is written (the machine's file is never touched)" || bad "post-install logrotate hook: $out"
# install.sh runs it, with the layout source, and never fails on it
printf '#!/usr/bin/env bash\nprintf "%%s|%%s\\n" "$*" "${PBO_SYSTEMD_DIR:-}" >> "%s"\nexit "${STUB_RC:-0}"\n' "$RUN/stub.calls" > "$RUN/bin/pbo-stub"; chmod 755 "$RUN/bin/pbo-stub"
SI() { PBO_INSTALL_TEST=1 PBO_INSTALL_CFGDIR="$RUN/inst" PBO_INSTALL_UNITDIR="$RUN/inst/units" PBO_INSTALL_PBO="$RUN/bin/pbo-stub" bash -c 'set -Eeuo pipefail; source ./install.sh; inst_post_install; echo "end rc=$?"' 2>&1; }
mkdir -p "$RUN/inst/units"; : > "$RUN/stub.calls"
out="$(SI)"; o2="$(STUB_RC=3 SI)"
[[ "$(head -1 "$RUN/stub.calls")" == "_post-install --layout source|$RUN/inst/units" && "$out" == *'end rc=0'* && "$o2" == *"did not run (exit 3)"*'end rc=0'* ]] \
    && ok "install.sh: inst_post_install runs 'pbo _post-install --layout source' (the drop-ins next to the units it wrote), and a failure never fails the install" \
    || bad "install.sh post-install: $(cat "$RUN/stub.calls") / $out / $o2"
body="$(bash -c 'source ./install.sh; declare -f main')"
grep -A1 'inst_janitor_units;' <<<"$body" | grep -q 'inst_post_install;' && [[ "$(grep -c 'inst_post_install;' <<<"$body")" == 2 ]] && ! grep -qE 'inst_perms|inst_schedules' <<<"$body" \
    && ok "install.sh main: _post-install for a host and a janitor, no permission pass or timers apply of its own" || bad "install.sh main: $body"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" == 0 ]]
