# shellcheck shell=bash
# lib/host.sh: back up the Proxmox HOST itself (config + rebuild metadata), not a
# guest. Manual only (`pbo backup-host` / menu), never part of run-schedule.
#
# It reuses the restic engine's plumbing: same repo, same cache→offsite copy, same
# prune retention. A host snapshot is tagged like a guest but with a synthetic
# vmid ("host-<node>") and type=host, so it shows up in list/status/menu and is
# pruned automatically, while restore branches on type=host to a FILE restore
# (never pct/qmrestore — you don't blindly overwrite /etc/pve on a live host).
#
# SECURITY: SSH keys and the restic DR key are excluded (HOST_BACKUP_EXCLUDES).
# The host must keep its own offline copy of those; they are NOT in this backup.

# _host_id → the synthetic vmid tag for this node's host snapshots.
_host_id() { printf 'host-%s' "$(_local_node)"; }

# _host_collect_meta <dir>: dump rebuild-relevant state that is not a file
# (versions, package list, storage/network layout). Best-effort; never fails the
# backup. Each command's output (or its error) is captured so the file exists.
_host_collect_meta() {
    local d="$1"; mkdir -p "$d"
    { pveversion -v 2>&1; }                                            > "$d/pveversion.txt"      || true
    { apt-mark showmanual 2>&1; }                                      > "$d/packages-manual.txt" || true
    { dpkg --get-selections 2>&1; }                                   > "$d/dpkg-selections.txt" || true
    { lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT 2>&1; echo
      pvs 2>&1; vgs 2>&1; lvs 2>&1; echo
      zpool status 2>&1; zfs list 2>&1; }                             > "$d/storage.txt"         || true
    { ip -o addr 2>&1; echo; ip route 2>&1; }                        > "$d/network.txt"         || true
    { pvesh get /cluster/resources --output-format json 2>/dev/null; } > "$d/cluster-resources.json" || true
    printf 'pbo host backup metadata\nnode: %s\ncollected: %s\n' \
        "$(_local_node)" "$(date --iso-8601=seconds)"                 > "$d/README.txt"
}

# rdo_backup_host: restic backup of HOST_BACKUP_PATHS + collected metadata,
# tagged vmid=host-<node>,type=host. Same cache→offsite copy as guest backups.
rdo_backup_host() {
    local node; node="$(_local_node)"
    local id; id="$(_host_id)"
    local ts; ts="$(date +%Y_%m_%d-%H_%M_%S)"
    local stage="${CACHE_DIR}/${id}/meta"
    local jobfile; jobfile="${JOBS_DIR}/backup-${id}-$(date +%Y%m%d-%H%M%S).log"

    if [[ "${DRY_RUN:-0}" == 1 ]]; then
        log_info "[dry-run] host backup of node $node (paths: ${HOST_BACKUP_PATHS})"
        [[ "${JSON_OUTPUT:-0}" == 1 ]] && json_result "dry_run" "true" "vmid" "$id" "type" "host" "engine" "restic"
        return "$EX_OK"
    fi

    # Say it every run: this backup does NOT contain the keys needed to log in.
    log_warn "host backup: private key material is excluded (HOST_BACKUP_EXCLUDES: DR key, rest password, an old pbo-web key, /etc/pve/priv, node TLS keys, SSH keys, *.key): keep your own offline copy, they will NOT be in this backup."

    # the repo must be there: a backup never creates one (lib/restic.sh _restic_require)
    _restic_require backup-host
    _restic_stale_unlock "$(_restic_write_repo)"
    [[ "${LOCAL_REPO:-true}" == "true" && -n "${RESTIC_OFFSITE_REPO:-}" ]] && _restic_stale_unlock "$RESTIC_OFFSITE_REPO"

    rm -rf "$stage"; mkdir -p "$stage" "$JOBS_DIR"
    log_info "host backup $node: collecting rebuild metadata → $stage"
    _host_collect_meta "$stage"

    # Split the space-separated lists without glob expansion (read -ra), then keep
    # only paths that exist (a missing source makes restic exit 3/warn).
    local allpaths=() paths=() p
    read -ra allpaths <<<"$HOST_BACKUP_PATHS"
    for p in "${allpaths[@]}"; do [[ -e "$p" ]] && paths+=("$p"); done
    paths+=("$stage")
    local expat=() excludes=() e
    read -ra expat <<<"$HOST_BACKUP_EXCLUDES"
    # the password files this host uses, whatever HOST_BACKUP_EXCLUDES says: a
    # list written out literally (the generated example does, 0.6) must not let
    # the DR key into the repo it protects after RESTIC_PASSWORD_FILE moves
    expat+=("${RESTIC_PASSWORD_FILE:-}" "${RESTIC_REST_PASSWORD_FILE:-}")
    for e in "${expat[@]}"; do [[ -n "$e" ]] && excludes+=(--exclude "$e"); done

    local wrepo; wrepo="$(_restic_write_repo)"
    # the host's name is its node name, recorded like a guest's (lib/guest.sh)
    _guest_name_tag "$node"
    local ntag=(); [[ -n "$GNT_TAG" ]] && ntag=(--tag "$GNT_TAG")
    log_info "host backup $node: restic backup → $wrepo (tags vmid=$id,type=host,ts=$ts${GNT_TAG:+,$GNT_TAG})"
    local rc=0
    run_stream "$jobfile" "restic-host[$node]" -- \
        _restic_w "$wrepo" backup "${excludes[@]}" \
            --tag "vmid=$id" --tag "ts=$ts" --tag "type=host" "${ntag[@]+"${ntag[@]}"}" --host "$node" \
            "${paths[@]}" || rc=$?
    # exit 3 (some files could not be read) is a warning here, unlike a guest
    # dump's (lib/restic.sh _upload_dumpdir): the host's files are independent,
    # and the snapshot keeps every one that was read
    if (( rc == 3 )); then
        log_warn "host backup $node: some files could not be read (restic warning), snapshot still created"
    elif (( rc != 0 )); then
        # the die is the alert (log_error alerts): one per failed run
        _restic_lock_die "$jobfile" "host backup on $node"
        die "$EX_SOFTWARE" "host backup FAILED on $node (see $jobfile)"
    fi

    # cached mode: the copy offsite; one that fails is recorded for the retry
    # (`ingest --pending`, the next run-schedule), as for a guest
    UD_LOCK='' UD_MSG=''
    if ! _upload_copy "$id" "$ts" "$jobfile" "host backup"; then
        rm -rf "$stage"
        _copy_pending_mark "$id" "$ts"
        [[ -n "$UD_LOCK" ]] && die "$EX_TEMPFAIL" "restic copy → offsite for host $node failed: repo locked ($UD_LOCK); ts=$ts is in the cache, the next run-schedule or 'pbo ingest --pending' copies it (see $jobfile)"
        die "$EX_UNAVAILABLE" "restic copy → offsite failed for host $node${UD_MSG:+: $UD_MSG}; ts=$ts is in the cache, the next run-schedule or 'pbo ingest --pending' copies it (see $jobfile)"
    fi

    rm -rf "$stage"
    if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then
        json_result "uploaded" "true" "vmid" "$id" "ts" "$ts" "type" "host" "engine" "restic" "job" "$jobfile"
    else
        log_info "host backup $node: DONE (restic), ts=$ts"
    fi
    notify_success "host backup OK on $node (ts=$ts)"
    return "$EX_OK"
}

