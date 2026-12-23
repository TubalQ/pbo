#!/usr/bin/env bash
export PBO_TESTING=1   # the test hooks count (lib/config_schema.sh CS_TEST_HOOKS)
export PBO_NO_NOTIFY=1   # tests must never reach a real ntfy server
# tests/timers_enable.sh: `pbo timers enable|disable <set>` (0.7, lib/timers.sh).
# The sets (default, all, short names, unit names; 64 for anything else), the
# test-restore timer only by name, the drop-in sync before an enable (a
# refused value of a timer in the set stops it with 78, nothing enabled), the
# calls in order (systemctl clean --what=state right before enable --now /
# start of a timer that is not running, so a Persistent=true timer does not
# fire at once from its old last-trigger stamp; disable --now / stop), a
# clean that fails (the timer still enabled, a note), a second run that
# changes nothing (no state-changing systemctl call: the stub's log), the dry
# run, the JSON object, the next run in the listing (a weekday calendar only
# where systemd-analyze has --base-time), one audit line per change, a
# failing systemctl (69), and the janitor: its timer's service gets
# User=/Group= from JANITOR_USER in a drop-in (78 for root, a user that does
# not exist or a name that is none), and a janitor started as root stays root
# for these commands, its audit lines appended to its log by JANITOR_USER.
#
# pbo runs as a copy of the entry point that sources
# tests/fixtures/run_dir_guard.sh: it stops (99) before any command when a
# path it resolved (config, directories, PVE paths, the systemd directory)
# lies outside run-timers-enable/, and before any drop-in or config write
# there. systemctl is the mock (every call logged); restic is a fake script.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
ROOT="$PWD"
pass=0; fail=0
ok()   { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }
skip() { printf '  SKIP %s\n' "$1"; }
command -v jq >/dev/null 2>&1 || { echo "jq not installed, skipping timers enable tests"; exit 77; }

printf 'pbo: timers enable/disable tests\n'
RUN="$ROOT/run-timers-enable"; rm -rf "$RUN"
mkdir -p "$RUN"/{bin,cache,state,log,lock,sysd,units,tree,pve,lxc,qemu,tmp,none,mnt}
for m in systemctl pvesh pvesm pct qm vzdump dpkg-query pveum; do install -m 0755 "tests/mocks/$m" "$RUN/bin/"; done
# TZ: the next run the listing shows is worked out in a known zone
export PATH="$RUN/bin:$PATH" MOCK_LOG="$RUN/calls" MOCK_CONF_DIR="$RUN/lxc" MOCK_SYSTEMCTL_DIR="$RUN/sysd" TMPDIR="$RUN/tmp" TZ=UTC
# only the units a test enables are enabled (the mock: MOCK_SYSTEMCTL_ENABLED set, even empty)
export MOCK_SYSTEMCTL_ENABLED=""
export PBO_PVE_TEMPLATE_DIR="$RUN/none/templates" RESTIC_ENV_FILE="$RUN/none/restic.env" NTFY_CREDS_FILE="$RUN/none/ntfy.env"
: > "$MOCK_LOG"; chmod 0700 "$RUN/mnt"
# sda_base: systemd-analyze works out a calendar from a given time (--base-time,
# systemd 250 or later). Without it pbo works out only plain daily calendars:
# the next run of a weekday one (verify, prune) is unknown, and the checks of
# it say so.
sda_base=0; systemd-analyze calendar --base-time=@0 --iterations=1 -- '*-*-* 00:00:00' >/dev/null 2>&1 && sda_base=1
printf '{"nodename":"pve1","version":3,"cluster":{"name":"lab","version":1,"nodes":1,"quorate":1},"nodelist":{"pve1":{"id":1,"online":1,"ip":"192.0.2.11"}}}\n' > "$RUN/pve/.members"
printf 'testpass\n' > "$RUN/pass"; chmod 600 "$RUN/pass"
cat > "$RUN/bin/restic-fake" <<'EOF'
#!/usr/bin/env bash
for a; do case "$a" in version) echo "restic 0.18.0 compiled with go1.24 on linux/amd64"; exit 0 ;; --help) exit 0 ;; esac; done
case " $* " in *" snapshots "*) echo '[]' ;; esac
exit 0
EOF
chmod 0755 "$RUN/bin/restic-fake"
UNITS="$RUN/units"   # PBO_SYSTEMD_DIR: where the drop-ins go

