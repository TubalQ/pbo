# shellcheck shell=bash
# lib/timers.sh: pbo's systemd timers, their schedules as config keys (ADR
# 0009, "Portability", MP part 2), and `pbo timers [apply]`.
#
# Each timer's OnCalendar= (and its RandomizedDelaySec=, where the unit has
# one) is a schema key (SCHEDULE_*, lib/config_schema.sh) whose default is the
# value in systemd/<timer>; tests/schedule_config.sh checks that the two agree.
# The unit files are never edited (a reinstall or a package upgrade replaces
# them): a timer whose keys differ from their defaults gets a drop-in,
# <PBO_SYSTEMD_DIR>/<timer>.d/schedule.conf, whose `OnCalendar=` line first
# clears the unit's calendar (OnCalendar= adds to a list) and then sets the
# configured one. A timer whose keys are all at their defaults has no drop-in:
# an old one is removed, and its directory when that leaves it empty (another
# drop-in an admin put there stays; schedule.conf sorts after override.conf,
# so the config wins over `systemctl edit`). Who writes them:
#   - the apply-schedule on_change hook (`pbo config set|unset`, lib/config.sh),
#     for the timers whose keys changed;
#   - `pbo timers apply` (install.sh, the .deb's postinst) and `pbo doctor
#     --fix`, for every timer of the role: a reinstall, or a config edited by
#     hand or in the cluster-shared file, ends with drop-ins that match it.
# After a change systemd reloads its units (daemon-reload). A schedule change
# resets the timer's persistent state: every pbo timer has Persistent=true, and
# systemd computes a calendar timer's next run from its last trigger (the
# stamp file), not from the restart, so a plain restart with a time earlier in
# the day (or week) than the last run would start the job at once. An enabled
# timer whose drop-in changes is therefore stopped before the drop-in is
# written (a stopped timer is not re-armed by the reload), its stamp is cleared
# after the reload (`systemctl clean --what=state`), and it is started again
# when it was running: its next run is the first one of the new calendar from
# now on, and a run missed under the old schedule is not caught up. A disabled
# timer stays disabled, an enabled one that was not running stays stopped (pbo
# never enables or starts a timer of its own accord). Every systemctl call
# goes through _sched_systemctl. A value pbo refuses (the calendar and
# timespan types, _cs_validate) is never written: that timer's drop-in stays as
# it is and the run fails with 78.

# The timer catalogue: every timer pbo ships, once, in the order pbo lists
# them. Everything else is derived from it: the schedule table below
# (SCHED_TIMERS), the short names of `pbo timers enable|disable`
# (TIMER_NAMES), the `default` set (_timers_default_units), the timers `pbo
# timers` shows (_pbo_timer_units), the timers init offers, the ones a PVE
# job's window is compared with (lib/integrate.sh), the list install.sh
# closes with and the package's fallback in prerm (packaging/build-deb.sh).
# Fields:
#   unit | short name | calendar key | delay key (empty: no RandomizedDelaySec)
#   | role | how it is enabled | what it does
# How it is enabled: `default` (in `pbo timers enable default`, and offered
# together by init), `name` (only by its name, or by its own question in init:
# the restore test boots a copy of a guest, the host backup is opt-in), or
# `integration` (`pbo integrate` enables it with the Proxmox integration).
readonly PBO_TIMER_CATALOG='pbo.timer|backup|SCHEDULE_BACKUP||host|default|backups, nightly
pbo-prune.timer|prune|SCHEDULE_PRUNE|SCHEDULE_PRUNE_DELAY|host|default|prune, weekly
pbo-verify.timer|verify|SCHEDULE_VERIFY|SCHEDULE_VERIFY_DELAY|host|default|integrity, weekly, 1/VERIFY_ROTATE of the data per run
pbo-test-restore.timer|test-restore|SCHEDULE_TEST_RESTORE|SCHEDULE_TEST_RESTORE_DELAY|host|name|restore test, weekly, one guest per run
pbo-host-backup.timer|host-backup|SCHEDULE_HOST_BACKUP|SCHEDULE_HOST_BACKUP_DELAY|host|name|this host'"'"'s configuration, daily
pbo-catalog.timer|catalog|SCHEDULE_CATALOG|SCHEDULE_CATALOG_DELAY|host|integration|the catalogue of the PVE storage, every 15 minutes
pbo-janitor.timer|janitor|SCHEDULE_JANITOR|SCHEDULE_JANITOR_DELAY|janitor|default|retention, verify and the freshness check of the repos'

# _timer_catalog [ROLE [HOW]] → the catalogue rows (of ROLE, enabled HOW), one per line
_timer_catalog() {
    local u n c d ro h w
    while IFS='|' read -r u n c d ro h w; do
        [[ -z "${1:-}" || "$ro" == "$1" ]] || continue
        [[ -z "${2:-}" || "$h" == "$2" ]] || continue
        printf '%s|%s|%s|%s|%s|%s|%s\n' "$u" "$n" "$c" "$d" "$ro" "$h" "$w"
    done <<<"$PBO_TIMER_CATALOG"
    return 0
}

# _timer_units [ROLE [HOW]] → the units of the catalogue (of ROLE, enabled HOW)
_timer_units() { local r; while IFS= read -r r; do printf '%s\n' "${r%%|*}"; done < <(_timer_catalog "$@"); }

# the schedule table: unit|calendar key|delay key|role (the role last)
SCHED_TIMERS="$(while IFS='|' read -r _u _n _c _d _ro _; do printf '%s|%s|%s|%s\n' "$_u" "$_c" "$_d" "$_ro"; done <<<"$PBO_TIMER_CATALOG")"
SCHED_DROPIN=schedule.conf
# the values a config change is about to give (the apply-schedule hook: the
# shell still holds the ones load_config read)
declare -gA _SCHED_OVR=()

# _sched_systemctl <args...>: the one way this file calls systemctl.
_sched_systemctl() { systemctl "$@"; }

# _sched_rows [ROLE] → the table rows of ROLE (default PBO_ROLE), one per line.
_sched_rows() {
    local role="${1:-${PBO_ROLE:-host}}" r
    while IFS= read -r r; do [[ "${r##*|}" == "$role" ]] && printf '%s\n' "$r"; done <<<"$SCHED_TIMERS"
    return 0
}

# _sched_units_of KEY... → the timers (of any role) whose schedule the KEYs are.
_sched_units_of() {
    local r u c d k
    while IFS='|' read -r u c d _; do
        for k in "$@"; do [[ "$k" == "$c" || ( -n "$d" && "$k" == "$d" ) ]] && { printf '%s\n' "$u"; break; }; done
    done <<<"$SCHED_TIMERS"
    return 0
}

# _sched_val_r KEY → _CS_R: KEY's effective value (_SCHED_OVR first).
_sched_val_r() {
    if [[ -n "${_SCHED_OVR[$1]+x}" ]]; then
        _CS_R="${_SCHED_OVR[$1]}"; [[ -n "$_CS_R" ]] || _cs_default_r "$1"
    else
        _cs_value_r "$1"
    fi
}

# _sched_dropin UNIT → the drop-in's path.
_sched_dropin() {
    local d="${PBO_SYSTEMD_DIR:-}"
    [[ -n "$d" ]] || { _cs_default_r PBO_SYSTEMD_DIR; d="$_CS_R"; }
    while [[ "$d" == */ && "$d" != / ]]; do d="${d%/}"; done
    printf '%s/%s.d/%s' "$d" "$1" "$SCHED_DROPIN"
}

# _sched_want_r CALKEY DELAYKEY → _SCHED_WANT: the drop-in the timer needs
# (empty: none, its keys are at their defaults); _SCHED_BAD: why a value is
# refused (then nothing may be written).
_sched_want_r() {
    local ck="$1" dk="$2" cal cdef dly='' ddef='' body='' why
    _SCHED_WANT='' _SCHED_BAD=''
    _sched_val_r "$ck"; cal="$_CS_R"; _cs_default_r "$ck"; cdef="$_CS_R"
    if [[ -n "$dk" ]]; then _sched_val_r "$dk"; dly="$_CS_R"; _cs_default_r "$dk"; ddef="$_CS_R"; fi
    if [[ "$cal" != "$cdef" ]] && ! why="$(_cs_validate "$ck" "$cal")"; then _SCHED_BAD="$why"; fi
    if [[ -n "$dk" && "$dly" != "$ddef" ]] && ! why="$(_cs_validate "$dk" "$dly")"; then _SCHED_BAD+="${_SCHED_BAD:+; }$why"; fi
    [[ -z "$_SCHED_BAD" ]] || return 0
    # OnCalendar= is a list: the empty assignment drops the unit's own entry
    [[ "$cal" == "$cdef" ]] || body+=$'OnCalendar=\nOnCalendar='"$cal"$'\n'
    [[ -z "$dk" || "$dly" == "$ddef" ]] || body+="RandomizedDelaySec=$dly"$'\n'
    [[ -n "$body" ]] || return 0
    _SCHED_WANT="# Written by pbo from its config (${ck}${dk:+, $dk}). pbo rewrites or removes
# this file ('pbo config set', 'pbo timers apply', 'pbo doctor --fix'): change
# the keys, not this file.
[Timer]
$body"
}

