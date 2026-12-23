# shellcheck shell=bash
# lib/common.sh: shared helper functions: config, logging, JSON, notify stub.
# Sourced by the main script. Must never be run standalone.
#
# Conventions:
#   - Comments in English, code and variable names in English.
#   - Every value that can fail returns a meaningful exit code (sysexits).
#   - No secrets in logs or error messages.

# ---------------------------------------------------------------------------
# Exit codes (subset of sysexits.h), consistent across the whole tool.
# ---------------------------------------------------------------------------
readonly EX_OK=0
readonly EX_USAGE=64        # incorrect argument usage
readonly EX_DATAERR=65      # bad input data (corrupt archive, config)
readonly EX_UNAVAILABLE=69  # a service/resource is missing (repo unreachable)
readonly EX_SOFTWARE=70     # internal error
readonly EX_TEMPFAIL=75     # temporary failure, lock busy, queue full
readonly EX_CANTCREAT=73    # cannot create/open file (lock file, holder)
readonly EX_CONFIG=78       # configuration error

# ---------------------------------------------------------------------------
# Default values: the schema's (lib/config_schema.sh), for every key the config
# and the environment left unset or empty; then the paths pbo derives itself.
# ---------------------------------------------------------------------------
# set_defaults: every schema key that is unset or empty gets its default, in
# table order (a derived default such as ${CACHE_DIR}/repo sees the keys before
# it; @fn defaults are computed). The same rule as the `: "${...:=default}"`
# lines of the 0.5 set_defaults (tests/config.sh compares with a frozen copy).
# It runs on every pbo start: only the core of the schema is loaded
# (_cs_core: the keys and their raw defaults), a ${REF} is expanded here from
# the value just assigned, and nothing forks.
set_defaults() {
    _cs_ensure core
    local _sd_i _sd_k _sd_d _sd_out _sd_ref
    for _sd_i in "${!CS_ORDER[@]}"; do
        _sd_k="${CS_ORDER[_sd_i]}"
        [[ -z "${!_sd_k-}" ]] || continue
        _sd_d="${_CS_DEFV[_sd_i]}"
        if [[ "$_sd_d" == @fn ]]; then "_cfgdef_$_sd_k"; _sd_d="$_CS_R"
        elif [[ "$_sd_d" == *'${'*'}'* ]]; then
            # ${REF}: an earlier key, assigned above (as _cs_default_r expands it)
            _sd_out=''
            while [[ "$_sd_d" == *'${'*'}'* ]]; do
                _sd_out+="${_sd_d%%\$\{*}"; _sd_d="${_sd_d#*\$\{}"
                _sd_ref="${_sd_d%%\}*}"; _sd_d="${_sd_d#*\}}"
                [[ -z "${CS_FLAGS[$_sd_ref]+x}" ]] || _sd_out+="${!_sd_ref-}"
            done
            _sd_d="$_sd_out$_sd_d"
        fi
        printf -v "$_sd_k" '%s' "$_sd_d"
    done
    # Derived paths: not config keys, always below the directories they follow.
    LOG_FILE="${LOG_DIR}/pbo.log"
    AUDIT_FILE="${LOG_DIR}/audit.log"
    GLOBAL_LOCK_FILE="${LOCK_DIR}/pbo.global"
    GLOBAL_HOLDER_FILE="${STATE_DIR}/global.holder"
    SCHED_LOCK_FILE="${LOCK_DIR}/pbo.schedule"
    SCHED_HOLDER_FILE="${STATE_DIR}/schedule.holder"
    JOBS_DIR="${STATE_DIR}/jobs"
}

# ---------------------------------------------------------------------------
# Config loading (0.6 M3, ADR 0009 "Loading"). The files are READ with the
# strict reader (lib/config_parse.sh), never run as code, and only schema keys
# become shell variables. The owner and mode rules stay: exec keys still name
# programs root runs. Keep the file 0600: it can hold an ntfy topic and the
# SFTP command.
# ---------------------------------------------------------------------------
# _config_file_check <file>: 0 when pbo may read it, 1 when it does not exist, 2
# when pbo must refuse it (_CFC_MSG says why): group- or world-WRITABLE (it
# decides what root runs; readable by others is no reason to refuse), or owned
# by anyone but root or the user pbo runs as (the janitor user on a janitor;
# /etc/pve files belong to root via pmxcfs).
_config_file_check() {
    local cfg="$1" st perms owner grp oth
    _CFC_MSG='' _CFC_ID=''
    [[ -f "$cfg" ]] || return 1
    # one stat for all three: this runs on every pbo start (the file's device
    # and inode, _CFC_ID, tell a process later whether the writer replaced it)
    st="$(stat -c '%a %u %d:%i' -- "$cfg" 2>/dev/null)" || { _CFC_MSG="cannot stat the config: $cfg"; return 2; }
    perms="${st%% *}"; owner="${st#* }"; _CFC_ID="${owner#* }"; owner="${owner%% *}"
    grp="${perms: -2:1}" oth="${perms: -1:1}"
    if (( (grp & 2) || (oth & 2) )); then
        _CFC_MSG="REFUSING to read a group-/world-writable config ($perms): $cfg"; return 2
    fi
    # EUID: what `id -u` prints, without the fork
    if [[ "$owner" != 0 && "$owner" != "$EUID" ]]; then
        _CFC_MSG="REFUSING to read a config owned by uid $owner: $cfg"; return 2
    fi
    return 0
}

# _cfg_parse_ensure: the strict reader (lib/config_parse.sh) and the schema
# loaded; ./pbo sources both, a caller that sourced only this file gets them here.
_cfg_parse_ensure() {
    _cs_ensure core
    if ! declare -F _cfg_parse_file >/dev/null; then
        local d="${SELF_DIR:-}"; [[ -n "$d" ]] && d+=/lib || d="$(dirname -- "${BASH_SOURCE[0]}")"
        # shellcheck source=lib/config_parse.sh
        source "$d/config_parse.sh"
    fi
}

# _cfg_apply: what the reader accepted becomes shell variables. Schema keys
# only: an unknown key is never assigned, so a PATH, IFS, BASH_ENV or one of
# pbo's own (readonly) names in the file changes nothing. printf -v, as an
# assignment in a sourced file did: a key the environment exported stays
# exported with the file's value. The proxy variables the config exports
# (CFG_EXPORT) are exported to the programs pbo runs.
_cfg_apply() {
    local _ca_k
    for _ca_k in "${!CFG_VAL[@]}"; do
        [[ -n "${CS_FLAGS[$_ca_k]+x}" ]] || continue
        printf -v "$_ca_k" '%s' "${CFG_VAL[$_ca_k]}"
    done
    for _ca_k in "${!CFG_EXPORT[@]}"; do export "$_ca_k=${CFG_EXPORT[$_ca_k]}"; done
}

