# shellcheck shell=bash
# lib/backup.sh: shared backup plumbing.
#   - run_stream: real-time, timestamped streaming of a subprocess to the log
#     and job file. Without it a long vzdump/restic looks hung and someone kills
#     it mid-run.
#   - vzdump mode helpers: fuse containers deadlock --mode snapshot, so they are
#     forced to --mode stop (short downtime instead of a frozen service).
#
# The backup flow itself is rdo_backup in lib/restic.sh.

# ---------------------------------------------------------------------------
# run_stream <jobfile> <label> -- <command...>
# Streams line by line, prefixed with ISO time and seconds since start, to
# stderr (so a human sees progress), the job file and the log file. Returns
# the child's exit code (not the pipeline's).
# ---------------------------------------------------------------------------
run_stream() {
    local jobfile="$1" label="$2"; shift 2
    [[ "${1:-}" == "--" ]] && shift
    local start now elapsed line rc rcfile
    start="$(date +%s)"
    rcfile="$(mktemp)"
    log_info "→ $label: $*"
    # Run the command in a subshell, merge stderr→stdout, save rc in rcfile.
    # The child gets no lock fds: a long-lived process it starts (qemu from
    # restore --start, a guest restarted by vzdump in stop mode) must not keep
    # pbo's locks held after pbo exits.
    # The reader ignores SIGTERM and drains until the writer closes the pipe:
    # a stopped unit (job cancel, systemctl stop, a time limit) sends SIGTERM
    # to every process at once, and vzdump's stop-mode cleanup (which starts
    # the guest again) still writes to this pipe after it. A reader that died
    # there would hand vzdump a broken pipe, which it treats as an interrupt,
    # and the guest could stay down. EOF still ends the reader, and the unit's
    # TimeoutStopSec (SIGKILL) bounds it.
    ( _close_lock_fds; "$@" 2>&1; echo $? > "$rcfile" ) | { trap '' TERM; while IFS= read -r line; do
        now="$(date +%s)"; elapsed=$(( now - start ))
        # to the job log and to stderr (the terminal or the journal)
        printf '%s [+%5ds] %s\n' "$(date --iso-8601=seconds)" "$elapsed" "$line" | tee -a "$jobfile" >&2
        [[ -n "${LOG_FILE:-}" ]] && printf '%s [%s] %s\n' "$(date --iso-8601=seconds)" "$label" "$line" >> "$LOG_FILE"
    done; }
    rc="$(<"$rcfile")"; rm -f "$rcfile"
    local dur=$(( $(date +%s) - start ))   # the command's OWN time (not $SECONDS = the whole process)
    log_info "← $label: done (rc=$rc, ${dur}s)"
    return "${rc:-1}"
}

# ---------------------------------------------------------------------------
# vzdump mode helpers.
# ---------------------------------------------------------------------------
# A CT with fuse=1 (podman/fuse-overlayfs) DEADLOCKS vzdump --mode snapshot AND
# suspend (the fuse mount hangs in fsfreeze/rsync-final). Must run --mode stop.
_ct_is_fuse() { pct config "$1" 2>/dev/null | grep -qE '^features:.*fuse=1'; }
_in_csv() { local n="$1" l=",${2// /},"; [[ "$l" == *",$n,"* ]]; }

# Effective vzdump mode for a vmid: stop if fuse OR in VZDUMP_STOP_VMIDS.
_effective_mode() {
    local vmid="$1"
    if _ct_is_fuse "$vmid"; then
        printf 'stop'; return
    fi
    if _in_csv "$vmid" "${VZDUMP_STOP_VMIDS:-}"; then
        printf 'stop'; return
    fi
    if _guest_force_stop "$vmid"; then   # Proxmox tag pbo-stop (lib/policy.sh)
        printf 'stop'; return
    fi
    printf '%s' "$VZDUMP_MODE"
}

# ---------------------------------------------------------------------------
# The chained vzdump hook (VZDUMP_CHAIN_HOOK). vzdump runs one hook script,
# and with the Proxmox integration that is pbo's (lib/vzdump-hook): an
# operator's own hook (one that quiesces a database before the snapshot, say)
# runs as the next link of it instead. pbo's hook runs it first in every
# phase of every backup on this node: PVE jobs to any storage (the hook line
# in vzdump.conf names pbo's hook for all of them) and pbo's own vzdump runs
# (lib/restic.sh passes --script, so standalone too). It gets the phase
# arguments and the environment vzdump gives a hookscript (STOREID, DUMPDIR,
# VMTYPE, HOSTNAME, TARGET, LOGFILE where vzdump sets them) plus PATH, and
# nothing of pbo's own. Its exit status is pbo's hook's: vzdump fails the
# guest (guest phases) or the job (job phases) as it would for its own hook
# (lib/ingest.sh rdo_vzdump_hook).
# It runs as root in every backup, so it is a PATH, never a command line, and
# it must be as safe as anything root runs: a regular executable file owned by
# root (or by the user pbo runs as), not writable by group or others, in
# directories (every one up to /, through the symlinks it is reached by) owned
# by root (or that user) and not writable by group or others. Anything else
# is refused, with the reason, in every phase: the backups fail rather than
# run without the hook or run a file someone else could change. Never pbo's
# own hook (that would call itself).

