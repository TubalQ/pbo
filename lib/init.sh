# shellcheck shell=bash
# lib/init.sh: the pieces `pbo init` (0.7) is built from, and the end every
# installation shares.
#  - the completion stamp: init writes STATE_DIR/init_completed_at at the end
#    of a successful first setup (_init_mark_completed);
#  - doctor's grace period after a new setup: until the first scheduled backup
#    after that stamp (plus INIT_GRACE_MARGIN) a guest without a snapshot is a
#    WARN "not backed up yet", not a FAIL (_doctor_grace_init, _doctor_grace_r).
#    Without the stamp doctor is what it was: a host set up before 0.7 sees no
#    change;
#  - `pbo _post-install`: what install.sh and the packages' postinst run once
#    the files are in place (_post_install).

# --- the completion stamp ------------------------------------------------------------
# _init_stamp_file → STATE_DIR/init_completed_at: when a first setup ended (epoch seconds)
_init_stamp_file() { printf '%s/init_completed_at' "${STATE_DIR%/}"; }

# _init_mark_completed: record that a first setup ended now. Atomic (a temp file
# in STATE_DIR renamed over the stamp), 0644 like the rest of STATE_DIR (nothing
# secret), never through a symlink, nothing in a dry run. Returns 1 when it
# could not be written: the caller says so (doctor then has no grace period).
_init_mark_completed() {
    [[ "${DRY_RUN:-0}" == 1 ]] && return 0
    local f d tmp
    f="$(_init_stamp_file)"; d="${f%/*}"
    [[ -d "$d" && ! -L "$d" && ! -L "$f" ]] || return 1
    tmp="$(mktemp "$d/.init_completed_at.XXXXXX" 2>/dev/null)" || return 1
    if printf '%s\n' "$(date +%s)" > "$tmp" && chmod 0644 -- "$tmp" && mv -f -- "$tmp" "$f"; then return 0; fi
    rm -f -- "$tmp"
    return 1
}