# rdo_restore_host <node|host-id> <ts> <target-dir> [path]
# Extracts the snapshot's files to <target-dir> (optionally a single <path>). It
# never writes to live host paths; you review and copy back by hand.
rdo_restore_host() {
    local who="$1" ts="$2" target="$3" path="${4:-}"
    local id="$who"; [[ "$id" == host-* ]] || id="host-$who"
    command -v jq >/dev/null 2>&1 || die "$EX_UNAVAILABLE" "jq required for restore-host"

    # the snapshot, from the tiers in turn (lib/restic.sh _restic_restore_tiers):
    # a repo that does not open (69) is told apart from no such snapshot (65),
    # with restic's own error. Looked up first: nothing is created for a
    # snapshot that is not there.
    _restic_restore_tiers "$id" "$ts" "" || die "$RX_EXIT" "restore-host: $RX_WHY"
    if [[ "${DRY_RUN:-0}" == 1 ]]; then
        log_info "[dry-run] restic restore ${RX_ID:0:8} ($RX_TIER tier) → $target ${path:+(include $path)}"
        [[ "${JSON_OUTPUT:-0}" == 1 ]] && json_result "dry_run" "true" "vmid" "$id" "target" "$target" "tier" "$RX_TIER"
        return "$EX_OK"
    fi

    # never into live system paths: the target must be a new or empty directory
    local real; real="$(realpath -m -- "$target" 2>/dev/null)" || real="$target"
    case "$real" in
        /|/etc|/etc/*|/usr|/usr/*|/boot|/boot/*|/bin|/sbin|/lib|/lib64|/root|/var/lib|/var/lib/pve*|/proc*|/sys*|/dev*)
            die "$EX_USAGE" "restore-host: refusing to extract into $real (a system path); use an empty directory such as /var/tmp/host-restore" ;;
    esac
    if [[ -e "$real" ]]; then
        [[ -d "$real" && -z "$(ls -A -- "$real" 2>/dev/null)" ]] || die "$EX_USAGE" "restore-host: $real exists and is not an empty directory"
    fi
    mkdir -p "$real"; target="$real"
    local args=()
    [[ -n "$path" ]] && args+=(--include "$path")
    _restic_restore_tiers "$id" "$ts" "$target" "${args[@]+"${args[@]}"}" || die "$RX_EXIT" "restore-host of $id ($ts) failed: $RX_WHY"

    log_warn "restore-host: files extracted to $target — review and copy back BY HAND (e.g. /etc/pve); nothing was written to live system paths."
    if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then
        json_result "restored" "true" "vmid" "$id" "ts" "$ts" "target" "$target" "type" "host" "engine" "restic" "tier" "$RX_TIER"
    else
        log_info "restore-host: DONE → $target"
    fi
    return "$EX_OK"
}