if [[ "$(tail -n 1 pbo)" != 'main "$@"' ]]; then
    bad "the entry point no longer ends in main \"\$@\": the harness needs a new hook"
    printf '\n%d passed, %d failed\n' "$pass" "$fail"; exit 1
fi
{ sed '$d' pbo; printf '%s\n' 'source "$SELF_DIR/../../tests/fixtures/run_dir_guard.sh"'; tail -n 1 pbo; } > "$RUN/tree/pbo"
chmod 755 "$RUN/tree/pbo"; ln -s "$ROOT/lib" "$RUN/tree/lib"
export TEST_RUN="$RUN"
BIN="$RUN/tree/pbo"

CFG="$RUN/config"
cfg() {   # cfg <extra lines...>: the suite's config, every path in $RUN
    { cat <<EOF
CACHE_DIR=$RUN/cache
LOG_DIR=$RUN/log
STATE_DIR=$RUN/state
LOCK_DIR=$RUN/lock
RESTIC_PASSWORD_FILE=$RUN/pass
RESTIC_CACHE_DIR=$RUN/rcache
RESTIC_CACHE_REPO=$RUN/cache/repo
RESTIC_BIN=$RUN/bin/restic-fake
OFFSITE_ENABLED=false
BACKUP_ORDER=8001
NOTIFY_PVE=false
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
PBO_SYSTEMD_DIR=$UNITS
EOF
      printf '%s\n' "$@"; } > "$CFG"; chmod 600 "$CFG"
}
export PBO_CONFIG="$CFG"
P()  { out="$("$BIN" "$@" 2>"$RUN/err")"; rc=$?; }
PJ() { out="$("$BIN" --json "$@" 2>"$RUN/err")"; rc=$?; }
# changes: the state-changing systemctl calls in the log, one per line
changes() { grep -E '^systemctl (enable|disable|start|stop|restart|daemon-reload|clean|mask|unmask)( |$)' "$MOCK_LOG" || true; }
on()  { [[ -e "$RUN/sysd/$1.enabled" && -e "$RUN/sysd/$1.active" ]]; }
off() { [[ ! -e "$RUN/sysd/$1.enabled" && ! -e "$RUN/sysd/$1.active" ]]; }
reset_units() { rm -f "$RUN"/sysd/*.enabled "$RUN"/sysd/*.active "$RUN"/sysd/*.show; rm -rf "${UNITS:?}"/*; : > "$MOCK_LOG"; }
audits() { local n; n="$(grep -c ' timers: ' "$RUN/log/audit.log" 2>/dev/null)"; printf '%s' "${n:-0}"; }

# --- the harness -------------------------------------------------------------------------------
cfg
P timers
[[ $rc == 0 ]] && ok "harness: with every path in the run directory pbo runs" || bad "guarded run: rc=$rc $(cat "$RUN/err")"

# --- sets: what is refused (64), before any systemctl call ------------------------------------
res=''
for a in "enable" "enable bogus" "enable all" "disable" "disable janitor" "enable pbo-janitor.timer" "enable default backups" "disable pbo.service"; do
    : > "$MOCK_LOG"
    # shellcheck disable=SC2086  # the words are the point
    P timers $a
    if [[ $rc != 64 || -n "$(changes)" ]]; then res+="[$a: rc=$rc $(head -c 200 "$RUN/err")] "; fi
done
[[ -z "$res" ]] && ok "64 for no set, an unknown name, 'enable all', a janitor timer on a host, a unit that is no pbo timer; no systemctl call changes anything" \
    || bad "refused sets: $res"
P timers enable bogus
grep -q "unknown timer 'bogus' (default, or one or more of backup, prune, verify, test-restore, host-backup, catalog, janitor" "$RUN/err" \
    && ok "an unknown name: the message names the sets and the short names" || bad "unknown msg: $(cat "$RUN/err")"
P timers enable all
grep -q 'pbo-test-restore.timer boots a copy of a guest, so it is enabled only by its name' "$RUN/err" \
    && ok "'enable all' is no set: the restore test is enabled only by name" || bad "enable all msg: $(cat "$RUN/err")"

# --- a dry run: the plan, nothing changed -------------------------------------------------------
reset_units
P --dry-run timers enable default
[[ $rc == 0 && -z "$(changes)" && -z "$(ls "$RUN/sysd")" ]] \
    && grep -qE '^pbo\.timer +enabled +would reset its last-trigger stamp, enable and start +[0-9]{4}-[0-9]{2}-[0-9]{2} 05:00$' <<<"$out" \
    && grep -qE '^pbo-prune\.timer +enabled +would reset its last-trigger stamp, enable and start' <<<"$out" \
    && grep -qE '^pbo-verify\.timer +enabled +would reset its last-trigger stamp, enable and start' <<<"$out" \
    && ! grep -q 'test-restore' <<<"$out" && grep -q '^(dry run: nothing is changed' <<<"$out" \
    && ok "--dry-run enable default: pbo.timer, prune and verify would have their stamp reset and be enabled (the next run from the schedule), the restore test is not in it; no systemctl call changes anything" \
    || bad "dry run: rc=$rc $out / $(changes)"

# --- enable default ----------------------------------------------------------------------------
reset_units; a0="$(audits)"
P timers enable default
want="$(printf 'systemctl clean --what=state %s\nsystemctl enable --now %s\n' pbo.timer pbo.timer pbo-prune.timer pbo-prune.timer pbo-verify.timer pbo-verify.timer)"
[[ $rc == 0 && "$(changes)" == "$want" ]] && on pbo.timer && on pbo-prune.timer && on pbo-verify.timer && off pbo-test-restore.timer && off pbo-catalog.timer \
    && ok "enable default: for pbo.timer, pbo-prune.timer and pbo-verify.timer, in that order, systemctl clean --what=state (the last-trigger stamp) right before enable --now; the restore test and the catalogue stay off" \
    || bad "enable default: rc=$rc $(changes) / $out $(cat "$RUN/err")"
# verify's next run is a weekday one (Wed): worked out only with --base-time
if (( sda_base )); then vnx=' +[0-9]{4}-[0-9]{2}-[0-9]{2} 10:00$'; vtx='from its calendar'; else vnx=' +-$'; vtx='pbo.timer from its daily calendar; verify none here (a weekday calendar without systemd-analyze --base-time)'; fi
grep -qE '^pbo\.timer +enabled +enabled and started +[0-9]{4}-[0-9]{2}-[0-9]{2} 05:00$' <<<"$out" \
    && grep -qE "^pbo-verify\\.timer +enabled +enabled and started$vnx" <<<"$out" && ! grep -q '^note: could not clear' <<<"$out" \
    && ok "the listing: each timer, its new state, its next run ($vtx, while systemd says none)" || bad "listing: $out"
[[ "$(( $(audits) - a0 ))" == 3 ]] && grep -q 'timers: pbo.timer enabled and started (systemctl clean --what=state pbo.timer, systemctl enable --now pbo.timer)$' "$RUN/log/audit.log" \
    && ok "one audit line per change (with the stamp reset)" || bad "audit: $(grep 'timers:' "$RUN/log/audit.log")"
jq -e 'select(.command == "timers") | .read_only == false' >/dev/null 2>&1 <<<"$(tail -1 "$RUN/log/audit.jsonl" 2>/dev/null)" \
    && ok "the command's audit record is not read-only" || bad "audit record: $(tail -1 "$RUN/log/audit.jsonl" 2>&1)"

# --- idempotent: nothing to do, no call that changes anything -------------------------------------
: > "$MOCK_LOG"; a0="$(audits)"
P timers enable default
[[ $rc == 0 && -z "$(changes)" && "$(audits)" == "$a0" ]] && grep -qE '^pbo\.timer +enabled +none \(already enabled and running\)' <<<"$out" \
    && ok "enable default again: no systemctl call that changes anything (only is-enabled/is-active/show in the stub's log), no audit line" \
    || bad "idempotent: rc=$rc $(changes) / $out"
grep -vE '^systemctl (is-enabled|is-active|show) ' "$MOCK_LOG" | grep -q . \
    && bad "idempotent: other calls in the log: $(grep -vE '^systemctl (is-enabled|is-active|show) ' "$MOCK_LOG")" \
    || ok "... the log holds only the state queries"
# enabled but stopped: only started
rm -f "$RUN/sysd/pbo-prune.timer.active"; : > "$MOCK_LOG"
P timers enable prune
[[ $rc == 0 && "$(changes)" == $'systemctl clean --what=state pbo-prune.timer\nsystemctl start pbo-prune.timer' ]] && on pbo-prune.timer \
    && grep -qE '^pbo-prune\.timer +enabled +started \(it was enabled\)' <<<"$out" \
    && ok "an enabled timer that is stopped is only started (its last-trigger stamp cleared right before)" || bad "start only: rc=$rc $(changes) $out"
# the full unit name works as well as the short one
: > "$MOCK_LOG"
P timers enable pbo-prune.timer verify
[[ $rc == 0 && -z "$(changes)" ]] && ok "unit names and short names mix; already on: nothing" || bad "unit name: rc=$rc $(cat "$RUN/err")"

# --- the restore test: by name only -------------------------------------------------------------
: > "$MOCK_LOG"
P timers enable test-restore
[[ $rc == 0 && "$(changes)" == $'systemctl clean --what=state pbo-test-restore.timer\nsystemctl enable --now pbo-test-restore.timer' ]] && on pbo-test-restore.timer \
    && grep -q 'note: pbo-test-restore.timer restores and boots a throwaway copy of a guest' <<<"$out" \
    && ok "test-restore by name: enabled, with a note that it boots a throwaway copy" || bad "test-restore: rc=$rc $(changes) $out"

# --- disable ------------------------------------------------------------------------------------
: > "$MOCK_LOG"
P timers disable default
want=$'systemctl disable --now pbo.timer\nsystemctl disable --now pbo-prune.timer\nsystemctl disable --now pbo-verify.timer'
[[ $rc == 0 && "$(changes)" == "$want" ]] && off pbo.timer && off pbo-verify.timer && on pbo-test-restore.timer \
    && grep -qE '^pbo\.timer +disabled +disabled and stopped +-$' <<<"$out" \
    && ok "disable default: disable --now for the default set; the restore test (not in it) stays on" || bad "disable default: rc=$rc $(changes) $out"
: > "$MOCK_LOG"
P timers disable default
[[ $rc == 0 && -z "$(changes)" ]] && grep -q 'none (already disabled)' <<<"$out" && ok "disable again: no call that changes anything" || bad "disable idem: rc=$rc $(changes)"
: > "$RUN/sysd/pbo-catalog.timer.active"; : > "$MOCK_LOG"
P timers disable all
[[ $rc == 0 && "$(changes)" == $'systemctl disable --now pbo-test-restore.timer\nsystemctl stop pbo-catalog.timer' ]] && off pbo-test-restore.timer && off pbo-catalog.timer \
    && grep -qE '^pbo-catalog\.timer +disabled +stopped \(it was not enabled\)' <<<"$out" \
    && ok "disable all: every timer of the host, the restore test too; one running without being enabled is only stopped" || bad "disable all: rc=$rc $(changes) $out"

# --- the schedules first ------------------------------------------------------------------------
# a schedule edited into the config by hand: the enable writes its drop-in
# (and reloads) before the timer starts on it
reset_units
cfg 'SCHEDULE_VERIFY="Thu *-*-* 09:00:00"'
P timers enable verify
seq="$(sed -nE 's/^systemctl (daemon-reload|clean --what=state pbo-verify.timer|enable --now pbo-verify.timer)$/\1/p' "$MOCK_LOG" | paste -sd'|' -)"
[[ $rc == 0 && "$(tail -1 "$UNITS/pbo-verify.timer.d/schedule.conf" 2>/dev/null)" == 'OnCalendar=Thu *-*-* 09:00:00' \
   && "$seq" == 'daemon-reload|clean --what=state pbo-verify.timer|enable --now pbo-verify.timer' ]] \
    && grep -q 'pbo-verify.timer: .*schedule.conf written' <<<"$out" \
    && ok "enable: the schedule drop-in (as timers apply writes it) and the daemon-reload come first, then the stamp reset (from the old stamp the new calendar would fire at once) and enable --now" \
    || bad "sync first: rc=$rc $seq $out"
if (( sda_base )); then
    grep -qE '^pbo-verify\.timer +enabled +enabled and started +[0-9]{4}-[0-9]{2}-[0-9]{2} 09:00$' <<<"$out" \
        && ok "... and its next run is the configured one" || bad "next configured: $out"
else
    skip "next run of a weekday calendar (systemd-analyze --base-time not available)"
fi
# a value pbo refuses, for a timer in the set: 78, nothing enabled
reset_units
cfg 'SCHEDULE_PRUNE="Sun 06:30 %n"'
P timers enable default
[[ $rc == 78 && -z "$(grep -E '^systemctl (enable|start|clean) ' "$MOCK_LOG")" ]] && off pbo.timer \
    && grep -q 'nothing was enabled' "$RUN/err" && grep -q 'SCHEDULE_PRUNE' "$RUN/err" \
    && ok "a refused schedule of a timer in the set: 78, nothing enabled" || bad "bad sched in set: rc=$rc $(changes) $(cat "$RUN/err")"
# ... for one that is not: the others are enabled, the refusal reported
: > "$MOCK_LOG"
P timers enable backup
[[ $rc == 0 && "$(changes)" == $'systemctl clean --what=state pbo.timer\nsystemctl enable --now pbo.timer' ]] && grep -q 'pbo-prune.timer: FAILED: SCHEDULE_PRUNE' <<<"$out" \
    && ok "a refused schedule of another timer: reported, the set is enabled" || bad "bad sched other: rc=$rc $(changes) $out"

# --- a dry run with a schedule to write --------------------------------------------------------
reset_units
cfg 'SCHEDULE_BACKUP="*-*-* 02:15:00"'
P --dry-run timers enable backup
[[ $rc == 0 && -z "$(changes)" && ! -e "$UNITS/pbo.timer.d" ]] && grep -q 'would write .*pbo.timer.d/schedule.conf' <<<"$out" \
    && grep -qE '^pbo\.timer +enabled +would reset its last-trigger stamp, enable and start +[0-9]{4}-[0-9]{2}-[0-9]{2} 02:15$' <<<"$out" \
    && ok "--dry-run: the drop-in it would write, the timer it would enable (next run from the configured schedule); nothing written or called" || bad "dry sync: rc=$rc $out $(changes)"

# --- JSON -----------------------------------------------------------------------------------------
reset_units; cfg
printf 'NextElapseUSecRealtime=Thu 2026-01-15 05:00:00 UTC\n' > "$RUN/sysd/pbo.timer.show"
PJ timers enable default
# prune's next run (Sun) from its calendar: only with systemd-analyze --base-time
jq -e --argjson sda "$sda_base" '.schema == 1 and .command == "timers" and .status == "ok" and .ok and (.dry_run | not) and .action == "enable"
       and .set == ["pbo.timer","pbo-prune.timer","pbo-verify.timer"] and .changed
       and (.timers | length) == 3 and all(.timers[]; .change == "enable" and .applied and .enabled and .active and .error == null and .stamp_reset == true and .note == null)
       and (.timers[0].next == "2026-01-15T05:00:00+00:00")
       and ((.timers[1].next == null and $sda == 0) or ((.timers[1].next // "") | test("^[0-9-]{10}T06:30:00")))
       and (.schedule.reload == "none") and .service_dropin == null' >/dev/null 2>&1 <<<"$out" \
    && [[ $(grep -c '^{' <<<"$out") == 1 ]] \
    && ok "--json: one object (envelope, action, set, per timer the change, applied, the stamp reset, state, next run: systemd's own when it has one)" || bad "json: $out"
PJ timers enable default
jq -e '.ok and (.changed | not) and all(.timers[]; .change == null and (.applied | not) and .stamp_reset == null)' >/dev/null 2>&1 <<<"$out" \
    && ok "--json again: changed false, no change per timer, no stamp reset" || bad "json idem: $out"
PJ --dry-run timers disable all
jq -e '.dry_run and .action == "disable" and .schedule == null and ([.timers[] | select(.change == "disable")] | length) == 3 and all(.timers[]; (.applied | not))' >/dev/null 2>&1 <<<"$out" \
    && on pbo.timer && ok "--json --dry-run disable all: the plan, nothing applied" || bad "json dry disable: $out"
PJ timers enable nosuch
[[ $rc == 64 ]] && jq -e '.status == "error" and .exit == 64' >/dev/null 2>&1 <<<"$out" && ok "--json: an unknown name is a JSON error with 64" || bad "json 64: rc=$rc $out"

# --- systemctl fails ------------------------------------------------------------------------------
reset_units
MOCK_SYSTEMCTL_FAIL=enable PJ timers enable default
[[ $rc == 69 ]] && jq -e '(.ok | not) and .status == "failed" and all(.timers[]; .applied == false and (.error | test("systemctl enable pbo")))' >/dev/null 2>&1 <<<"$out" \
    && ok "systemctl enable fails: 69, each timer with its error" || bad "fail: rc=$rc $out"
# clean fails (systemd before 247 cannot clear a timer's stamp): the timer is
# still enabled; the listing, the JSON and the audit line say it may start at once
reset_units
MOCK_SYSTEMCTL_FAIL=clean P timers enable backup
[[ $rc == 0 && "$(changes)" == $'systemctl clean --what=state pbo.timer\nsystemctl enable --now pbo.timer' ]] && on pbo.timer \
    && grep -qE '^pbo\.timer +enabled +enabled and started ' <<<"$out" \
    && grep -qx 'note: could not clear the last-trigger stamp of pbo.timer (systemctl clean --what=state needs systemd 247 or later): it starts at once if its schedule had a run while it was off' <<<"$out" \
    && grep -q 'timers: pbo.timer enabled and started (systemctl enable --now pbo.timer; could not clear its last-trigger stamp: systemctl clean --what=state needs systemd 247 or later)$' "$RUN/log/audit.log" \
    && ok "clean fails: the timer is still enabled and started; a note and the audit line say it may start at once" \
    || bad "clean fails: rc=$rc $(changes) / $out / $(grep 'timers:' "$RUN/log/audit.log" | tail -2)"
reset_units
MOCK_SYSTEMCTL_FAIL=clean PJ timers enable backup
[[ $rc == 0 ]] && jq -e '.ok and .timers[0].applied and .timers[0].enabled and .timers[0].stamp_reset == false
       and (.timers[0].note | startswith("could not clear the last-trigger stamp of pbo.timer"))' >/dev/null 2>&1 <<<"$out" \
    && ok "clean fails, --json: ok, applied, stamp_reset false and the note" || bad "clean fails json: rc=$rc $out"
# a timer that runs without being enabled is armed already, and clean needs a
# stopped unit: only enabled, no stamp reset
reset_units; : > "$RUN/sysd/pbo.timer.active"
P timers enable backup
[[ $rc == 0 && "$(changes)" == 'systemctl enable --now pbo.timer' ]] && on pbo.timer \
    && ok "a timer that runs but is not enabled: enable --now only (no clean of a running unit)" || bad "running not enabled: rc=$rc $(changes) $out"

# --- the janitor ----------------------------------------------------------------------------------
# a user of the system that is not root and has a group of its own name
jusr=""; for c in daemon bin backup sys; do
    id "$c" >/dev/null 2>&1 && [[ "$(id -u "$c")" != 0 ]] && getent group "$c" >/dev/null 2>&1 && { jusr="$c"; break; }
done
jcfg() { cfg 'PBO_ROLE=janitor' 'LOCAL_REPO=false' 'OFFSITE_ENABLED=true' "RESTIC_OFFSITE_REPO=$RUN/jrepo" "$@"; sed -i '/^RESTIC_CACHE_REPO=/d; /^BACKUP_ORDER=/d' "$CFG"; }
udrop="$UNITS/pbo-janitor.service.d/user.conf"
export PBO_JANITOR_ALLOW_ROOT=1
if [[ -n "$jusr" ]]; then
    reset_units; jcfg "JANITOR_USER=$jusr"
    P timers enable default
    want="$(printf '%s\n' "# Written by pbo from its config (JANITOR_USER) when 'pbo timers enable' enables" \
        "# pbo-janitor.timer: change the key and enable it again, not this file." '[Service]' "User=$jusr" "Group=$jusr")"
    seq="$(changes | paste -sd'|' -)"
    [[ $rc == 0 && "$(cat "$udrop" 2>/dev/null)" == "$want" && "$(stat -c %a "$udrop" 2>/dev/null)" == 644 \
       && "$seq" == 'systemctl daemon-reload|systemctl clean --what=state pbo-janitor.timer|systemctl enable --now pbo-janitor.timer' ]] \
        && on pbo-janitor.timer && grep -q "pbo-janitor.service: runs as $jusr (User=, Group=): .*user.conf written" <<<"$out" \
        && ok "janitor: enable default writes pbo-janitor.service's User=/Group= ($jusr) drop-in, reloads, then enables pbo-janitor.timer" \
        || bad "janitor enable: rc=$rc $seq / $(cat "$udrop" 2>&1) / $out $(cat "$RUN/err")"
    grep -q "timers: pbo-janitor.service drop-in written ($udrop: User=$jusr, Group=$jusr)" "$RUN/log/audit.log" 2>/dev/null \
        && ok "janitor: the drop-in is audit-logged" || bad "janitor audit: $(grep timers "$RUN/log/audit.log" 2>&1)"
    : > "$MOCK_LOG"
    P timers enable janitor
    [[ $rc == 0 && -z "$(changes)" ]] && grep -q "pbo-janitor.service: runs as $jusr (User=, Group=:" <<<"$out" \
        && ok "janitor: again (by name): the drop-in is as JANITOR_USER says, nothing written or called" || bad "janitor idem: rc=$rc $(changes) $out"
    P timers enable backup
    [[ $rc == 64 ]] && grep -q 'pbo.timer is a timer of a host, this machine is a janitor' "$RUN/err" && ok "janitor: a host timer is refused (64)" || bad "janitor host timer: rc=$rc $(cat "$RUN/err")"
    : > "$MOCK_LOG"
    P timers disable default
    [[ $rc == 0 && "$(changes)" == 'systemctl disable --now pbo-janitor.timer' && -f "$udrop" ]] && off pbo-janitor.timer \
        && ok "janitor: disable default disables pbo-janitor.timer (the drop-in stays)" || bad "janitor disable: rc=$rc $(changes)"
    PJ --dry-run timers enable default
    jq -e '.service_dropin.status == "ok" and .service_dropin.user == $u and .timers[0].change == "enable"' --arg u "$jusr" >/dev/null 2>&1 <<<"$out" \
        && ok "janitor --json: the service drop-in in service_dropin" || bad "janitor json: $out"
    # a janitor started as root stays root for these commands (no re-exec);
    # root writes nothing in the janitor's LOG_DIR, JANITOR_USER appends the
    # audit lines (tagged "as root") and the command's record. The fake
    # runuser records each call and runs it, but never a pbo: a re-exec would
    # be the bug.
    if [[ "$(id -u)" == 0 ]]; then
        printf '%s\n' '#!/usr/bin/env bash' "printf '%s\\n' \"\$*\" >> \"$RUN/runuser.argv\"" \
            '[[ "$1" == -u ]] && shift 2; [[ "$1" == -- ]] && shift' 'case "$1" in */pbo) exit 0 ;; esac' 'exec "$@"' > "$RUN/bin/fake-runuser"
        chmod 755 "$RUN/bin/fake-runuser"
        rm -f "$RUN/runuser.argv" "$udrop" "$RUN"/sysd/pbo-janitor.timer.*; : > "$MOCK_LOG"
        n0="$(wc -l < "$RUN/log/audit.log")"; j0="$(wc -l < "$RUN/log/audit.jsonl")"
        out="$(PBO_JANITOR_ALLOW_ROOT=0 PBO_RUNUSER_BIN="$RUN/bin/fake-runuser" "$BIN" timers enable default 2>&1)"; rc=$?
        [[ $rc == 0 && -f "$udrop" ]] && ! grep -qE '/pbo( |$)' "$RUN/runuser.argv" 2>/dev/null && on pbo-janitor.timer \
            && ok "janitor started as root: timers enable stays root (systemctl and the drop-in are root's)" || bad "janitor root: rc=$rc $(cat "$RUN/runuser.argv" 2>&1) $out"
        anew="$(tail -n +"$((n0 + 1))" "$RUN/log/audit.log")"; jnew="$(tail -n +"$((j0 + 1))" "$RUN/log/audit.jsonl")"
        grep -q "user=root timers: pbo-janitor.service drop-in written ($udrop: User=$jusr, Group=$jusr) (as root)$" <<<"$anew" \
            && grep -q "user=root timers: pbo-janitor.timer enabled and started (systemctl clean --what=state pbo-janitor.timer, systemctl enable --now pbo-janitor.timer) (as root)$" <<<"$anew" \
            && [[ "$(grep -c '' "$RUN/runuser.argv" 2>/dev/null)" == 2 ]] && grep -q "^-u $jusr -- sh -c .* $RUN/log/audit.log$" "$RUN/runuser.argv" \
            && jq -se 'any(.[]; .kind == "event" and .event == "timers: pbo-janitor.service drop-in written ('"$udrop"': User='"$jusr"', Group='"$jusr"') (as root)")
                       and any(.[]; .kind == "command" and .command == "timers" and .user == "root" and (.read_only | not))' >/dev/null 2>&1 <<<"$jnew" \
            && ok "janitor started as root: the audit lines (tagged 'as root') and the command's record land in its audit.log and audit.jsonl, appended through runuser -u $jusr" \
            || bad "janitor root audit: argv=$(cat "$RUN/runuser.argv" 2>&1) / log=$anew / json=$jnew"
    else
        skip "janitor started as root (needs root)"
    fi
    # the drop-in follows a changed JANITOR_USER
    jusr2=""; for c in bin backup sys daemon; do
        [[ "$c" != "$jusr" ]] && id "$c" >/dev/null 2>&1 && [[ "$(id -u "$c")" != 0 ]] && getent group "$c" >/dev/null 2>&1 && { jusr2="$c"; break; }
    done
    if [[ -n "$jusr2" ]]; then
        jcfg "JANITOR_USER=$jusr2"; : > "$RUN/sysd/pbo-janitor.timer.enabled"; : > "$RUN/sysd/pbo-janitor.timer.active"; : > "$MOCK_LOG"
        P timers enable default
        [[ $rc == 0 && "$(grep '^User=' "$udrop")" == "User=$jusr2" && "$(changes)" == 'systemctl daemon-reload' ]] \
            && ok "janitor: another JANITOR_USER rewrites the drop-in and reloads (the timer runs already)" || bad "janitor user change: rc=$rc $(changes) $(cat "$udrop")"
    fi
else
    skip "janitor drop-in (no non-root user with a group of its own name)"
fi
# JANITOR_USER pbo-janitor.service cannot run as: 78, nothing written or enabled
res=''
for u in root no-such-user-pbo 'a:b'; do
    reset_units; jcfg "JANITOR_USER=$u"
    P timers enable default
    [[ $rc == 78 && ! -e "$udrop" && -z "$(changes)" ]] || res+="[$u: rc=$rc $(head -c 200 "$RUN/err")] "
done
[[ -z "$res" ]] && ok "janitor: JANITOR_USER root, a user that does not exist, or no user name: 78, no drop-in, nothing enabled" || bad "janitor bad user: $res"
reset_units; jcfg "JANITOR_USER=root"
P timers disable default
[[ $rc == 0 ]] && ok "janitor: disable does not need a valid JANITOR_USER" || bad "janitor disable root: rc=$rc $(cat "$RUN/err")"
unset PBO_JANITOR_ALLOW_ROOT

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" == 0 ]]