# _sched_file_is FILE CONTENT: FILE holds exactly CONTENT.
_sched_file_is() {
    [[ -f "$1" && ! -L "$1" ]] || return 1
    local cur
    { IFS= read -r -d '' cur < "$1"; } 2>/dev/null || true
    [[ "$cur" == "$2" ]]
}

# _sched_write FILE CONTENT: replace FILE atomically (_atomic_write, 0644 as
# systemd's own files); its directory is created 0755. A symlink in either
# place is refused: root writes here, and a link would let the write land
# somewhere else. → _SCHED_ERR on failure.
_sched_write() {
    local f="$1" dir
    dir="${f%/*}"; _SCHED_ERR=''
    if [[ -L "$dir" || -L "$f" ]]; then _SCHED_ERR="$( [[ -L "$dir" ]] && echo "$dir" || echo "$f") is a symlink: not written"; return 1; fi
    [[ -d "${dir%/*}" ]] || { _SCHED_ERR="${dir%/*} does not exist (are the units installed?)"; return 1; }
    _atomic_write --no-symlink --mkdir 0755 "$f" 0644 < <(printf '%s' "$2") || { _SCHED_ERR="$_AW_ERR"; return 1; }
}

# _sched_remove FILE: the drop-in goes, and its directory when it is empty then.
_sched_remove() {
    local f="$1"; _SCHED_ERR=''
    [[ ! -L "${f%/*}" ]] || { _SCHED_ERR="${f%/*} is a symlink: not changed"; return 1; }
    rm -f -- "$f" 2>/dev/null || { _SCHED_ERR="cannot remove $f"; return 1; }
    rmdir -- "${f%/*}" 2>/dev/null || true
    return 0
}

# _sched_res UNIT STATUS PATH MESSAGE: one result (SCHED_RES).
_sched_res() { SCHED_RES+=("$1"$'\x1f'"$2"$'\x1f'"$3"$'\x1f'"$4"); }

