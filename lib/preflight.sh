# shellcheck shell=bash
# lib/preflight.sh: checks BEFORE a backup.
#
# Hard requirements (FAIL → abort backup):
#   - the guest exists          (pct/qm config <vmid>)
#   - ZFS pool free ≥ 1.5 × used size of the volumes to be backed up
#   - the cache directory exists and is writable
#   - the restic repo responds  (restic cat config)
# Warnings (WARN → continue, but record in meta):
#   - bind mounts (NEVER backed up, silently skipped by vzdump)
#   - volumes with backup=0 (excluded)
#
# All external commands (pct/qm/zfs/zpool/restic) go via PATH → mockable in tests.

# Global result collectors (reset per run).
PF_CHECKS_JSON=""       # array elements for --json
PF_WARNINGS=()          # human-readable warnings
PF_BINDMOUNTS=()        # "mp1=/srv/host" for meta.json (step 3)
PF_EXCLUDED=()          # "mp0" volumes with backup=0
PF_FAIL=0

_pf_add_check() { # <name> <ok:true|false> <detail>
    local sep=""; [[ -n "$PF_CHECKS_JSON" ]] && sep=","
    PF_CHECKS_JSON+="${sep}{\"name\":\"$(json_escape "$1")\",\"ok\":$2,\"detail\":\"$(json_escape "$3")\"}"
    if [[ "$2" == "true" ]]; then
        log_info "preflight: $1, OK ($3)"
    else
        log_error "preflight: $1, ERROR ($3)"
        PF_FAIL=1
    fi
}

# Storage type for a storeid (zfspool/lvmthin/dir/…) from storage.cfg (PVE_STORAGE_CFG).
_pf_storage_type() {
    awk -v id="$1" '/^[a-z]+:[[:space:]]*[^ ]/{ ty=$1; sub(/:$/,"",ty); if($2==id){print ty; exit} }' \
        "${PVE_STORAGE_CFG:-/etc/pve/storage.cfg}" 2>/dev/null
}

# Build a storeid→pool map from storage.cfg (zfspool type only).
_pf_pool_for_storeid() {
    local want="$1"
    awk -v want="$want" '
        /^zfspool:/ { id=$2; next }
        /^[a-z]+:/  { id="" }          # new block type, reset
        id!="" && $1=="pool" { map[id]=$2 }
        END { print (want in map) ? map[want] : want }
    ' "${PVE_STORAGE_CFG:-/etc/pve/storage.cfg}" 2>/dev/null || printf '%s' "$want"
}

