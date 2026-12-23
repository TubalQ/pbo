# shellcheck shell=bash
# lib/schedule.sh: step 9: run-schedule (scheduled sequential backup) + status.
#
# ONE timer, not one per container: run-schedule works through BACKUP_ORDER one CT
# at a time. Each CT runs as its own `backup --queue` call → queues on the global
# lock (so manual runs can't collide). One CT's failure doesn't stop
# the rest; the whole run sends one alert (ntfy and/or Proxmox notifications) if
# anything went wrong, the backups it starts none of their own.

# _offsite_is_storagebox: the offsite repo is an SFTP login on a Storage Box
# (recognised by its host name, in the repo or, for a repo whose host is only a
# label, in RESTIC_SFTP_COMMAND: lib/init_steps.sh _setup_sftp_parse).
_offsite_is_storagebox() {
    [[ "${OFFSITE_ENABLED:-true}" == true && "${RESTIC_OFFSITE_REPO:-}" == sftp:* ]] || return 1
    declare -F _setup_sftp_parse >/dev/null && declare -F _setup_is_storagebox >/dev/null || return 1
    _setup_sftp_parse "$RESTIC_OFFSITE_REPO" "${RESTIC_SFTP_COMMAND:-}"
    _setup_is_storagebox "$_SP_HOST" || _setup_is_storagebox "$_SP_LABEL"
}

# _storagebox_reminder: a Storage Box target whose own snapshots (the
# provider's snapshot plan, which this host cannot delete) are not confirmed
# is the one case without a backstop against a host that deletes its
# backups, and the operator can fix it in the provider's console: one WARN a
# day in the log (a stamp in STATE_DIR), not one per run. Other targets get no
# reminder here: an append-only server or a target of another kind is doctor's
# ransomware-backstop line, in provider-neutral words. A dry run writes no stamp.
_storagebox_reminder() {
    [[ "${STORAGE_BOX_SNAPSHOTS_CONFIRMED:-false}" != true && "${OFFSITE_APPEND_ONLY:-false}" != true ]] || return 0
    _offsite_is_storagebox || return 0
    local stamp="${STATE_DIR%/}/storagebox-reminder.day" today
    today="$(date +%F)"
    [[ "$(cat -- "$stamp" 2>/dev/null)" != "$today" ]] || return 0
    log_warn "run-schedule: the offsite target is a Storage Box and its own snapshots are not confirmed: a compromised host can delete the offsite copies. Turn on the box's snapshot plan in the provider's console, then 'pbo config set STORAGE_BOX_SNAPSHOTS_CONFIRMED true' (this reminder: once a day)."
    [[ "${DRY_RUN:-0}" == 1 ]] || { printf '%s\n' "$today" > "$stamp"; } 2>/dev/null || true
    return 0
}

# --- the backup window (BACKUP_WINDOW_END, BACKUP_WINDOW_START) ----------------------
# A run that would go on into the working day (a first full upload, a big VM
# on a slow line) stops starting guests at BACKUP_WINDOW_END. The window ends
# at the first HH:MM after the run started: 07:00 for a run that started at
# 05:00, and the next morning for one that started at 23:00. A guest already
# started is never cut off. Without a start bound a run that begins after the
# end (pbo.timer catching up after the host was down at the scheduled time,
# a manual run-schedule at noon) would get a window until the next morning
# and upload through the day; with BACKUP_WINDOW_START set too, a run that
# starts outside [START, END) (the range may wrap past midnight) starts no
# guest at all. START alone does nothing: the window needs its end. The guests left are "deferred": logged, in the
# JSON (deferred_vmids), in the run's alert (a warning) and in the metrics;
# they are not failures, and the next run takes them in BACKUP_ORDER again.
# doctor's freshness check (DOCTOR_MAX_AGE) names a guest the window leaves
# out night after night.

