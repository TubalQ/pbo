# shellcheck shell=bash
# lib/preflight.sh: checks BEFORE a backup.
#
# Hard requirements (FAIL → abort backup):
#   - the guest exists          (pct/qm config <vmid>)
#   - the ZFS space its volumes' storage has ≥ 1.5 × what they use
#   - the cache directory exists and is writable
#   - the cache directory's filesystem has room for the uncompressed dump
#   - the restic repo responds  (restic cat config)
# Warnings (WARN → continue, but record in meta):
#   - bind mounts (NEVER backed up, silently skipped by vzdump)
#   - volumes with backup=0 (excluded)
#
# All external commands (pct/qm/zfs/restic) go via PATH → mockable in tests.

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

# The `pool` of a zfspool storage in storage.cfg: a ZFS DATASET, which is a
# pool only when it has no '/' (PVE's own default is rpool/data). The storeid
# itself when the storage has none. Volumes are <pool>/<volume>.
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
            pool="$(_pf_pool_for_storeid "$storeid")"   # a dataset (rpool/data), not always a pool
            PF_BACKUP_VOLUMES+=("$pool|$pool/$volume")
        else
            PF_NONZFS_VOLUMES+=("$key=$storeid:$volume(${st:-unknown})")
        fi
    done <<<"$conf"
    return 0
}

# ZFS space: per storage dataset involved (storage.cfg's `pool`, rpool/data on
# a default install), require its available space ≥ PREFLIGHT_POOL_FREE_PCT %
# (150 by default) of the sum of the volumes' used. `zfs get available` on the
# dataset, not `zpool list` (which takes pool names only, and fails on
# rpool/data): it is also what a quota or reservation leaves.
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
        free="$(zfs get -Hpo value available "$pool" 2>/dev/null)" || free=""
        [[ "$free" =~ ^[0-9]+$ ]] || {
            _pf_add_check "zfs_space" "false" "cannot read the available space of dataset $pool"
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
    _mount_missing_r "$CACHE_DIR"
    [[ -z "$MM_R" ]] || PF_WARNINGS+=("CACHE_DIR $CACHE_DIR is below $MM_R, $MM_WHY: the dump would land on the filesystem below it")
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

# _pf_size_bytes <size= value> → bytes (PVE writes 8G, 512M, 1T; a bare
# number is bytes); empty when it is none of these
_pf_size_bytes() {
    local s="$1" n u
    [[ "$s" =~ ^([0-9]+)([KMGT]?)$ ]] || return 0
    n="${BASH_REMATCH[1]}" u="${BASH_REMATCH[2]}"
    case "$u" in
        K) n=$(( n * 1024 )) ;; M) n=$(( n * 1048576 )) ;;
        G) n=$(( n * 1073741824 )) ;; T) n=$(( n * 1099511627776 )) ;;
    esac
    printf '%s' "$n"
}

