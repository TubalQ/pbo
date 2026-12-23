# shellcheck shell=bash
# lib/init.sh: `pbo init` (0.7), the whole setup, and the end every
# installation shares.
#  - `pbo init` and its alias `pbo setup` (init_main, below the post-install
#    part): the guide, the answers path, the plan and the 0.6 repos-only init;
#    the step bodies are in lib/init_steps.sh;
#  - the completion stamp: init writes STATE_DIR/init_completed_at once a
#    setup ran its steps up to the timers without a stop (_init_mark_completed);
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
    _atomic_write --no-symlink "$(_init_stamp_file)" 0644 < <(printf '%s\n' "$(date +%s)")
}

# _init_stamp_completed: the check step's effect function for the stamp: in a
# plan its row; otherwise the stamp (_init_mark_completed), the marker of the
# first setup that began removed. 1 when the stamp could not be written.
_init_stamp_completed() {
    if _init_planning; then _init_row create "$(_init_stamp_file): doctor's grace period for this new setup"; return 0; fi
    _init_mark_completed || return 1
    rm -f -- "$(_init_pending_file)"
}

# _init_pending_file → STATE_DIR/init_pending: a first setup began and has not
# ended yet. Only a rerun that finishes such a setup (it stopped, the operator
# fixed what stopped it) writes the stamp; a rerun of a host set up some other
# way (0.6, by hand) never does: the stamp would turn its existing doctor
# FAILs into WARNs.
_init_pending_file() { printf '%s/init_pending' "${STATE_DIR%/}"; }

# _init_mark_pending: the marker above, written as the stamp is (atomic, never
# through a symlink, nothing in a dry run); 1 when it could not be written
_init_mark_pending() {
    [[ "${DRY_RUN:-0}" == 1 ]] && return 0
    local f; f="$(_init_pending_file)"
    [[ -L "$f" || ! -f "$f" ]] || return 0
    _atomic_write --no-symlink "$f" 0644 < <(printf '%s\n' "$(date +%s)")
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
#   0. layout deb only: /etc/logrotate.d/pbo from the package's template when
#      there is none (_post_install_logrotate; the one file it writes itself,
#      in place of the conffile the package no longer ships);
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

# _post_install_logrotate QUIET JSON: a package install (layout deb) writes
# /etc/logrotate.d/pbo from the template the package ships when there is no
# such file yet (lib/logrotate.sh _logrotate_install_default: an existing one
# is never replaced). Not a step of its own in --json: a problem is said on
# stderr, which the postinst shows. Under the test suite (PBO_TESTING=1) only
# PBO_TEST_LOGROTATE_CONF and PBO_TEST_LOGROTATE_TEMPLATE are used, never the
# machine's files: without the first, nothing is done.
_post_install_logrotate() {
    local quiet="$1" json="$2" f=/etc/logrotate.d/pbo t=/usr/share/pbo/logrotate st rc=0 chk=''
    if [[ "${PBO_TESTING:-0}" == 1 ]]; then
        f="${PBO_TEST_LOGROTATE_CONF:-}"; t="${PBO_TEST_LOGROTATE_TEMPLATE:-}"
        [[ -n "$f" ]] || return 0
    fi
    [[ "${DRY_RUN:-0}" == 1 ]] && chk=--check
    st="$(_logrotate_install_default "$t" "$f" "$chk")" || rc=$?
    if (( rc )); then
        printf 'pbo _post-install: could not write %s from %s (%s): logrotate does not rotate the logs of pbo until it exists\n' "$f" "$t" "${st:-write failed}" >&2
        return 0
    fi
    [[ "$st" == created ]] || return 0
    (( quiet || json )) && return 0
    _post_install_show "Logrotate" 1 "$f: $([[ -n "$chk" ]] && printf 'would be written' || printf written) from $t"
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
    # 0. the package's logrotate file, before the permission pass turns it
    # into a janitor's (install.sh writes its own)
    [[ "$layout" == deb ]] && _post_install_logrotate "$quiet" "$json"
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

# === pbo init: the whole setup (0.7) ======================================================
# `pbo init` is the one entry point of a setup, `pbo setup` its alias. Which
# way it runs (init_main):
#   - the guide: stdin and stdout are a terminal (_init_tty), no --json, no
#     --repos-only, no answers: the steps below, one question at a time;
#   - the answers path: --answers FILE|- or a configuration flag (--set,
#     --password-file, --rest-pass-file, --env-file, --ssh-key, --dr-key-stdin):
#     the same steps, apply functions and exit codes, every question answered
#     from that source or taking its default. It needs --yes without a terminal
#     (else the plan and 64); on a terminal it shows the plan and asks once;
#   - a plan (--plan, the global --dry-run): the preflight and every step's
#     decision logic as if every question took its default (or its answer),
#     printed as a table; nothing is written (main() starts it read only);
#   - otherwise (no terminal, --json, `pbo job start init`, the janitor,
#     scripts) and with --repos-only: the 0.6 `pbo init`, restic_init alone,
#     with its JSON and exit codes, plus one line on stderr naming what is not
#     set up yet. `pbo setup` without a terminal and without answers is
#     refused (64): 0.6 read positional answers there, which the new order
#     would map to the wrong questions.
# The steps, in this order, each one detect (read only), plan and apply
# through an existing command or writer: preflight, target, dr-key, cache,
# repos, guests, advanced (mode, retention, ntfy), integration,
# notifications, timers, export, first-backup, check. A step that cannot go
# on stops init with its status; the integration, timers, export, first
# backup and the health check let the steps after them run and are named at
# the end. Exit status: 0 only when every step succeeded; else the first
# failure's: 64 usage or short input, 69 target unreachable or a real doctor
# FAIL, 75 locked or a cache move running, 78 config, key or permission
# error, or the failing command's own.

# --- the answer keys -----------------------------------------------------------------------
# Every question of the guide has a stable answer key: a schema key the guide
# may set (INIT_SCHEMA_KEYS) or an INIT_* name (the table). The answers path
# answers it from the answers file (KEY=value lines, the strict config
# reader), --set KEY=value (the same rules; a later one wins, a flag wins over
# the file) or a path flag; a key the source does not give takes the step's
# default (DEFAULT below). INIT_* never reaches the config. A secret is never
# an answer: the path flags name a file whose content the shell reads
# (INIT_DR_KEY_FILE, INIT_REST_PASS_FILE, INIT_ENV_FILE), and the server and
# topic of ntfy are set up on a terminal or in NTFY_CREDS_FILE.
# KEY|TYPE|STEP|DEFAULT|WHAT (TYPE: yn, enum:a,b..., host, port, user, path
# (absolute, no blanks), rpath, url, vmid, secret (a file the shell reads, under
# the answers file's rules), keypath (a path; a file there is held to those
# rules), secretq (a secret question, answered from a path flag or stdin
# only, never a value here), term (asked on a terminal only, never an answer))
INIT_KEY_TABLE='INIT_TARGET|enum:keep,change|target|keep (change when the answers give a key of the target step)|keep the configured offsite target, or change it
INIT_TARGET_TYPE|enum:sftp,rest,dir,other,none|target|the kind of the configured (or answered) repo, else sftp|the type of a new target; none: the local cache repo only
INIT_REPLACE_REPO|yn|target|y|use a new repo that replaces the configured one (pbo moves no snapshot)
INIT_SFTP_HOST|host|target|the configured host|the SFTP server (a host name, IPv4 or IPv6 address)
INIT_SFTP_PORT|port|target|22 (a Storage Box 23), or the configured port|the SFTP port
INIT_SFTP_USER|user|target|the configured user (a Storage Box: its account)|the SFTP user
INIT_SFTP_KEY|keypath|target|the configured key, else ~/.ssh/id_ed25519|the SSH private key restic logs in with (also --ssh-key); one that exists is held to the rules of a secret file
INIT_SFTP_KEYGEN|yn|target|y|generate the key pair when INIT_SFTP_KEY does not exist
INIT_SFTP_PATH|rpath|target|the configured path, else pbo|the repo path on the server
INIT_SFTP_PIN|yn|target|y|pin the server host key in PBO_KNOWN_HOSTS (no trust on first use)
INIT_SFTP_RETRY|term|target|y|retry a failed login (a terminal only: without one a failed login stops init, 69)
INIT_REST_URL|url|target|the configured URL|the rest-server URL, without a login
INIT_REST_MOVE_PASS|yn|target|y|move a password written into the configured URL to RESTIC_REST_PASSWORD_FILE
INIT_REST_PASS_FILE|secret|target|-|a file with the rest-server password (also --rest-pass-file)
INIT_REST_PASS|secretq|target|-|the rest-server password itself: only from the file INIT_REST_PASS_FILE names
INIT_ENV_FILE|secret|target|-|a file of KEY=value lines for RESTIC_ENV_FILE: the credentials of another backend (also --env-file); each variable answers the question of that variable (INIT_ENV_FILE:<NAME>), the others are added
INIT_ENV_VAR|term|target|-|another variable for restic (a terminal only: the answers path takes those of INIT_ENV_FILE)
INIT_REPO_EXISTS|yn|dr-key|y|the target holds a repo already (asked when the probe cannot tell)
INIT_DR_KEY_FILE|secret|dr-key|-|the DR key: a password file or an export (also --password-file; --dr-key-stdin reads it from stdin)
INIT_DR_KEY|secretq|dr-key|-|the DR key itself: only from --dr-key-stdin or the file INIT_DR_KEY_FILE names
INIT_DR_KEY_UNCHECKED|yn|dr-key|n|use a DR key that cannot be checked against the repo now
INIT_DR_KEY_UNKNOWN|term|dr-key|another|a key that cannot be checked: give another, use it unchecked, or no repo there (a terminal only)
INIT_DR_KEY_GENERATE|yn|dr-key|y (n when a key is given)|generate a new DR key for a new repo
INIT_CACHE_MOVE|yn|cache|y|change CACHE_DIR as its dry run shows
INIT_CACHE_FIX_PARENTS|yn|cache|y|traverse-only ACL entries on the directories above CACHE_DIR, for unprivileged CTs
INIT_CACHE_RETRY|term|cache|y|choose another CACHE_DIR after a refused one (a terminal only)
INIT_ADVANCED|yn|advanced|n (y when the answers give a key of its steps)|adjust the backup mode, retention and notifications
INIT_RETENTION|yn|advanced|n (y when the answers give a KEEP_* key)|change the retention
INIT_NTFY|enum:keep,on,off|advanced|keep|ntfy: keep it, set it up (a terminal only), or turn it off
INIT_INTEGRATION|enum:standalone,both,integrated|integration|first setup: both with the storage plugin, else standalone; a rerun: the mode in use|the Proxmox integration mode
INIT_CATALOG_ONLY|yn|integration|y for a catalogue-only storage in use, else n|both: a storage for browsing and restores only
INIT_CHAIN_HOOK|yn|integration|n|vzdump.conf runs its own hook script: move it into VZDUMP_CHAIN_HOOK, which the hook of pbo runs in every phase (pbo integrate prepare --chain-hook); no keeps prepare refusing
INIT_PREPARE|yn|integration|y (n on a rerun that keeps the mode)|prepare this node (pbo integrate prepare)
INIT_REGISTER|enum:now,gui|integration|now (gui on a rerun that keeps the mode)|add the storage now (pvesm add) or in the GUI
INIT_DISABLE|yn|integration|n|turn the integration off (pbo integrate disable)
INIT_SCHEDULE|yn|timers|n (y when the answers give a SCHEDULE_* key)|change when the timers run
INIT_TIMERS|yn|timers|y on a first setup, n on a rerun|enable the default timers: pbo.timer, pbo-prune.timer, pbo-verify.timer (an explicit n turns them off)
INIT_TEST_RESTORE_TIMER|yn|timers|n|enable pbo-test-restore.timer: it restores and boots a copy of a guest (an explicit n turns it off)
INIT_HOST_BACKUP_TIMER|yn|timers|n|enable pbo-host-backup.timer: a daily backup of the configuration of this host, pbo backup-host (an explicit n turns it off)
INIT_EXPORT|enum:show,file,done|export|file on a first setup, done on a rerun|the DR key export: show it, write it to a file, or already done
INIT_EXPORT_FILE|path|export|pbo-dr-key-<node>.txt in the home of root, as the menu suggests|the file the export is written to (0600)
INIT_EXPORT_REPLACE|yn|export|n|replace an existing export file
INIT_FIRST_BACKUP|yn|first-backup|y on a first setup (n in integrated mode), n on a rerun|start the first backup now
INIT_FIRST_BACKUP_GUEST|vmid|first-backup|the first guest of this node|integrated mode: the guest of the first backup (a PVE task)'
# the schema keys a question of the guide sets (the answers may give them;
# every other schema key is refused there)
INIT_SCHEMA_KEYS='RESTIC_OFFSITE_REPO RESTIC_REST_USERNAME RESTIC_REST_PASSWORD_FILE RESTIC_CACERT OFFSITE_APPEND_ONLY
RESTIC_ENV_FILE STORAGE_BOX_SNAPSHOTS_CONFIRMED LOCAL_REPO CACHE_DIR BACKUP_ORDER BACKUP_MODE KEEP_LOCAL KEEP_OFFSITE_DAILY
KEEP_OFFSITE_WEEKLY KEEP_OFFSITE_MONTHLY KEEP_OFFSITE_YEARLY NOTIFY_LEVEL SCHEDULE_BACKUP SCHEDULE_PRUNE SCHEDULE_VERIFY
SCHEDULE_TEST_RESTORE'
# the keys of the advanced step (INIT_ADVANCED defaults to yes when one is given)
INIT_ADVANCED_KEYS='BACKUP_MODE KEEP_LOCAL KEEP_OFFSITE_DAILY KEEP_OFFSITE_WEEKLY KEEP_OFFSITE_MONTHLY KEEP_OFFSITE_YEARLY
NOTIFY_LEVEL INIT_RETENTION INIT_NTFY'
# the path flags and the answer key each one gives
INIT_PATH_FLAGS='--password-file|INIT_DR_KEY_FILE
--rest-pass-file|INIT_REST_PASS_FILE
--env-file|INIT_ENV_FILE
--ssh-key|INIT_SFTP_KEY'

# _init_key_row KEY → _IKR_TYPE, _IKR_STEP: KEY's row of the table; 1 for none
_init_key_row() {
    local k t s rest
    while IFS='|' read -r k t s rest; do
        [[ "$k" == "$1" ]] || continue
        _IKR_TYPE="$t" _IKR_STEP="$s"; return 0
    done <<<"$INIT_KEY_TABLE"
    return 1
}

# --- the TTY test ----------------------------------------------------------------------------
# _init_tty [in]: stdin and stdout are a terminal (in: stdin alone). init's one
# TTY test: no environment variable bypasses it (the test copies of pbo replace
# this function, tests/fixtures/run_dir_guard.sh).
_init_tty() {
    if [[ "${1:-}" == in ]]; then [[ -t 0 ]]; return; fi
    [[ -t 0 && -t 1 ]]
}

# --- the arguments ---------------------------------------------------------------------------
INIT_REPOS_ONLY=0 INIT_PLAN_FLAG=0 INIT_YES=0 INIT_ANSWERS_FILE='' INIT_DRKEY_STDIN=0 INIT_HAVE_ANSWERS=0
INIT_PLAN=0 INIT_PLAN_MODE=0 INIT_INTERACTIVE=1 INIT_RERUN=0 INIT_STEP='' INIT_STEP_ASK=0 INIT_PLAN_RC=0
INIT_PLAN_KEY='' INIT_LOCK_FD='' INIT_EXPORTED='' INIT_DR_KEY_IN='' INIT_PLAN_PENDING='' INIT_PLAN_PENDING_SAID=0
INIT_SETS=() INIT_PATHS=() INIT_ROWS=() INIT_DECISIONS=() INIT_RIP_ROWS=() INIT_UNUSED=()
# _INIT_SECV: the content of the secret files the answers name (the DR key,
# the rest-server password), read once where they are checked
declare -gA INIT_ANS=() INIT_ANS_SRC=() _INIT_ENVV=() _INIT_SECV=()

readonly INIT_SYNOPSIS='init [--repos-only] [--plan] | init --answers FILE|- [--set KEY=value]... [--password-file F] [--rest-pass-file F] [--env-file F] [--ssh-key F] [--dr-key-stdin] [--yes]'

# _init_args ARGS...: init's (and setup's) arguments → INIT_REPOS_ONLY,
# INIT_PLAN_FLAG, INIT_YES, INIT_ANSWERS_FILE, INIT_SETS (KEY=value),
# INIT_PATHS ("flag<US>key<US>path"), INIT_DRKEY_STDIN; INIT_HAVE_ANSWERS and
# INIT_PLAN_MODE from them. A word init does not take is a usage error (64),
# and so are --repos-only with answers and --answers - with --dr-key-stdin
# (one stdin).
_init_args() {
    local a v f k row
    INIT_REPOS_ONLY=0 INIT_PLAN_FLAG=0 INIT_YES=0 INIT_ANSWERS_FILE='' INIT_DRKEY_STDIN=0
    INIT_SETS=() INIT_PATHS=()
    while (( $# )); do
        a="$1"; v=''
        case "$a" in
            --repos-only) INIT_REPOS_ONLY=1; shift; continue ;;
            --plan) INIT_PLAN_FLAG=1; shift; continue ;;
            --yes|-y) INIT_YES=1; shift; continue ;;
            --dr-key-stdin) INIT_DRKEY_STDIN=1; shift; continue ;;
            --*=*) v="${a#*=}"; a="${a%%=*}"; shift ;;
            --answers|--set|--password-file|--rest-pass-file|--env-file|--ssh-key)
                (( $# >= 2 )) || die "$EX_USAGE" "init: $a needs a value ($INIT_SYNOPSIS)"
                v="$2"; shift 2 ;;
            *) die "$EX_USAGE" "init: unknown argument '$a' ($INIT_SYNOPSIS)" ;;
        esac
        case "$a" in
            --answers)
                [[ -z "$INIT_ANSWERS_FILE" ]] || die "$EX_USAGE" "init: --answers is given twice"
                [[ -n "$v" ]] || die "$EX_USAGE" "init: --answers needs a file (or - for stdin)"
                INIT_ANSWERS_FILE="$v" ;;
            --set)
                [[ "$v" == *=* ]] || die "$EX_USAGE" "init: --set takes KEY=value (got '${v%%=*}')"
                INIT_SETS+=("$v") ;;
            --password-file|--rest-pass-file|--env-file|--ssh-key)
                [[ -n "$v" ]] || die "$EX_USAGE" "init: $a needs a file"
                k=''
                while IFS='|' read -r f row; do [[ "$f" == "$a" ]] && k="$row"; done <<<"$INIT_PATH_FLAGS"
                INIT_PATHS+=("$a"$'\x1f'"$k"$'\x1f'"$v") ;;
            *) die "$EX_USAGE" "init: unknown argument '$a' ($INIT_SYNOPSIS)" ;;
        esac
    done
    INIT_HAVE_ANSWERS=0
    if [[ -n "$INIT_ANSWERS_FILE" ]] || (( ${#INIT_SETS[@]} || ${#INIT_PATHS[@]} || INIT_DRKEY_STDIN )); then INIT_HAVE_ANSWERS=1; fi
    INIT_PLAN_MODE=0
    if (( INIT_PLAN_FLAG )) || [[ "${DRY_RUN:-0}" == 1 ]]; then INIT_PLAN_MODE=1; fi
    if (( INIT_REPOS_ONLY && INIT_HAVE_ANSWERS )); then
        die "$EX_USAGE" "init: --repos-only sets up the repos alone and takes no answers"
    fi
    if [[ "$INIT_ANSWERS_FILE" == - ]] && (( INIT_DRKEY_STDIN )); then
        die "$EX_USAGE" "init: --answers - and --dr-key-stdin both read stdin: give the answers in a file, or the DR key with --password-file"
    fi
    return 0
}

# _init_readonly_start COMMAND ARGS...: this init writes nothing at all, so
# main() starts it without ensure_dirs, a log or audit file, a JSON marker or
# an alert: a plan (--plan, the global --dry-run), the answers path without
# --yes that prints its plan and exits 64 (no terminal, or the answers on
# stdin), and `pbo setup` refused for want of a terminal and of answers. It
# never dies: init's own parser does that.
_init_readonly_start() {
    local cmd="$1" a plan=0 yes=0 ans=0 stdin_ans=0 ro=0 prev=''
    shift
    [[ "${DRY_RUN:-0}" == 1 ]] && plan=1
    for a; do
        case "$a" in
            --plan) [[ "$prev" == --set ]] || plan=1 ;;
            --yes|-y) yes=1 ;;
            --repos-only) ro=1 ;;
            --answers=-) ans=1 stdin_ans=1 ;;
            --answers|--answers=*|--set|--set=*|--password-file|--password-file=*|--rest-pass-file|--rest-pass-file=*|--env-file|--env-file=*|--ssh-key|--ssh-key=*|--dr-key-stdin) ans=1 ;;
            -) [[ "$prev" == --answers ]] && stdin_ans=1 ;;
        esac
        prev="$a"
    done
    (( plan )) && return 0
    if (( ans && ! yes )); then
        (( stdin_ans )) && return 0
        _init_tty || return 0
    fi
    if [[ "$cmd" == setup ]] && (( ! ans && ! ro )) && ! _init_tty in; then return 0; fi
    return 1
}