# _window_deadline_r <start epoch> → _WD_R: the epoch the window ends, or
# empty without BACKUP_WINDOW_END (or with a value the schema refuses: the
# config check reports that one, and no window is safer than a wrong one).
# _WD_OUTSIDE=1 when BACKUP_WINDOW_START is set and the run started outside
# the window: the deadline is then the start itself, so nothing starts.
_window_deadline_r() {
    local start="$1" end="${BACKUP_WINDOW_END:-}" from="${BACKUP_WINDOW_START:-}" d
    local re='^([01][0-9]|2[0-3]):[0-5][0-9]$' now_m from_m end_m
    _WD_R=''; _WD_OUTSIDE=0
    [[ "$end" =~ $re ]] || return 0
    if [[ "$from" =~ $re && "$from" != "$end" ]]; then
        # minutes since midnight; 10# because 08 and 09 are no octal numbers
        now_m="$(date -d "@$start" +%H:%M)" || return 0
        now_m=$(( 10#${now_m%:*} * 60 + 10#${now_m#*:} ))
        from_m=$(( 10#${from%:*} * 60 + 10#${from#*:} ))
        end_m=$(( 10#${end%:*} * 60 + 10#${end#*:} ))
        if (( from_m < end_m ? (now_m < from_m || now_m >= end_m) : (now_m < from_m && now_m >= end_m) )); then
            _WD_R="$start"; _WD_OUTSIDE=1; return 0
        fi
    fi
    d="$(date -d "$(date -d "@$start" +%F) $end" +%s 2>/dev/null)" || return 0
    # the same HH:MM or earlier today: the window ends tomorrow
    (( d > start )) || d="$(date -d "$(date -d "@$start" +%F) $end tomorrow" +%s 2>/dev/null)" || return 0
    _WD_R="$d"
}

# _window_closed <deadline>: the window has ended (never without a deadline)
_window_closed() { [[ -n "$1" ]] && (( $(date +%s) >= $1 )); }

# do_run_schedule, run backup for each vmid in BACKUP_ORDER, sequentially.
do_run_schedule() {
    _guest_meta_load   # guest tags/names once for the whole run (lib/policy.sh)
    [[ "${DRY_RUN:-0}" == 1 ]] || _cache_dir_protect   # plaintext dumps: CACHE_DIR closed to local users
    _storagebox_reminder
    local self="${PBO_SELF_BIN:-${SELF_DIR}/pbo}"
    # The guests that live on THIS node: BACKUP_ORDER=auto → all local; an explicit
    # list → the listed vmids that live here (cluster-aware, no-op on one node).
    # With the Proxmox integration on, guests a PVE backup job owns are left to
    # that job (lib/ownership.sh). Loaded here, once: the <(...) below inherit it.
    _pve_jobs_load
    local mode; mode="$(_integration_mode)"
    # first what earlier runs left: offsite copies that failed (any mode) and,
    # with the integration on, spool leftovers of PVE jobs (lib/ingest.sh; a
    # failure is a warning; standalone with nothing recorded runs nothing)
    [[ "${DRY_RUN:-0}" == 1 ]] || _ingest_pending_hook run-schedule
    local ids=(); mapfile -t ids < <(_timer_set)
    local skipped=(); mapfile -t skipped < <(_backup_set_skipped)
    (( ${#skipped[@]} )) && log_info "run-schedule: skipping ${skipped[*]} (Proxmox tag pbo-skip)"
    # guests nothing backs up (lib/cluster.sh _backup_set_uncovered): said in
    # the log and, as a warning, in the run's alert, every night until the
    # list names them or a tag says they are left out on purpose
    local uncovered=(); mapfile -t uncovered < <(_backup_set_uncovered)
    RS_NOT_COVERED="${#uncovered[@]}"   # for the metrics (pbo _pbo_on_exit)
    RS_WARN_TEXT=''
    if (( ${#uncovered[@]} )); then
        log_warn "run-schedule: guest(s) ${uncovered[*]} NOT COVERED: on this node, but not in BACKUP_ORDER, owned by no PVE job and not tagged pbo-skip"
        RS_WARN_TEXT="guest(s) ${uncovered[*]} in no backup (not in BACKUP_ORDER, no PVE job, no pbo-skip tag)"
    fi
    # the backup window: when no guest may start any more (empty: no window)
    _window_deadline_r "${PBO_TEST_WINDOW_START:-$(date +%s)}"
    RS_WINDOW_END="$_WD_R"
    if [[ "${_WD_OUTSIDE:-0}" == 1 ]]; then
        log_warn "run-schedule: started at $(date -d "@$RS_WINDOW_END" '+%Y-%m-%d %H:%M'), outside the backup window ${BACKUP_WINDOW_START}-${BACKUP_WINDOW_END} (BACKUP_WINDOW_START, BACKUP_WINDOW_END): no guest starts"
    elif [[ -n "$RS_WINDOW_END" ]]; then
        log_info "run-schedule: backup window until $(date -d "@$RS_WINDOW_END" '+%Y-%m-%d %H:%M') (BACKUP_WINDOW_END): no guest starts after that"
    fi
    if [[ "$mode" != standalone ]] && _pve_owner_known; then
        local oid
        while read -r oid; do
            [[ -n "$oid" ]] && log_info "run-schedule: skipping $oid (owned by PVE job $(_pve_owner_job "$oid"))"
        done < <(_pve_owned_guests)
        while read -r oid; do
            [[ -n "$oid" ]] && log_warn "run-schedule: guest $oid has no owner: no PVE job that targets pbo selects it (PBO_INTEGRATION=integrated)"
        done < <(_backup_set_unowned)
    fi
    # --dry-run: say what would be backed up and stop. The per-guest `backup --queue`
    # children are separate processes that never saw --dry-run, so running the loop
    # would take REAL backups (and stop stop-mode guests).
    if [[ "${DRY_RUN:-0}" == 1 ]]; then
        log_info "[dry-run] run-schedule would back up: ${ids[*]:-nothing} (mode ${BACKUP_MODE:-stream})"
        [[ "${JSON_OUTPUT:-0}" == 1 ]] && json_result "dry_run" "true" "would_backup" "${ids[*]:-}" "backups_ok:n" 0 "backups_failed:n" 0
        return "$EX_OK"
    fi
    if (( ${#ids[@]} == 0 )); then
        [[ -z "$RS_WARN_TEXT" ]] || notify_warning "run-schedule on $(_local_node): $RS_WARN_TEXT"
        if [[ "$mode" == integrated ]]; then
            log_info "run-schedule: PBO_INTEGRATION=integrated, PVE jobs back up the guests on node '$(_local_node)', nothing to do."
            _catalog_refresh_hook run-schedule
            [[ "${JSON_OUTPUT:-0}" == 1 ]] && json_result "ok" "true" "backups_ok:n" 0 "backups_failed:n" 0 "note" "integrated: PVE jobs back up the guests"
            return "$EX_OK"
        fi
        log_warn "run-schedule: no guests to back up on node '$(_local_node)' (BACKUP_ORDER=${BACKUP_ORDER:-auto}), nothing to do."
        _catalog_refresh_hook run-schedule
        [[ "${JSON_OUTPUT:-0}" == 1 ]] && json_result "ok" "true" "backups_ok:n" 0 "backups_failed:n" 0 "note" "no local guests"
        return "$EX_OK"
    fi

    # BATCH mode: dump all → upload all, the SAME repo. Fallback→stream on space shortage.
    if [[ "${BACKUP_MODE:-stream}" == "batch" ]]; then
        local brc=0; rdo_run_batch "${ids[@]}" || brc=$?
        (( brc == 2 )) || { _catalog_refresh_hook run-schedule; return "$brc"; }   # 2 = didn't fit → continue with stream below
        log_info "run-schedule: batch didn't fit in the cache → running stream (one-by-one) instead"
    fi

    local start okc=0 failc=0; start="$(date +%s)"
    local failed=() first_reason="" id out errs=() deferred=()
    for id in "${ids[@]}"; do
        [[ -n "$id" ]] || continue
        if (( ${#deferred[@]} )) || _window_closed "$RS_WINDOW_END"; then deferred+=("$id"); continue; fi
        log_info "run-schedule: → backup $id"
        # Capture output so a failure carries WHY into the log and the alert,
        # instead of just "$id FAILED" with the reason buried in the job file.
        # the catalogue is refreshed once after the loop, not after each guest.
        # The child sends no alert of its own (PBO_NO_NOTIFY): this run's one
        # alert carries its reason.
        if out="$(PBO_NO_NOTIFY=1 PBO_BACKUP_NO_REFRESH=1 "$self" backup --queue "$id" 2>&1)"; then
            okc=$((okc+1))
            # an error in a backup that worked (a stop-mode guest left down)
            local err; err="$(printf '%s\n' "$out" | grep -m1 '\[ERROR\]' | sed -E 's/^.*\[ERROR\] //' || true)"
            [[ -z "$err" ]] || { errs+=("$err"); log_warn "run-schedule: backup $id OK, but: $err"; }
        else
            failc=$((failc+1)); failed+=("$id")
            local reason; reason="$(printf '%s\n' "$out" | grep -iE '\[ERROR\]|failed|denied|locked' | tail -1 || true)"
            [[ -n "$reason" ]] || reason="$(printf '%s\n' "$out" | tail -1 || true)"
            [[ -n "$first_reason" ]] || first_reason="$id: $reason"
            log_warn "run-schedule: backup $id FAILED (continuing) - ${reason:-see job log}"
        fi
    done
    local dur=$(( $(date +%s) - start ))
    # what the run did not do although it ended well: in the alert, as a
    # warning when nothing failed
    local dtext='' wtext=''
    if (( ${#deferred[@]} )); then
        dtext="${#deferred[@]} deferred by the backup window (BACKUP_WINDOW_END=${BACKUP_WINDOW_END}): ${deferred[*]}"
        log_warn "run-schedule: $dtext; the next run takes them"
    fi
    wtext="$RS_WARN_TEXT"
    [[ -z "$dtext" ]] || wtext="$dtext${wtext:+; $wtext}"

    # the run's one alert (sent when it ends: lib/notify.sh _notify_flush)
    if (( failc > 0 )); then
        notify_failure "run-schedule: ${failc}/$((okc+failc)) failed (${failed[*]}) in ${dur}s. ${first_reason}${errs[0]:+ Also: ${errs[0]}}${wtext:+ Also: $wtext.}"
    elif (( ${#errs[@]} )); then
        notify_failure "run-schedule: ${okc} backups OK in ${dur}s, but: ${errs[*]}${wtext:+ Also: $wtext.}"
    elif [[ -n "$wtext" ]]; then
        notify_warning "run-schedule: ${okc} backups OK in ${dur}s, but: $wtext"
    else
        notify_success "run-schedule: ${okc} backups OK in ${dur}s"
    fi

    if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then
        json_result "$( ((failc==0)) && echo ok || echo partial )" "$( ((failc==0)) && echo true || echo false )" \
            "backups_ok:n" "$okc" "backups_failed:n" "$failc" "duration_s:n" "$dur" "failed_vmids" "${failed[*]:-}" \
            "backups_deferred:n" "${#deferred[@]}" "deferred_vmids" "${deferred[*]:-}"
    else
        log_info "run-schedule: done, ${okc} ok, ${failc} failed, ${#deferred[@]} deferred, ${dur}s"
    fi
    RS_FAILED="$failc"   # for the run_schedule metrics (pbo _pbo_on_exit)
    RS_DEFERRED="${#deferred[@]}"
    # with the Proxmox integration on, the PVE storage view shows the new snapshots
    _catalog_refresh_hook run-schedule
    (( failc == 0 )) || return "$EX_SOFTWARE"
}

# do_status, global lock holder (+ pid liveness) and latest jobs.
# _lock_json <holder-file> <fields> → {state, vmid?, op, pid, since_s} or {state:"free"}
# The holder file is "vmid|op|pid|since" (global) or "op|pid|since" (schedule).
_lock_json() {
    local f="$1" fields="$2" line vmid="" op pid since state
    [[ -f "$f" ]] || { printf '{"state":"free"}'; return 0; }
    line="$(<"$f")"
    if [[ "$fields" == global ]]; then IFS='|' read -r vmid op pid since <<<"$line"
    else IFS='|' read -r op pid since <<<"$line"; fi
    [[ "$pid" =~ ^[0-9]+$ ]] || pid=0; [[ "$since" =~ ^[0-9]+$ ]] || since="$(date +%s)"
    if (( pid > 0 )) && kill -0 "$pid" 2>/dev/null; then state=held; else state=stale; fi
    jq -cn --arg st "$state" --arg vmid "$vmid" --arg op "$op" --argjson pid "$pid" \
        --argjson since "$since" --argjson now "$(date +%s)" \
        '{state:$st, op:$op, pid:$pid, since:($since|todate), held_s:($now - $since)}
         + (if $vmid != "" then {vmid:$vmid} else {} end)'
}

# status --json: locks + the newest job logs (the job model extends this).
_status_json() {
    local jobs; jobs="$(ls -1t "$JOBS_DIR" 2>/dev/null | head -10 || true)"
    local active='' id
    while read -r id; do
        [[ -n "$id" && ! -e "$(_job_dir "$id")/result.json" ]] || continue
        active+="$(_job_json "$id" 2>/dev/null | jq -c 'select(.state | IN("running","queued","starting")) | {id, command, args, state, started_by, created}')"$'\n'
    done < <(find "$(_runs_dir)" -mindepth 1 -maxdepth 1 -type d -regex '.*/[0-9]+' -printf '%f\n' 2>/dev/null | sort -n)
    active="$(printf '%s' "$active" | jq -cs '.')"
    jq -cn --argjson active "$active" --argjson g "$(_lock_json "$GLOBAL_HOLDER_FILE" global)" --argjson s "$(_lock_json "$SCHED_HOLDER_FILE" schedule)" \
        --arg jobs "$jobs" --arg node "$(_local_node)" --arg role "${PBO_ROLE:-host}" --arg integ "$(_integration_mode)" \
        '{status:"ok", ok:true, node:$node, role:$role, integration:$integ, locks:{global:$g, schedule:$s},
          recent_job_logs: ($jobs | split("\n") | map(select(length > 0))), jobs_active: $active}' | json_emit
}

do_status() {
    local holder pid alive="free" hstr
    hstr="$(read_global_holder)"
    if [[ -n "$hstr" ]]; then
        pid="$(sed -n 's/.*pid=\([0-9]\+\).*/\1/p' <<<"$hstr")"
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then alive="active"; else alive="stale (dead pid)"; fi
    fi
    local jobs; jobs="$(ls -1t "$JOBS_DIR" 2>/dev/null | head -5 | paste -sd',' - || true)"

    if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then
        _status_json
    else
        log_info "Global lock: ${hstr:-free} [${alive}]"
        log_info "Latest jobs: ${jobs:-none}"
    fi
}