# _sched_apply [--check] [UNIT...]: bring the drop-ins of the UNITs (default:
# every timer of the role) in line with the config. --check changes nothing
# (doctor); DRY_RUN=1 says what it would change. Results:
#   SCHED_RES    "unit<US>status<US>path<US>message" per timer, status one of
#                ok (as the config wants), written, removed, would-write,
#                would-remove, drift, stale (--check: a drop-in that differs
#                from the config, or one the config no longer wants), bad (a
#                value pbo refuses), failed
#   SCHED_RELOAD none (nothing changed), ok, would, skipped (no systemctl),
#                failed; SCHED_RELOAD_MSG the reason
#   SCHED_RESTARTED  the timers started again (enabled and running ones whose
#                drop-in changed: stopped, stamp cleared, started)
#   SCHED_NFAIL, SCHED_NBAD  counts
# Returns 0, 78 when a value is refused, 69 when a change failed.
_sched_apply() {
    local check=0 dry="${DRY_RUN:-0}" r u ck dk f want have cal changed=() rc=0 sd=0
    # held: enabled timers stopped (or found stopped) before their drop-in
    # changed, in order; up: those that were running and are started again
    local held=() noclean=() idle=()
    local -A up=()
    [[ "${1:-}" == --check ]] && { check=1; shift; }
    declare -ga SCHED_RES=() SCHED_RESTARTED=()
    SCHED_RELOAD=none SCHED_RELOAD_MSG='' SCHED_NFAIL=0 SCHED_NBAD=0
    command -v systemctl >/dev/null 2>&1 && sd=1
    _cs_load
    while IFS='|' read -r u ck dk _; do
        [[ -n "$u" ]] || continue
        if (( $# )) && [[ " $* " != *" $u "* ]]; then continue; fi
        f="$(_sched_dropin "$u")"
        _sched_want_r "$ck" "$dk"; want="$_SCHED_WANT"
        _sched_val_r "$ck"; cal="$_CS_R"
        have=0; [[ -e "$f" || -L "$f" ]] && have=1
        if [[ -n "$_SCHED_BAD" ]]; then
            SCHED_NBAD=$((SCHED_NBAD+1))
            _sched_res "$u" bad "$f" "$_SCHED_BAD: not applied, $u keeps its $( (( have )) && echo "drop-in" || echo "unit's schedule")"
            continue
        fi
        if [[ -n "$want" ]] && _sched_file_is "$f" "$want"; then _sched_res "$u" ok "$f" "$cal (drop-in)"; continue; fi
        if [[ -z "$want" ]] && (( ! have )); then _sched_res "$u" ok "$f" "$cal (default)"; continue; fi
        if (( check )); then
            if [[ -n "$want" ]]; then _sched_res "$u" drift "$f" "$( (( have )) && echo "its drop-in does not match" || echo "has no drop-in for") ${ck}=$cal"
            else _sched_res "$u" stale "$f" "its drop-in is left from another schedule; the config has the default ($cal)"; fi
            continue
        fi
        if [[ "$dry" == 1 ]]; then
            if [[ -n "$want" ]]; then _sched_res "$u" would-write "$f" "would write $f (${ck}=$cal)"
            else _sched_res "$u" would-remove "$f" "would remove $f (back to the default $cal)"; fi
            changed+=("$u"); continue
        fi
        # an enabled timer stops before its drop-in changes: the reload would
        # re-arm a running one from its old stamp (see the top of this file)
        if (( sd )) && _sched_systemctl is-enabled --quiet "$u" >/dev/null 2>&1; then
            if _sched_systemctl is-active --quiet "$u" >/dev/null 2>&1; then
                if ! _sched_systemctl stop "$u" >/dev/null 2>&1; then
                    _sched_res "$u" failed "$f" "could not stop $u before its schedule changes (systemctl stop $u): its drop-in is not changed"
                    SCHED_NFAIL=$((SCHED_NFAIL+1)); continue
                fi
                up[$u]=1
            fi
            held+=("$u")
        fi
        if [[ -n "$want" ]]; then
            if _sched_write "$f" "$want"; then _sched_res "$u" written "$f" "$f written (${ck}=$cal)"; changed+=("$u")
            else _sched_res "$u" failed "$f" "$_SCHED_ERR"; SCHED_NFAIL=$((SCHED_NFAIL+1)); fi
        else
            if _sched_remove "$f"; then _sched_res "$u" removed "$f" "$f removed (back to the default $cal)"; changed+=("$u")
            else _sched_res "$u" failed "$f" "$_SCHED_ERR"; SCHED_NFAIL=$((SCHED_NFAIL+1)); fi
        fi
    done < <(_sched_rows "${PBO_ROLE:-host}")
    if (( ${#changed[@]} )); then
        if [[ "$dry" == 1 ]]; then
            SCHED_RELOAD=would SCHED_RELOAD_MSG="would run systemctl daemon-reload, and stop, reset (clean --what=state) and start again the running enabled ones of: ${changed[*]}"
        elif (( ! sd )); then
            SCHED_RELOAD=skipped SCHED_RELOAD_MSG="no systemctl here: systemd reads the drop-ins when it starts"
        elif _sched_systemctl daemon-reload >/dev/null 2>&1; then
            SCHED_RELOAD=ok SCHED_RELOAD_MSG="systemctl daemon-reload"
            # the stamp goes (last trigger unknown): the next run counts from
            # the start below, not from the last run under the old schedule.
            # Needs systemd 247 or later and a stopped unit.
            for u in "${held[@]+"${held[@]}"}"; do
                [[ " ${changed[*]} " == *" $u "* ]] || continue
                _sched_systemctl clean --what=state "$u" >/dev/null 2>&1 || noclean+=("$u")
            done
        else
            SCHED_RELOAD=failed SCHED_RELOAD_MSG="systemctl daemon-reload failed: the timers keep their old schedule until systemd reloads"
            SCHED_NFAIL=$((SCHED_NFAIL+1))
        fi
    fi
    # what was stopped runs again, also when its write or the reload failed
    for u in "${held[@]+"${held[@]}"}"; do
        if [[ -z "${up[$u]+x}" ]]; then idle+=("$u"); continue; fi
        if _sched_systemctl start "$u" >/dev/null 2>&1; then SCHED_RESTARTED+=("$u")
        else SCHED_NFAIL=$((SCHED_NFAIL+1)); _sched_res "$u" failed "$(_sched_dropin "$u")" "could not start $u again (systemctl start $u)"; fi
    done
    if [[ "$SCHED_RELOAD" == ok ]]; then
        if (( ${#SCHED_RESTARTED[@]} )); then
            SCHED_RELOAD_MSG+=", restarted ${SCHED_RESTARTED[*]} (next run computed from now; a run missed under the old schedule is not caught up)"
        elif (( ${#idle[@]} )); then
            SCHED_RELOAD_MSG+=" (no timer restarted: ${idle[*]} enabled but not running, left stopped)"
        else
            SCHED_RELOAD_MSG+=" (no timer restarted: none of them is enabled)"
        fi
        (( ${#noclean[@]} == 0 )) || SCHED_RELOAD_MSG+="; could not clear the last-trigger stamp of ${noclean[*]} (systemctl clean --what=state needs systemd 247 or later): it starts at once if its new schedule had a run since its last one"
    fi
    (( SCHED_NBAD == 0 )) || rc="$EX_CONFIG"
    (( SCHED_NFAIL == 0 )) || rc="$EX_UNAVAILABLE"
    return "$rc"
}

# _sched_audit: audit-log each drop-in change of the last _sched_apply.
_sched_audit() {
    [[ "${DRY_RUN:-0}" == 1 ]] && return 0
    local r u st f m
    for r in "${SCHED_RES[@]+"${SCHED_RES[@]}"}"; do
        IFS=$'\x1f' read -r u st f m <<<"$r"
        case "$st" in written|removed) audit_log "timers: $u schedule drop-in $st ($f)" ;; esac
    done
    return 0
}

# --- the PVE job window (doctor) -------------------------------------------------
# _sched_minutes_r SPEC → _SM_R: the minutes of the local day at which a
# calendar expression elapses, space-separated; empty when that is not known
# (every minute, or a form only systemd can expand while systemd-analyze is
# missing). Plain HH:MM[:SS] (lists allowed) is read here; wildcards, ranges,
# repetitions and a time zone go to `systemd-analyze calendar --iterations`,
# which prints the next elapses in local time, like a PVE job's next run.
_sched_minutes_r() {
    local s="$1" t='' tz=0 i h m hl ml line
    local -a p=() seenm=()
    _SM_R=''
    case "$s" in
        minutely|'') return 0 ;;
        hourly) for (( i = 0; i < 24; i++ )); do _SM_R+="${_SM_R:+ }$(( i * 60 ))"; done; return 0 ;;
        daily|weekly|monthly|yearly|annually|quarterly|semiannually) _SM_R=0; return 0 ;;
    esac
    read -r -a p <<<"$s"
    for i in "${!p[@]}"; do
        if [[ "${p[i]}" == *:* ]]; then t="${p[i]}"
        elif [[ -n "$t" ]]; then tz=1; fi
    done
    if (( ! tz )) && [[ -z "$t" ]]; then _SM_R=0; return 0; fi   # a date alone: midnight
    if (( ! tz )) && [[ "$t" =~ ^([0-9]{1,2}(,[0-9]{1,2})*):([0-9]{1,2}(,[0-9]{1,2})*)(:[0-9]{1,2}(\.[0-9]+)?)?$ ]]; then
        hl="${BASH_REMATCH[1]}" ml="${BASH_REMATCH[3]}"
        for h in ${hl//,/ }; do
            for m in ${ml//,/ }; do
                (( 10#$h < 24 && 10#$m < 60 )) && _SM_R+="${_SM_R:+ }$(( 10#$h * 60 + 10#$m ))"
            done
        done
        return 0
    fi
    _cs_sd_analyze || return 0
    local tmo=(); command -v timeout >/dev/null 2>&1 && tmo=(timeout 10)
    while IFS= read -r line; do
        [[ "$line" =~ ^[[:space:]]*(Next\ elapse|Iter[a-z.]*\ \#[0-9]+):[[:space:]]+[A-Za-z]+\ [0-9-]+\ ([0-9]{2}):([0-9]{2}) ]] || continue
        m=$(( 10#${BASH_REMATCH[2]} * 60 + 10#${BASH_REMATCH[3]} ))
        [[ -n "${seenm[m]:-}" ]] && continue
        seenm[m]=1; _SM_R+="${_SM_R:+ }$m"
    done < <(LC_ALL=C "${tmo[@]}" systemd-analyze calendar --iterations=96 -- "$s" 2>/dev/null)
    return 0
}

# _sched_hm MINUTE → HH:MM
_sched_hm() { printf '%02d:%02d' $(( $1 / 60 )) $(( $1 % 60 )); }

# --- the next run of a calendar (doctor, timers enable) ---------------------------
# _sched_next_after_r SPEC BASE → _SNA_R: the first time (epoch seconds) after
# BASE (epoch seconds) at which the calendar SPEC elapses, in this host's time
# zone; empty when that cannot be worked out here. systemd-analyze calendar
# --base-time (systemd 250 or later) answers for any form systemd takes. Without
# it only the plain daily forms (HH:MM lists, daily, hourly) are worked out, from
# _sched_minutes_r; a weekday, a date or a repetition is left unknown rather than
# guessed, since a guess earlier than systemd's own run would end doctor's grace
# period for a new setup (lib/init.sh) too soon.
_sched_next_after_r() {
    local s="$1" b="$2" line u p m off day e best=''
    local t=()
    _SNA_R=''
    [[ -n "$s" && "$b" =~ ^[0-9]+$ ]] || return 0
    if _cs_sd_analyze; then
        command -v timeout >/dev/null 2>&1 && t=(timeout 10)
        # the "(in UTC)" line where the local zone has an offset or DST; in a
        # zone at +0 with no DST systemd prints only the "Next elapse" line,
        # named UTC or GMT (GMT is always +0, also where a "Next elapse ... GMT"
        # line comes before the "(in UTC)" one, as in London in winter)
        while IFS= read -r line; do
            if [[ "$line" =~ ^[[:space:]]*(\(in\ UTC\)|Next\ elapse):[[:space:]]+[A-Za-z]+\ ([0-9]{4}-[0-9]{2}-[0-9]{2}\ [0-9]{2}:[0-9]{2}:[0-9]{2})\ (UTC|GMT)[[:space:]]*$ ]]; then
                u="$(date -u -d "${BASH_REMATCH[2]}" +%s 2>/dev/null)" || u=''
                [[ "$u" =~ ^[0-9]+$ ]] && { _SNA_R="$u"; return 0; }
            fi
        done < <(LC_ALL=C "${t[@]}" systemd-analyze calendar --base-time="@$b" --iterations=1 -- "$s" </dev/null 2>/dev/null)
    fi
    p="$s"; [[ "$p" == '*-*-* '* ]] && p="${p#'*-*-* '}"
    case "$p" in
        daily|hourly) ;;
        *) [[ "$p" =~ ^[0-9]{1,2}(,[0-9]{1,2})*:[0-9]{1,2}(,[0-9]{1,2})*(:[0-9]{1,2})?$ ]] || return 0 ;;
    esac
    _sched_minutes_r "$p"
    [[ -n "$_SM_R" ]] || return 0
    day="$(date -d "@$b" +%F 2>/dev/null)" || return 0
    for off in 0 1; do
        (( off == 0 )) || day="$(date -d "$day +1 day" +%F 2>/dev/null)" || return 0
        for m in $_SM_R; do
            # a time the clock skips (a DST change) is not there: skipped
            e="$(date -d "$day $(_sched_hm "$m")" +%s 2>/dev/null)" || continue
            (( e > b )) && { [[ -z "$best" ]] || (( e < best )); } && best="$e"
        done
        [[ -z "$best" ]] || break
    done
    _SNA_R="$best"
}

# _sched_next_any_r SPECS BASE → _SNA_R: the earliest of _sched_next_after_r for
# each calendar in SPECS ("; " between them, as _sched_effective_r joins
# several OnCalendar= entries); empty when one of them is unknown.
_sched_next_any_r() {
    local rest="$1" one best=''
    while [[ -n "$rest" ]]; do
        one="${rest%%; *}"
        if [[ "$rest" == *'; '* ]]; then rest="${rest#*; }"; else rest=''; fi
        _sched_next_after_r "$one" "$2"
        [[ -n "$_SNA_R" ]] || return 0
        [[ -n "$best" ]] && (( best <= _SNA_R )) || best="$_SNA_R"
    done
    _SNA_R="$best"
}

# _sched_spec_r UNIT → _SSP_R: the calendar UNIT runs on: what systemd runs
# (TimersCalendar), else the config's (its SCHEDULE_* key); empty for a unit
# without a schedule key that systemd does not know either.
_sched_spec_r() {
    local row ck
    _SSP_R=''
    _sched_effective_r "$1"
    if [[ -n "$_SE_R" ]]; then _SSP_R="$_SE_R"; return 0; fi
    row="$(_sched_row_of "$1")"
    [[ -n "$row" ]] || return 0
    ck="${row#*|}"; ck="${ck%%|*}"
    _cs_ensure; _sched_val_r "$ck"; _SSP_R="$_CS_R"
}

# _sched_next_r UNIT → _SNX_R: when UNIT runs next (epoch seconds): systemd's
# own NextElapseUSecRealtime when it has one (an active timer), else worked out
# from its calendar from now on; empty when neither is known. The caller says
# whether the timer is enabled: a timer that is not runs at none of these times.
_sched_next_r() {
    local raw e
    _SNX_R=''
    raw="$(_sd_prop "$1" NextElapseUSecRealtime)"
    if [[ -n "$raw" && "$raw" != n/a && "$raw" != 0 ]] && e="$(date -d "$raw" +%s 2>/dev/null)" && [[ "$e" =~ ^[0-9]+$ ]]; then
        _SNX_R="$e"; return 0
    fi
    _sched_spec_r "$1"
    [[ -n "$_SSP_R" ]] || return 0
    _sched_next_any_r "$_SSP_R" "$(date +%s)"; _SNX_R="$_SNA_R"
}

# _sched_when EPOCH → the local time as the timer listings show it (YYYY-MM-DD HH:MM)
_sched_when() { date -d "@$1" '+%Y-%m-%d %H:%M' 2>/dev/null || printf '%s' "$1"; }

# _sched_next_text UNIT NAME NOW → for doctor's "nothing recorded yet" lines:
# when the enabled UNIT runs next ("next run: <time> (UNIT)"), or that it is not
# enabled and how to enable it (NAME: its short name for `pbo timers enable`);
# NOW is the command that runs one at once.
_sched_next_text() {
    if _sched_systemctl is-enabled --quiet "$1" >/dev/null 2>&1; then
        _sched_next_r "$1"
        if [[ -n "$_SNX_R" ]]; then printf "next run: %s (%s), or '%s' now" "$(_sched_when "$_SNX_R")" "$1" "$3"
        else printf "%s is enabled, or '%s' now" "$1" "$3"; fi
    else
        printf "%s is not enabled: 'pbo timers enable %s', or '%s' now" "$1" "$2" "$3"
    fi
}

# --- pbo timers [apply] ----------------------------------------------------------
# _pbo_timer_units → the timers of this role (the catalogue); the ones of the
# Proxmox integration (pbo-catalog.timer) only with it on (PBO_INTEGRATION
# both|integrated).
_pbo_timer_units() {
    local u n c d ro h w
    while IFS='|' read -r u n c d ro h w; do
        [[ "$h" != integration ]] || ! _integration_standalone || continue
        printf '%s\n' "$u"
    done < <(_timer_catalog "${PBO_ROLE:-host}")
    return 0
}

# _sd_prop <unit> <property> → the value (systemctl show), empty if none
_sd_prop() { _sched_systemctl show -p "$2" --value "$1" 2>/dev/null || true; }
# _sd_time <systemd timestamp> → ISO 8601, or empty for none ("n/a", "0", "")
_sd_time() { [[ -n "$1" && "$1" != n/a && "$1" != 0 ]] && date -d "$1" --iso-8601=seconds 2>/dev/null || true; }

# _sched_effective_r UNIT → _SE_R: the calendar systemd runs UNIT on, its
# OnCalendar= entries from TimersCalendar ("; " between several), in systemd's
# normalized form; empty when that is not known (no systemctl, the unit not
# loaded). It can differ from the config: another drop-in in <timer>.d (an
# override.conf from `systemctl edit`, the way to change a time before 0.6), or
# a daemon-reload that did not happen or failed.
_sched_effective_r() {
    local raw e
    _SE_R=''
    command -v systemctl >/dev/null 2>&1 || return 0
    [[ "$(_sd_prop "$1" LoadState)" == loaded ]] || return 0
    raw="$(_sd_prop "$1" TimersCalendar)"
    while [[ "$raw" == *OnCalendar=* ]]; do
        raw="${raw#*OnCalendar=}"; e="${raw%%;*}"
        e="${e%"${e##*[![:space:]]}"}"; e="${e%\}}"; e="${e%"${e##*[![:space:]]}"}"
        [[ -n "$e" ]] && _SE_R+="${_SE_R:+; }$e"
    done
    return 0
}

# _sched_norm_r SPEC → _SN_R: SPEC in systemd's normalized form (what
# TimersCalendar shows: 'Sun 06:30' is 'Sun *-*-* 06:30:00'); empty when
# systemd-analyze cannot be used to tell (then nothing is compared: a plain
# string compare would call '*:0/15' different from its own normal form).
_sched_norm_r() {
    local line t=()
    _SN_R=''
    _cs_sd_analyze || return 0
    command -v timeout >/dev/null 2>&1 && t=(timeout 10)
    while IFS= read -r line; do
        [[ "$line" =~ ^[[:space:]]*Normalized\ form:[[:space:]]*(.*[^[:space:]])[[:space:]]*$ ]] && { _SN_R="${BASH_REMATCH[1]}"; break; }
    done < <(LC_ALL=C "${t[@]}" systemd-analyze calendar -- "$1" </dev/null 2>/dev/null)
    return 0
}

# _sched_differs_r UNIT CALKEY → _SD_R: what systemd runs UNIT on when that is
# known and is not the config's value (normalized on both sides), else empty.
_sched_differs_r() {
    local eff
    _SD_R=''
    _sched_effective_r "$1"; eff="$_SE_R"
    [[ -n "$eff" ]] || return 0
    _sched_val_r "$2"; _sched_norm_r "$_CS_R"
    [[ -n "$_SN_R" && "$eff" != "$_SN_R" ]] && _SD_R="$eff"
    return 0
}

# _sched_row_of UNIT → its table row (empty when UNIT has no schedule key)
_sched_row_of() {
    local r
    while IFS= read -r r; do [[ "${r%%|*}" == "$1" ]] && { printf '%s' "$r"; return 0; }; done <<<"$SCHED_TIMERS"
    return 0
}

# _sched_json UNIT → {key, value, default, source, delay_key, delay, delay_default,
# delay_source, dropin, dropin_present, dropin_current}: the schedule the config
# gives UNIT (null when it has no key).
_sched_json() {
    local row u ck dk v d dv='' dd='' f cur=false pres=false
    row="$(_sched_row_of "$1")"
    [[ -n "$row" ]] || { printf 'null'; return 0; }
    IFS='|' read -r u ck dk _ <<<"$row"
    _cs_load
    _sched_val_r "$ck"; v="$_CS_R"; _cs_default_r "$ck"; d="$_CS_R"
    if [[ -n "$dk" ]]; then _sched_val_r "$dk"; dv="$_CS_R"; _cs_default_r "$dk"; dd="$_CS_R"; fi
    f="$(_sched_dropin "$u")"
    [[ -e "$f" ]] && pres=true
    _sched_want_r "$ck" "$dk"
    if [[ -z "$_SCHED_BAD" ]]; then
        if [[ -n "$_SCHED_WANT" ]]; then _sched_file_is "$f" "$_SCHED_WANT" && cur=true
        elif [[ "$pres" == false ]]; then cur=true; fi
    fi
    jq -cn --arg k "$ck" --arg v "$v" --arg d "$d" --arg s "$(_cfg_key_source "$ck")" \
        --arg dk "$dk" --arg dv "$dv" --arg dd "$dd" --arg ds "$( [[ -n "$dk" ]] && _cfg_key_source "$dk")" \
        --arg f "$f" --argjson pres "$pres" --argjson cur "$cur" '
        def nz: if . == "" then null else . end;
        {key:$k, value:$v, default:$d, source:$s, delay_key:($dk|nz), delay:($dv|nz), delay_default:($dd|nz),
         delay_source:($ds|nz), dropin:$f, dropin_present:$pres, dropin_current:$cur}'
}

rdo_timers() {
    case "${1:-}" in
        "") ;;
        apply) shift; _timers_apply_cmd "$@"; return ;;
        enable|disable) _timers_switch_cmd "$@"; return ;;
        *) die "$EX_USAGE" "timers [apply | enable <set> | disable <set>] (got '$1')" ;;
    esac
    local u svc out='' row ck diff
    while read -r u; do
        svc="${u%.timer}.service"
        # the calendar systemd runs, and whether it is the config's (null: not known)
        _sched_effective_r "$u"; diff=null
        row="$(_sched_row_of "$u")"
        if [[ -n "$row" && -n "$_SE_R" ]]; then
            ck="${row#*|}"; ck="${ck%%|*}"
            _sched_val_r "$ck"; _sched_norm_r "$_CS_R"
            if [[ -n "$_SN_R" ]]; then diff=false; [[ "$_SE_R" == "$_SN_R" ]] || diff=true; fi
        fi
        out+="$(jq -cn --arg unit "$u" --arg svc "$svc" \
            --arg load "$(_sd_prop "$u" LoadState)" --arg file "$(_sd_prop "$u" UnitFileState)" \
            --arg act "$(_sd_prop "$u" ActiveState)" --arg cal "$_SE_R" --argjson diff "$diff" \
            --arg next "$(_sd_time "$(_sd_prop "$u" NextElapseUSecRealtime)")" \
            --arg last "$(_sd_time "$(_sd_prop "$u" LastTriggerUSec)")" \
            --arg sload "$(_sd_prop "$svc" LoadState)" --arg res "$(_sd_prop "$svc" Result)" \
            --arg ex "$(_sd_prop "$svc" ExecMainStatus)" --arg sact "$(_sd_prop "$svc" ActiveState)" \
            --argjson sched "$(_sched_json "$u")" '
            def nz: if . == "" then null else . end;
            ($load == "loaded") as $inst
            | { unit: $unit, service: $svc, installed: $inst,
                enabled: ($file == "enabled"), active: ($act == "active"),
                calendar: ($cal | nz), calendar_differs: $diff,
                schedule: $sched,
                next: ($next | nz), last: ($last | nz),
                last_result: (if $inst and $sload == "loaded" and ($last != "") then ($res | nz) else null end),
                last_exit: (if $inst and ($last != "") and ($ex | test("^[0-9]+$")) then ($ex | tonumber) else null end),
                running: ($sact == "activating" or $sact == "active") }')" || die "$EX_SOFTWARE" "timers: could not read $u"
        out+=$'\n'
    done < <(_pbo_timer_units)
    out="$(printf '%s' "$out" | jq -cs '{status:"ok", ok:true, timers:.}')"
    if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then json_emit "$out"; return "$EX_OK"; fi
    { printf 'TIMER\tSTATE\tSCHEDULE\tSOURCE\tNEXT\tLAST\tRESULT\n'
      jq -r '.timers[] | [ .unit, (if .installed | not then "not installed" elif .enabled then "enabled" else "disabled" end),
              (.calendar // .schedule.value // "-"), (.schedule.source // "-"),
              ((.next // "-") | .[0:16] | sub("T";" ")), ((.last // "-") | .[0:16] | sub("T";" ")),
              (.last_result // "-") ] | @tsv' <<<"$out"; } | { column -t -s $'\t' 2>/dev/null || cat; }
    jq -r '.timers[] | select(.schedule != null and (.schedule.dropin_current | not))
        | "note: \(.unit): \(.schedule.dropin) does not match the config (pbo timers apply, or pbo doctor --fix, rewrites it)"' <<<"$out"
    # SCHEDULE is what systemd runs: say so where the config says otherwise
    jq -r '.timers[] | select(.installed and .schedule != null and .schedule.dropin_current and .calendar_differs == true)
        | "note: \(.unit): systemd runs \(.calendar), the config says \(.schedule.value) (another drop-in in \(.unit).d, e.g. an override.conf from systemctl edit, sets OnCalendar=, or a daemon-reload is pending)"' <<<"$out"
}

# pbo timers apply: the drop-ins of every timer of the role from the config
# (install.sh runs it after installing the units, so a reinstall keeps a
# custom schedule). On a janitor it stays root (lib/appendonly.sh _role_check):
# the drop-ins are root's, in the systemd directory; its audit lines reach the
# janitor's log through JANITOR_USER (_janitor_audit_flush).
_timers_apply_cmd() {
    (( $# == 0 )) || die "$EX_USAGE" "timers apply (got '$1')"
    # `timers` is a read-only command in the audit record; apply changes files
    AUDIT_RW_OVERRIDE=1
    local rc=0 r u st f m res=''
    _sched_apply || rc=$?
    _sched_audit
    if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then
        for r in "${SCHED_RES[@]+"${SCHED_RES[@]}"}"; do res+="$r"$'\x1e'; done
        json_emit "$(jq -cn --arg r "$res" --arg rl "$SCHED_RELOAD" --arg rm "$SCHED_RELOAD_MSG" \
            --arg rs "${SCHED_RESTARTED[*]-}" --argjson rc "$rc" --argjson dry "${DRY_RUN:-0}" '
            [ $r | split("\u001e")[] | select(length > 0) | split("\u001f") | {unit:.[0], status:.[1], dropin:.[2], message:.[3]} ] as $t
            | {status:(if $rc == 0 then "ok" else "failed" end), ok:($rc == 0), dry_run:($dry == 1),
               changed:any($t[]; .status | IN("written","removed","would-write","would-remove")),
               timers:$t, reload:$rl, reload_message:(if $rm == "" then null else $rm end),
               restarted:($rs | split(" ") | map(select(length > 0)))}')"
    else
        for r in "${SCHED_RES[@]+"${SCHED_RES[@]}"}"; do
            IFS=$'\x1f' read -r u st f m <<<"$r"
            case "$st" in
                ok) printf '%s: %s\n' "$u" "$m" ;;
                bad|failed) printf '%s: FAILED: %s\n' "$u" "$m" ;;
                *) printf '%s: %s\n' "$u" "$m" ;;
            esac
        done
        [[ "$SCHED_RELOAD" == none ]] || printf '%s\n' "$SCHED_RELOAD_MSG"
        (( ${#SCHED_RESTARTED[@]} == 0 )) || printf 'restarted: %s\n' "${SCHED_RESTARTED[*]}"
    fi
    if (( rc )); then PBO_ERROR_LOGGED=1; log_error "timers apply: ${SCHED_NBAD} refused value(s), ${SCHED_NFAIL} failed step(s) (see above)"; fi
    return "$rc"
}

# --- pbo timers enable|disable <set> ---------------------------------------------------
# Which timers run is the operator's choice, made with `pbo init` (0.7) or with
# these two commands: install.sh, the packages and `pbo _post-install` never
# enable or disable a timer, and an upgrade keeps the ones that run.
# A set is `default`, `all` (disable only) or names: the short names of
# TIMER_NAMES or the units themselves, several at once. `default` is
# pbo.timer, pbo-prune.timer and pbo-verify.timer on a host (pbo.timer also
# with the Proxmox integration on: it runs the only scheduled `ingest
# --pending` and the catalogue refresh after it), pbo-janitor.timer on a
# janitor. pbo-test-restore.timer is in no implicit set: it boots a copy of a
# guest, so it is enabled only by its name (`all` names it to disable it,
# which is always safe). Neither is pbo-host-backup.timer (the daily
# `backup-host`): an upgrade must not start backing up the host's
# configuration on its own, so it is enabled by its name or by pbo init.
# enable: on a janitor the User=/Group= drop-in of pbo-janitor.service from
# JANITOR_USER first (the manual `systemctl edit` a .deb janitor needed), then
# the drop-in sync of `timers apply` (a timer starts on the schedule the
# config says), then `systemctl enable --now` (a timer that is enabled but
# stopped is only started). A timer that is not running gets its last-trigger
# stamp cleared first (`systemctl clean --what=state`, as _sched_apply does
# after a schedule change): every pbo timer has Persistent=true, and
# `disable --now` leaves the stamp, so a run its calendar had while it was off
# would start the job the moment it is enabled again (a backup that stops
# stop-mode guests, a restore test that boots a copy) instead of at its next
# scheduled time. Its next run then counts from now, and a run missed while it
# was off is not caught up. Where clean is not supported (systemd before 247)
# the timer is still enabled, and the output, the JSON and the audit line say
# that it may start at once. disable: `systemctl disable --now` (one that runs
# without being enabled is only stopped). A timer already in the wanted state
# gets no call that changes anything: only the two queries that tell. The
# global --dry-run shows the plan and changes nothing. One audit line per
# change; on a janitor started as root (it stays root, _role_check) the lines
# reach the janitor's own audit log through JANITOR_USER, tagged "(as root)"
# (_janitor_audit_flush). Every systemctl call goes through _sched_systemctl.

# the short names, and the unit each one names (from the catalogue)
TIMER_NAMES="$(while IFS='|' read -r _u _n _; do printf '%s|%s\n' "$_n" "$_u"; done <<<"$PBO_TIMER_CATALOG")"
readonly TIMER_NAMES
# the service the janitor's timer starts, and its drop-in with User= and Group=
readonly TIMER_JANITOR_SERVICE=pbo-janitor.service
readonly TIMER_USER_DROPIN=user.conf

# _timers_unit_of WORD → the unit WORD names (a short name or the unit), empty for none
_timers_unit_of() {
    local n u
    while IFS='|' read -r n u; do
        [[ "$1" == "$n" || "$1" == "$u" ]] && { printf '%s' "$u"; return 0; }
    done <<<"$TIMER_NAMES"
    return 0
}

# _timers_default_units [ROLE] → the timers of the `default` set of ROLE (this
# machine's role without one), from the catalogue
_timers_default_units() { _timer_units "${1:-${PBO_ROLE:-host}}" default; }

# _timers_set VERB WORD... → TM_SET: the units the words name, each once, in
# the order of SCHED_TIMERS. Exits 64 for a word that names no timer of this
# role (or none at all).
_timers_set() {
    local verb="$1" role="${PBO_ROLE:-host}" w u r n names='' sets=default
    shift
    local -A want=()
    while IFS='|' read -r n _; do names+="${names:+, }$n"; done <<<"$TIMER_NAMES"
    [[ "$verb" == disable ]] && sets="default, all"
    (( $# )) || die "$EX_USAGE" "timers $verb <set>: $sets, or one or more of $names (or the unit names)"
    for w in "$@"; do
        case "$w" in
            default) while IFS= read -r u; do want[$u]=1; done < <(_timers_default_units "$role") ;;
            all)
                [[ "$verb" == disable ]] || die "$EX_USAGE" "timers enable all: there is no such set: pbo-test-restore.timer boots a copy of a guest, so it is enabled only by its name (timers enable default, or name the timers)"
                while IFS='|' read -r u _; do want[$u]=1; done < <(_sched_rows "$role") ;;
            *)
                u="$(_timers_unit_of "$w")"
                [[ -n "$u" ]] || die "$EX_USAGE" "timers $verb: unknown timer '$w' ($sets, or one or more of $names, or the unit names)"
                r="$(_sched_row_of "$u")"; r="${r##*|}"
                [[ "$r" == "$role" ]] || die "$EX_USAGE" "timers $verb: $u is a timer of a $r, this machine is a $role (PBO_ROLE)"
                want[$u]=1 ;;
        esac
    done
    TM_SET=()
    while IFS='|' read -r u _; do [[ -n "${want[$u]+x}" ]] && TM_SET+=("$u"); done <<<"$SCHED_TIMERS"
    return 0
}

# _timers_user_dropin → the drop-in of pbo-janitor.service with User= and Group=
_timers_user_dropin() {
    local f; f="$(_sched_dropin "$TIMER_JANITOR_SERVICE")"
    printf '%s/%s' "${f%/*}" "$TIMER_USER_DROPIN"
}

# _timers_janitor_user_r → _TJ_USER: JANITOR_USER as pbo-janitor.service may run
# as it: a plain user name (it goes into a unit file), a user that exists, not
# root (a prune as root leaves repo files rest-server cannot read), with a
# group of the same name (the group the janitor's config is readable by,
# lib/perms.sh). Exits 78 otherwise, before anything is changed.
_timers_janitor_user_r() {
    local ju="${JANITOR_USER:-}" uid
    _TJ_USER=''
    [[ "$ju" =~ ^[A-Za-z_][A-Za-z0-9_.-]{0,31}$ ]] \
        || die "$EX_CONFIG" "timers enable: JANITOR_USER '$ju' is not a user name (letters, digits, '.', '_', '-'; a letter or '_' first)"
    uid="$(id -u -- "$ju" 2>/dev/null)" \
        || die "$EX_CONFIG" "timers enable: JANITOR_USER '$ju' does not exist: set it to the user rest-server runs as (pbo config set JANITOR_USER <user>)"
    [[ "$uid" != 0 ]] || die "$EX_CONFIG" "timers enable: JANITOR_USER '$ju' is root: the janitor never runs as root (a prune as root leaves repo files rest-server cannot read)"
    if command -v getent >/dev/null 2>&1 && ! getent group "$ju" >/dev/null 2>&1; then
        die "$EX_CONFIG" "timers enable: there is no group '$ju': $TIMER_JANITOR_SERVICE runs with the group named like JANITOR_USER, the one the janitor's config is readable by"
    fi
    _TJ_USER="$ju"
}

# _timers_change_text CHANGE [would [RESET]] → what a change does, for the
# listing and the audit line; RESET=1: the last-trigger stamp is cleared first
_timers_change_text() {
    if [[ "${2:-}" == would ]]; then
        local rs=''; [[ "${3:-0}" == 1 ]] && rs='reset its last-trigger stamp, '
        case "$1" in
            enable) printf 'would %senable and start' "$rs" ;;
            start) [[ -n "$rs" ]] && printf 'would reset its last-trigger stamp and start (it is enabled)' || printf 'would start (it is enabled)' ;;
            disable) printf 'would disable and stop' ;; stop) printf 'would stop (it is not enabled)' ;;
        esac
        return 0
    fi
    case "$1" in
        enable) printf 'enabled and started' ;;  start) printf 'started (it was enabled)' ;;
        disable) printf 'disabled and stopped' ;; stop) printf 'stopped (it was not enabled)' ;;
    esac
}

# _timers_switch_cmd enable|disable WORD...: `pbo timers enable|disable <set>`.
# Exits 64 for a word that names no timer, 78 for a JANITOR_USER pbo-janitor.service
# cannot run as or a schedule value pbo refuses (for a timer of the set:
# nothing is enabled), 69 when a systemctl call failed.
_timers_switch_cmd() {
    local rc=0
    _timers_switch "$@" || rc=$?
    _timers_switch_report
    if (( TM_NFAIL )); then PBO_ERROR_LOGGED=1; log_error "timers $TM_VERB: $TM_NFAIL timer(s) could not be changed (see above)"; fi
    return "$rc"
}

# _timers_switch enable|disable WORD...: the work of `pbo timers
# enable|disable`, without its output, so that another command can switch a
# timer the same way (`pbo integrate prepare` enables pbo-catalog.timer
# through it). Refusals stop pbo as described above (die); TM_RETRY names the
# command to run again in their text (default: pbo timers <verb>).
# TM_SYNC=set: an enable syncs the drop-ins of the timers it enables only, not
# every timer of the role (another command that switches one timer leaves the
# others as they are). Results:
#   TM_VERB, TM_SET (the units), TM_SCHED (1: the drop-ins were synced first)
#   TM_RES       "unit<US>change<US>ok<US>enabled<US>active<US>next<US>error<US>
#                stamp<US>note" per timer: change none|enable|start|disable|stop,
#                ok 1|0, the state after it (a dry run: the one it would have),
#                the next run (ISO 8601, empty: not known), stamp would|ok|failed
#                or empty (see _timers_change_text)
#   TM_NOTES     notes for the operator (a stamp that could not be cleared)
#   TM_UD_STATUS, TM_UD_PATH  the janitor's User= drop-in (empty: none here)
#   TM_CHANGED   1 when something changed (a dry run: would change)
#   TM_NFAIL     the timers whose systemctl call failed
#   SCHED_RES, SCHED_RELOAD, SCHED_RELOAD_MSG  the drop-in sync (_sched_apply)
# Returns 0, or 69 when a systemctl call failed (TM_NFAIL).
_timers_switch() {
    local verb="$1"; shift
    TM_VERB="$verb" TM_SCHED=0 TM_CHANGED=0 TM_NFAIL=0 TM_UD_STATUS='' TM_UD_PATH=''
    declare -ga TM_RES=() TM_NOTES=()
    _timers_set "$verb" "$@"
    local again="${TM_RETRY:-pbo timers $verb}"
    command -v systemctl >/dev/null 2>&1 || die "$EX_UNAVAILABLE" "timers $verb: systemctl not found (pbo's timers are systemd units)"
    # `timers` is a read-only command in the audit record; these change units
    AUDIT_RW_OVERRIDE=1
    local dry="${DRY_RUN:-0}" u st f m r stop='' stopbad=0 nfail=0 chg=0 sched=0
    local ud_status='' ud_path='' ud_want=''
    _TJ_USER=''
    [[ "$verb" == enable ]] && sched=1
    # the janitor's service runs as JANITOR_USER: its drop-in first, so the
    # reload of the schedule sync reads it too
    if (( sched )) && [[ " ${TM_SET[*]} " == *" pbo-janitor.timer "* ]]; then
        _timers_janitor_user_r
        ud_path="$(_timers_user_dropin)"
        ud_want="# Written by pbo from its config (JANITOR_USER) when 'pbo timers enable' enables
# pbo-janitor.timer: change the key and enable it again, not this file.
[Service]
User=$_TJ_USER
Group=$_TJ_USER
"
        if _sched_file_is "$ud_path" "$ud_want"; then ud_status=ok
        elif [[ "$dry" == 1 ]]; then ud_status=would-write; chg=1
        elif _sched_write "$ud_path" "$ud_want"; then
            ud_status=written; chg=1
            audit_log "timers: $TIMER_JANITOR_SERVICE drop-in written ($ud_path: User=$_TJ_USER, Group=$_TJ_USER)"
        else
            die "$EX_UNAVAILABLE" "timers enable: cannot write $ud_path ($_SCHED_ERR): nothing was enabled"
        fi
        TM_UD_STATUS="$ud_status" TM_UD_PATH="$ud_path"
    fi
    # the schedules as the config says before a timer starts on them
    declare -ga SCHED_RES=()
    SCHED_RELOAD=none SCHED_RELOAD_MSG=''
    if (( sched )); then
        if [[ "${TM_SYNC:-all}" == set ]]; then _sched_apply "${TM_SET[@]}" || true; else _sched_apply || true; fi
        _sched_audit
        for r in "${SCHED_RES[@]+"${SCHED_RES[@]}"}"; do
            IFS=$'\x1f' read -r u st f m <<<"$r"
            case "$st" in
                written|removed|would-write|would-remove) chg=1 ;;
                bad|failed)
                    [[ " ${TM_SET[*]} " == *" $u "* ]] || continue
                    stop+="${stop:+; }$u: $m"; [[ "$st" == bad ]] && stopbad=1 ;;
            esac
        done
        [[ "$SCHED_RELOAD" != failed ]] || stop+="${stop:+; }$SCHED_RELOAD_MSG"
        # the service's drop-in needs a reload of its own when the schedules had none
        if [[ "$ud_status" == written && "$SCHED_RELOAD" != ok ]] && ! _sched_systemctl daemon-reload >/dev/null 2>&1; then
            stop+="${stop:+; }systemctl daemon-reload failed: $TIMER_JANITOR_SERVICE would not run as $_TJ_USER yet"
        fi
        if [[ -n "$stop" ]]; then
            local code="$EX_UNAVAILABLE"; (( stopbad )) && code="$EX_CONFIG"
            die "$code" "timers enable: $stop; nothing was enabled (fix it, then run '$again' again)"
        fi
    fi
    # each timer: its state, the change it needs, the change
    local -a res=() notes=()
    local en act ch ok err ne na nx rst note how
    for u in "${TM_SET[@]}"; do
        en=0 act=0
        _sched_systemctl is-enabled --quiet "$u" >/dev/null 2>&1 && en=1
        _sched_systemctl is-active --quiet "$u" >/dev/null 2>&1 && act=1
        if (( sched )); then
            if (( en && act )); then ch=none; elif (( en )); then ch=start; else ch=enable; fi
        else
            if (( ! en && ! act )); then ch=none; elif (( en )); then ch=disable; else ch=stop; fi
        fi
        ok=1 err='' rst='' note=''
        [[ "$ch" == none ]] || chg=1
        # rst: the last-trigger stamp of a timer that is not running is
        # cleared before it starts (see above; clean needs a stopped unit, and
        # one that runs already is armed): would, ok, failed, or '' (not here)
        [[ ( "$ch" == enable || "$ch" == start ) && "$act" == 0 ]] && rst=would
        if [[ "$ch" != none && "$dry" != 1 ]]; then
            if [[ "$rst" == would ]]; then
                if _sched_systemctl clean --what=state "$u" >/dev/null 2>&1; then rst=ok
                else
                    rst=failed
                    note="could not clear the last-trigger stamp of $u (systemctl clean --what=state needs systemd 247 or later): it starts at once if its schedule had a run while it was off"
                fi
            fi
            case "$ch" in
                enable)  err="$(_sched_systemctl enable --now "$u" 2>&1)" || ok=0 ;;
                start)   err="$(_sched_systemctl start "$u" 2>&1)" || ok=0 ;;
                disable) err="$(_sched_systemctl disable --now "$u" 2>&1)" || ok=0 ;;
                stop)    err="$(_sched_systemctl stop "$u" 2>&1)" || ok=0 ;;
            esac
            if (( ok )); then
                err=''
                how="systemctl $ch"
                if [[ "$ch" == enable || "$ch" == disable ]]; then how+=" --now $u"; else how+=" $u"; fi
                case "$rst" in
                    ok) how="systemctl clean --what=state $u, $how" ;;
                    failed) how+="; could not clear its last-trigger stamp: systemctl clean --what=state needs systemd 247 or later" ;;
                esac
                audit_log "timers: $u $(_timers_change_text "$ch") ($how)"
                [[ -z "$note" ]] || notes+=("$note")
            else
                nfail=$((nfail+1)) note=''
                err="${err%%$'\n'*}"; err="systemctl $ch $u failed${err:+: $err}"
            fi
        fi
        # the state after it (a dry run: the one it would have)
        ne="$en" na="$act"
        if (( ok )); then
            case "$ch" in enable) ne=1 na=1 ;; start) na=1 ;; disable) ne=0 na=0 ;; stop) na=0 ;; esac
        fi
        nx=''
        if (( ne )); then _sched_next_r "$u"; [[ -z "$_SNX_R" ]] || nx="$(date -d "@$_SNX_R" --iso-8601=seconds 2>/dev/null)"; fi
        res+=("$u"$'\x1f'"$ch"$'\x1f'"$ok"$'\x1f'"$ne"$'\x1f'"$na"$'\x1f'"$nx"$'\x1f'"$err"$'\x1f'"$rst"$'\x1f'"$note")
    done
    TM_RES=("${res[@]}") TM_NOTES=("${notes[@]+"${notes[@]}"}")
    TM_SCHED="$sched" TM_CHANGED="$chg" TM_NFAIL="$nfail"
    (( nfail == 0 )) || return "$EX_UNAVAILABLE"
    return 0
}