# _cfg_key_source KEY → config | shared | env | default: where KEY's value
# comes from, as `pbo config list` names it (the reader's CFG_SRC, the
# environment snapshot CFG_ENV; a caller without load_config: default).
_cfg_key_source() {
    local s=''
    declare -p CFG_SRC >/dev/null 2>&1 && s="${CFG_SRC[$1]-}"
    if [[ -n "$s" ]]; then if [[ "${s%%:*}" == shared ]]; then printf shared; else printf config; fi
    elif declare -p CFG_ENV >/dev/null 2>&1 && [[ -n "${CFG_ENV[$1]:-}" ]]; then printf env
    else printf default; fi
}

# _config_refuse: the config has lines the reader refuses. pbo stops (78)
# rather than run on the rest: a lost line would silently fall back to a
# default (another repo, another retention). The first three errors, the way
# to see them all, and for a file bash accepts the hint that 0.6 no longer
# runs it as code. stderr only: the logs are not set up yet.
_config_refuse() {
    local e n=0 f
    printf 'pbo: the config has %d line(s) pbo cannot read:\n' "${#CFG_ERRORS[@]}" >&2
    for e in "${CFG_ERRORS[@]}"; do
        (( n++ < 3 )) || break
        printf '  %s\n' "$(_mask_url "$e")" >&2
    done
    printf "pbo: run 'pbo config check' for all of them\n" >&2
    for f in "${PBO_CONFIG_FILES[@]}"; do
        [[ " ${CFG_ERRORS[*]}" == *" $f:"* ]] || continue
        "${BASH:-bash}" -n -- "$f" 2>/dev/null || continue
        printf 'pbo: %s is valid bash, but pbo 0.6 no longer runs the config as code; see the 0.6.0 migration notes in CHANGELOG.md\n' "$f" >&2
    done
    exit "$EX_CONFIG"
}