# Parse `pct config <vmid>` → find rootfs + mpN, classify bind-mount/backup=0,
# and collect (pool, dataset) for the volumes that will actually be backed up.
# Fills the global PF_BACKUP_VOLUMES=("pool|dataset" ...).
_pf_parse_volumes() {
    local vmid="$1" conf gtype
    gtype="$(_guest_type "$vmid")" || {
        _pf_add_check "container_exists" "false" "vmid $vmid: not found (neither qm nor pct)"
        return 1
    }
    if ! conf="$(_g_config "$gtype" "$vmid" 2>/dev/null)"; then
        _pf_add_check "container_exists" "false" "vmid $vmid: config read failed"
        return 1
    fi
    _pf_add_check "container_exists" "true" "vmid $vmid exists ($gtype)"

    PF_BACKUP_VOLUMES=()
    local line key val volspec opts
    while IFS= read -r line; do
        key="${line%%:*}"
        if [[ "$gtype" == qemu ]]; then
            [[ "$key" =~ ^(scsi|virtio|sata|ide|efidisk|tpmstate)[0-9]*$ ]] || continue
        else
            [[ "$key" == "rootfs" || "$key" =~ ^mp[0-9]+$ ]] || continue
        fi
        val="${line#*: }"
        volspec="${val%%,*}"        # "storeid:volume" OR "/host/path"
        opts=",${val#*,},"          # wrap with commas for safe matching

        # qemu: cdrom / cloudinit drives are not data disks, skip them.
        if [[ "$gtype" == qemu && ( "$opts" == *",media=cdrom,"* || "$volspec" == *cloudinit* ) ]]; then
            continue
        fi
        # Bind mount (lxc only): volspec is an absolute path, not storeid:volume.
        if [[ "$gtype" != qemu && "$volspec" == /* ]]; then
            PF_WARNINGS+=("$key is a bind mount ($volspec), NEVER backed up by vzdump")
            PF_BINDMOUNTS+=("$key=$volspec")
            continue
        fi
        # Excluded volume (backup=0).
        if [[ "$opts" == *",backup=0,"* ]]; then
            PF_WARNINGS+=("$key ($volspec) has backup=0, excluded from the archive")
            PF_EXCLUDED+=("$key")
            continue
        fi
        # Volume to be backed up: ZFS volumes get a ZFS space check, others (LVM/dir)
        # are skipped (vzdump handles their snapshot space itself).
        local storeid="${volspec%%:*}" volume="${volspec#*:}" pool st
        st="$(_pf_storage_type "$storeid")"
        if [[ "$st" == "zfspool" ]]; then
            pool="$(_pf_pool_for_storeid "$storeid")"
            PF_BACKUP_VOLUMES+=("$pool|$pool/$volume")
        else
            PF_NONZFS_VOLUMES+=("$key=$storeid:$volume(${st:-unknown})")
        fi
    done <<<"$conf"
    return 0
}

# ZFS space: per involved pool, require free ≥ PREFLIGHT_POOL_FREE_PCT % (150 by
# default) of the sum of the volumes' used.
_pf_check_zfs_space() {
    if [[ "${#PF_BACKUP_VOLUMES[@]}" -eq 0 ]]; then
        if [[ "${#PF_NONZFS_VOLUMES[@]}" -gt 0 ]]; then
            _pf_add_check "zfs_space" "true" "no ZFS volumes (${PF_NONZFS_VOLUMES[*]}), ZFS space check skipped"
        else
            _pf_add_check "zfs_space" "false" "no backable volumes found"
        fi
        return 0
    fi
    # Sum used per pool.
    declare -A used_by_pool=()
    local entry pool ds u
    for entry in "${PF_BACKUP_VOLUMES[@]}"; do
        pool="${entry%%|*}"; ds="${entry#*|}"
        u="$(zfs list -Hpo used "$ds" 2>/dev/null)" || u=""
        [[ "$u" =~ ^[0-9]+$ ]] || {
            _pf_add_check "zfs_space" "false" "cannot read 'used' for dataset $ds"
            return 1
        }
        used_by_pool[$pool]=$(( ${used_by_pool[$pool]:-0} + u ))
    done
    # Check each pool.
    local free need ok_all=1 detail="" pct
    _cfg_int_r PREFLIGHT_POOL_FREE_PCT; pct="$_CI_R"
    for pool in "${!used_by_pool[@]}"; do
        free="$(zpool list -Hpo free "$pool" 2>/dev/null)" || free=""
        [[ "$free" =~ ^[0-9]+$ ]] || {
            _pf_add_check "zfs_space" "false" "cannot read free for pool $pool"
            return 1
        }
        need=$(( used_by_pool[$pool] * pct / 100 ))
        detail+="${pool}: free=$(_pf_h "$free") need=$(_pf_h "$need"); "
        (( free >= need )) || ok_all=0
    done
    _pf_add_check "zfs_space" "$( ((ok_all)) && echo true || echo false )" "${detail%%; }"
}

# Cache directory: exists and is writable. A check makes nothing (0.7): a
# backup made a missing CACHE_DIR before it ran this (_cache_dir_ensure), so
# one that is still missing here passes only when the backup could make it
# (`pbo preflight` alone, a dry run): its nearest existing parent is writable.
_pf_check_cache() {
    local free p
    if [[ -d "$CACHE_DIR" && -w "$CACHE_DIR" ]]; then
        free="$(df -PB1 "$CACHE_DIR" 2>/dev/null | awk 'NR==2{print $4}')"
        _pf_add_check "cache_writable" "true" "$CACHE_DIR writable (free $(_pf_h "${free:-0}"))"
        return 0
    fi
    # (a relative path, which the dir type takes, from the working directory)
    p="$CACHE_DIR"; [[ "$p" == /* ]] || p="${PWD%/}/$p"
    while [[ "$p" == /?* && ! -e "$p" && ! -L "$p" ]]; do p="${p%/*}"; [[ -n "$p" ]] || p=/; done
    if [[ ! -e "$CACHE_DIR" && "$p" == /* && -d "$p" && -w "$p" ]]; then
        free="$(df -PB1 "$p" 2>/dev/null | awk 'NR==2{print $4}')"
        _pf_add_check "cache_writable" "true" "$CACHE_DIR does not exist yet: the backup creates it (free $(_pf_h "${free:-0}") on $p)"
    else
        _pf_add_check "cache_writable" "false" "$CACHE_DIR missing or not writable"
    fi
}

# The restic repo responds (cat config = a cheap read that proves reachability
# and the password). In offsite-only mode with offsite disabled, nothing to check.
_pf_check_repo() {
    if [[ "${OFFSITE_ENABLED:-true}" != "true" || -z "${RESTIC_OFFSITE_REPO:-}" ]] \
        && [[ "${LOCAL_REPO:-true}" != "true" ]]; then
        _pf_add_check "restic_repo" "true" "offsite disabled and no local repo, skipping repo check"
        return
    fi
    local repo; repo="$(_restic_read_repo)"
    # --no-lock: a reachability check must not fail just because a prune holds the lock.
    if _restic "$repo" --no-lock cat config >/dev/null 2>&1; then
        _pf_add_check "restic_repo" "true" "repo '$repo' reachable"
    else
        _pf_add_check "restic_repo" "false" "repo '$repo' not responding / not initialized"
    fi
}

# Bytes → human-readable (GiB/MiB), integer math.
_pf_h() {
    local b="${1:-0}"
    if   (( b >= 1073741824 )); then printf '%d.%02dG' $(( b/1073741824 )) $(( (b%1073741824)*100/1073741824 ))
    elif (( b >= 1048576 ));    then printf '%dM' $(( b/1048576 ))
    else printf '%dB' "$b"; fi
}

# Main entry: run_preflight <vmid> → 0 if all hard requirements ok, else EX_UNAVAILABLE.
run_preflight() {
    local vmid="$1"
    PF_CHECKS_JSON=""; PF_WARNINGS=(); PF_BINDMOUNTS=(); PF_EXCLUDED=(); PF_FAIL=0
    PF_BACKUP_VOLUMES=(); PF_NONZFS_VOLUMES=()

    if _pf_parse_volumes "$vmid"; then
        _pf_check_zfs_space
    fi
    _pf_check_cache
    _pf_check_repo

    # Warnings are logged (and included in meta in step 3).
    local w
    for w in "${PF_WARNINGS[@]:-}"; do [[ -n "$w" ]] && log_warn "preflight: $w"; done

    (( PF_FAIL == 0 )) && return "$EX_OK" || return "$EX_UNAVAILABLE"
}

# Emit the preflight result as JSON (for the GUI and --json).
emit_preflight_json() {
    local vmid="$1" rc="$2"
    local warns="" b sep=""
    for b in "${PF_WARNINGS[@]:-}"; do
        [[ -n "$b" ]] || continue
        warns+="${sep}\"$(json_escape "$b")\""; sep=","
    done
    printf '{"status":"%s","ok":%s,"vmid":"%s","checks":[%s],"warnings":[%s]}\n' \
        "$( ((rc==0)) && echo ready || echo not_ready )" \
        "$( ((rc==0)) && echo true || echo false )" \
        "$(json_escape "$vmid")" "$PF_CHECKS_JSON" "$warns" | json_emit
}