# _timers_switch_report: the output of `pbo timers enable|disable` for the
# last _timers_switch: the JSON object, or the drop-ins, the reload and a
# table of the timers with their new state and next run.
_timers_switch_report() {
    local verb="$TM_VERB" dry="${DRY_RUN:-0}" sched="$TM_SCHED" nfail="$TM_NFAIL" chg="$TM_CHANGED"
    local ud_status="$TM_UD_STATUS" ud_path="$TM_UD_PATH" u st f m r ch ok ne na nx err rst note
    local -a res=("${TM_RES[@]+"${TM_RES[@]}"}") notes=("${TM_NOTES[@]+"${TM_NOTES[@]}"}")
    if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then
        local rs='' sr=''
        for r in "${res[@]}"; do rs+="$r"$'\x1e'; done
        for r in "${SCHED_RES[@]+"${SCHED_RES[@]}"}"; do sr+="$r"$'\x1e'; done
        json_emit "$(jq -cn --arg v "$verb" --arg rs "$rs" --arg sr "$sr" --argjson sched "$sched" --argjson dry "$dry" \
            --arg rl "$SCHED_RELOAD" --arg rm "$SCHED_RELOAD_MSG" --arg up "$ud_path" --arg uu "$_TJ_USER" --arg us "$ud_status" \
            --argjson nfail "$nfail" --argjson changed "$chg" '
            def nz: if . == "" then null else . end;
            [ $rs | split("\u001e")[] | select(length > 0) | split("\u001f")
              | {unit:.[0], change:(if .[1] == "none" then null else .[1] end),
                 applied:(.[1] != "none" and $dry == 0 and .[2] == "1"),
                 enabled:(.[3] == "1"), active:(.[4] == "1"), next:(.[5] | nz), error:(.[6] | nz),
                 stamp_reset:(if .[7] == "ok" then true elif .[7] == "failed" then false else null end), note:(.[8] // "" | nz)} ] as $t
            | {status:(if $nfail == 0 then "ok" else "failed" end), ok:($nfail == 0), action:$v,
               set:[$t[].unit], changed:($changed == 1), timers:$t,
               schedule:(if $sched == 1 then
                   {timers:[ $sr | split("\u001e")[] | select(length > 0) | split("\u001f") | {unit:.[0], status:.[1], dropin:.[2], message:.[3]} ],
                    reload:$rl, reload_message:($rm | nz)} else null end),
               service_dropin:(if $us == "" then null else {unit:"pbo-janitor.service", path:$up, user:$uu, group:$uu, status:$us} end)}')"
    else
        [[ "$dry" != 1 ]] || printf '(dry run: nothing is changed; each timer with the state it would have)\n'
        for r in "${SCHED_RES[@]+"${SCHED_RES[@]}"}"; do
            IFS=$'\x1f' read -r u st f m <<<"$r"
            case "$st" in
                written|removed|would-write|would-remove) printf '%s: %s\n' "$u" "$m" ;;
                bad|failed) printf '%s: FAILED: %s\n' "$u" "$m" ;;
            esac
        done
        [[ "$SCHED_RELOAD" == none ]] || printf '%s\n' "$SCHED_RELOAD_MSG"
        case "$ud_status" in
            written) printf '%s: runs as %s (User=, Group=): %s written\n' "$TIMER_JANITOR_SERVICE" "$_TJ_USER" "$ud_path" ;;
            would-write) printf '%s: would write %s (User=%s, Group=%s)\n' "$TIMER_JANITOR_SERVICE" "$ud_path" "$_TJ_USER" "$_TJ_USER" ;;
            ok) printf '%s: runs as %s (User=, Group=: %s)\n' "$TIMER_JANITOR_SERVICE" "$_TJ_USER" "$ud_path" ;;
        esac
        local state text
        { printf 'TIMER\tSTATE\tCHANGE\tNEXT\n'
          for r in "${res[@]}"; do
              IFS=$'\x1f' read -r u ch ok ne na nx err rst note <<<"$r"
              if (( ne && na )); then state=enabled; elif (( ne )); then state="enabled, stopped"
              elif (( na )); then state="disabled, running"; else state=disabled; fi
              if [[ "$ok" != 1 ]]; then text="FAILED: $err"
              elif [[ "$ch" == none ]]; then text="none (already $( (( sched )) && echo "enabled and running" || echo disabled))"
              elif [[ "$dry" == 1 ]]; then text="$(_timers_change_text "$ch" would "$([[ "$rst" == would ]] && echo 1 || echo 0)")"
              else text="$(_timers_change_text "$ch")"; fi
              nx="${nx:0:16}"; nx="${nx/T/ }"
              printf '%s\t%s\t%s\t%s\n' "$u" "$state" "$text" "${nx:--}"
          done; } | { column -t -s $'\t' 2>/dev/null || cat; }
        for r in "${notes[@]+"${notes[@]}"}"; do printf 'note: %s\n' "$r"; done
        if (( sched )) && [[ " ${TM_SET[*]} " == *" pbo-test-restore.timer "* ]]; then
            printf 'note: pbo-test-restore.timer restores and boots a throwaway copy of a guest on its schedule (TR_PER_RUN guests a run, network cut off)\n'
        fi
    fi
    return 0
}