# _cfg_test_log: test hook (tests/all.sh sets PBO_TEST_CONFIG_LOG). Every file a
# test run loads is logged with the reader's verdict and, for a file it accepts,
# the keys bash reads differently (_cfg_compare_bash), so the whole suite proves
# the reader agrees with bash on every config the tests write. A file the
# reader refuses is not compared: it may hold code a test proves pbo never runs.
# Values are not logged.
_cfg_test_log() {
    local f e k
    declare -ga CFG_DIFF=()
    (( ${#CFG_ERRORS[@]} )) || _cfg_compare_bash
    {
        for f in "${PBO_CONFIG_FILES[@]}"; do printf 'FILE\t%s\n' "$f"; done
        for e in "${CFG_ERRORS[@]}"; do printf 'ERROR\t%s\n' "$e"; done
        for k in "${CFG_DIFF[@]}"; do printf 'DIFF\t%s\t%s\n' "${CFG_SRC[$k]#*:}" "$k"; done
    } >> "$PBO_TEST_CONFIG_LOG" 2>/dev/null || true
}

# _cfg_test_log_files: test hook, after set_defaults: where this load resolved
# the files that hold secrets (their paths, never their content), so tests/all.sh
# can prove that no suite reads or fixes the machine's own files.
_cfg_test_log_files() {
    local k p
    for k in RESTIC_ENV_FILE RESTIC_PASSWORD_FILE RESTIC_REST_PASSWORD_FILE NTFY_CREDS_FILE; do
        p="${!k:-}"; [[ -n "$p" ]] || continue
        [[ "$p" == /* ]] || p="${PWD%/}/$p"
        printf 'SECRETFILE\t%s\t%s\t%s\n' "$k" "$p" "${PBO_CONFIG_LOADED:-(no config file)}"
    done >> "$PBO_TEST_CONFIG_LOG" 2>/dev/null || true
}

# load_config: the config files, merged as 0.5 sourced them: with PBO_CONFIG
# unset the cluster-shared /etc/pve/pbo/config (a non-secret base replicated by
# pmxcfs, edited once for the whole cluster), then the local /etc/pbo/config,
# which wins; with PBO_CONFIG set that file alone. A file value beats the
# environment, which beats the default; an empty value means the default.
# Sets:
#   PBO_CONFIG_LOCAL   the local file (/etc/pbo/config or PBO_CONFIG), whether
#                      it exists or not: the only file pbo ever writes
#   PBO_CONFIG_FILES   the files read, in order
#   PBO_CONFIG_LOADED  the last file read (the shared one when no local file
#                      exists). Kept for 0.5 callers that only READ it; a writer
#                      must use PBO_CONFIG_LOCAL, never this
#   PBO_CONFIG_SHARED_LOADED  the shared file, when it was read
#   PBO_CONFIG_EXPLICIT       PBO_CONFIG as given (jobs pass it on)
# plus the reader's results (CFG_VAL, CFG_SRC, CFG_ENV, ...) for config and
# doctor. PBO_CFG_LENIENT=1 (main(), `pbo config check` and `catalog _umount`
# only): lines the reader refuses are left out instead of stopping pbo, so
# check can report them and the mount cleanup still runs. `help` and `config
# template` never call this (main(), _pbo_stateless): they read no config.
load_config() {
    PBO_CONFIG_EXPLICIT="${PBO_CONFIG:-}"
    # when this process read its config (microseconds, no fork): a process
    # that waits for a lock compares the files with it (lib/lock.sh
    # _lock_reexec_if_changed); before the files are read, so a change while
    # they are read counts too
    PBO_START_US="${EPOCHREALTIME//[!0-9]/}"
    # An explicit PBO_CONFIG that isn't there is a mistake, not "use defaults":
    # defaults point at a different repo (a leaked PBO_CONFIG could make a
    # janitor prune the empty default cache repo).
    if [[ -n "${PBO_CONFIG:-}" && ! -f "$PBO_CONFIG" ]]; then
        printf 'pbo: PBO_CONFIG=%s does not exist\n' "$PBO_CONFIG" >&2
        exit "$EX_CONFIG"
    fi
    _cfg_parse_ensure
    # the schema keys the environment holds, taken before any is assigned: what
    # a ${KEY} no earlier line set refers to, and config list's source=env
    _cfg_env_snapshot
    _cfg_reset
    _cfg_config_files
    PBO_CONFIG_LOCAL='' PBO_CONFIG_LOADED='' PBO_CONFIG_SHARED_LOADED='' PBO_START_ID=''
    local _lc_i _lc_f _lc_o _lc_rc
    for _lc_i in "${!_CFG_FPATH[@]}"; do
        _lc_f="${_CFG_FPATH[_lc_i]}" _lc_o="${_CFG_FORIGIN[_lc_i]}"
        [[ "$_lc_o" == shared ]] || PBO_CONFIG_LOCAL="$_lc_f"
        _lc_rc=0; _config_file_check "$_lc_f" || _lc_rc=$?
        (( _lc_rc != 1 )) || continue
        if (( _lc_rc == 2 )); then printf 'pbo: %s\n' "$_CFC_MSG" >&2; exit "$EX_CONFIG"; fi
        # the local file's identity, taken by the same stat (lib/lock.sh)
        [[ "$_lc_o" == shared ]] || PBO_START_ID="$_CFC_ID"
        # pmxcfs gives the cluster-shared file root:www-data 0640: a non-root
        # caller outside that group runs on the rest, as with a local file it
        # cannot reach (0.5's source failed the same way and went on). Root reads
        # everything, so a node's backups never skip it.
        if [[ "$_lc_o" == shared && "$EUID" != 0 && ! -r "$_lc_f" ]]; then
            printf 'pbo: note: %s is not readable by uid %s (pmxcfs: root:www-data 0640); skipped\n' "$_lc_f" "$EUID" >&2
            continue
        fi
        PBO_CONFIG_FILES+=("$_lc_f")
        _cfg_parse_file "$_lc_f" "$_lc_o" || true
        PBO_CONFIG_LOADED="$_lc_f"
        [[ "$_lc_o" != shared ]] || PBO_CONFIG_SHARED_LOADED="$_lc_f"
    done
    [[ -z "${PBO_TEST_CONFIG_LOG:-}" ]] || _cfg_test_log
    (( ${#CFG_ERRORS[@]} == 0 )) || [[ "${PBO_CFG_LENIENT:-0}" == 1 ]] || _config_refuse
    _cfg_apply
    set_defaults
    [[ -z "${PBO_TEST_CONFIG_LOG:-}" ]] || _cfg_test_log_files
    # a start that must write nothing (main(): `pbo --dry-run init`) makes no directory
    [[ "${PBO_READONLY_START:-0}" == 1 ]] || ensure_dirs
    # RESTIC_ENV_FILE (lib/restic.sh): checked once here, its values are read
    # only in the subshell of each restic call
    if declare -F _restic_env_check >/dev/null; then _restic_env_check; fi
}

# Config schema version. Bump when a key is renamed or changes meaning, and mark
# the old key deprecated=<NEW> in lib/config_schema.sh. A config may declare
# PBO_CONFIG_VERSION.
readonly PBO_CONFIG_SCHEMA=1

# _cfg_int_r KEY: KEY's value into _CI_R when it is a whole number, else the
# schema default. For the thresholds in arithmetic: a typo in an advanced key
# must not break a backup with a bash arithmetic error (doctor names the bad
# value, _config_check). A global result: no fork.
_cfg_int_r() {
    _CI_R="${!1-}"
    if [[ "$_CI_R" =~ ^[0-9]{1,15}$ ]]; then _CI_R=$(( 10#$_CI_R )); return 0; fi
    _cs_ensure; _cs_default_r "$1"; _CI_R="$_CS_R"
}

# _cs_ensure [core]: the schema (lib/config_schema.sh) loaded, the whole table or
# (core) just what load_config needs (_cs_core). ./pbo sources the file; a
# caller that sourced only this file (tests, helpers) gets it here.
_cs_ensure() {
    if ! declare -F _cs_load >/dev/null; then
        local d="${SELF_DIR:-}"; [[ -n "$d" ]] && d+=/lib || d="$(dirname -- "${BASH_SOURCE[0]}")"
        # shellcheck source=lib/config_schema.sh
        source "$d/config_schema.sh"
    fi
    if [[ "${1:-}" == core ]]; then _cs_core; else _cs_load; fi
}

# _config_check <file> [<shared file>]: lines for doctor, driven by the schema.
# Unknown keys are usually typos (KEEP_OFSITE_DAILY silently falls back to the
# default), so name them, per file: the local one and the cluster-shared one
# load_config also read. An environment switch set in a file (PBO_REPO=cache)
# is named as one: pbo 0.5 honoured it (it sourced the file), 0.6 ignores it.
# The effective values are checked once: a value of the wrong type is named
# with what pbo does instead; a deprecated key in use names its replacement; a
# config newer than this pbo says so.
_config_check() {
    local f="$1" sf="${2:-}"; CC_LINES=(); CC_WARNS=0
    [[ -r "$f" ]] || return 0
    _cs_ensure
    local keys k v msg unknown=() switches=() hooks=() cf files=("$f") hasx=0
    [[ -n "$sf" && "$sf" != "$f" && -r "$sf" ]] && files+=("$sf")
    # the proxy variables a file exports (CFG_EXPORT, load_config's read) reach
    # the programs pbo runs: not unknown. A bare HTTPS_PROXY= line still is (the
    # reader warns about it too). A caller without load_config has none.
    declare -p CFG_EXPORT >/dev/null 2>&1 && hasx=1
    for cf in "${files[@]}"; do
        unknown=() switches=() hooks=()
        keys="$(sed -nE 's/^[[:space:]]*(export[[:space:]]+)?([A-Z][A-Z0-9_]*)=.*/\2/p' "$cf" | sort -u)"
        while read -r k; do
            [[ -n "$k" ]] || continue
            _cs_has "$k" && continue
            (( hasx )) && [[ -n "${CFG_EXPORT[$k]+x}" ]] && continue
            if _cs_test_hook "$k"; then hooks+=("$k")
            elif _cs_env_switch "$k"; then switches+=("$k"); else unknown+=("$k"); fi
        done <<<"$keys"
        if (( ${#unknown[@]} )); then
            CC_LINES+=("unknown config key(s) in $cf: ${unknown[*]} (typo? pbo ignores them)"); CC_WARNS=1
        fi
        if (( ${#switches[@]} )); then
            CC_LINES+=("environment switch(es) in $cf: ${switches[*]} (pbo 0.6 ignores them in the config: set them in pbo's environment)"); CC_WARNS=1
        fi
        if (( ${#hooks[@]} )); then
            CC_LINES+=("test hook(s) in $cf: ${hooks[*]} (not config keys; pbo ignores them, and in the environment without PBO_TESTING=1)"); CC_WARNS=1
        fi
    done
    # Every key's effective value (file, environment or default) against its
    # type. Defaults are valid by construction (tests/config.sh).
    for k in "${CS_ORDER[@]}"; do
        v="${!k-}"
        [[ -n "$v" ]] || continue
        [[ "$k" == PBO_CONFIG_VERSION ]] && continue   # below, with its own message
        _cs_validate "$k" "$v" >/dev/null && continue   # no fork for the common case
        msg="$(_cs_validate "$k" "$v")" || true   # it fails on purpose; errexit must not end doctor
        case "$k" in   # what pbo does with the bad value, where it says so
            NOTIFY_LEVEL)    msg+=": only failures are sent" ;;
            PBO_INTEGRATION) msg+=": treated as standalone (pbo.timer backs up every guest)" ;;
            VZDUMP_STOP_VMIDS) msg+=": pbo splits it on commas only, a guest in it may not be forced to --mode stop" ;;
            RETENTION_GROUP_BY) msg+=": retained per path as in 0.5 (split guests are not pruned)" ;;
        esac
        CC_LINES+=("$msg"); CC_WARNS=1
    done
    # RETENTION_GROUP_BY=paths still works (the 0.5 grouping) and goes in 0.8:
    # said now, with the fix, so that the release that drops it changes no
    # host's retention unannounced
    if [[ "${RETENTION_GROUP_BY:-}" == paths ]]; then
        CC_LINES+=("RETENTION_GROUP_BY=paths (the 0.5 grouping per snapshot path) is deprecated and will be removed in pbo 0.8, which retains per guest only: 'pbo config set RETENTION_GROUP_BY guest', then 'pbo --dry-run prune' before the next prune shows what it forgets (only a guest whose snapshots have more than one path set differs)")
        CC_WARNS=1
    fi
    # Deprecated keys that still change something: name the replacement.
    local new
    for k in "${CS_ORDER[@]}"; do
        [[ ",${CS_FLAGS[$k]}" == *",deprecated="* ]] || continue
        new="$(_cs_flag "$k" deprecated)"
        _cs_value_r "$k"; v="$_CS_R"; _cs_default_r "$k"
        [[ "$v" != "$_CS_R" && -z "${!new-}" ]] || continue
        _cs_validate "$k" "$v" >/dev/null || continue   # named above already
        msg="$k is replaced by $new"
        [[ "${CS_TYPE[$new]}" == enum:* ]] && msg+="=$(_cs_enum_values "$new")"
        [[ "$k" == NTFY_ON_SUCCESS ]] && msg+=" (still honoured: true means all)"
        CC_LINES+=("$msg"); CC_WARNS=1
    done
    v="${PBO_CONFIG_VERSION:-$PBO_CONFIG_SCHEMA}"
    if [[ "$v" =~ ^[0-9]+$ ]] && (( v > PBO_CONFIG_SCHEMA )); then
        CC_LINES+=("$f is written for config schema $v, this pbo knows $PBO_CONFIG_SCHEMA: upgrade pbo"); CC_WARNS=1
    elif ! msg="$(_cs_validate PBO_CONFIG_VERSION "$v")"; then
        CC_LINES+=("$msg"); CC_WARNS=1
    fi
    return 0
}

# Create the directories pbo keeps its state, locks and logs in. The log
# directory falls back to stderr-only if it cannot be created (e.g. isolated
# dev without a root install). Every pbo start runs this: an existing
# directory costs no mkdir fork. Not CACHE_DIR (0.7): where the cache lives is
# a choice (pbo init's cache step, `pbo config set CACHE_DIR`), so it is made
# only by a command that writes below it (_cache_dir_ensure), never by one that
# merely started before anyone chose.
ensure_dirs() {
    # A janitor started as root makes no directory: STATE_DIR, the jobs and
    # LOCK_DIR belong to the janitor user, and root re-execs as that user
    # (_role_check), which makes them. Made here they would be root's and lock
    # the janitor user out of its own locks; a command that stays root (config
    # check|set, timers apply) needs none of them.
    if [[ "$EUID" == 0 && "${PBO_ROLE:-host}" == janitor && "${PBO_JANITOR_ALLOW_ROOT:-0}" != 1 ]]; then
        return 0
    fi
    if ! [[ -d "$STATE_DIR" && -d "$JOBS_DIR" ]]; then
        mkdir -p "$STATE_DIR" "$JOBS_DIR" 2>/dev/null || true
    fi
    [[ -d "$LOCK_DIR" ]] || { mkdir -p "$LOCK_DIR" 2>/dev/null && chmod 0700 "$LOCK_DIR"; } || true
    # logs hold repo paths, guest names, errors: root (or the janitor user) only
    # (created here with umask 077; no global umask: vzdump of an unprivileged CT
    # runs tar as the mapped uid and must traverse CACHE_DIR)
    # A janitor started as root creates none: its LOG_DIR belongs to the
    # janitor user, and root re-execs as that user or writes no log file at
    # all (_role_check, lib/appendonly.sh).
    local lf; for lf in "${LOG_FILE:-}" "${AUDIT_FILE:-}"; do
        [[ -n "$lf" ]] || continue
        [[ "$EUID" != 0 || "${PBO_ROLE:-host}" != janitor || "${PBO_JANITOR_ALLOW_ROOT:-0}" == 1 ]] || break
        [[ -e "$lf" ]] || ( umask 077; : >> "$lf" ) 2>/dev/null || true
        [[ -f "$lf" ]] && chmod 0600 "$lf" 2>/dev/null || true
    done
    if ! { [[ -d "$LOG_DIR" ]] || mkdir -p "$LOG_DIR" 2>/dev/null; } || [[ ! -w "$LOG_DIR" ]]; then
        LOG_FILE=""   # signal: log only to stderr/stdout
        AUDIT_JSON=""
    fi
}

# _ct_root_uid <vmid> → the host uid that an unprivileged CT's root maps to: its
# first "lxc.idmap: u 0 <host> <n>" line in the main section, else 100000.
# Without such a line pve-container always maps CT root to 100000 and never
# reads /etc/subuid (parse_id_maps), so neither does pbo: a uid from there
# would put the CACHE_DIR ACL on a uid the CT does not run as. Fails for a
# privileged CT or no such CT.
_ct_root_uid() {
    local f="${PBO_PVE_LXC_DIR:-/etc/pve/lxc}/$1.conf" cfg u
    [[ "$1" =~ ^[0-9]+$ && -r "$f" ]] || return 1
    cfg="$(sed -n '/^\[/q;p' -- "$f" 2>/dev/null)"
    grep -qE '^unprivileged:[[:space:]]*1[[:space:]]*$' <<<"$cfg" || return 1
    u="$(awk '$1 == "lxc.idmap:" && $2 == "u" && $3 == "0" { print $4; exit }' <<<"$cfg")"
    [[ "$u" =~ ^[0-9]+$ ]] || u=100000
    printf '%s' "$u"
}

# _cache_dir_protect [vmid...]: CACHE_DIR holds plaintext vzdump archives while a
# backup runs (pbo's own dumps and the Proxmox spool), so other local users must
# not enter it. vzdump's tar of an unprivileged CT runs as the CT's mapped root
# and reads its tmpdir inside the dump directory: that uid gets an ACL entry
# (u:<uid>:--x) on CACHE_DIR first, and only then is CACHE_DIR closed to others
# (tested: closed without the entry, the backup fails with "Cannot
# open: Permission denied"). It covers every CT on this node plus any vmid given.
# Without setfacl it never closes a directory an unprivileged CT needs; doctor
# warns instead. The CACHE_DIR rule of the permission table (lib/perms.sh) does
# the work; this keeps the backup paths' contract: only a directory this user
# owns, never in a dry run, never fails the caller. The vmids are optional:
# the backup paths pass theirs, a directory _cache_dir_ensure just made has none.
# shellcheck disable=SC2120
_cache_dir_protect() {
    _is_janitor && return 0
    [[ "${DRY_RUN:-0}" == 1 ]] && return 0
    local d="${CACHE_DIR%/}"
    [[ -n "$d" && -d "$d" && ! -L "$d" ]] || return 0
    [[ "$(stat -c %u -- "$d" 2>/dev/null)" == "$(id -u)" ]] || return 0
    _perm_ensure
    # dynamic scope: _perm_ct_uids also lets these vmids' CTs through
    local PERM_EXTRA_VMIDS=("$@") c f lv n p what from to applied
    _perm_apply --fix --only CACHE_DIR:dir || return 0
    for c in "${PERM_CHANGES[@]+"${PERM_CHANGES[@]}"}"; do
        IFS=$'\t' read -r n p what from to applied <<<"$c"
        case "$what" in
            mode) log_info "CACHE_DIR $p closed to other users (mode ${to#0}; unprivileged CTs pass through an ACL)" ;;
            acl)  log_info "CACHE_DIR $p: ACL entry ${to} added (vzdump of an unprivileged CT runs tar as its mapped root)" ;;
            *)    log_info "CACHE_DIR $p: $what $from -> $to" ;;
        esac
    done
    for c in "${PERM_FIX_ERRORS[@]+"${PERM_FIX_ERRORS[@]}"}"; do log_warn "$c"; done
    for f in "${PERM_FINDINGS[@]+"${PERM_FINDINGS[@]}"}"; do
        lv="${f%%$'\t'*}"
        [[ "$lv" == ok ]] || log_warn "${f##*$'\t'}"
    done
    return 0
}

# _cache_dir_ensure <op>: CACHE_DIR exists before <op> writes below it. Since
# 0.7 ensure_dirs no longer makes it on every start, so a command that does not
# use the cache (status, doctor, config, timers, a fresh install's
# _post-install) never creates the default /var/cache/pbo before the operator
# chose a place. The commands that write below it call this: backup,
# run-schedule (batch; stream runs backup), backup-host, ingest, fetch,
# restore, test-restore, catalog materialize, a repo init of a cache repo below
# it, integrate enable. An existing directory costs nothing (a host that ran
# 0.6 has it, nothing changes there). A missing one is made the way `pbo config
# set CACHE_DIR` makes an empty cache: 0755 first (its parents too), then the
# CACHE_DIR rule of the permission table (closed to other users, an ACL entry
# per unprivileged CT: never closed before a CT can pass), audit-logged; a
# janitor's is 0700 (its rule, nothing else enters it). Never in a dry run
# (the caller says what it would do), never where a finished cache move left
# the cache (75: a process that read the config before the move would make it
# again), and a directory that cannot be made stops <op> (73) with the
# commands that choose or set up another one.
_cache_dir_ensure() {
    local op="$1" d="$CACHE_DIR" err
    [[ -d "$d" ]] && return 0
    [[ "${DRY_RUN:-0}" == 1 ]] && return 0
    if [[ -e "${STATE_DIR%/}/cache-move.json" ]] && declare -F _cm_old_location >/dev/null && _cm_old_location "$d"; then
        die "$EX_TEMPFAIL" "$op: CACHE_DIR $d is where the cache was before it moved to $(_cm_jv .new) ($(_cm_jfile)): pbo does not create it again (a process started before the move?); run the command again"
    fi
    [[ -n "$d" ]] || die "$EX_CONFIG" "$op: CACHE_DIR is empty: choose one with 'pbo config set CACHE_DIR <dir>'"
    if [[ -e "$d" || -L "$d" ]]; then
        die "$EX_CANTCREAT" "$op: CACHE_DIR $d exists and is not a directory: run 'pbo init' to set up the cache, or choose another directory with 'pbo config set CACHE_DIR <dir>'"
    fi
    local um=022; _is_janitor && um=077
    if ! err="$( (umask "$um"; mkdir -p -- "$d") 2>&1 )"; then
        err="${err##*: }"
        die "$EX_CANTCREAT" "$op: cannot create CACHE_DIR $d (${err:-mkdir failed}): run 'pbo init' to set up the cache, or choose another directory with 'pbo config set CACHE_DIR <dir>'"
    fi
    audit_log "cache: CACHE_DIR $d created ($op: it did not exist)"
    _mount_missing_r "$d"
    [[ -z "$MM_R" ]] || log_warn "$op: CACHE_DIR $d was created below $MM_R, $MM_WHY: what pbo writes there lands on the filesystem below it; mount it and check"
    _cache_dir_protect
    return 0
}

# _mount_missing_r <dir> → MM_R: the mount point at or above <dir> that is set
# up to be mounted (a line in /etc/fstab, or a ZFS filesystem with canmount=on
# and a mountpoint) but has nothing mounted on it now, with MM_WHY saying so;
# both empty when there is none. A disk or pool that did not come up after a
# reboot leaves its mount point as an empty directory of the filesystem below,
# and a dump or a new repo written there fills that one (often the root disk).
# Test hooks: PBO_TEST_FSTAB and PBO_TEST_MOUNTINFO are read instead of
# /etc/fstab and /proc/self/mountinfo.
MM_R='' MM_WHY=''
_mount_missing_r() {
    local p="${1%/}" fstab="${PBO_TEST_FSTAB:-/etc/fstab}" mi="${PBO_TEST_MOUNTINFO:-/proc/self/mountinfo}" mp f2 f3
    MM_R='' MM_WHY=''
    [[ "$p" == /?* ]] || return 0
    local -A want=() mounted=()
    if [[ -r "$fstab" ]]; then
        while read -r mp; do
            [[ "$mp" != *\\* ]] || printf -v mp '%b' "${mp//\\/\\0}"
            [[ "$mp" == / ]] || mp="${mp%/}"
            want[$mp]=fstab
        done < <(awk '$1 !~ /^#/ && NF >= 2 && $2 ~ /^\// && $3 != "swap" { print $2 }' "$fstab" 2>/dev/null)
    fi
    if command -v zfs >/dev/null 2>&1; then
        while IFS=$'\t' read -r mp f2 f3; do
            [[ "$mp" == /* && "$f2" == on && "$f3" == no ]] || continue
            [[ "$mp" == / ]] || mp="${mp%/}"
            want[$mp]=zfs
        done < <(zfs list -H -o mountpoint,canmount,mounted -t filesystem 2>/dev/null)
    fi
    (( ${#want[@]} )) || return 0
    if [[ -r "$mi" ]]; then
        while read -r mp; do
            [[ "$mp" != *\\* ]] || printf -v mp '%b' "${mp//\\/\\0}"
            mounted[$mp]=1
        done < <(awk '{ print $5 }' "$mi" 2>/dev/null)
    fi
    while :; do
        if [[ -n "${want[$p]:-}" && -z "${mounted[$p]:-}" ]]; then
            MM_R="$p"
            if [[ "${want[$p]}" == zfs ]]; then MM_WHY="the mountpoint of a ZFS filesystem that is not mounted"
            else MM_WHY="a mount point in ${fstab} with nothing mounted on it"; fi
            return 0
        fi
        [[ "$p" == / ]] && return 0
        p="${p%/*}"; [[ -n "$p" ]] || p=/
    done
}

# _cache_repo_gone_msg REPO → why REPO cannot be there (a local repo below a
# CACHE_DIR that does not exist), empty otherwise: verify and prune say this
# instead of restic's "unable to open", and make no directory.
_cache_repo_gone_msg() {
    local repo="${1#local:}"
    [[ "$repo" == "${CACHE_DIR%/}"/* && ! -d "$CACHE_DIR" ]] || return 0
    printf "the cache repo %s cannot be there: CACHE_DIR %s does not exist (a disk that is not mounted? 'pbo init' sets up the cache, 'pbo config set CACHE_DIR <dir>' chooses another place)" "$1" "$CACHE_DIR"
}

# _doctor_scratch <warn> → DSC_SCRATCH_LINE (empty: nothing to say): extracted
# archives older than a day in CACHE_DIR, each as large as its guest: a fetch
# keeps its archive until it is removed by hand, and a restore or test-restore
# that was killed (SIGKILL, a reboot) could not remove its own. A day: no run
# that is still extracting is named.
_doctor_scratch() {
    local d n=0 bytes=0 b names=()
    DSC_SCRATCH_LINE=''
    [[ -d "$CACHE_DIR" ]] || return 0
    while IFS= read -r -d '' d; do
        n=$((n+1)); names+=("${d##*/}")
        b="$(du -sb -- "$d" 2>/dev/null | cut -f1)"; [[ "$b" =~ ^[0-9]+$ ]] && bytes=$((bytes+b))
    done < <(find "$CACHE_DIR" -mindepth 1 -maxdepth 1 -type d \( -name 'fetch-[0-9]*' -o -name 'restore-[0-9]*' -o -name 'testrestore-*' \) -mmin +1440 -print0 2>/dev/null | sort -z)
    (( n )) || return 0
    local hs; hs="$(numfmt --to=iec --suffix=B "$bytes" 2>/dev/null)" || hs="${bytes} bytes"
    DSC_SCRATCH_LINE="$1  CACHE_DIR $CACHE_DIR holds $n extracted archive director$( ((n == 1)) && echo y || echo ies) older than a day ($hs): ${names[*]}; a fetch keeps its archive until you remove it, a killed restore leaves its own. Nothing else uses them: rm -rf $CACHE_DIR/<name>"
}

# _doctor_cache_dir <warn> → DCD_LINE (empty: nothing to say): doctor on a host
# whose CACHE_DIR does not exist. No pbo start makes it since 0.7, the first
# command that writes below it does; one a config names may be on a disk that
# is not mounted, and that command would make it below the mount point.
_doctor_cache_dir() {
    local src
    DCD_LINE=''
    { declare -F _is_janitor >/dev/null && _is_janitor; } && return 0
    # below a mount point with nothing mounted on it: whether the directory is
    # there or not, what is written there lands on the filesystem below
    _mount_missing_r "$CACHE_DIR"
    if [[ -n "$MM_R" ]]; then
        DCD_LINE="$1  CACHE_DIR $CACHE_DIR is below $MM_R, $MM_WHY: is the disk there? Mount it before the next backup (backups refuse a cache repo they cannot open; the dumps would fill the filesystem below)"
        return 0
    fi
    [[ -d "$CACHE_DIR" ]] && return 0
    if [[ -e "$CACHE_DIR" || -L "$CACHE_DIR" ]]; then
        DCD_LINE="$1  CACHE_DIR $CACHE_DIR is not a directory: backups, ingest and restores stop on it ('pbo config set CACHE_DIR <dir>' chooses another place)"
        return 0
    fi
    src="$(_cfg_key_source CACHE_DIR)"
    case "$src" in
        default) DCD_LINE="$1  CACHE_DIR $CACHE_DIR (the default) does not exist yet: 'pbo init' sets up the cache, or the first backup creates it there ('pbo config set CACHE_DIR <dir>' chooses another place)" ;;
        *) DCD_LINE="$1  CACHE_DIR $CACHE_DIR (set in the $( [[ "$src" == env ]] && echo environment || { [[ "$src" == shared ]] && echo cluster-shared config || echo config; } )) does not exist: if it is on a disk that is not mounted, mount it before the next backup, which would create it below the mount point ('pbo config set CACHE_DIR <dir>' chooses another place)" ;;
    esac
}

# _cfg_write_ensure: the config writer (_cfg_write, lib/config.sh) loaded with
# what it needs; ./pbo sources them, a caller that sourced only some gets them here.
_cfg_write_ensure() {
    _cfg_parse_ensure
    _cs_ensure
    _perm_ensure
    if ! declare -F _cfg_write >/dev/null; then
        local d="${SELF_DIR:-}"; [[ -n "$d" ]] && d+=/lib || d="$(dirname -- "${BASH_SOURCE[0]}")"
        # shellcheck source=lib/config.sh
        source "$d/config.sh"
    fi
}

# _sched_ensure: the timer schedules (lib/timers.sh) loaded; ./pbo sources it,
# a caller that sourced only some libraries (a test, lib/integrate.sh's job
# window) gets it here.
_sched_ensure() {
    if ! declare -F _sched_apply >/dev/null; then
        local d="${SELF_DIR:-}"; [[ -n "$d" ]] && d+=/lib || d="$(dirname -- "${BASH_SOURCE[0]}")"
        # shellcheck source=lib/timers.sh
        source "$d/timers.sh"
    fi
}

# _perm_ensure: the permission engine (lib/perms.sh) loaded; ./pbo sources it,
# a caller that sourced only this file gets it here.
_perm_ensure() {
    if ! declare -F _perm_apply >/dev/null; then
        local d="${SELF_DIR:-}"; [[ -n "$d" ]] && d+=/lib || d="$(dirname -- "${BASH_SOURCE[0]}")"
        # shellcheck source=lib/perms.sh
        source "$d/perms.sh"
    fi
}

# ---------------------------------------------------------------------------
# Paths, filesystems and whole-file writes: one definition each, for every
# library that needs them.
# ---------------------------------------------------------------------------

# _path_norm PATH → PATH without trailing slashes ("/" stays "/")
_path_norm() { local p="$1"; while [[ "$p" == */ && "$p" != / ]]; do p="${p%/}"; done; printf '%s' "$p"; }

# _existing_path PATH → PATH, or its nearest ancestor that exists ("/" at worst)
_existing_path() {
    local p="$1"
    while [[ -n "$p" && "$p" != / && ! -e "$p" ]]; do p="${p%/*}"; [[ -n "$p" ]] || p=/; done
    printf '%s' "${p:-/}"
}

# _mount_of PATH → the mount point PATH is on, from mountinfo (findmnt -T): it
# tells bind mounts of one filesystem apart, which share st_dev and stat's %m.
# Empty when findmnt cannot say. PBO_TEST_MOUNT_OF="DIR=MOUNT" (a test hook):
# DIR and everything below it is on MOUNT.
_mount_of() {
    local t="${PBO_TEST_MOUNT_OF:-}"
    if [[ -n "$t" && ( "$1" == "${t%%=*}" || "$1" == "${t%%=*}"/* ) ]]; then printf '%s\n' "${t#*=}"; return 0; fi
    findmnt -n -o TARGET -T "$1" 2>/dev/null | head -n 1
}

# _same_fs A B: A and B (each the nearest of it that exists) are on one
# filesystem (st_dev): one disk, whatever mount shows it. For "a disk that
# fails takes both", not for a rename (_same_mount).
_same_fs() {
    local a b
    a="$(stat -c %d -- "$(_existing_path "$1")" 2>/dev/null)"; b="$(stat -c %d -- "$(_existing_path "$2")" 2>/dev/null)"
    [[ -n "$a" && "$a" == "$b" ]]
}

# _same_mount A B [MOUNT_B]: a rename(2) from A to B can work: one filesystem
# AND one mount (each the nearest of it that exists). Two bind mounts of a
# filesystem (or a btrfs subvolume mounted twice) share st_dev and stat's %m,
# yet rename between them fails with EXDEV, and mv then copies and deletes
# instead. Without findmnt the filesystem decides alone. MOUNT_B stands for
# B's mount point (a test hook of the cache move). → _SM_WHY: why not
# ("another filesystem", or the two mounts).
_same_mount() {
    local a b ma mb
    _SM_WHY=''
    a="$(_existing_path "$1")" b="$(_existing_path "$2")"
    if ! _same_fs "$a" "$b"; then _SM_WHY='another filesystem'; return 1; fi
    if [[ -z "${3:-}" ]] && ! command -v findmnt >/dev/null 2>&1; then return 0; fi
    ma="$(_mount_of "$a")"; mb="${3:-$(_mount_of "$b")}"
    [[ -n "$ma" && "$ma" == "$mb" ]] && return 0
    _SM_WHY="the same filesystem through another mount (${ma:-?}, ${mb:-?}: a bind mount?), where a rename fails"
    return 1
}

# _atomic_write [--keep] [--no-symlink] [--mkdir MODE] [--check CMD] FILE MODE:
# FILE replaced by what stdin holds, the one way pbo writes a whole file. A
# temp file in FILE's directory (mktemp: a name nobody can predict, created
# 0600) gets the content and MODE (--keep: an existing FILE's mode, owner and
# group instead; a new FILE gets MODE), `CMD TEMP` must accept it (it prints
# why not), it is flushed to disk (fsync), renamed over FILE, and the directory
# is flushed after the rename: a reader sees the old file or the new one, never
# a part, and a power cut right after leaves no empty file. Anything but a
# regular file at FILE is refused; a symlink at FILE is replaced by the file
# (the rename never follows it), with --no-symlink refused, as a symlink as
# FILE's directory is (root writes there). --mkdir MODE creates a missing
# directory (and the ones above it) with MODE; without it the directory must
# exist. Returns 0, or 1 with the reason in _AW_ERR: FILE is as it was then
# and no temp file is left. In a plan of pbo init (_init_planning, lib/
# init_steps.sh) nothing is written: the plan's steps record rows instead, so
# a write that reaches this point from a plan is refused.
_atomic_write() {
    _atomic_write_do "$@" && return 0
    local rc=$?
    # refused before the content was read (a link, no directory, a plan):
    # read it anyway, so a writer feeding it (a pipe, < <(printf ...)) never
    # gets a broken pipe, whose error would land in the caller's output
    [[ -t 0 ]] || cat >/dev/null 2>&1 || true
    return "$rc"
}
_atomic_write_do() {
    local keepa=0 nolink=0 mkd='' chk='' f mode d tmp st u g msg
    _AW_ERR=''
    if declare -F _init_planning >/dev/null && _init_planning; then
        _AW_ERR="init --plan writes nothing (${*: -2:1} not written)"; return 1
    fi
    while [[ "${1:-}" == --* ]]; do
        case "$1" in
            --keep) keepa=1; shift ;;
            --no-symlink) nolink=1; shift ;;
            --mkdir) mkd="$2"; shift 2 ;;
            --check) chk="$2"; shift 2 ;;
            *) _AW_ERR="internal: _atomic_write $1"; return 1 ;;
        esac
    done
    f="$1" mode="$2"
    d="$(dirname -- "$f")"
    if (( nolink )) && [[ -L "$d" ]]; then _AW_ERR="$d is a symlink: not written"; return 1; fi
    if (( nolink )) && [[ -L "$f" ]]; then _AW_ERR="$f is a symlink: not written"; return 1; fi
    if [[ ! -L "$f" && -e "$f" && ! -f "$f" ]]; then _AW_ERR="$f exists and is not a regular file: not written"; return 1; fi
    if [[ ! -d "$d" ]]; then
        [[ -n "$mkd" ]] || { _AW_ERR="$d does not exist"; return 1; }
        ( umask "$(printf '%03o' $(( 8#777 & ~8#$mkd )))"; mkdir -p -- "$d" ) 2>/dev/null || { _AW_ERR="cannot create $d"; return 1; }
    fi
    tmp="$(mktemp -- "$d/.${f##*/}.pbo.XXXXXX" 2>/dev/null)" || { _AW_ERR="cannot write in $d"; return 1; }
    if (( keepa )) && [[ -f "$f" && ! -L "$f" ]] && st="$(stat -c '%u %g %a' -- "$f" 2>/dev/null)"; then
        read -r u g mode <<<"$st"
        (( EUID != 0 )) || chown "$u:$g" -- "$tmp" 2>/dev/null || true
    fi
    if ! cat > "$tmp" || ! chmod "$mode" -- "$tmp"; then rm -f -- "$tmp"; _AW_ERR="cannot write $tmp"; return 1; fi
    if [[ -n "$chk" ]] && ! msg="$("$chk" "$tmp")"; then rm -f -- "$tmp"; _AW_ERR="$f not written: $msg"; return 1; fi
    sync -- "$tmp" 2>/dev/null || true
    if ! mv -f -- "$tmp" "$f"; then rm -f -- "$tmp"; _AW_ERR="cannot replace $f"; return 1; fi
    sync -- "$d" 2>/dev/null || true
    return 0
}

# ---------------------------------------------------------------------------
# Logging. Format: "2026-01-15T05:00:00Z [INFO] message".
# In --json mode the human log goes to stderr so stdout stays pure JSON.
# ---------------------------------------------------------------------------
_log() {
    local level="$1"; shift
    local msg="$*"
    # credentials inside URLs never reach a log line, a job log or an alert
    [[ "$msg" == *"://"*"@"* || "$msg" == *"://"*"?"* || "$msg" == *"sftp:"*"@"* ]] && msg="$(_mask_url "$msg")"
    # PBO_ASCII_LOG=1 (set by the vzdump hook): the line lands in a Proxmox task
    # log, whose API hands bytes out as latin1, so "→" shows up as "â" in the GUI
    if [[ "${PBO_ASCII_LOG:-0}" == 1 ]]; then
        msg="${msg//→/->}"; msg="${msg//←/<-}"; msg="${msg//—/-}"; msg="${msg//…/...}"
    fi
    local line; line="$(date --iso-8601=seconds) [$level] $msg"
    # File: always if we have a writable log file.
    [[ -n "${LOG_FILE:-}" ]] && printf '%s\n' "$line" >> "$LOG_FILE" 2>/dev/null || true
    # Terminal: stderr in json mode, otherwise stderr for WARN/ERROR and stdout for INFO.
    if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then
        printf '%s\n' "$line" >&2
    elif [[ "$level" == "INFO" ]]; then
        printf '%s\n' "$line"
    else
        printf '%s\n' "$line" >&2
    fi
}
log_info()  { _log INFO  "$@"; }
log_warn()  { _log WARN  "$@"; }
# Errors are logged, and alert through _alert_error (which leaves out the
# ones an alert would only be noise for).
log_error() { PBO_ERROR_LOGGED=1; _log ERROR "$@"; _alert_error "$*"; }

# The alert of an error line. None for a usage error (die with EX_USAGE sets
# PBO_ALERT_SKIP for its line): a mistyped vmid or flag is answered on the
# terminal and by the exit code, and an alert for it would teach the
# recipients to ignore pbo's alerts. Under PBO_ALERT_ONCE (run-schedule: one
# alert per run) the first error is kept for that one alert
# (lib/notify.sh _notify_flush) instead of being sent at once. notify_failure
# itself sends nothing for a command a person runs on a terminal
# (lib/notify.sh _notify_attended). Both flags are set by pbo itself, never
# taken from the environment (reset when this file is sourced).
PBO_ALERT_SKIP=0 PBO_ALERT_ONCE=0 PBO_ALERT_FIRST_ERROR=''
_alert_error() {
    [[ "$PBO_ALERT_SKIP" != 1 ]] || return 0
    # the alert leaves the host: the same masking as the log line (_log)
    set -- "$(_mask_url "$1")"
    if [[ "$PBO_ALERT_ONCE" == 1 ]]; then
        [[ -n "$PBO_ALERT_FIRST_ERROR" ]] || PBO_ALERT_FIRST_ERROR="$1"
        return 0
    fi
    # no 2>/dev/null here: notify_failure asks whether stdin is a terminal,
    # and its own warnings (a backend that failed) belong in the log
    notify_failure "$1" || true
}

# A janitor command that stays root (`timers apply|enable|disable`) writes
# nothing into the janitor user's LOG_DIR itself (_role_check): it keeps its
# audit lines here, and _janitor_audit_flush (lib/appendonly.sh) has
# JANITOR_USER append them at the exit. _PBO_JA_FILE, _PBO_JA_JSON: the audit
# files they belong in (set by _role_check only, never from the environment);
# _PBO_JA_TEXT, _PBO_JA_JLINES: the lines kept.
_PBO_JA_FILE='' _PBO_JA_JSON=''
_PBO_JA_TEXT=() _PBO_JA_JLINES=()

# Audit log for destructive/outbound actions (who did what).
# Line: "2026-01-15T.. user=<sudo/uid> restore src=101 target=9010 …".
audit_log() {
    local who; if declare -F _audit_who >/dev/null; then who="$(_audit_who)"; else who="${SUDO_USER:-$(id -un 2>/dev/null || echo root)}"; fi
    # a line kept for JANITOR_USER says that root made the change
    local tag=''; [[ -z "${AUDIT_FILE:-}" && -n "${_PBO_JA_FILE:-}${_PBO_JA_JSON:-}" ]] && tag=' (as root)'
    local line; line="$(date --iso-8601=seconds) user=${who} $*$tag"
    [[ -n "${AUDIT_FILE:-}" ]] && printf '%s\n' "$line" >> "$AUDIT_FILE" 2>/dev/null || true
    [[ -z "${AUDIT_FILE:-}" && -n "${_PBO_JA_FILE:-}" ]] && _PBO_JA_TEXT+=("$line")
    # same event in the JSON audit log (lib/metrics.sh), if loaded
    declare -F _audit_json >/dev/null && _audit_json "$(jq -cn --arg time "$(date --iso-8601=seconds)" --arg user "$who" \
        --arg cmd "${PBO_COMMAND:-}" --arg what "$*$tag" '{time:$time, kind:"event", user:$user, command:$cmd, event:$what}' 2>/dev/null)"
    _log INFO "audit: $*"
}

# die <exit-code> <message...>. PBO_DIE_NOTE: the name of a function whose
# output is added to the message, set while a command of several steps
# changes things (`pbo integrate enable`: which step stopped, what is in place
# already). Never from the environment: cleared when this file is sourced.
PBO_DIE_NOTE=''
die() {
    local code="$1"; shift
    local msg="$*"
    if [[ -n "$PBO_DIE_NOTE" ]] && declare -F "$PBO_DIE_NOTE" >/dev/null; then msg+="$("$PBO_DIE_NOTE" 2>/dev/null || true)"; fi
    # a usage error is logged, never alerted (_alert_error)
    [[ "$code" != "$EX_USAGE" ]] || PBO_ALERT_SKIP=1
    log_error "$msg"
    declare -F json_error >/dev/null && json_error "$code" "$msg"
    exit "$code"
}

# ---------------------------------------------------------------------------
# Notification fallbacks for a script that sources this file without
# lib/notify.sh (which defines the real ones later, so they win in pbo): they
# send nothing.
# ---------------------------------------------------------------------------
notify_failure() { :; }
notify_warning() { :; }
notify_success() { :; }

# ---------------------------------------------------------------------------
# JSON output built in bash, without jq (manual string escaping): the
# envelope and the error results need no external tool.
# ---------------------------------------------------------------------------
json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"   # backslash first
    s="${s//\"/\\\"}"   # quote character
    s="${s//$'\n'/\\n}" # newline
    s="${s//$'\t'/\\t}" # tab
    s="${s//$'\r'/\\r}"
    printf '%s' "$s"
}

# _mask_url <value>: drop credentials from anything URL-like before it is shown
# or logged: userinfo (with or without a password), query strings, and the user
# in sftp:user@host.
_mask_url() {
    sed -E 's#(://)[^/@[:space:]]+@#\1***@#g; s#(://[^[:space:]?"]*)\?[^[:space:]"]*#\1?***#g; s#(^|[[:space:]"=])(sftp:)[^@/:[:space:]"]+@#\1\2***@#g' <<<"$1"
}

# json_result / json_emit / json_error: lib/json.sh

# Validate that an argument looks like a vmid (integer 100-999999999).
is_vmid() { [[ "$1" =~ ^[0-9]+$ ]] && (( $1 >= 100 )); }
require_vmid() {
    is_vmid "${1:-}" || die "$EX_USAGE" "invalid vmid: '${1:-<missing>}'"
}