# _chain_hook_dir_ok <dir> → 0 when <dir> is owned by root (or EUID) and not
# writable by group or others; CHK_WHY otherwise
_chain_hook_dir_ok() {
    local st u m
    st="$(stat -L -c '%u %a' -- "$1" 2>/dev/null)" || { CHK_WHY="cannot stat the directory $1"; return 1; }
    u="${st%% *}"; m="${st#* }"
    if [[ "$u" != 0 && "$u" != "$EUID" ]]; then CHK_WHY="the directory $1 is owned by uid $u, not by root"; return 1; fi
    if (( 8#$m & 8#022 )); then CHK_WHY="the directory $1 is writable by group or others (mode $m)"; return 1; fi
    return 0
}

# _chain_hook_dirs_ok <path>: every directory above <path> passes
# _chain_hook_dir_ok, up to / (or, in the test suites, the directory
# PBO_PERMS_PARENTS_TOP names: the checkout sits below a world-writable
# temporary directory there)
_chain_hook_dirs_ok() {
    local d="$1" top="${PBO_PERMS_PARENTS_TOP:-}"
    top="${top%/}"
    while :; do
        d="${d%/*}"; [[ -n "$d" ]] || d=/
        [[ -n "$top" && "$d/" != "$top"/* && "$d" != "$top" ]] && return 0
        _chain_hook_dir_ok "$d" || return 1
        [[ "$d" != / ]] || return 0
    done
}

# _chain_hook_check <path> → 0 when pbo may run it; CHK_WHY says why not.
# CHK_REAL is the resolved file that was checked: run that, not <path>, so a
# link in the middle of a chain (whose directory nobody checked) cannot be
# swapped between the check and the run
_chain_hook_check() {
    local p="$1" real st u m
    CHK_WHY='' CHK_REAL=''
    if [[ ! "$p" =~ ^/[^[:space:]]+$ ]]; then
        CHK_WHY="'$p' is not an absolute path (VZDUMP_CHAIN_HOOK takes the path of one program, never a command line)"; return 1
    fi
    if declare -F _integ_is_our_hook >/dev/null && _integ_is_our_hook "$p"; then
        CHK_WHY="$p is pbo's own vzdump hook (it would run itself)"; return 1
    fi
    real="$(readlink -e -- "$p" 2>/dev/null)" || { CHK_WHY="$p does not exist"; return 1; }
    [[ -f "$real" ]] || { CHK_WHY="$p is not a regular file"; return 1; }
    [[ -x "$real" ]] || { CHK_WHY="$p is not executable"; return 1; }
    st="$(stat -c '%u %a' -- "$real" 2>/dev/null)" || { CHK_WHY="cannot stat $p"; return 1; }
    u="${st%% *}"; m="${st#* }"
    if [[ "$u" != 0 && "$u" != "$EUID" ]]; then CHK_WHY="$p is owned by uid $u, not by root"; return 1; fi
    if (( 8#$m & 8#022 )); then CHK_WHY="$p is writable by group or others (mode $m)"; return 1; fi
    _chain_hook_dirs_ok "$p" || return 1
    [[ "$real" == "$p" ]] || _chain_hook_dirs_ok "$real" || return 1
    CHK_REAL="$real"
    return 0
}

# _chain_hook_script_r → VZS_R: the vzdump arguments of pbo's own runs:
# --script <pbo's hook> when VZDUMP_CHAIN_HOOK is set (so the chained hook
# runs for them too, in any mode), else none (vzdump.conf's script: as
# before). Returns 1, CHK_WHY set, when the chained hook is refused: the
# caller fails the guest before vzdump stops or snapshots it.
_chain_hook_script_r() {
    VZS_R=()
    [[ -n "${VZDUMP_CHAIN_HOOK:-}" ]] || return 0
    _chain_hook_check "$VZDUMP_CHAIN_HOOK" || return 1
    local h; h="$(_integ_hook_path)"
    [[ -x "$h" ]] || { CHK_WHY="pbo's vzdump hook $h, which runs it, is missing or not executable"; return 1; }
    VZS_R=(--script "$h")
}