# --- doctor --------------------------------------------------------------------------
# _sched_root_pass: a janitor started as root drops to JANITOR_USER before it
# writes anything (_role_check), and the drop-ins are root's: `doctor --fix`
# applies them here, right before the re-exec, and hands the result to the
# doctor that runs as JANITOR_USER (PBO_SCHED_FIX_REPORT, PBO_SCHED_FIXED=1),
# as the permission pass does (lib/perms.sh _perm_root_pass).
_sched_root_pass() {
    [[ "${PBO_SCHED_FIXED:-0}" == 1 ]] && return 0
    local a seen=0 args=() dry="${DRY_RUN:-0}" r rep=''
    for a in "${PBO_ORIG_ARGS[@]+"${PBO_ORIG_ARGS[@]}"}"; do
        if (( seen )); then args+=("$a"); elif [[ "$a" == doctor ]]; then seen=1; fi
    done
    _doctor_args "${args[@]+"${args[@]}"}" || { DRY_RUN="$dry"; return 0; }
    (( DOCTOR_FIX && ! DOCTOR_PERMS_ONLY )) || { DRY_RUN="$dry"; return 0; }
    _sched_apply || true
    for r in "${SCHED_RES[@]+"${SCHED_RES[@]}"}"; do rep+="${r//$'\n'/ }"$'\n'; done
    [[ "$SCHED_RELOAD" == none ]] || rep+="reload"$'\x1f'"$SCHED_RELOAD"$'\x1f'$'\x1f'"$SCHED_RELOAD_MSG"$'\n'
    export PBO_SCHED_FIXED=1 PBO_SCHED_FIX_REPORT="$rep"
    DRY_RUN="$dry"
}