# --- the answers: a file, --set, the path flags ------------------------------------------------
# _init_file_rules FILE WHAT [answers]: the rules of the answers file and of
# the secret files the path flags name, those of RESTIC_ENV_FILE: a regular
# file (no symlink), owned by root (or by the user pbo runs as), mode & 027
# == 0. The answers file also never lies below /etc/pbo (or the config's own
# directory): backup-host backs that up, and the answers would land in every
# host backup. Prints why it refuses one (status 1). FD: FILE is open on that
# descriptor (_init_open_checked): the type, owner and mode checked are those
# of the open file, the one that is read.
_init_file_rules() {
    local f="$1" what="$2" kind="${3:-}" fd="${4:-}" p="$1" o m d c
    if [[ -n "$fd" ]]; then p="/dev/fd/$fd"
    elif [[ -L "$f" ]]; then printf '%s %s is a symlink: name the file itself' "$what" "$f"; return 1; fi
    if [[ ! -e "$p" ]]; then printf '%s %s does not exist' "$what" "$f"; return 1; fi
    if [[ ! -f "$p" ]]; then printf '%s %s is not a regular file' "$what" "$f"; return 1; fi
    if [[ ! -r "$p" ]]; then printf '%s %s cannot be read' "$what" "$f"; return 1; fi
    o="$(stat -L -c %u -- "$p" 2>/dev/null)"; m="$(stat -L -c %a -- "$p" 2>/dev/null)"
    if [[ "$o" != 0 && "$o" != "$EUID" ]]; then
        printf '%s %s belongs to uid %s: it must belong to root%s' "$what" "$f" "${o:-?}" "$( [[ "$EUID" == 0 ]] || printf ' or to the user pbo runs as')"; return 1
    fi
    if [[ ! "$m" =~ ^[0-7]+$ ]] || (( 8#$m & 8#027 )); then
        printf '%s %s has mode %s: group write and any access by others are refused (chmod 600 it)' "$what" "$f" "${m:-?}"; return 1
    fi
    if [[ "$kind" == answers ]]; then
        d="$(readlink -f -- "$(dirname -- "$f")" 2>/dev/null)"
        for c in /etc/pbo "${PBO_PERMS_CONFIG_DIR:-}" "$(dirname -- "${PBO_CONFIG_LOCAL:-/etc/pbo/config}")"; do
            [[ -n "$c" ]] || continue
            c="$(readlink -f -- "$c" 2>/dev/null || printf '%s' "$c")"
            if [[ "$d" == "$c" || "$d" == "${c%/}"/* ]]; then
                printf '%s %s lies below %s: backup-host backs that directory up, so the answers would be in every host backup; keep the file elsewhere (root'"'"'s home, 0600)' "$what" "$f" "$c"; return 1
            fi
        done
    fi
    return 0
}

# _init_open_checked FILE WHAT [answers] → _IOC_FD: FILE opened for reading
# once and held to _init_file_rules through that open file, or status 1 with
# _IOC_MSG saying why (nothing left open). What init reads afterwards comes
# from this descriptor: a file renamed over the path, or a symlink put there,
# between the check and the read (a writable directory above it, the minutes
# the plan's probes take) is never what init uses. The caller closes it.
_init_open_checked() {
    local f="$1" what="$2" kind="${3:-}" fd a b
    _IOC_FD='' _IOC_MSG=''
    # a symlink, a missing or a special file: refused by its path, unopened
    # (a FIFO would block the open)
    if [[ -L "$f" || ! -f "$f" ]]; then
        _IOC_MSG="$(_init_file_rules "$f" "$what" "$kind")" && _IOC_MSG="$what $f is not a regular file"
        return 1
    fi
    if ! { exec {fd}<"$f"; } 2>/dev/null; then _IOC_MSG="$what $f cannot be read"; return 1; fi
    # the path still names the file that was opened (no symlink swapped in)
    a="$(stat -c '%d:%i' -- "$f" 2>/dev/null)"; b="$(stat -L -c '%d:%i' -- "/dev/fd/$fd" 2>/dev/null)"
    if [[ -z "$a" || "$a" != "$b" ]]; then
        exec {fd}<&-; _IOC_MSG="$what $f changed while it was opened: run pbo init again"; return 1
    fi
    if ! _IOC_MSG="$(_init_file_rules "$f" "$what" "$kind" "$fd")"; then exec {fd}<&-; return 1; fi
    _IOC_FD="$fd"
    return 0
}

# _init_secret_read KEY FILE WHAT: the secret file a path flag or the answers
# give for KEY (INIT_DR_KEY_FILE: the DR key, as _setup_key_from_file takes it
# from a password file or an export; INIT_REST_PASS_FILE: its first line),
# opened and checked once (_init_open_checked) and read from that descriptor
# into _INIT_SECV[KEY]. Its path is never opened again. Status 1 with
# _IOC_MSG when it is refused.
_init_secret_read() {
    local k="$1" fd l=''
    _init_open_checked "$2" "$3" || return 1
    fd="$_IOC_FD"
    case "$k" in
        # /dev/fd/N opens the file this descriptor holds, not the path
        INIT_DR_KEY_FILE) _INIT_SECV[$k]="$(_setup_key_from_file "/dev/fd/$fd")" ;;
        *) { IFS= read -r l <&"$fd"; } 2>/dev/null || true; _INIT_SECV[$k]="$l" ;;
    esac
    exec {fd}<&-
    return 0
}

# _init_parse_lines ORIGIN FILE: FILE (KEY=value lines) through the strict
# config reader (lib/config_parse.sh) with the origin "answers", in a subshell
# so that load_config's results (CFG_*) stay as they are. Prints
# "K<US>key<US>value<US>line<RS>" per assignment that counts and
# "E<US>message<RS>" per refused line.
_init_parse_lines() {
    local src="$1" f="$2"
    (
        _cfg_parse_ensure
        _cfg_reset
        _cfg_parse_file "$f" answers || true
        local k e src_l
        for e in "${CFG_ERRORS[@]+"${CFG_ERRORS[@]}"}"; do printf 'E\x1f%s\x1e' "${e//"$f"/$src}"; done
        for k in "${!CFG_VAL[@]}"; do
            src_l="${CFG_SRC[$k]##*:}"
            printf 'K\x1f%s\x1f%s\x1f%s\x1e' "$k" "${CFG_VAL[$k]}" "$src_l"
        done
    )
}

# _init_check_answer KEY VALUE → why the answer is refused (status 1): a key
# that is no INIT_* key of the table and no schema key the guide sets, a
# secret schema key, a value its type or the schema refuses. An empty value
# means the step's default (Enter), and is always taken.
_init_check_answer() {
    local k="$1" v="$2" msg t
    if [[ "$k" == INIT_* ]]; then
        _init_key_row "$k" || { printf 'unknown key %s (the INIT_* keys: pbo init --plan lists the questions; lib/init.sh has the table)' "$k"; return 1; }
        [[ -n "$v" ]] || return 0
        t="$_IKR_TYPE"
        case "$t" in
            yn) [[ "${v,,}" =~ ^(y|yes|n|no|true|false)$ ]] || { printf '%s=%s: y or n' "$k" "$v"; return 1; } ;;
            enum:*) [[ ",${t#enum:}," == *",${v,,},"* ]] || { printf '%s=%s: one of %s' "$k" "$v" "${t#enum:}"; return 1; } ;;
            host) msg="$(_setup_chk_host "$v")" || { printf '%s: %s' "$k" "$msg"; return 1; } ;;
            port) msg="$(_setup_chk_port "$v")" || { printf '%s: %s' "$k" "$msg"; return 1; } ;;
            user) msg="$(_setup_chk_user "$v")" || { printf '%s: %s' "$k" "$msg"; return 1; } ;;
            path) msg="$(_setup_chk_abs_nb "$v")" || { printf '%s: %s' "$k" "$msg"; return 1; } ;;
            rpath) msg="$(_setup_chk_rpath "$v")" || { printf '%s: %s' "$k" "$msg"; return 1; } ;;
            url) msg="$(_setup_chk_rest_url "$v")" || { printf '%s: %s' "$k" "$msg"; return 1; } ;;
            vmid) is_vmid "$v" || { printf '%s=%s: a vmid (100 or more)' "$k" "$v"; return 1; } ;;
            keypath)
                msg="$(_setup_chk_abs_nb "$v")" || { printf '%s: %s' "$k" "$msg"; return 1; }
                if [[ -e "$v" || -L "$v" ]]; then msg="$(_init_file_rules "$v" "$k:")" || { printf '%s' "$msg"; return 1; }; fi ;;
            # the value is never repeated: a secret pasted where its file
            # belongs would land in the log, an alert and the JSON (the
            # source, answers FILE:LINE, names the line)
            secret)
                [[ "$v" == /* ]] || { printf '%s: not an absolute path (the value is not repeated: it may be the secret itself)' "$k"; return 1; }
                msg="$(_init_file_rules "$v" "$k:")" || { printf '%s' "${msg//"$v"/<the path given>}"; return 1; } ;;
            term) printf '%s is asked on a terminal only: without one there is no second try' "$k"; return 1 ;;
            secretq) printf '%s is a secret: no answer carries one (the DR key: --password-file FILE or --dr-key-stdin; a rest-server password: --rest-pass-file FILE)' "$k"; return 1 ;;
        esac
        return 0
    fi
    if _cs_has "$k"; then
        if _cs_flag "$k" secret >/dev/null; then
            printf '%s is a secret: no answer carries one (the DR key: --password-file FILE or --dr-key-stdin; a rest-server password: --rest-pass-file FILE; backend credentials: --env-file FILE; ntfy: a terminal, or NTFY_CREDS_FILE)' "$k"; return 1
        fi
        [[ " ${INIT_SCHEMA_KEYS//$'\n'/ } " == *" $k "* ]] \
            || { printf '%s is not a key the setup sets (pbo config set %s, after init)' "$k" "$k"; return 1; }
        [[ -n "$v" ]] || return 0
        msg="$(_cs_validate "$k" "$v")" || { printf '%s' "$msg"; return 1; }
        return 0
    fi
    case "$k" in
        *PASSWORD*|*PASS|*TOKEN*|*SECRET*|*_KEY)
            printf '%s: a secret is never an answer (the DR key: --password-file FILE or --dr-key-stdin; a rest-server password: --rest-pass-file FILE; backend credentials: --env-file FILE)' "$k"; return 1 ;;
    esac
    printf 'unknown key %s: neither an INIT_* key nor a schema key the setup sets' "$k"
    return 1
}

# _init_answers_load: the answers of this run → INIT_ANS[KEY] (the value),
# INIT_ANS_SRC[KEY] (answers FILE:LINE, flag --set, flag --<path flag>):
# the file (or stdin), then --set (a later one wins), then the path flags,
# and --dr-key-stdin (INIT_DR_KEY_IN). Every refusal at once, before any step
# runs and with nothing written: 78 (the file's rules, a line the reader
# refuses, a key or value refused), 64 for a --set that is no KEY=value line.
_init_answers_load() {
    local f src rec typ k v l e tmp fl i fd
    local -a errs=() lines=()
    declare -gA INIT_ANS=() INIT_ANS_SRC=() _INIT_ENVV=() _INIT_SECV=()
    INIT_DR_KEY_IN=''
    if [[ -n "$INIT_ANSWERS_FILE" ]]; then
        if [[ "$INIT_ANSWERS_FILE" == - ]]; then
            mapfile -t lines || true
            src=stdin
            while IFS= read -r -d $'\x1e' rec; do
                IFS=$'\x1f' read -r typ k v l <<<"$rec"
                case "$typ" in
                    E) errs+=("answers ${k}") ;;
                    K) INIT_ANS[$k]="$v" INIT_ANS_SRC[$k]="answers stdin:$l" ;;
                esac
            done < <(_init_parse_lines "$src" <(printf '%s\n' "${lines[@]+"${lines[@]}"}"))
        else
            f="$INIT_ANSWERS_FILE"
            [[ "$f" == /* ]] || f="$PWD/$f"
            # parsed from the descriptor it was checked through
            if _init_open_checked "$f" "the answers file" answers; then
                fd="$_IOC_FD"
                while IFS= read -r -d $'\x1e' rec; do
                    IFS=$'\x1f' read -r typ k v l <<<"$rec"
                    case "$typ" in
                        E) errs+=("answers ${k}") ;;
                        K) INIT_ANS[$k]="$v" INIT_ANS_SRC[$k]="answers $f:$l" ;;
                    esac
                done < <(_init_parse_lines "$f" "/dev/fd/$fd")
                exec {fd}<&-
            else
                errs+=("$_IOC_MSG")
            fi
        fi
    fi
    i=0
    for e in "${INIT_SETS[@]+"${INIT_SETS[@]}"}"; do
        i=$((i+1)); k="${e%%=*}"
        [[ "$k" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || die "$EX_USAGE" "init: --set '$k=...': not KEY=value (KEY: letters, digits and _)"
        tmp=''
        while IFS= read -r -d $'\x1e' rec; do
            IFS=$'\x1f' read -r typ k v l <<<"$rec"
            case "$typ" in
                E) errs+=("--set (#$i): ${k#*: }"); tmp=x ;;
                K) INIT_ANS[$k]="$v" INIT_ANS_SRC[$k]="flag --set"; tmp=x ;;
            esac
        done < <(_init_parse_lines "--set" <(printf '%s\n' "$e"))
        [[ -n "$tmp" ]] || errs+=("--set (#$i): not a KEY=value line")
    done
    local -A byflag=()
    for e in "${INIT_PATHS[@]+"${INIT_PATHS[@]}"}"; do
        IFS=$'\x1f' read -r fl k v <<<"$e"
        [[ "$v" == /* ]] || v="$PWD/$v"
        # a refusal never repeats the path: it may be the secret itself,
        # typed where its file belongs
        case "$k" in
            INIT_DR_KEY_FILE|INIT_REST_PASS_FILE)
                if _init_secret_read "$k" "$v" "$fl"; then INIT_ANS[$k]="$v" INIT_ANS_SRC[$k]="flag $fl" byflag[$k]=1
                else errs+=("${_IOC_MSG//"$v"/<the path given>}"); fi ;;
            *)
                if tmp="$(_init_file_rules "$v" "$fl")"; then INIT_ANS[$k]="$v" INIT_ANS_SRC[$k]="flag $fl" byflag[$k]=1
                else errs+=("${tmp//"$v"/<the path given>}"); fi ;;
        esac
    done
    for k in "${!INIT_ANS[@]}"; do
        [[ -z "${byflag[$k]+x}" ]] || continue   # a path flag: its file was checked above
        if ! e="$(_init_check_answer "$k" "${INIT_ANS[$k]}")"; then errs+=("${INIT_ANS_SRC[$k]}: $e"); continue; fi
        # a secret file the answers file names: read once, as the flags' (an
        # empty value is the step's default: no file)
        case "$k" in
            INIT_DR_KEY_FILE|INIT_REST_PASS_FILE)
                [[ -n "${INIT_ANS[$k]}" ]] || continue
                _init_secret_read "$k" "${INIT_ANS[$k]}" "$k:" \
                    || errs+=("${INIT_ANS_SRC[$k]}: ${_IOC_MSG//"${INIT_ANS[$k]}"/<the path given>}") ;;
        esac
    done
    if (( INIT_DRKEY_STDIN )); then
        l=''
        if [[ -t 0 ]]; then read -r -s -p "The DR key (the repo password; not shown): " l || true; echo >&2
        else IFS= read -r l || true; fi
        [[ -n "$l" ]] || die "$EX_USAGE" "init: --dr-key-stdin: no DR key on stdin (one line); nothing was changed"
        INIT_DR_KEY_IN="$l"
    fi
    if (( ${#errs[@]} )); then
        PBO_ERROR_LOGGED=1
        die "$EX_CONFIG" "init: the answers are refused, nothing was changed: $(printf '%s; ' "${errs[@]}" | sed 's/; $//')"
    fi
    # the variables of --env-file, for the credentials questions (never shown)
    if [[ -n "${INIT_ANS[INIT_ENV_FILE]:-}" ]]; then
        local RESTIC_ENV_FILE="${INIT_ANS[INIT_ENV_FILE]}"
        _restic_env_read >/dev/null 2>&1 || true
        if (( ${#RENV_ERRORS[@]} )); then
            PBO_ERROR_LOGGED=1
            die "$EX_CONFIG" "init: ${INIT_ANS_SRC[INIT_ENV_FILE]}: $RESTIC_ENV_FILE is refused: ${RENV_ERRORS[0]}; nothing was changed"
        fi
        for k in "${!_RENV_VAL[@]}"; do _INIT_ENVV[$k]="${_RENV_VAL[$k]}"; done
        _RENV_VAL=() RENV_ERRORS=()
    fi
    return 0
}

# _init_given KEY...: the answers give one of the KEYs (INIT_DR_KEY: the key
# on stdin, or a DR key file)
_init_given() {
    local k
    for k; do
        [[ -n "${INIT_ANS[$k]+x}" ]] && return 0
        [[ "$k" == INIT_DR_KEY && -n "${INIT_DR_KEY_IN:-}" ]] && return 0
    done
    return 1
}
# _init_given_value KEY → the answer the source gives for KEY
_init_given_value() { printf '%s' "${INIT_ANS[$1]-}"; }

# _init_env_names → the variables of the --env-file, one per line
_init_env_names() { local k; for k in "${!_INIT_ENVV[@]}"; do printf '%s\n' "$k"; done | sort; }

# _init_secret_of KEY → _ISV: what the secret file of KEY held when the
# answers were loaded (INIT_DR_KEY_FILE: the DR key, INIT_REST_PASS_FILE: the
# password; _init_secret_read); status 1 when the answers name no such file
_init_secret_of() {
    _ISV=''
    [[ -n "${INIT_ANS[$1]:-}" && -n "${_INIT_SECV[$1]+x}" ]] || return 1
    _ISV="${_INIT_SECV[$1]}"
}

# _init_secret_value KEY → _ISV: the secret a secret question takes from the
# answers: INIT_DR_KEY (the key from stdin, or the one INIT_DR_KEY_FILE holds),
# INIT_REST_PASS (the first line of INIT_REST_PASS_FILE), INIT_ENV_FILE:<NAME>
# (that variable of the --env-file). Status 1 when the answers give none. The
# files are read once, when the answers are loaded, never again by path.
_init_secret_value() {
    local k="$1"
    _ISV=''
    case "$k" in
        INIT_DR_KEY)
            if [[ -n "${INIT_DR_KEY_IN:-}" ]]; then _ISV="$INIT_DR_KEY_IN"; return 0; fi
            _init_secret_of INIT_DR_KEY_FILE; return ;;
        INIT_REST_PASS)
            _init_secret_of INIT_REST_PASS_FILE && [[ -n "$_ISV" ]]; return ;;
        INIT_ENV_FILE:*)
            [[ -n "${_INIT_ENVV[${k#INIT_ENV_FILE:}]+x}" ]] || return 1
            _ISV="${_INIT_ENVV[${k#INIT_ENV_FILE:}]}"; return 0 ;;
    esac
    return 1
}

# _init_answer KEY PROMPT DEFAULT SECRET → _A, _A_RAW, _A_SRC: the answer of a
# question (_setup_read) from the answers, or, without a terminal (the answers
# path, a plan), its default; the question and the answer are printed (a
# secret never). Status 1: the guide asks on the terminal.
_init_answer() {
    local k="$1" p="$2" d="$3" sec="$4" v='' src='' shown
    if (( sec )) && _init_secret_value "$k"; then
        v="$_ISV" src="${INIT_ANS_SRC[INIT_DR_KEY_FILE]:-}"
        case "$k" in
            INIT_DR_KEY) [[ -z "${INIT_DR_KEY_IN:-}" ]] || src='flag --dr-key-stdin' ;;
            INIT_REST_PASS) src="${INIT_ANS_SRC[INIT_REST_PASS_FILE]}" ;;
            INIT_ENV_FILE:*) src="${INIT_ANS_SRC[INIT_ENV_FILE]}" ;;
        esac
    elif (( ! sec )) && [[ -n "${INIT_ANS[$k]+x}" ]]; then
        v="${INIT_ANS[$k]}" src="${INIT_ANS_SRC[$k]}"
    elif (( INIT_INTERACTIVE )); then
        return 1
    else
        src=default
        _cs_has "$k" 2>/dev/null && [[ "$d" == "${!k-}" ]] && _setup_cfg_has "$k" && src=current
    fi
    [[ -n "$v" ]] || v="$d"
    _A="$v" _A_RAW="$v" _A_SRC="$src"
    if (( sec )); then shown='<not shown>'; [[ -n "$v" ]] || shown='<none>'
    else shown="$(_mask_url "$v")"; [[ -n "$v" ]] || shown='<empty>'; fi
    printf '  %s: %s  (%s)\n' "$p" "$shown" "$src"
    _init_decided "$k" "$v" "$src" "$sec"
    return 0
}

# _init_consumed KEY: the answer for KEY is taken without a question of its
# own (it gives the defaults of other questions, or a step acts on it
# directly): a decision, so that the plan lists it and _init_unused_r counts it
_init_consumed() {
    [[ -n "${INIT_ANS[$1]+x}" ]] || return 0
    _init_decided "$1" "${INIT_ANS[$1]}" "${INIT_ANS_SRC[$1]}" 0
}

# _init_unused_r → INIT_UNUSED ("key<US>source" per answer, sorted): the
# answers that no question of this run took (INIT_DECISIONS), because a step
# does not ask it here (a kept target's other kind, a step this mode skips,
# a thing that is in place already). A file of a path flag counts as taken by
# the secret question it answers. The plan and the run say each one: no
# answer is dropped without a word.
_init_unused_r() {
    local d k
    local -A used=()
    INIT_UNUSED=()
    for d in "${INIT_DECISIONS[@]+"${INIT_DECISIONS[@]}"}"; do
        k="${d%%$'\x1f'*}"; used[$k]=1
        case "$k" in
            INIT_REST_PASS) used[INIT_REST_PASS_FILE]=1 ;;
            INIT_ENV_FILE:*|RESTIC_ENV_FILE) used[INIT_ENV_FILE]=1 ;;
            INIT_DR_KEY) used[INIT_DR_KEY_FILE]=1 ;;
        esac
    done
    while IFS= read -r k; do
        [[ -n "$k" && -z "${used[$k]+x}" ]] && INIT_UNUSED+=("$k"$'\x1f'"${INIT_ANS_SRC[$k]-}")
    done < <(for k in "${!INIT_ANS[@]}"; do printf '%s\n' "$k"; done | LC_ALL=C sort)
    return 0
}

# _init_decided_name KEY NAME: the last decision, KEY's, holds the choice by
# its name (a pick answered with its number)
_init_decided_name() {
    local n="${#INIT_DECISIONS[@]}" k v src
    (( n )) || return 0
    IFS=$'\x1f' read -r k v src <<<"${INIT_DECISIONS[n-1]}"
    [[ "$k" == "$1" ]] || return 0
    INIT_DECISIONS[n-1]="$k"$'\x1f'"$2"$'\x1f'"$src"
}

# _init_decided KEY VALUE SOURCE SECRET: a decision of this run, for the plan
# (INIT_DECISIONS: "key<US>value<US>source"; a secret's value is never kept)
_init_decided() {
    local v="$2"
    if (( $4 )) || { [[ "$1" != INIT_* ]] && _cs_has "$1" 2>/dev/null && _cs_flag "$1" secret >/dev/null; }; then v='<secret>'; fi
    INIT_DECISIONS+=("$1"$'\x1f'"$(_mask_url "$v")"$'\x1f'"$3")
}

# --- the plan ----------------------------------------------------------------------------------
# A plan (INIT_PLAN=1) runs every step's decision logic and records what it
# would do instead of doing it: each writer of the guide (the config writer,
# _setup_write_file, the key pair, a pbo it would run) adds a row and returns.
# INIT_ROWS: "step<US>action<US>what<US>command"; action keep, set, change,
# create, run, enable, disable, skip, ask (needs an answer) or stop.

# _init_row ACTION WHAT [COMMAND]: a row of the current step
_init_row() { INIT_ROWS+=("${INIT_STEP:-?}"$'\x1f'"$1"$'\x1f'"$2"$'\x1f'"${3:-}"); }

# _init_plan_cfg OP...: the config change _cfg_change_local would write (set
# KEY VALUE, unset KEY), as rows with the `pbo config` command, and the values
# this shell holds changed to it (a secret is never shown)
_init_plan_cfg() {
    local op k v shown act
    while (( $# )); do
        op="$1" k="$2"
        if [[ "$op" == set ]]; then v="$3"; shift 3; else v=''; shift 2; fi
        shown="$(_mask_url "$v")"
        _config_is_secret "$k" && shown='<secret>'
        if [[ "$op" == unset ]]; then
            _init_row change "$k removed (the default applies)" "pbo config unset $k"
            _cs_default_r "$k"; printf -v "$k" '%s' "$_CS_R"
            continue
        fi
        act='set'; _setup_cfg_has "$k" && act=change
        _init_row "$act" "$k=$shown" "pbo config set $k $(printf '%q' "$shown")"
        printf -v "$k" '%s' "$v"
    done
}

# _init_plan_cache_dir CURRENT NEW: the cache step's change, planned: the
# command, and CACHE_DIR (with the paths that follow it and are not pinned)
# set in this shell
_init_plan_cache_dir() {
    local cur="$1" new="$2" k
    if [[ -n "$(find "$cur" -mindepth 1 ! -type d -print -quit 2>/dev/null)" ]]; then
        _init_row change "CACHE_DIR $cur -> $new: the cache with its data is moved (pbo checks it first)" "pbo config set CACHE_DIR $new --yes"
    else
        _init_row change "CACHE_DIR $cur -> $new: an empty cache, the directory is made" "pbo config set CACHE_DIR $new --yes"
    fi
    for k in RESTIC_CACHE_REPO PVE_SPOOL_DIR PVE_STAGING_DIR; do
        _setup_cfg_has "$k" && continue
        [[ "${!k-}" == "${cur%/}"/* ]] && printf -v "$k" '%s' "${new%/}/${!k#"${cur%/}"/}"
    done
    CACHE_DIR="$new"
    return 0
}

# _init_cmd COMMAND...: run a command of a step (not pbo: _setup_pbo), or in
# a plan add it as a row (action run, what INIT_CMD_WHAT, else the command)
# and run nothing; its exit status
_init_cmd() {
    if _init_planning; then
        local c="$*"
        c="${c#_sched_systemctl }"; [[ "$c" == "$*" ]] || c="systemctl $c"
        _init_row run "${INIT_CMD_WHAT:-$c}" "$c"
        return 0
    fi
    if [[ "${INIT_LOCK_FD:-}" =~ ^[0-9]+$ ]]; then ( exec {INIT_LOCK_FD}>&-; "$@" ); else "$@"; fi
}

# --- the lock ----------------------------------------------------------------------------------
# _init_lock: LOCK_DIR/init.lock (flock) for the whole run of the guide and of
# the answers path; a second one exits 75 and names the one that runs (the
# lock file holds its pid, user, start and terminal). A plan takes none (it
# writes nothing), nor does the 0.6 `pbo init` (repos only).
_init_lock() {
    local f="${LOCK_DIR%/}/init.lock" h t
    [[ -d "$LOCK_DIR" ]] || { mkdir -p -- "$LOCK_DIR" && chmod 0700 -- "$LOCK_DIR"; } 2>/dev/null || true
    [[ ! -L "$f" ]] || die "$EX_CANTCREAT" "init: the lock $f is a symlink: remove it"
    { exec {INIT_LOCK_FD}>>"$f"; } 2>/dev/null || { INIT_LOCK_FD=''; die "$EX_CANTCREAT" "init: cannot open the lock $f"; }
    if ! flock -n "$INIT_LOCK_FD"; then
        h="$(head -c 300 -- "$f" 2>/dev/null | tr -d '\n')"
        exec {INIT_LOCK_FD}>&-; INIT_LOCK_FD=''
        PBO_ERROR_LOGGED=1
        die "$EX_TEMPFAIL" "init: another pbo init is running (${h:-no details in $f}): let it finish, then run pbo init again"
    fi
    t="$(tty 2>/dev/null)" || t=''
    printf 'pid %s, user %s, started %s%s' "$$" "${SUDO_USER:-$(id -un 2>/dev/null || echo "$EUID")}" \
        "$(date '+%Y-%m-%d %H:%M:%S')" "${t:+, on $t}" > "$f" 2>/dev/null || true
    return 0
}

# --- the steps ---------------------------------------------------------------------------------
# Each _init_step_<name> returns its status: 0, or the reason it stopped or
# failed (1 is read as 78, a config error). _setup_stop_why: what to do about
# a stop; _setup_fail_why: how the closing list names a failure (both set the
# locals of _init_run_step for this one step).

# 1. preflight (read only): who runs it, Proxmox VE, the node, the versions,
# what is configured; first setup or rerun.
_init_step_preflight() {
    printf '\n%s— Preflight (read only) —%s\n' "$C_B" "$C_0"
    local v min pm ls node cfgf="${PBO_CONFIG_LOCAL:-}" what rb
    if [[ "$EUID" == 0 ]]; then printf '  user:        root\n'
    else printf '  user:        %s (not root: the steps that write the config, the units or storage.cfg will fail)\n' "$(id -un 2>/dev/null || echo "$EUID")"; fi
    node="$(_local_node 2>/dev/null)"
    if [[ -d "${PBO_PVE_CFS_DIR:-/etc/pve}" ]]; then
        pm="$(_integ_pkg_version pve-manager)"; ls="$(_integ_pkg_version libpve-storage-perl)"
        printf '  Proxmox VE:  yes, node %s (pve-manager %s, libpve-storage-perl %s)\n' "${node:-?}" "${pm:-?}" "${ls:-?}"
        if [[ -n "$pm" && -n "$ls" ]] && _integ_ver_ge "$pm" "$INTEG_MIN_PVE_MANAGER" && _integ_ver_ge "$ls" "$INTEG_MIN_LIBPVE_STORAGE"; then
            printf '               the Proxmox integration'"'"'s minimums hold (pve-manager >= %s, libpve-storage-perl >= %s)\n' "$INTEG_MIN_PVE_MANAGER" "$INTEG_MIN_LIBPVE_STORAGE"
        else
            printf '               %sbelow the Proxmox integration'"'"'s minimums (pve-manager >= %s, libpve-storage-perl >= %s): standalone only%s\n' "$C_Y" "$INTEG_MIN_PVE_MANAGER" "$INTEG_MIN_LIBPVE_STORAGE" "$C_0"
        fi
    else
        printf '  Proxmox VE:  no (%s is not there): no guests to back up here\n' "${PBO_PVE_CFS_DIR:-/etc/pve}"
    fi
    v="$(_restic_version)"; min="${RESTIC_MIN:-0.14.0}"; rb="${RESTIC_BIN:-restic}"
    if [[ -z "$v" ]]; then printf '  restic:      %snot found (%s): install restic, the repos step needs it%s\n' "$C_Y" "$rb" "$C_0"
    elif _version_ge "$v" "$min"; then printf '  restic:      %s (>= %s)\n' "$v" "$min"
    else printf '  restic:      %s%s, older than RESTIC_MIN %s%s\n' "$C_Y" "$v" "$min" "$C_0"; fi
    if [[ -n "$cfgf" && -f "$cfgf" ]]; then printf '  config:      %s\n' "$cfgf"; else printf '  config:      none yet (%s: init writes it)\n' "${cfgf:-/etc/pbo/config}"; fi
    if [[ -n "${RESTIC_OFFSITE_REPO:-}" ]]; then printf '  offsite:     %s%s\n' "$(_mask_url "$RESTIC_OFFSITE_REPO")" "$( [[ "${OFFSITE_ENABLED:-true}" == true ]] || printf ' (OFFSITE_ENABLED=false)')"
    else printf '  offsite:     none configured\n'; fi
    if [[ "${LOCAL_REPO:-true}" == true ]]; then
        printf '  cache repo:  %s%s\n' "${RESTIC_CACHE_REPO:-?}" "$( [[ -e "${RESTIC_CACHE_REPO:-}/config" ]] && printf ' (exists)' || printf ' (not made yet)')"
    else printf '  cache repo:  off (LOCAL_REPO=false)\n'; fi
    if [[ -s "${RESTIC_PASSWORD_FILE:-}" ]]; then printf '  DR key:      %s\n' "$RESTIC_PASSWORD_FILE"; else printf '  DR key:      none yet (%s)\n' "${RESTIC_PASSWORD_FILE-}"; fi
    printf '  mode:        %s\n' "$(_integration_mode)"
    if (( INIT_RERUN )); then
        what='rerun: nothing changes unless you say so (Enter keeps each setting)'
    else
        what='first setup'
    fi
    printf '  %s%s.%s\n' "$C_B" "$what" "$C_0"
    _init_note keep "$what"
    return 0
}

# _init_no_tier: neither a local cache repo nor an offsite repo is on, so
# there is nothing to back up into: init stops (78). The target step checks it
# (a rerun whose LOCAL_REPO is false already), and so does the cache step,
# where LOCAL_REPO is decided after the target step may have chosen "none"
# while the cache repo was still on. A plan holds the planned values in its
# shell (_init_plan_cfg), so it stops at the same step, before anything is
# written.
_init_no_tier() {
    [[ "${LOCAL_REPO:-true}" != true && ( "${OFFSITE_ENABLED:-true}" != true || -z "${RESTIC_OFFSITE_REPO:-}" ) ]] || return 0
    _setup_stop_why "no local cache repo and no offsite repo: there is nothing to back up into"
    printf '  %s%s.%s\n' "$C_R" "no local cache repo and no offsite repo: there is nothing to back up into" "$C_0"
    return "$EX_CONFIG"
}

# 2. target: the offsite repo (_setup_offsite_step and its helpers). A failed
# connection test stops init before anything more is written (69).
_init_step_target() { _setup_offsite_step || return; _init_no_tier; }

# 3. the DR key (_setup_drkey_step, with the probe of the target)
_init_step_dr_key() { _setup_drkey_step; }

# 4. the cache (_setup_cache_step): on or off, the directory
_init_step_cache() { _setup_cache_step "$INIT_RERUN" || return; _init_no_tier; }

# 5. the repos: restic_init through pbo (`pbo init --repos-only`), or in a
# plan its probe (_restic_init_plan_r, with the DR key the plan writes first)
_init_step_repos() {
    printf '\n%s— Repos —%s\n' "$C_B" "$C_0"
    local rc row tier repo st act
    if _init_planning; then
        RIP_KEY="$INIT_PLAN_KEY" CM_INIT_PLANNED=1 RIP_OFFSITE_PENDING="$INIT_PLAN_PENDING"
        _restic_init_plan_r
        RIP_KEY='' CM_INIT_PLANNED=0 RIP_OFFSITE_PENDING=''
        INIT_RIP_ROWS=("${RIP_ROWS[@]+"${RIP_ROWS[@]}"}") INIT_RIP_RC="$RIP_RC" INIT_RIP_HASKEY="$RIP_HASKEY"
        for row in "${RIP_ROWS[@]+"${RIP_ROWS[@]}"}"; do
            IFS=$'\x1f' read -r tier repo st act <<<"$row"
            case "$st" in
                absent) _init_row create "$tier repo $(_mask_url "$repo"): $act" "pbo init --repos-only" ;;
                pending) _init_row run "$tier repo $(_mask_url "$repo"): $act" "pbo init --repos-only" ;;
                exists) _init_row keep "$tier repo $(_mask_url "$repo"): $act" ;;
                *) _init_row stop "$tier repo $(_mask_url "$repo"): $act" ;;
            esac
        done
        (( ${#RIP_ROWS[@]} )) || _init_row keep "no repo configured"
        return "$RIP_RC"
    fi
    printf '  Creating/verifying the restic repo(s)…\n'
    _setup_pbo init --repos-only; rc=$?
    if (( rc != 0 )); then
        _setup_stop_why "the repo init failed (exit $rc): fix the target above and run pbo init again (it keeps what is set)"
        printf '  %sinit failed (exit %s): fix the target above and run pbo init again (it keeps what is set).%s\n' "$C_R" "$rc" "$C_0"
        return "$rc"
    fi
    return 0
}

# 6. guests: auto or a list; integrated mode leaves them to the PVE backup jobs
_init_step_guests() {
    if [[ "$(_integration_mode)" == integrated ]]; then
        printf '\n%s— Guests —%s\n  Skipped: in integrated mode the PVE backup jobs choose the guests (Datacenter -> Backup).\n' "$C_B" "$C_0"
        _init_note skip "integrated mode: the PVE backup jobs choose the guests"
        return 0
    fi
    _setup_guests_step
}

# 7. advanced, behind one question: the backup mode, retention, ntfy. Enter
# skips all three and changes nothing.
_init_step_advanced() {
    printf '\n%s— Backup mode, retention, notifications —%s\n' "$C_B" "$C_0"
    local def=n k
    for k in $INIT_ADVANCED_KEYS; do _setup_given "$k" && def=y; done
    if ! _setup_yn INIT_ADVANCED "Adjust backup mode, retention and notifications?" "$def"; then
        printf '  Kept as they are (BACKUP_MODE=%s, retention, notifications).\n' "${BACKUP_MODE:-stream}"
        _init_note keep "the backup mode, retention and notifications as they are"
        return 0
    fi
    _setup_mode_step || return
    _setup_retention_step || return
    _setup_ntfy_step
}

# 8. the Proxmox integration (_setup_integration_step: prepare, then register)
_init_step_integration() {
    local rc=0
    _setup_integration_step "$INIT_RERUN" || rc=$?
    (( rc == 0 )) || _setup_fail_why "the Proxmox integration, ${SETUP_INTEG_FAIL:-the step failed}"
    return "$rc"
}

# 9. notifications (read only): the template check doctor makes, and which
# matchers of this node's notifications.cfg a pbo warning or error reaches;
# the matchers only when pbo sends its alerts there (the rule the sending
# path follows, _notify_pve_planned: NOTIFY_PVE=auto with ntfy set up sends
# through ntfy alone)
_init_step_notifications() {
    printf '\n%s— Notifications (read only) —%s\n' "$C_B" "$C_0"
    local l DOCTOR_FIX=0 DOCTOR_PERMS_ONLY=0 sum
    _doctor_templates "  OK" "  FAIL" "  WARN"
    for l in "${DTP_LINES[@]+"${DTP_LINES[@]}"}"; do printf '%s\n' "$l"; done
    if [[ "${NOTIFY_PVE:-auto}" == false ]]; then
        sum='pbo sends no Proxmox notifications (NOTIFY_PVE=false)'
        printf '  %s.\n' "$sum"
    elif [[ ! -d "${PBO_PVE_CFS_DIR:-/etc/pve}" ]]; then
        sum='no Proxmox VE here: no Proxmox notifications'
        printf '  %s.\n' "$sum"
    elif [[ "${NOTIFY_PVE:-auto}" != true ]] && _ntfy_configured 2>/dev/null; then
        sum='pbo sends its alerts through ntfy, not Proxmox notifications (NOTIFY_PVE=auto with ntfy set up; NOTIFY_PVE=true sends both)'
        printf '  %s.\n' "$sum"
    elif ! _notify_pve_planned 2>/dev/null; then
        sum="Proxmox's notification module (PVE::Notify) does not load here: pbo sends no Proxmox notifications"
        printf '  %s.\n' "$sum"
    else
        _init_matchers
        sum="$INIT_MATCH_SUM"
    fi
    if _ntfy_configured 2>/dev/null; then printf '  ntfy: on (%s).\n' "$(_mask_url "${NTFY_URL:-}")"; fi
    _init_note keep "read only: $sum"
    return 0
}

# _init_matchers → printed, INIT_MATCH_SUM: the matchers of
# PBO_PVE_CFS_DIR/notifications.cfg that a pbo notification of this node
# reaches (the fields pbo sets: type=pbo, hostname=<node>; severity warning or
# error), each with its targets. Evaluated as the matcher syntax reads:
# match-severity, match-field exact:/regex:, mode all|any, invert-match,
# disable; a match-calendar rule is counted as matching (it depends on the
# time). Never writes the file. Only this node: another node has another
# hostname, which a matcher may treat differently.
# Proxmox (proxmox-notify, PVE 8.1 and later) adds two built-in entries
# whenever the file does not name them: the target `sendmail: mail-to-root`
# (root@pam's email) and `matcher: default-matcher` (mode all, no match rule,
# target mail-to-root). A built-in entry cannot be removed, only switched off:
# `matcher: default-matcher` in the file with `disable 1`. So they count here
# unless the file names them, also when there is no file at all.
_init_matchers() {
    local f="${PBO_PVE_CFS_DIR:-/etc/pve}/notifications.cfg" node l kind='' name='' k v builtin_dm=0
    local -a order=() reach=()
    local -A mprops=() ttype=()
    node="$(_local_node 2>/dev/null)"
    INIT_MATCH_SUM=''
    if [[ -f "$f" ]]; then
        while IFS= read -r l || [[ -n "$l" ]]; do
            [[ "$l" =~ ^[[:space:]]*(#|$) ]] && continue
            if [[ "$l" =~ ^([A-Za-z0-9_-]+):[[:space:]]*([^[:space:]]+)[[:space:]]*$ ]]; then
                kind="${BASH_REMATCH[1]}" name="${BASH_REMATCH[2]}"
                if [[ "$kind" == matcher ]]; then order+=("$name"); mprops[$name]=''; else ttype[$name]="$kind"; fi
                continue
            fi
            if [[ "$kind" == matcher && "$l" =~ ^[[:space:]]+([a-z-]+)([[:space:]]+(.*[^[:space:]]))?[[:space:]]*$ ]]; then
                mprops[$name]+="${BASH_REMATCH[1]}"$'\x1f'"${BASH_REMATCH[3]}"$'\x1e'
            fi
        done < "$f"
    fi
    if [[ -z "${mprops[default-matcher]+x}" ]]; then
        order=(default-matcher "${order[@]+"${order[@]}"}")
        mprops[default-matcher]="mode"$'\x1f'"all"$'\x1e'"target"$'\x1f'"mail-to-root"$'\x1e'
        builtin_dm=1
    fi
    [[ -n "${ttype[mail-to-root]+x}" ]] || ttype[mail-to-root]=sendmail
    if [[ -f "$f" ]]; then
        printf '  Matchers in %s (and the built-in ones it does not name) that a pbo notification from this node (type=pbo, hostname=%s) reaches:\n' "$f" "${node:-?}"
    else
        printf '  No %s yet: Proxmox'"'"'s built-in default-matcher sends pbo'"'"'s warnings and errors to mail-to-root (root@pam'"'"'s email). A pbo notification from this node (type=pbo, hostname=%s) reaches:\n' "$f" "${node:-?}"
    fi
    local m sev any=0 res props cal tg bi
    for m in "${order[@]+"${order[@]}"}"; do
        props="${mprops[$m]}"
        local -a hit=()
        for sev in warning error; do
            _init_matcher_eval "$props" "$sev" "$node" && hit+=("$sev")
        done
        (( ${#hit[@]} )) || continue
        any=1
        cal=''; [[ "$props" == *match-calendar$'\x1f'* ]] && cal=' (only at the times its match-calendar allows)'
        tg=''
        while IFS=$'\x1f' read -r -d $'\x1e' k v; do
            [[ "$k" == target ]] || continue
            for res in ${v//,/ }; do tg+="${tg:+, }$res${ttype[$res]:+ (${ttype[$res]})}"; done
        done <<<"$props"
        bi=''; [[ "$m" != default-matcher ]] || (( ! builtin_dm )) || bi=' (built-in)'
        printf '    %s%s: %s%s -> %s\n' "$m" "$bi" "$(IFS=/; printf '%s' "${hit[*]}")" "$cal" "${tg:-no target}"
        reach+=("$m$bi")
    done
    if (( any )); then
        INIT_MATCH_SUM="pbo's warnings and errors reach the matcher(s) $(IFS=,; printf '%s' "${reach[*]}" | sed 's/,/, /g')"
    else
        INIT_MATCH_SUM="no matcher reaches pbo's warnings or errors"
        printf '    none: no matcher reaches a pbo warning or error from this node, so those alerts go nowhere (a matcher with match-field exact:type=pbo, Datacenter -> Notifications).\n'
    fi
    printf '  %sThis is this node only: another node'"'"'s notifications carry its own hostname. pbo never writes notifications.cfg.%s\n' "$C_D" "$C_0"
    return 0
}

# _init_matcher_eval PROPS SEVERITY NODE: the matcher (its property lines
# "key<US>value<RS>") matches a pbo notification of SEVERITY from NODE
_init_matcher_eval() {
    local props="$1" sev="$2" node="$3" k v mode=all inv=0 n=0 ok=0 r spec fld val got a
    while IFS=$'\x1f' read -r -d $'\x1e' k v; do
        case "$k" in
            disable) [[ "$v" == 1 || "${v,,}" == true ]] && return 1 ;;
            mode) mode="${v,,}" ;;
            invert-match) [[ "$v" == 1 || "${v,,}" == true ]] && inv=1 ;;
            match-severity)
                n=$((n+1)); r=0
                for a in ${v//,/ }; do [[ "${a,,}" == "$sev" ]] && r=1; done
                ok=$((ok+r)) ;;
            match-field)
                n=$((n+1)); r=0
                spec="${v%%:*}" fld="${v#*:}"; val="${fld#*=}"; fld="${fld%%=*}"
                case "$fld" in type) got=pbo ;; hostname) got="$node" ;; *) got='' ;; esac
                if [[ -n "$got" ]]; then
                    case "$spec" in
                        exact) for a in ${val//,/ }; do [[ "$a" == "$got" ]] && r=1; done ;;
                        regex) [[ "$got" =~ $val ]] 2>/dev/null && r=1 ;;
                    esac
                fi
                ok=$((ok+r)) ;;
            match-calendar) n=$((n+1)); ok=$((ok+1)) ;;
        esac
    done <<<"$props"
    if (( n == 0 )); then r=1
    elif [[ "$mode" == any ]]; then r=$(( ok > 0 ))
    else r=$(( ok == n )); fi
    (( inv )) && r=$(( ! r ))
    (( r ))
}

# 10. the schedule and the timers, through `pbo timers enable|disable` (never
# systemctl itself). A first setup offers the default set (pbo.timer,
# pbo-prune.timer, pbo-verify.timer; pbo.timer also in integrated mode: it runs
# the only scheduled `ingest --pending` and the catalogue refresh), yes by
# default; pbo-test-restore.timer is a question of its own, no by default (it
# boots a copy of a guest); pbo-host-backup.timer (the daily backup of this
# host's configuration) one too, no by default on every run: it is strictly
# opt-in, so neither a first setup nor an upgraded host gets it without an
# explicit yes. A rerun leaves the active timers as they are and every
# "enable" defaults to no. An explicit no in the answers turns them off.
_init_step_timers() {
    _setup_schedule_step || return
    printf '\n%s— Timers —%s\n' "$C_B" "$C_0"
    if ! command -v systemctl >/dev/null 2>&1; then
        printf '  No systemctl here: the timers are not set (pbo timers enable default, where systemd runs).\n'
        _init_note skip "no systemctl here"
        return 0
    fi
    local u ck d def=y rc=0 r tr=pbo-test-restore.timer hb=pbo-host-backup.timer what
    local -a on=() off=()
    (( ! INIT_RERUN )) || def=n
    for u in $(_timers_default_units host); do
        if _sched_systemctl is-enabled --quiet "$u" </dev/null >/dev/null 2>&1; then on+=("$u"); else off+=("$u"); fi
    done
    (( ${#on[@]} == 0 )) || printf '  Enabled: %s (left as they are).\n' "${on[*]}"
    if (( ${#off[@]} )); then
        # what each one does and when, from the timer catalogue (lib/timers.sh);
        # in integrated mode pbo.timer runs no backups of its own
        what=''
        while IFS='|' read -r u _ ck _ _ _ d; do
            [[ "$u" != pbo.timer || "$(_integration_mode)" != integrated ]] || d='spool leftovers and the catalogue, no backups of its own'
            what+="${what:+, }$u: $d (${!ck-})"
        done < <(_timer_catalog host default)
        printf '  %s%s%s\n' "$C_D" "$what" "$C_0"
        if _setup_yn INIT_TIMERS "Enable ${off[*]}?" "$def"; then
            _setup_effect enable "${off[*]}" "pbo timers enable ${off[*]}" _setup_pbo timers enable "${off[@]}" \
                || { rc=$?; _setup_fail_why "the timers: 'pbo timers enable ${off[*]}' failed"; }
        else
            printf '  Left off: %s (pbo timers enable default enables them).\n' "${off[*]}"
        fi
    elif _setup_given INIT_TIMERS; then
        # every default timer is on: a yes is what is there, a no turns them off
        _init_consumed INIT_TIMERS
        if [[ "${INIT_ANS[INIT_TIMERS],,}" =~ ^(n|no|false)$ ]]; then
            printf '  The answers turn the default timers off.\n'
            _setup_effect disable "${on[*]}" "pbo timers disable ${on[*]}" _setup_pbo timers disable "${on[@]}" \
                || { rc=$?; _setup_fail_why "the timers: 'pbo timers disable ${on[*]}' failed"; }
        fi
    fi
    if _sched_systemctl is-enabled --quiet "$tr" </dev/null >/dev/null 2>&1; then
        printf '  %s is enabled (left as it is).\n' "$tr"
        _init_consumed INIT_TEST_RESTORE_TIMER
        if _setup_given INIT_TEST_RESTORE_TIMER && [[ "${INIT_ANS[INIT_TEST_RESTORE_TIMER],,}" =~ ^(n|no|false)$ ]]; then
            _setup_effect disable "$tr" "pbo timers disable test-restore" _setup_pbo timers disable test-restore \
                || { r=$?; (( rc )) || { rc=$r; _setup_fail_why "the timers: 'pbo timers disable test-restore' failed"; }; }
        fi
    elif _setup_yn INIT_TEST_RESTORE_TIMER "Enable $tr (the restore test: it restores and boots a copy of one guest, $SCHEDULE_TEST_RESTORE)?" n; then
        _setup_effect enable "$tr" "pbo timers enable test-restore" _setup_pbo timers enable test-restore \
            || { r=$?; (( rc )) || { rc=$r; _setup_fail_why "the timers: 'pbo timers enable test-restore' failed"; }; }
    fi
    if _sched_systemctl is-enabled --quiet "$hb" </dev/null >/dev/null 2>&1; then
        printf '  %s is enabled (left as it is).\n' "$hb"
        _init_consumed INIT_HOST_BACKUP_TIMER
        if _setup_given INIT_HOST_BACKUP_TIMER && [[ "${INIT_ANS[INIT_HOST_BACKUP_TIMER],,}" =~ ^(n|no|false)$ ]]; then
            _setup_effect disable "$hb" "pbo timers disable host-backup" _setup_pbo timers disable host-backup \
                || { r=$?; (( rc )) || { rc=$r; _setup_fail_why "the timers: 'pbo timers disable host-backup' failed"; }; }
        fi
    elif _setup_yn INIT_HOST_BACKUP_TIMER "Enable $hb (a backup of this host's configuration: /etc/pve, the network, /etc/pbo; $SCHEDULE_HOST_BACKUP)?" n; then
        _setup_effect enable "$hb" "pbo timers enable host-backup" _setup_pbo timers enable host-backup \
            || { r=$?; (( rc )) || { rc=$r; _setup_fail_why "the timers: 'pbo timers enable host-backup' failed"; }; }
    fi
    return "$rc"
}

# 11. the DR key export, through `pbo key export`: [1] show [2] a file [3]
# already done (2 by default on a first setup, 3 on a rerun)
_init_step_export() {
    printf '\n%s— Export the DR key —%s\n' "$C_B" "$C_0"
    local def=2 f rc=0
    local -a force=()
    if [[ ! -s "${RESTIC_PASSWORD_FILE:-}" ]] && ! _init_planning; then
        printf '  No DR key yet: nothing to export.\n'; return 0
    fi
    (( ! INIT_RERUN )) || def=3
    printf '  The export holds the DR key and what a new host needs to reach the repos (the repo, a rest-server\n'
    printf '  login, the SFTP command with its SSH key and the host keys, RESTIC_ENV_FILE). Without it a restore\n'
    printf '  on a new host is impossible: keep it off this host (a password manager), delete it here.\n'
    if ! _setup_pick INIT_EXPORT "Export" "$def" "show|show it on screen (secrets on screen)" "file|write it to a file (0600)" "done|already done, skip"; then
        _setup_interactive || { _setup_noanswer INIT_EXPORT "Export" "'$_A' is no choice (show, file, done)"; return; }
        printf '  No such choice: not exported (pbo key export --to FILE).\n'; return 0
    fi
    case "$((10#$_PI))" in
        1)  _setup_pbo key export --to - || { rc=$?; _setup_fail_why "the DR key export: 'pbo key export --to -' failed"; } ;;
        2)  _setup_ask f INIT_EXPORT_FILE "File (written 0600)" "$(_menu_export_default)" _setup_chk_abs_nb || return 1
            if [[ -e "$f" || -L "$f" ]]; then
                if ! _setup_yn INIT_EXPORT_REPLACE "$f exists. Replace it?" n; then
                    printf '  Not written: %s is kept as it is.\n' "$f"; return 0
                fi
                force=(--force)
            fi
            if _setup_pbo key export --to "$f" "${force[@]+"${force[@]}"}"; then INIT_EXPORTED="$f"
            else rc=$?; _setup_fail_why "the DR key export: 'pbo key export --to $f' failed"; fi ;;
        *)  printf '  Skipped (pbo key export --to FILE exports it).\n'
            _init_note skip "already done" ;;
    esac
    return "$rc"
}

# 12. the first backup: offered on a first setup (yes), on a rerun (no).
# Standalone and both: pbo.service started without waiting, the timer's own
# path. Integrated mode: run-schedule backs up nothing there, so one guest as
# a PVE task (no by default).
_init_step_first_backup() {
    printf '\n%s— First backup —%s\n' "$C_B" "$C_0"
    local def=y rc=0 g sid node mode gm x
    mode="$(_integration_mode)"
    (( ! INIT_RERUN )) || def=n
    if [[ "$mode" == integrated ]]; then
        printf '  Integrated mode: the PVE backup jobs back up the guests (pbo.service backs up none). A first one can run\n'
        printf '  now as a Proxmox task for one guest, to the pbo storage, as a job would.\n'
        _setup_yn INIT_FIRST_BACKUP "Back up one guest now (a PVE task)?" n || { printf '  No first backup now: the PVE backup job makes it.\n'; _init_note skip "the PVE backup job makes it"; return 0; }
        # the default: the first guest of the set a job to pbo backs up (the
        # order of BACKUP_ORDER), not one tagged pbo-skip
        g=''
        while read -r x; do
            [[ "$x" =~ ^[0-9]+$ ]] && ! _guest_skipped "$x" && { g="$x"; break; }
        done < <(_backup_set_all 2>/dev/null)
        _setup_ask g INIT_FIRST_BACKUP_GUEST "Guest (vmid)" "$g" _init_chk_vmid || return 1
        # the guest's own mode, as the jobs register printed: stop for a fuse
        # container, VZDUMP_STOP_VMIDS or the tag pbo-stop (pbo's hook refuses
        # such a guest in another mode), else VZDUMP_MODE
        sid="$(_pve_storage_id)" node="$(_local_node)" gm="$(_effective_mode "$g")"
        # pvesh waits for the task: the API's vzdump forks its worker without
        # the background flag, and pvesh runs as a 'cli' environment, where
        # fork_worker runs the worker in the foreground and prints its log
        # until it ends (PVE::RESTEnvironment::fork_worker, Proxmox VE 9.3). A
        # transient unit (systemd-run, as `pbo job start` uses) lets init go
        # on at once; the task still shows in the GUI, and its output is in
        # the unit's journal. Run on a Proxmox VE 9.3.1 node (pbo 0.7.2): the
        # task ends OK and pbo's hook ingests the archive.
        local -a run=()
        if command -v systemd-run >/dev/null 2>&1; then
            run=(systemd-run --unit "pbo-first-backup-$g" --collect --quiet)
            INIT_CMD_WHAT="a PVE backup task of guest $g (mode $gm) to the storage $sid, in the background"
        else
            printf '  No systemd-run here: the task runs in the foreground and init waits for it to end.\n'
            INIT_CMD_WHAT="a PVE backup task of guest $g (mode $gm) to the storage $sid"
        fi
        _init_cmd "${run[@]+"${run[@]}"}" pvesh create "/nodes/$node/vzdump" --vmid "$g" --storage "$sid" --mode "${gm:-snapshot}" --compress 0 </dev/null \
            || { rc="$EX_UNAVAILABLE"; _setup_fail_why "the first backup: the PVE task for guest $g did not start$( (( ${#run[@]} )) || printf " or failed") (${run[*]+"${run[*]} "}pvesh create /nodes/$node/vzdump)"; }
        INIT_CMD_WHAT=''
        if (( ! rc )) && ! _init_planning; then
            if (( ${#run[@]} )); then
                printf '  Started in the background: the task shows in the GUI (Tasks, and the guest'"'"'s Backup view), its log also in\n'
                printf '  journalctl -fu pbo-first-backup-%s; pbo ingests the archive when the task ends.\n' "$g"
            else
                printf '  Done: the task is in the GUI (Tasks, and the guest'"'"'s Backup view); pbo ingests the archive at its end.\n'
            fi
        fi
        return "$rc"
    fi
    command -v systemctl >/dev/null 2>&1 || { printf '  No systemctl here: run pbo run-schedule for a first backup.\n'; return 0; }
    printf '  %sThe first backup uploads every guest in full: the longest run there is.%s\n' "$C_D" "$C_0"
    _setup_yn INIT_FIRST_BACKUP "Start the first backup now, in the background (pbo.service, as the timer does)?" "$def" \
        || { printf '  Not now: pbo.timer runs it (%s), or pbo run-schedule now.\n' "${SCHEDULE_BACKUP:-}"; _init_note skip "pbo.timer runs it"; return 0; }
    INIT_CMD_WHAT="the first backup of every guest, in the background"
    _init_cmd _sched_systemctl start --no-block pbo.service </dev/null \
        || { rc="$EX_UNAVAILABLE"; _setup_fail_why "the first backup: 'systemctl start --no-block pbo.service' failed"; }
    INIT_CMD_WHAT=''
    (( rc )) || _init_planning || printf '  Started. Follow it: journalctl -fu pbo.service, or pbo status.\n'
    return "$rc"
}
_init_chk_vmid() { is_vmid "$1" || { printf "'%s' is not a vmid" "$1"; return 1; }; }

# 13. the check: the stamp doctor's grace period counts from (once the steps up
# to the timers ran without a stop), on a first setup, or on a rerun that
# finishes a first setup which stopped before (its marker, _init_pending_file,
# and no stamp yet); never on a rerun of a host set up another way, whose
# doctor FAILs it would mute. Then `pbo doctor --fix`.
_init_step_check() {
    local rc=0 why
    if (( ! INIT_RERUN )) || { ! _init_completed_r && [[ -f "$(_init_pending_file)" ]]; }; then
        _init_stamp_completed \
            || printf '  %scould not write %s: doctor has no grace period for this setup.%s\n' "$C_Y" "$(_init_stamp_file)" "$C_0"
    fi
    _setup_doctor_step || rc=$?
    if (( rc )); then
        why="pbo doctor found problems (exit $rc, the FAIL lines above)"
        _setup_fail_why "the health check: $why"
    fi
    return "$rc"
}

# --- the flow ----------------------------------------------------------------------------------
# the steps in their order, and how a failure counts: stop (init stops there
# with its status) or go (named at the end, the steps after it run)
readonly INIT_STEPS='preflight stop
target stop
dr-key stop
cache stop
repos stop
guests stop
advanced stop
integration go
notifications go
timers go
export go
first-backup go
check go'

# _init_run_step NAME KIND: one step. A plan records its status and goes on
# (it shows every step); a step that needs an answer the plan has not is
# listed, not a stop. Otherwise a stop ends init with the step's status
# (1 counts as 78), a failure of a go step is named at the end. What the step
# says about its stop or failure is in this function's own locals
# INIT_STOP_MSG and INIT_FAIL_WHAT (_setup_stop_why, _setup_fail_why): they
# live for this one step.
_init_run_step() {
    local name="$1" kind="$2" rc=0 before INIT_STOP_MSG='' INIT_FAIL_WHAT=''
    INIT_STEP="$name" SETUP_STEP="$name" INIT_STEP_ASK=0
    before="${#INIT_ROWS[@]}"
    "_init_step_${name//-/_}" || rc=$?
    (( rc != 1 )) || rc="$EX_CONFIG"
    if _init_planning; then
        if (( rc && INIT_STEP_ASK )); then rc=0; fi
        if (( rc )); then
            _init_row stop "init would stop here (exit $rc)${INIT_STOP_MSG:+: $INIT_STOP_MSG}"
            (( INIT_PLAN_RC )) || INIT_PLAN_RC="$rc"
        elif (( ${#INIT_ROWS[@]} == before )); then
            _init_row keep "$(_init_keep_text "$name")"
        fi
        return 0
    fi
    (( rc )) || return 0
    if [[ "$kind" == stop ]]; then
        [[ -z "$INIT_STOP_MSG" ]] || printf '\n  %s%s%s\n' "$C_R" "$INIT_STOP_MSG" "$C_0"
        _setup_stopped "$name"
        PBO_ERROR_LOGGED=1
        exit "$rc"
    fi
    _setup_fail "$rc" "${INIT_FAIL_WHAT:-the $name step failed} (exit $rc)"
    return 0
}

# _init_keep_text STEP → what stays, for a step of a plan that changes nothing
_init_keep_text() {
    case "$1" in
        cache) printf 'CACHE_DIR %s, the local cache repo %s' "${CACHE_DIR:-?}" "$( [[ "${LOCAL_REPO:-true}" == true ]] && printf on || printf off)" ;;
        guests) printf 'BACKUP_ORDER=%s' "${BACKUP_ORDER:-auto}" ;;
        timers) printf 'the schedules and the timers as they are' ;;
        *) printf 'nothing changes' ;;
    esac
}

# _init_flow: every step in order (the guide, the answers path, a plan)
_init_flow() {
    set +e +u
    SETUP_EOF=0 SETUP_FIX_PARENTS=0 SETUP_PARENTS_HINT=0 SETUP_STEP='' SETUP_RC=0
    SETUP_FAILS=() INIT_ROWS=() INIT_DECISIONS=() INIT_PLAN_RC=0 INIT_PLAN_KEY='' INIT_EXPORTED=''
    INIT_RIP_ROWS=() INIT_RIP_RC=0 INIT_RIP_HASKEY=0 INIT_PLAN_PENDING='' INIT_PLAN_PENDING_SAID=0 INIT_UNUSED=()
    command -v jq >/dev/null 2>&1 || die "$EX_UNAVAILABLE" "init: jq is required (apt install jq)"
    _cfg_write_ensure
    _sched_ensure
    _init_planning || _init_lock
    INIT_RERUN=0
    _setup_rerun_check && INIT_RERUN=1
    # a first setup begins: a rerun that finishes it, should this one stop,
    # still gets doctor's grace period (_init_step_check)
    _init_planning || (( INIT_RERUN )) || _init_mark_pending || true
    if ! _init_planning; then
        printf '\n%s=== PBO · Proxmox Backup Offsite: pbo init ===%s\n' "$C_B" "$C_0"
        if (( INIT_INTERACTIVE )); then
            printf '%sEvery question offers the current setting: Enter keeps it, so running pbo init again changes only what you change.%s\n' "$C_D" "$C_0"
        else
            printf '%sThe answers path: each question takes its answer, or its default.%s\n' "$C_D" "$C_0"
        fi
    fi
    # (an array, not a loop reading the list: the steps read their answers
    # from stdin)
    local name kind l
    local -a steps=()
    mapfile -t steps <<<"$INIT_STEPS"
    for l in "${steps[@]}"; do
        read -r name kind <<<"$l"
        _init_run_step "$name" "$kind"
    done
    _init_planning && return 0
    _init_summary
    if (( ${#SETUP_FAILS[@]} )); then
        printf '\n  %sinit ran to the end, but not everything worked:%s\n' "$C_R" "$C_0"
        local f; for f in "${SETUP_FAILS[@]}"; do printf '    - %s\n' "$f"; done
        printf '  Fix that, then run pbo init again (it keeps what is set) or pbo doctor.\n'
        # the list above says what failed: no "stopped unexpectedly" from
        # pbo's exit on top (and no alert)
        PBO_ERROR_LOGGED=1
        return "$SETUP_RC"
    fi
    printf '\n%s  Setup complete.%s\n' "$C_G" "$C_0"
    return 0
}

# _init_summary: what this host is set up with now
_init_summary() {
    local u t on next mode guests key
    mode="$(_integration_mode)"
    printf '\n%s— Summary —%s\n' "$C_B" "$C_0"
    if [[ "${OFFSITE_ENABLED:-true}" == true && -n "${RESTIC_OFFSITE_REPO:-}" ]]; then
        printf '  target:   %s\n' "$(_mask_url "$RESTIC_OFFSITE_REPO")"
    else
        printf '  target:   none (the local cache repo only)\n'
    fi
    printf '  cache:    %s (local cache repo %s)\n' "${CACHE_DIR:-?}" "$( [[ "${LOCAL_REPO:-true}" == true ]] && printf 'on: %s' "${RESTIC_CACHE_REPO:-?}" || printf off)"
    key="${RESTIC_PASSWORD_FILE-}"
    if [[ -n "$INIT_EXPORTED" ]]; then key+=", exported to $INIT_EXPORTED (store it off this host, delete it here)"
    else key+=" (export it: pbo key export --to FILE)"; fi
    printf '  DR key:   %s\n' "$key"
    case "$mode" in
        integrated) guests='the PVE backup jobs choose them (Datacenter -> Backup)' ;;
        both) guests="${BACKUP_ORDER:-auto} (pbo.timer), and those a PVE backup job to the pbo storage selects" ;;
        *) guests="${BACKUP_ORDER:-auto}" ;;
    esac
    printf '  guests:   %s\n' "$guests"
    printf '  mode:     %s\n' "$mode"
    if command -v systemctl >/dev/null 2>&1; then
        printf '  timers:\n'
        while IFS='|' read -r u _; do
            [[ -n "$u" ]] || continue
            [[ "$u" != pbo-catalog.timer || "$mode" != standalone ]] || continue
            on=off next=''
            if _sched_systemctl is-enabled --quiet "$u" </dev/null >/dev/null 2>&1; then
                on=on; _sched_next_r "$u"; [[ -z "$_SNX_R" ]] || next=", next run $(_sched_when "$_SNX_R")"
            fi
            printf '    %-24s %s%s\n' "$u" "$on" "$next"
        done < <(_sched_rows host)
    fi
    t='pbo list (the snapshots), then pbo restore <vmid> <timestamp> --to <new vmid> (or pbo menu -> Restore)'
    [[ "$mode" == standalone ]] || t+='; with the integration also the PVE GUI: the pbo storage -> Backups -> Restore'
    printf '  restore:  %s\n' "$t"
}

# --- the plan's output ---------------------------------------------------------------------------
# _init_plan_print [answers]: the plan as a table (each action with its
# command) or, with --json, one object: the fields of `pbo --dry-run --json
# init` (status, ok, engine, dr_key, repos) and steps (step, action, what,
# command) and decisions (key, value, source); nothing secret in it.
_init_plan_print() {
    local row s a w c last='' d k v src
    if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then
        local base steps decs unused
        RIP_ROWS=("${INIT_RIP_ROWS[@]+"${INIT_RIP_ROWS[@]}"}") RIP_RC="$INIT_PLAN_RC" RIP_HASKEY="$INIT_RIP_HASKEY"
        base="$(_restic_init_plan_json)"
        steps="$(printf '%s\x1e' "${INIT_ROWS[@]+"${INIT_ROWS[@]}"}" | jq -R -s -c 'split("\u001e") | map(select(length > 0) | split("\u001f")
            | {step: .[0], action: .[1], what: .[2], command: (if (.[3] // "") == "" then null else .[3] end)})')"
        decs="$(printf '%s\x1e' "${INIT_DECISIONS[@]+"${INIT_DECISIONS[@]}"}" | jq -R -s -c 'split("\u001e") | map(select(length > 0) | split("\u001f")
            | {key: .[0], value: .[1], source: .[2]})')"
        unused="$(printf '%s\x1e' "${INIT_UNUSED[@]+"${INIT_UNUSED[@]}"}" | jq -R -s -c 'split("\u001e") | map(select(length > 0) | split("\u001f")
            | {key: .[0], source: .[1]})')"
        json_emit "$(jq -c --argjson s "$steps" --argjson d "$decs" --argjson u "$unused" --argjson rc "$INIT_PLAN_RC" --argjson asks "${INIT_PLAN_ASKS:-0}" \
            '. + {steps: $s, decisions: $d, unused_answers: $u, exit: $rc, needs_answers: $asks}' <<<"$base")"
        return 0
    fi
    printf 'pbo init: the plan (nothing was changed; %s)\n' \
        "$( (( INIT_HAVE_ANSWERS )) && printf 'each question takes its answer, or its default' || printf 'each question at its default')"
    printf '  %-14s %-8s %s\n' STEP ACTION WHAT
    for row in "${INIT_ROWS[@]+"${INIT_ROWS[@]}"}"; do
        IFS=$'\x1f' read -r s a w c <<<"$row"
        if [[ "$s" == "$last" ]]; then printf '  %-14s %-8s %s\n' '' "$a" "$w"; else printf '  %-14s %-8s %s\n' "$s" "$a" "$w"; fi
        [[ -z "$c" ]] || printf '  %-14s %-8s $ %s\n' '' '' "$c"
        last="$s"
    done
    if (( ${#INIT_DECISIONS[@]} )); then
        printf '\n  The questions (their answer keys), the answer each takes and where it comes from (answers, flag, default, current):\n'
        for d in "${INIT_DECISIONS[@]}"; do
            IFS=$'\x1f' read -r k v src <<<"$d"
            printf '    %-28s %-34s %s\n' "$k" "${v:-<empty>}" "$src"
        done
    fi
    if (( ${#INIT_UNUSED[@]} )); then
        printf '\n'
        for d in "${INIT_UNUSED[@]}"; do
            IFS=$'\x1f' read -r k src <<<"$d"
            printf '  answer %s (%s) is not used: its question is not asked in this run\n' "$k" "$src"
        done
    fi
    if (( INIT_PLAN_RC )); then printf '\n  init would stop (exit %s): see the stop line above.\n' "$INIT_PLAN_RC"
    else printf '\n  init would run to the end.\n'; fi
    if (( ${INIT_PLAN_ASKS:-0} )); then printf '  %s question(s) need an answer that no default gives (the ask lines above).\n' "$INIT_PLAN_ASKS"; fi
    return 0
}

# _init_plan_run: the plan of this run's answers (or of the defaults) in a
# subshell: the values a plan sets in the shell stay there. Prints the table
# (or the JSON object); its status: the plan's (the status init would end
# with where the plan can tell), 64 when an answer is needed (STRICT=1, the
# answers path).
_init_plan_run() {
    local strict="${1:-0}" rc=0
    (
        INIT_PLAN=1 INIT_INTERACTIVE=0
        _init_flow >/dev/null
        INIT_PLAN_ASKS=0
        local r; for r in "${INIT_ROWS[@]+"${INIT_ROWS[@]}"}"; do [[ "$r" == *$'\x1f'ask$'\x1f'* ]] && INIT_PLAN_ASKS=$((INIT_PLAN_ASKS+1)); done
        _init_unused_r
        _init_plan_print
        (( INIT_PLAN_RC == 0 )) || exit "$INIT_PLAN_RC"
        (( ! strict || ! INIT_PLAN_ASKS )) || exit "$EX_USAGE"
        exit 0
    ) || rc=$?
    # the subshell printed the one JSON object (the plan, or a die's error)
    [[ "${JSON_OUTPUT:-0}" != 1 ]] || JSON_EMITTED=1
    # the plan's stop line (or the die's message) says why: no "stopped
    # unexpectedly" from pbo's exit on top, as _restic_init_plan
    (( rc == 0 )) || PBO_ERROR_LOGGED=1
    return "$rc"
}

# --- the ways init runs ------------------------------------------------------------------------
# _init_unconfigured_note: the 0.6 `pbo init` sets up the repos alone; one
# line on stderr names what is not set up yet (nothing when all is), never on
# stdout (its JSON stays the 0.6 object)
_init_unconfigured_note() {
    local -a miss=()
    [[ "${OFFSITE_ENABLED:-true}" != true || -n "${RESTIC_OFFSITE_REPO:-}" ]] || miss+=("the offsite target")
    [[ -r "${RESTIC_PASSWORD_FILE:-}" ]] || miss+=("the DR key")
    if command -v systemctl >/dev/null 2>&1 && ! _sched_systemctl is-enabled --quiet pbo.timer </dev/null >/dev/null 2>&1; then miss+=("the timers"); fi
    (( ${#miss[@]} )) || return 0
    printf "pbo init: the repos only (no terminal, or --json); not set up yet: %s. 'pbo init' on a terminal, or 'pbo init --answers FILE --yes', sets them up\n" \
        "$(IFS=,; printf '%s' "${miss[*]}" | sed 's/,/, /g')" >&2
    return 0
}

# _init_repos_only: `pbo init` as in 0.6: restic_init, its JSON (status, ok,
# engine) and exit codes (75 during a cache move, 78 without a readable key).
# The line on what is not set up yet is for the init that fell back to this
# (no terminal, --json), not for an explicit --repos-only (the guide's own
# repos step runs that).
_init_repos_only() {
    (( INIT_REPOS_ONLY )) || _init_unconfigured_note
    restic_init
    if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then json_result "ok" "true" "engine" "restic"; else log_info "restic: repo(s) initialized/ready"; fi
}

# _init_janitor: a janitor's `pbo init` stays the repo alone (a full janitor
# init comes later); what does not apply there is said once
_init_janitor() {
    (( ! INIT_HAVE_ANSWERS )) || die "$EX_USAGE" "init: on a janitor init sets up the repo alone and takes no answers"
    printf "pbo init on a janitor: the repo only. The target, the DR key, the cache, guests, the Proxmox integration, notifications, the export and a first backup are a Proxmox host's steps; the janitor's timer: 'pbo timers enable default' (as root).\n" >&2
    if (( INIT_PLAN_MODE )); then _restic_init_plan; return; fi
    restic_init
    if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then json_result "ok" "true" "engine" "restic"; else log_info "restic: repo(s) initialized/ready"; fi
}

# _init_setup_refused: `pbo setup` without a terminal and without answers:
# 0.6 read the answers of its questions from stdin, one per line; the
# questions have a new order, so such answers would land on the wrong ones.
# Nothing is read, mapped or written (main() started it read only).
_init_setup_refused() {
    PBO_ERROR_LOGGED=1
    die "$EX_USAGE" "setup: no terminal and no answers: pbo 0.7 no longer reads answers from stdin one per line (the questions have a new order, so they would land on the wrong ones); nothing was read or changed. Write the answers as KEY=value lines (the keys: 'pbo init --plan' lists each question's key) and run 'pbo init --answers FILE --yes' (or 'pbo init --set KEY=value ... --yes'), or run 'pbo init' on a terminal"
}

# _init_answers_main: the answers path: the answers checked (78 before any
# step), the plan (a subshell, nothing written): without --yes it is shown
# and, with a terminal, confirmed once (else 64); an answer it needs and does
# not have, or a stop it foresees, ends here with that status. Then the steps,
# without a question.
_init_answers_main() {
    local prc=0 out a
    _init_answers_load
    # With --json the plan is text on stderr: this run's one object on stdout
    # is the steps' (_init_flow_json), or pbo's error object with the status
    # it ends with (a plan that stops, 64 without --yes). The plan as an
    # object: pbo --json init --plan --answers FILE.
    if (( ! INIT_YES )); then
        if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then JSON_OUTPUT=0 _init_plan_run 1 >&2 || prc=$?
        else _init_plan_run 1 || prc=$?; fi
        if (( prc )); then printf 'init: nothing was changed (exit %s).\n' "$prc" >&2; PBO_ERROR_LOGGED=1; return "$prc"; fi
        if ! _init_tty || [[ "$INIT_ANSWERS_FILE" == - ]]; then
            printf "init: nothing was changed: without a terminal the answers path needs --yes (pbo init ... --yes applies this plan).\n" >&2
            PBO_ERROR_LOGGED=1
            return "$EX_USAGE"
        fi
        read -r -p "Apply this plan? [y/N] " a || a=''
        [[ "$a" == [yYjJ]* ]] || { printf 'init: nothing was changed.\n' >&2; PBO_ERROR_LOGGED=1; return "$EX_USAGE"; }
    else
        out="$(JSON_OUTPUT=0 _init_plan_run 1 2>&1)" || prc=$?
        if (( prc )); then
            if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then printf '%s\n' "$out" >&2; else printf '%s\n' "$out"; fi
            printf 'init: the plan of these answers stops (exit %s), so nothing was changed: see above.\n' "$prc" >&2
            PBO_ERROR_LOGGED=1
            return "$prc"
        fi
        # the answers no question takes (the plan's lines), said before the
        # steps run (without --yes the plan above showed them)
        grep -E '^  answer .* is not used: ' <<<"$out" | sed 's/^  /init: warning: /' >&2 || true
    fi
    INIT_INTERACTIVE=0
    if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then _init_flow_json; return; fi
    _init_flow
}

# _init_flow_json: the answers path with --json: the steps' text on stderr,
# one object on stdout (status, ok, engine, failures)
_init_flow_json() {
    local rc=0
    _init_flow 1>&2 || rc=$?
    json_emit "$(printf '%s\x1e' "${SETUP_FAILS[@]+"${SETUP_FAILS[@]}"}" | jq -R -s -c --argjson rc "$rc" '
        split("\u001e") | map(select(length > 0)) as $f
        | {status: (if $rc == 0 then "ok" else "failed" end), ok: ($rc == 0), engine: "restic", exit: $rc, failures: $f}')"
    return "$rc"
}

# _init_audit_args COMMAND ARGS...: AUDIT_ARGS, the copy of the command line
# the audit record keeps (audit_command_end; as `pbo config set` masks its
# own): the global flags and COMMAND as given, then init's arguments with the
# value of each --set kept only for a key whose value is no secret (an INIT_*
# key of the table that is no secret file or secret question, a schema key
# that is not secret), a login in a URL masked there too (_mask_url), and
# KEY=<secret> for any other. A secret file's path that is not absolute is
# not kept either: it may be the secret itself, typed where its file belongs.
# Built before the arguments are parsed, so a usage error is audited masked.
_init_audit_args() {
    local cmd="$1" a want=''
    shift
    declare -ga AUDIT_ARGS=()
    for a in "${PBO_ORIG_ARGS[@]+"${PBO_ORIG_ARGS[@]}"}"; do [[ "$a" == "$cmd" ]] && break; AUDIT_ARGS+=("$a"); done
    AUDIT_ARGS+=("$cmd")
    for a; do
        case "$want" in
            set) AUDIT_ARGS+=("$(_init_audit_set "$a")"); want=''; continue ;;
            path) AUDIT_ARGS+=("$(_init_audit_path "$a")"); want=''; continue ;;
        esac
        case "$a" in
            --set) want='set'; AUDIT_ARGS+=("$a") ;;
            --set=*) AUDIT_ARGS+=("--set=$(_init_audit_set "${a#--set=}")") ;;
            --password-file|--rest-pass-file|--env-file) want=path; AUDIT_ARGS+=("$a") ;;
            --password-file=*|--rest-pass-file=*|--env-file=*) AUDIT_ARGS+=("${a%%=*}=$(_init_audit_path "${a#*=}")") ;;
            *) AUDIT_ARGS+=("$a") ;;
        esac
    done
    return 0
}
# _init_audit_set KEY=VALUE → the word the audit record keeps for it
_init_audit_set() {
    local k="${1%%=*}" pub=0
    if [[ "$1" == *=* && "$k" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        if [[ "$k" == INIT_* ]]; then
            _init_key_row "$k" && [[ "$_IKR_TYPE" != secret && "$_IKR_TYPE" != secretq ]] && pub=1
        elif _cs_has "$k" && ! _cs_flag "$k" secret >/dev/null; then
            pub=1
        fi
    fi
    if (( pub )); then _mask_url "$1"
    elif [[ "$1" == *=* && "$k" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then printf '%s=<secret>' "$k"
    else printf '<secret>'; fi
}
# _init_audit_path PATH → PATH when it is absolute, else a placeholder
_init_audit_path() { if [[ "$1" == /* ]]; then printf '%s' "$1"; else printf '<a relative path, not kept>'; fi; }

# init_main COMMAND ARGS...: `pbo init` and `pbo setup` (cmd_init, cmd_setup)
init_main() {
    local cmd="$1"; shift
    _init_audit_args "$cmd" "$@"
    _init_args "$@"
    if _is_janitor; then _init_janitor; return; fi
    if (( INIT_REPOS_ONLY )); then
        if (( INIT_PLAN_MODE )); then _restic_init_plan; return; fi
        _init_repos_only; return
    fi
    if (( INIT_PLAN_MODE )); then
        (( ! INIT_HAVE_ANSWERS )) || _init_answers_load
        _init_plan_run 0
        return
    fi
    if (( INIT_HAVE_ANSWERS )); then _init_answers_main; return; fi
    if [[ "$cmd" == setup ]] && ! _init_tty in; then _init_setup_refused; fi
    if [[ "${JSON_OUTPUT:-0}" != 1 ]] && _init_tty; then
        INIT_INTERACTIVE=1
        _init_flow
        return
    fi
    _init_repos_only
}