# _guest_bytes_r <vmid> → GB_EXACT and GB_ROUGH, the estimated size of the
# guest's uncompressed dump in bytes, in two parts. GB_EXACT: what ZFS reports
# as the logical (uncompressed) data of each backed-up volume on a zfspool
# storage (logicalreferenced of <pool>/<volume>, the dataset from storage.cfg's
# pool, not the storeid). GB_ROUGH: the size= of the other volumes (LVM, dir,
# a dataset ZFS cannot tell), an upper bound, since a dump holds the data and
# not the empty part of a disk; 4G per container volume and 8G per VM without
# one. Bind mounts, backup=0, cdrom and cloudinit drives are not in a dump.
GB_EXACT=0 GB_ROUGH=0
_guest_bytes_r() {
    local vmid="$1" gt line key spec volid opts storeid ds v def o os=()
    GB_EXACT=0 GB_ROUGH=0
    gt="$(_guest_type "$vmid")" || gt=lxc
    def=4294967296; [[ "$gt" == qemu ]] && def=8589934592
    while IFS= read -r line; do
        key="${line%%:*}"
        if [[ "$gt" == qemu ]]; then
            [[ "$key" =~ ^(scsi|virtio|sata|ide|efidisk|tpmstate)[0-9]*$ ]] || continue
        else
            [[ "$key" == rootfs || "$key" =~ ^mp[0-9]+$ ]] || continue
        fi
        spec="${line#*: }"; volid="${spec%%,*}"; opts=",${spec#*,},"
        [[ "$gt" == qemu && ( "$opts" == *",media=cdrom,"* || "$volid" == *cloudinit* ) ]] && continue
        [[ "$volid" == /* ]] && continue                       # bind mount, never in the archive
        [[ "$opts" == *",backup=0,"* ]] && continue            # excluded volume
        v=""
        storeid="${volid%%:*}"
        if [[ "$volid" == *:* && "$(_pf_storage_type "$storeid")" == zfspool ]]; then
            ds="$(_pf_pool_for_storeid "$storeid")/${volid#*:}"
            v="$(zfs get -Hpo value logicalreferenced "$ds" 2>/dev/null)" || v=""
        fi
        if [[ "$v" =~ ^[0-9]+$ ]]; then
            GB_EXACT=$(( GB_EXACT + v ))
        else
            v=""; IFS=, read -ra os <<<"${spec#*,}"
            for o in "${os[@]}"; do [[ "$o" == size=* ]] && v="${o#size=}"; done
            v="$(_pf_size_bytes "$v")"
            [[ -n "$v" ]] || { [[ "$gt" == qemu ]] && v=0 || v="$def"; }
            GB_ROUGH=$(( GB_ROUGH + v ))
        fi
    done < <(_g_config "$gt" "$vmid" 2>/dev/null)
    (( GB_EXACT + GB_ROUGH > 0 )) || GB_ROUGH="$def"
    return 0
}

# _guest_bytes <vmid> → the estimate as one number (batch's fit check)
_guest_bytes() { _guest_bytes_r "$1"; printf '%s' $(( GB_EXACT + GB_ROUGH )); }

# Cache space: vzdump writes the dump uncompressed (--compress 0) below
# CACHE_DIR, and a full filesystem there fails the dump after a long time,
# or, with CACHE_DIR on the guests' own pool, takes every guest on it down
# with ENOSPC. The free space of CACHE_DIR's filesystem (plus what an old dump
# of this guest holds, which the backup removes first) must be at least
# PREFLIGHT_CACHE_FREE_PCT % (110 by default; 0 = no check) of the estimate
# (_guest_bytes_r). The part ZFS measured (logicalreferenced, a logical
# size) is a FAIL when it does not fit, but only when CACHE_DIR's filesystem
# stores the dump as written (_pf_fs_compresses false): free space is
# physical, and on a compressing filesystem (a ZFS dataset with compression
# on, Proxmox VE's default on a ZFS root, or btrfs) the dump takes only a
# part of its logical size, so the two numbers are not comparable and not
# fitting is a warning there. The part guessed from disk sizes is an upper
# bound (thin disks, empty space), so not fitting with it is a warning only.
# A backup that ran before this check existed must not stop on a guess.
_pf_check_cache_space() {
    local vmid="$1" pct free p old=0 f sz need_exact need_all
    _cfg_int_r PREFLIGHT_CACHE_FREE_PCT; pct="$_CI_R"
    (( pct > 0 )) || return 0
    p="$CACHE_DIR"; [[ "$p" == /* ]] || p="${PWD%/}/$p"
    while [[ "$p" == /?* && ! -d "$p" ]]; do p="${p%/*}"; [[ -n "$p" ]] || p=/; done
    free="$(df -PB1 "$p" 2>/dev/null | awk 'NR==2{print $4}')"
    if [[ ! "$free" =~ ^[0-9]+$ ]]; then
        PF_WARNINGS+=("cannot read the free space of $CACHE_DIR: the dump's size is not checked")
        return 0
    fi
    for f in "${CACHE_DIR%/}/$vmid"/vzdump-*; do
        [[ -f "$f" && ! -L "$f" ]] || continue
        sz="$(stat -c %s -- "$f" 2>/dev/null)" || sz=0
        old=$(( old + ${sz:-0} ))
    done
    free=$(( free + old ))
    _guest_bytes_r "$vmid"
    need_exact=$(( GB_EXACT * pct / 100 ))
    need_all=$(( (GB_EXACT + GB_ROUGH) * pct / 100 ))
    if (( free < need_exact )) && _pf_fs_compresses "$p"; then
        PF_WARNINGS+=("the dump of vmid $vmid may not fit in $CACHE_DIR ($(_pf_h "$free") free, $(_pf_h "$need_exact") logical with ${pct#0}%; the filesystem compresses, so the dump takes less, not checked further)")
        _pf_add_check "cache_space" "true" "$(_pf_h "$free") free in $CACHE_DIR (compressing filesystem), the dump is $(_pf_h "$GB_EXACT") logical: a warning only"
    elif (( free < need_exact )); then
        _pf_add_check "cache_space" "false" "the uncompressed dump of vmid $vmid needs about $(_pf_h "$GB_EXACT") (ZFS logicalreferenced) + ${pct#0}% = $(_pf_h "$need_exact"), $CACHE_DIR has $(_pf_h "$free") free: free space there, or set PREFLIGHT_CACHE_FREE_PCT (0 = no check)"
    elif (( free < need_all )); then
        PF_WARNINGS+=("the dump of vmid $vmid may not fit in $CACHE_DIR ($(_pf_h "$free") free, up to $(_pf_h "$need_all") with the disks' full size= counted)")
        _pf_add_check "cache_space" "true" "$(_pf_h "$free") free in $CACHE_DIR, the dump is estimated at $(_pf_h "$GB_EXACT")..$(_pf_h $(( GB_EXACT + GB_ROUGH )))"
    else
        _pf_add_check "cache_space" "true" "$(_pf_h "$free") free in $CACHE_DIR, the dump needs about $(_pf_h "$need_all") (with ${pct#0}%)"
    fi
}

# _pf_fs_compresses <existing dir>: the filesystem of <dir> may store a file
# in less than its size: a ZFS dataset whose compression is not off (or
# cannot be read: unsure is compressing, which only turns a FAIL into a
# warning), or btrfs (compression is a mount option or a per-file property).
_pf_fs_compresses() {
    local t ds c
    t="$(stat -f -c %T -- "$1" 2>/dev/null)" || return 1
    case "$t" in
        zfs)
            ds="$(df --output=source -- "$1" 2>/dev/null | awk 'NR==2{print $1}')"
            [[ -n "$ds" ]] || return 0
            c="$(zfs get -Hpo value compression "$ds" 2>/dev/null)" || return 0
            [[ "$c" != off ]] ;;
        btrfs) return 0 ;;
        *) return 1 ;;
    esac
}

# The restic repo responds (cat config = a cheap read that proves reachability
# and the password). In offsite-only mode with offsite disabled, nothing to check.
_pf_check_repo() {
    if [[ "${OFFSITE_ENABLED:-true}" != "true" || -z "${RESTIC_OFFSITE_REPO:-}" ]] \
        && [[ "${LOCAL_REPO:-true}" != "true" ]]; then
        _pf_add_check "restic_repo" "true" "offsite disabled and no local repo, skipping repo check"
        return
    fi
    # the repo the backup writes to (the cache in cached mode): a hard
    # requirement. Offsite in cached mode is a warning only: the backup still
    # goes to the cache, and its copy is recorded and retried (lib/restic.sh
    # _copy_pending_mark), which is better than no backup at all.
    local repo; repo="$(_restic_write_repo)"
    # --no-lock: a reachability check must not fail just because a prune holds the lock.
    if _restic "$repo" --no-lock cat config >/dev/null 2>&1; then
        _pf_add_check "restic_repo" "true" "repo '$repo' reachable"
    else
        _pf_add_check "restic_repo" "false" "repo '$repo' not responding / not initialized"
    fi
    if [[ "${LOCAL_REPO:-true}" == "true" && "${OFFSITE_ENABLED:-true}" == "true" && -n "${RESTIC_OFFSITE_REPO:-}" ]] \
       && ! _restic "$RESTIC_OFFSITE_REPO" --no-lock cat config >/dev/null 2>&1; then
        PF_WARNINGS+=("the offsite repo '$(_mask_url "$RESTIC_OFFSITE_REPO")' does not respond: the backup goes to the cache, and its copy offsite is recorded and retried (the next run-schedule, 'pbo ingest --pending')")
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
        _pf_check_cache_space "$vmid"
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