# _doctor_schedule <ok> <bad> <warn> → DSC_LINES, DSC_PROBLEMS, DSC_WARNS: the
# timer schedules. With --fix the drop-ins are applied first (FIXED / WOULD
# FIX; on a janitor started as root that ran before the re-exec). Then: a
# drop-in that does not match the config (drift) or that the config no longer
# wants (stale) is a WARN (the timer runs, on another schedule than the config
# says), a value pbo refuses a WARN (config check names it too), a timer whose
# unit files systemd has not reloaded yet (NeedDaemonReload) a WARN, one whose
# calendar in systemd (TimersCalendar) is not the config's a WARN; else one OK
# line. A janitor's root pass is audit-logged here, by the re-exec'd doctor.
_doctor_schedule() {
    local ok="$1" bad="$2" warn="$3" r u st f m custom=() n=0 by='' row ck
    DSC_LINES=() DSC_PROBLEMS=0 DSC_WARNS=0
    if (( DOCTOR_FIX )); then
        local -a fixres=()
        if _is_janitor && [[ "${PBO_SCHED_FIXED:-0}" == 1 ]]; then
            # root applied them before the re-exec and wrote no audit line (it
            # writes nothing into the janitor user's LOG_DIR): this doctor,
            # running as JANITOR_USER, records them, as the permission pass's
            by=" (as root, before dropping to ${JANITOR_USER:-restic})"
            while IFS= read -r r; do [[ -n "$r" ]] && fixres+=("$r"); done <<<"${PBO_SCHED_FIX_REPORT:-}"
        elif ! _is_janitor || [[ "$EUID" == 0 ]]; then
            _sched_apply || true
            _sched_audit
            fixres=("${SCHED_RES[@]+"${SCHED_RES[@]}"}")
            [[ "$SCHED_RELOAD" == none ]] || fixres+=("reload"$'\x1f'"$SCHED_RELOAD"$'\x1f'$'\x1f'"$SCHED_RELOAD_MSG")
        fi
        for r in "${fixres[@]+"${fixres[@]}"}"; do
            IFS=$'\x1f' read -r u st f m <<<"$r"
            if [[ "$u" == reload ]]; then   # the daemon-reload record (st: SCHED_RELOAD)
                case "$st" in
                    ok) DSC_LINES+=("  ${C_G:-}FIXED${C_0:-} $m") ;;
                    would) DSC_LINES+=("  ${C_Y:-}WOULD FIX${C_0:-} $m") ;;
                    *) DSC_LINES+=("$warn  $m"); DSC_WARNS=$((DSC_WARNS+1)) ;;
                esac
                continue
            fi
            case "$st" in
                written|removed)
                    DSC_LINES+=("  ${C_G:-}FIXED${C_0:-} $u: $m")
                    # (the other branch audited them in _sched_audit; a dry run
                    # reports would-* only)
                    [[ -z "$by" ]] || audit_log "timers: $u schedule drop-in $st ($f)$by" ;;
                would-write|would-remove) DSC_LINES+=("  ${C_Y:-}WOULD FIX${C_0:-} $u: $m") ;;
                failed) DSC_LINES+=("$warn  $u: $m"); DSC_WARNS=$((DSC_WARNS+1)) ;;
            esac
            # doctor --json lists the changes (`changes`, next to the permission
            # fixes): {name: the timer, path: its drop-in, change, applied}
            case "$st" in
                written|removed|would-write|would-remove)
                    DP_CHANGES_JSON="$(jq -c --arg u "$u" --arg f "$f" --arg st "${st#would-}" --argjson ap "$( [[ "$st" == would-* ]] && echo false || echo true )" \
                        '(. // []) + [{name:$u, path:$f, change:("schedule drop-in " + (if $st == "remove" or $st == "removed" then "removed" else "written" end)), from:null, to:null, applied:$ap}]' <<<"$DP_CHANGES_JSON")" ;;
            esac
        done
    fi
    _sched_apply --check || true
    for r in "${SCHED_RES[@]+"${SCHED_RES[@]}"}"; do
        IFS=$'\x1f' read -r u st f m <<<"$r"
        case "$st" in
            ok)
                # the drop-in is as the config says; whether systemd runs it is
                # its own question: a reload that did not happen (also after a
                # drop-in was removed), or another drop-in that sets OnCalendar=
                row="$(_sched_row_of "$u")"; ck="${row#*|}"; ck="${ck%%|*}"
                if [[ "$(_sd_prop "$u" NeedDaemonReload)" == yes ]]; then
                    DSC_LINES+=("$warn  $u: systemd has not reloaded its unit files since they changed, so its schedule may not be the config's yet (systemctl daemon-reload)"); DSC_WARNS=$((DSC_WARNS+1))
                    continue
                fi
                _sched_differs_r "$u" "$ck"
                if [[ -n "$_SD_R" ]]; then
                    _sched_val_r "$ck"
                    DSC_LINES+=("$warn  $u: systemd runs $_SD_R, the config says $_CS_R (another drop-in in $u.d such as override.conf from systemctl edit sets OnCalendar=, or a daemon-reload is pending)"); DSC_WARNS=$((DSC_WARNS+1))
                    continue
                fi
                n=$((n+1))
                [[ "$m" == *"(drop-in)" ]] && custom+=("$u ${m% (drop-in)}") ;;
            drift|stale) DSC_LINES+=("$warn  $u $m: 'pbo doctor --fix' (or 'pbo timers apply') $( [[ "$st" == drift ]] && echo writes || echo removes) $f"); DSC_WARNS=$((DSC_WARNS+1)) ;;
            bad) DSC_LINES+=("$warn  $u: $m"); DSC_WARNS=$((DSC_WARNS+1)) ;;
        esac
    done
    if (( n )); then
        if (( ${#custom[@]} )); then
            local c txt=''
            for c in "${custom[@]}"; do txt+="${txt:+; }$c"; done
            DSC_LINES+=("$ok  timer schedules as the config says (custom: $txt)")
        else
            DSC_LINES+=("$ok  timer schedules as the config says (all defaults)")
        fi
    fi
    return 0
}