# _init_completed_r → _INIT_AT: when the first setup ended (epoch seconds), from
# the stamp; 1 (and empty) without one. A stamp that is not a regular file, not
# a plain number, or later than now (a clock that was set back) counts as none:
# a stamp can only make doctor milder, so anything doubtful leaves it as it was.
_init_completed_r() {
    local f v=''
    _INIT_AT=''
    f="$(_init_stamp_file)"
    [[ -f "$f" && ! -L "$f" ]] || return 1
    { IFS= read -r v < "$f"; } 2>/dev/null || [[ -n "$v" ]] || return 1
    [[ "$v" =~ ^[0-9]{1,12}$ ]] || return 1
    (( 10#$v <= $(date +%s) )) || return 1
    _INIT_AT=$(( 10#$v ))
}

# --- doctor's grace period after a new setup --------------------------------------------
# The first scheduled backup after a setup uploads every guest in full, the
# longest run there is (hours for a large first upload), and a host that was
# off at that time runs it at boot (Persistent=true): its guests stay WARN for
# this long after the time it was due.
readonly INIT_GRACE_MARGIN=$(( 12 * 3600 ))

# _doctor_grace_init: the windows of this doctor run. Host only, and only with
# the stamp (DG_ON=1). Sets
#   DG_AT         when the setup ended (the stamp)
#   DG_SPEC       the calendar pbo.timer runs on (systemd's, else the config's
#                 SCHEDULE_BACKUP), DG_FIRST its first run after DG_AT (empty:
#                 not known here), DG_END = DG_FIRST + INIT_GRACE_MARGIN
#   DG_FIXED_END  DG_AT + DOCTOR_MAX_AGE: the window for a guest a PVE backup
#                 job backs up (integrated mode, or a guest a job owns in both
#                 mode): pbo does not schedule PVE jobs, so it allows a new
#                 guest as long as an old one's newest snapshot may be old, and
#                 for a pbo.timer calendar it cannot work out here
#   DG_TIMER_ON   pbo.timer is enabled; DG_NEXT its next run (systemd's own)
_doctor_grace_init() {
    DG_ON=0 DG_AT='' DG_SPEC='' DG_FIRST='' DG_END='' DG_FIXED_END='' DG_TIMER_ON=0 DG_NEXT=''
    DG_USED_TIMER=0 DG_USED_FIXED=0
    { declare -F _is_janitor >/dev/null && _is_janitor; } && return 0
    _init_completed_r || return 0
    DG_ON=1 DG_AT="$_INIT_AT"
    _cfg_int_r DOCTOR_MAX_AGE; DG_FIXED_END=$(( DG_AT + _CI_R ))
    _sched_ensure
    _sched_spec_r pbo.timer; DG_SPEC="$_SSP_R"
    _sched_next_any_r "$DG_SPEC" "$DG_AT"; DG_FIRST="$_SNA_R"
    [[ -z "$DG_FIRST" ]] || DG_END=$(( DG_FIRST + INIT_GRACE_MARGIN ))
    if _sched_systemctl is-enabled --quiet pbo.timer >/dev/null 2>&1; then
        DG_TIMER_ON=1
        _sched_next_r pbo.timer; DG_NEXT="$_SNX_R"
    fi
    return 0
}

# _doctor_grace_r VMID → DG_LINE: the WARN text for a guest without a snapshot
# while its window is open; 1 when it is a FAIL as before (no stamp, or the
# window has passed).
_doctor_grace_r() {
    local id="$1" now mode pve=0
    DG_LINE=''
    (( ${DG_ON:-0} )) || return 1
    now="$(date +%s)"
    mode="$(_integration_mode)"
    if [[ "$mode" == integrated ]] || { [[ "$mode" == both ]] && [[ -n "$(_pve_owner_job "$id")" ]]; }; then pve=1; fi
    if (( pve )); then
        (( now < DG_FIXED_END )) || return 1
        DG_USED_FIXED=1
        DG_LINE="guest $id not backed up yet (next run: its PVE backup job's, which pbo does not schedule; still no snapshot at $(_sched_when "$DG_FIXED_END"), DOCTOR_MAX_AGE after the setup, is a FAIL)"
        return 0
    fi
    if [[ -z "$DG_END" ]]; then
        (( now < DG_FIXED_END )) || return 1
        DG_USED_FIXED=1
        DG_LINE="guest $id not backed up yet (next run: not known here, pbo.timer's calendar '${DG_SPEC:-?}' cannot be worked out without systemd-analyze; still no snapshot at $(_sched_when "$DG_FIXED_END"), DOCTOR_MAX_AGE after the setup, is a FAIL)"
        return 0
    fi
    (( now < DG_END )) || return 1
    DG_USED_TIMER=1
    if (( ! DG_TIMER_ON )); then
        DG_LINE="guest $id not backed up yet (next run: none, pbo.timer is not enabled: 'pbo timers enable default', or 'pbo backup $id' now)"
    elif (( now < DG_FIRST )); then
        DG_LINE="guest $id not backed up yet (next run: $(_sched_when "${DG_NEXT:-$DG_FIRST}"))"
    else
        DG_LINE="guest $id not backed up yet (the first scheduled run, $(_sched_when "$DG_FIRST"), has not stored it yet; a FAIL from $(_sched_when "$DG_END"))"
    fi
    return 0
}

# _doctor_grace_note → DG_NOTE: one line on the grace period, when a guest got
# it in this run (empty otherwise).
_doctor_grace_note() {
    local w=()
    DG_NOTE=''
    (( ${DG_USED_TIMER:-0} )) && w+=("until $(_sched_when "$DG_END") for pbo.timer's guests (its first run after the setup, $(_sched_when "$DG_FIRST"), plus $(( INIT_GRACE_MARGIN / 3600 )) h)")
    (( ${DG_USED_FIXED:-0} )) && w+=("until $(_sched_when "$DG_FIXED_END") for the others (DOCTOR_MAX_AGE after the setup)")
    (( ${#w[@]} )) || return 0
    DG_NOTE="a new setup (finished $(_sched_when "$DG_AT"), $(_init_stamp_file)): a guest without a snapshot is a WARN, not a FAIL, $(IFS=';'; printf '%s' "${w[*]}" | sed 's/;/; /g')"
}

# --- pbo _post-install [--layout deb|source] [--quiet] ------------------------------------
# The common end of every installation: install.sh (layout source) and the
# postinst of both packages (layout deb) run it once the files are in place,
# so a host ends up the same whichever way pbo came. Hidden (not in usage()),
# stateless (it writes nothing of its own: no log line, audit record, lock or
# stamp; each step is a pbo of its own, which loads the config, logs and
# audits as usual), and it never fails: a step's problem is reported and the
# exit status is 0, so apt's configure never breaks on it. It never enables or
# disables a timer and never touches the Proxmox integration: only pbo init
# and the operator do. The steps:
#   1. config check (report only), when a config file exists;
#   2. doctor --fix --perms-only (the permission table), when a config file
#      exists: without one nothing of the operator's is there to fix yet;
#   3. timers apply: the schedule drop-ins as the config says, when a config
#      file exists (also when only the cluster-shared one does). Without one
#      it is skipped: a node whose schedule is in the cluster-shared file sees
#      none while pmxcfs is not mounted, and an apply on the defaults would
#      remove its drop-ins and restart its timers on the units' calendars;
#   4. the notification template check (doctor's, report only: install.sh and
#      the package copy the templates themselves);
#   5. a status block: the version and the layout, configured or not, the
#      timers that run, the next command.
# --layout: how it was installed (install.sh runs from a source tree); without
# it, from where this pbo runs (_integ_layout). --quiet: only the problems and
# the status block (the postinst). The global --dry-run is passed on to the
# steps. --json: one object with each step's exit status and output.

# _post_install_layout → deb or source, from where this pbo runs
_post_install_layout() {
    case "$(_integ_layout)" in deb) printf deb ;; *) printf source ;; esac
}

# _post_install_probe: run in a subshell. The config read the way `config
# check` reads it (a line pbo refuses does not stop it) and without writing
# anything (no directory, log or audit line): KEY<TAB>VALUE lines with the
# role, the integration mode, the template check's lines and its state.
_post_install_probe() {
    PBO_CFG_LENIENT=1 PBO_READONLY_START=1
    load_config >/dev/null 2>&1 || exit 1
    LOG_FILE='' AUDIT_FILE='' AUDIT_JSON='' PBO_NO_NOTIFY=1
    printf 'role\t%s\n' "${PBO_ROLE:-host}"
    printf 'integration\t%s\n' "$(_integration_mode)"
    local l DOCTOR_FIX=0 DOCTOR_PERMS_ONLY=0
    _doctor_templates "  OK" "  FAIL" "  WARN"
    for l in "${DTP_LINES[@]+"${DTP_LINES[@]}"}"; do printf 'tpl\t%s\n' "${l//$'\n'/ }"; done
    printf 'tplstate\t%s\n' "$DTP_STATE"
}

# _post_install_show HEADER SHOW OUTPUT [NOTE]: a step's section (SHOW=1), its
# output indented, NOTE after it
_post_install_show() {
    (( $2 )) || return 0
    printf '==> %s\n' "$1"
    [[ -z "$3" ]] || printf '%s\n' "$3" | sed 's/^/    /'
    [[ -z "${4:-}" ]] || printf '    %s\n' "$4"
}

_post_install() {
    local layout='' quiet=0 self="${SELF_DIR}/pbo" dry=()
    while (( $# )); do
        case "$1" in
            --layout) layout="${2:-}"; shift; if (( $# )); then shift; fi ;;
            --layout=*) layout="${1#--layout=}"; shift ;;
            --quiet) quiet=1; shift ;;
            *) printf 'pbo _post-install: ignoring the unknown argument %s\n' "$1" >&2; shift ;;
        esac
    done
    case "$layout" in
        deb|source) ;;
        '') layout="$(_post_install_layout)" ;;
        *) printf "pbo _post-install: unknown layout '%s' (deb or source): taken from where pbo runs\n" "$layout" >&2
           layout="$(_post_install_layout)" ;;
    esac
    [[ "${DRY_RUN:-0}" == 1 ]] && dry=(--dry-run)
    local json=0; [[ "${JSON_OUTPUT:-0}" == 1 ]] && { json=1; exec {PBO_JSON_FD}>&1; }
    # which config files exist (PBO_CONFIG: that one alone)
    local i local_f='' shared_f='' have_local=0 have_shared=0
    _cfg_parse_ensure
    _cfg_config_files
    for i in "${!_CFG_FPATH[@]}"; do
        if [[ "${_CFG_FORIGIN[i]}" == shared ]]; then shared_f="${_CFG_FPATH[i]}"; [[ -f "$shared_f" ]] && have_shared=1
        else local_f="${_CFG_FPATH[i]}"; [[ -f "$local_f" ]] && have_local=1; fi
    done
    local -a steps=()
    local out rc show note bad=0 cfgbad=0
    # 1. config check
    if (( have_local || have_shared )); then
        rc=0; out="$("$self" "${dry[@]+"${dry[@]}"}" config check </dev/null 2>&1)" || rc=$?
        show=$(( ! quiet )); note=''
        if (( rc )) || grep -q ': warning: ' <<<"$out"; then show=1; fi
        (( rc == 0 )) || { note="pbo refuses lines of the config (exit $rc): every pbo command stops with 78 until they are fixed ('pbo config check' lists them)"; bad=1 cfgbad=1; }
    else
        rc=0 out='' show=$(( ! quiet )) note='skipped: no config file yet (pbo init writes one)'
    fi
    (( json )) || _post_install_show "Config check (pbo config check)" "$show" "$out" "$note"
    steps+=("config check"$'\x1f'"$rc"$'\x1f'"$out")
    # 2. the permission table
    if (( have_local || have_shared )); then
        rc=0; out="$("$self" "${dry[@]+"${dry[@]}"}" doctor --fix --perms-only </dev/null 2>&1)" || rc=$?
        show=$(( ! quiet )); note=''
        if (( rc )); then show=1; bad=1; note="the permission check reported problems (exit $rc): fix them, then run 'pbo doctor --fix'"
        elif (( quiet )) && grep -qE '(FIXED|WOULD FIX|WARN|FAIL) ' <<<"$out"; then
            show=1; out="$(grep -E '(FIXED|WOULD FIX|WARN|FAIL) ' <<<"$out")"
        fi
    else
        rc=0 out='' show=$(( ! quiet )) note='skipped: no config file yet, nothing to fix'
    fi
    (( json )) || _post_install_show "Permissions (pbo doctor --fix --perms-only)" "$show" "$out" "$note"
    steps+=("permissions"$'\x1f'"$rc"$'\x1f'"$out")
    # 3. the timer schedules (only from a config: without one, e.g. pmxcfs not
    # mounted on a node whose schedule is in the cluster-shared file, apply
    # would remove the drop-ins and restart the timers on the unit defaults)
    if (( have_local || have_shared )); then
        rc=0; out="$("$self" "${dry[@]+"${dry[@]}"}" timers apply </dev/null 2>&1)" || rc=$?
        show=$(( ! quiet )); note=''
        if (( rc )); then show=1; bad=1; note="the timer schedules could not all be applied (exit $rc): fix the config, then run 'pbo timers apply'"
        elif grep -qE 'written|removed|would write|would remove|FAILED' <<<"$out"; then show=1; fi
    else
        rc=0 out='' show=$(( ! quiet )) note='skipped: no config file yet, the timers keep the schedules of their units'
    fi
    (( json )) || _post_install_show "Timer schedules (pbo timers apply)" "$show" "$out" "$note"
    steps+=("timers apply"$'\x1f'"$rc"$'\x1f'"$out")
    # 4. the notification templates, and what the status block needs
    local info prc=0 k v role=host integ=standalone tstate='' tpl=''
    info="$( (_post_install_probe) 2>/dev/null )" || prc=$?
    while IFS=$'\t' read -r k v; do
        case "$k" in
            role) role="$v" ;; integration) integ="$v" ;; tplstate) tstate="$v" ;;
            tpl) tpl+="${tpl:+$'\n'}${v#  }" ;;
        esac
    done <<<"$info"
    show=$(( ! quiet )); note=''
    if (( prc )); then
        note="not checked: pbo cannot read its config (see the config check)"
        (( have_local || have_shared )) && show=1
    elif [[ "$tstate" == skip ]]; then
        note="not checked: no Proxmox notifications here (no /etc/pve, NOTIFY_PVE=false, ntfy, or a janitor)"
    elif grep -q '^WARN' <<<"$tpl"; then show=1
    fi
    (( json )) || _post_install_show "Notification templates" "$show" "$tpl" "$note"
    steps+=("templates"$'\x1f'"$prc"$'\x1f'"$tpl")
    # 5. the status block: which of the role's timers run
    local u sd=1 active=() nextcmd tline cline
    command -v systemctl >/dev/null 2>&1 || sd=0
    if (( sd )); then
        while IFS='|' read -r u _; do
            [[ -n "$u" ]] || continue
            _sched_systemctl is-active --quiet "$u" >/dev/null 2>&1 && active+=("$u")
        done < <(_sched_rows "$role")
    fi
    if (( ! sd )); then tline="Timers: not known (no systemctl here)."
    elif (( ${#active[@]} )); then tline="Timers active: $(IFS=,; printf '%s' "${active[*]}" | sed 's/,/, /g')."
    elif (( have_local )); then
        if [[ "$role" == janitor ]]; then tline="Timers: none active ('pbo timers enable default' enables pbo-janitor.timer, run as JANITOR_USER)."
        else tline="Timers: none active ('pbo timers enable default' enables the default set)."; fi
    else tline="Timers: none active (pbo init enables them)."
    fi
    if (( ! have_local )); then
        cline="Not configured."
        (( have_shared )) && cline="Not configured on this node (the cluster-shared config $shared_f exists)."
        nextcmd="pbo init"
    elif (( prc || cfgbad )); then
        cline="Configured ($local_f), but pbo cannot read the config (see the config check above)."
        nextcmd="pbo config check"
    else
        cline="Configured ($local_f$([[ "$role" == janitor ]] && printf ', janitor')$([[ "$integ" != standalone ]] && printf ', Proxmox integration %s' "$integ"))."
        nextcmd="pbo doctor"
    fi
    if (( json )); then
        local sr='' s
        for s in "${steps[@]}"; do sr+="$s"$'\x1e'; done
        json_emit "$(jq -cn --arg ver "${VERSION:-}" --arg layout "$layout" --argjson configured "$have_local" \
            --arg lf "$local_f" --arg sf "$( (( have_shared )) && printf '%s' "$shared_f")" --arg role "$role" --arg integ "$integ" \
            --arg tstate "$tstate" --arg act "${active[*]-}" --argjson sd "$sd" --arg next "$nextcmd" --arg sr "$sr" --argjson bad "$bad" '
            def nz: if . == "" then null else . end;
            {status:(if $bad == 0 then "ok" else "problems" end), ok:($bad == 0), version:$ver, layout:$layout,
             configured:($configured == 1), config:(if $configured == 1 then $lf else null end), shared_config:($sf | nz),
             role:$role, integration:$integ,
             steps:[ $sr | split("\u001e")[] | select(length > 0) | split("\u001f") | {step:.[0], exit:(.[1] | tonumber), output:.[2]} ],
             templates:($tstate | nz),
             timers_active:(if $sd == 1 then ($act | split(" ") | map(select(length > 0))) else null end),
             next:$next}')"
    else
        printf '\npbo %s installed (layout: %s).\n%s %s\nNext: %s\n' "${VERSION:-?}" "$layout" "$cline" "$tline" "$nextcmd"
    fi
    return 0
}
