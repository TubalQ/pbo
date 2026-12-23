# shellcheck shell=bash
# lib/restic.sh: the backup engine (ADR 0001, Path A). restic is the only engine.
#
# The vzdump archive (UNCOMPRESSED: vzdump runs with --compress 0) is stored in
# restic, which deduplicates and encrypts it. restore goes via `restic restore`
# → `pct restore` / `qmrestore`.
#
# Repo model:
#   LOCAL_REPO=true  (cached)      : backup → RESTIC_CACHE_REPO → copy → RESTIC_OFFSITE_REPO
#   LOCAL_REPO=false (offsite-only): backup → RESTIC_OFFSITE_REPO directly (dumpdir transient)
#
# Grouping trick: we back up the DIRECTORY $CACHE_DIR/<vmid> (stable path per
# guest) → the snapshot's .paths stays stable → `forget --group-by paths` gives
# keep-per-guest. A guest whose path changed (CACHE_DIR moved) is retained as one
# guest by an extra pass (lib/policy.sh _forget_policy_runs). ts is added as a TAG
# (ts=YYYY_MM_DD-HH_MM_SS) for selection, vmid as a tag for migration safety. The sidecar (.conf) is included in the snapshot.

# _archive_ts <name>: the timestamp (YYYY_MM_DD-HH_MM_SS) in a vzdump archive
# name, taken as the text it is (the node's local time, no conversion). The
# backup tags each snapshot with it (ts=); list, fetch and restore select by it.
_archive_ts() { [[ "$1" =~ ([0-9]{4}_[0-9]{2}_[0-9]{2}-[0-9]{2}_[0-9]{2}_[0-9]{2}) ]] && printf '%s' "${BASH_REMATCH[1]}"; }

# --- restic wrapper: repo + password + own metadata cache + optional native-sftp command ---
# Used by ALL restic calls (also via run_stream) so sftp.command is set in ONE
# place. Runs as a function in run_stream's subshell (functions are inherited).
# _restic_opts: backend options shared by every restic call (also rotate-key,
# which runs restic with its own password files). Fills the RESTIC_OPTS array.
_restic_opts() {               # _restic_opts <repo>: options for THAT repo's backend
    RESTIC_OPTS=()
    case "$1" in
        sftp:*)
            [[ -n "${RESTIC_SFTP_COMMAND:-}" ]] && RESTIC_OPTS+=(-o "sftp.command=${RESTIC_SFTP_COMMAND}")
            [[ -n "${RESTIC_SFTP_CONNECTIONS:-}" ]] && RESTIC_OPTS+=(-o "sftp.connections=${RESTIC_SFTP_CONNECTIONS}") ;;
        rest:*)
            [[ -n "${RESTIC_CACERT:-}" ]] && RESTIC_OPTS+=(--cacert "${RESTIC_CACERT}") ;;
    esac
    # bandwidth limits (KiB/s) for a repo behind a network: any backend
    # scheme but local:. A repo in a local directory (the cache, a USB disk)
    # is never limited: restic would throttle the disk, not the line. restic
    # applies them to every backend the command opens, so a copy into a
    # remote repo reads the cache at the download limit too.
    if [[ "$1" =~ ^[a-z][a-z0-9]*: && "$1" != local:* ]]; then
        [[ "${RESTIC_LIMIT_UPLOAD:-0}" =~ ^[0-9]+$ ]] && (( 10#${RESTIC_LIMIT_UPLOAD:-0} > 0 )) \
            && RESTIC_OPTS+=(--limit-upload "$((10#$RESTIC_LIMIT_UPLOAD))")
        [[ "${RESTIC_LIMIT_DOWNLOAD:-0}" =~ ^[0-9]+$ ]] && (( 10#${RESTIC_LIMIT_DOWNLOAD:-0} > 0 )) \
            && RESTIC_OPTS+=(--limit-download "$((10#$RESTIC_LIMIT_DOWNLOAD))")
    fi
    return 0
}
# _restic_rest_env: export rest-server basic auth for the restic child. Via env,
# never argv (argv shows up in ps for every user on the host).
_restic_rest_env() {
    if [[ -n "${RESTIC_REST_USERNAME:-}" ]]; then
        export RESTIC_REST_USERNAME
        RESTIC_REST_PASSWORD="$(_rest_password)"; export RESTIC_REST_PASSWORD
    fi
    return 0
}
# --- RESTIC_ENV_FILE: the backend's environment, for restic only ----------------
# S3, B2, Azure, GCS and rclone take their credentials from environment variables
# (AWS_ACCESS_KEY_ID, B2_ACCOUNT_KEY, AZURE_ACCOUNT_KEY, GOOGLE_APPLICATION_CREDENTIALS,
# RCLONE_CONFIG, ...), which the strict config reader does not export (an
# exported PATH or LD_PRELOAD would change what root runs). They live in
# RESTIC_ENV_FILE instead: KEY=VALUE lines in the config grammar
# (lib/config_parse.sh, origin envfile), read in the subshell of each restic
# call and set on restic's command there only (env), so pbo's own shell, the
# programs it runs (vzdump, pct, curl, ...) and the hooks never see them.
# load_config checks the file once (_restic_env_check) and keeps only its key
# names. RESTIC_ENV_FILE is local-only: the cluster-shared config cannot name it.
#
# Names the file may not set: what changes which program runs or how the shell
# behaves, what pbo sets for restic itself (the repo, the DR key, the cache,
# the rest-server login from the config; the host: pbo passes the node as
# --host on backup only and expects every snapshot query, listings and
# retention alike, to see all hosts, which a RESTIC_HOST filter would narrow),
# and pbo's own names: every config key (RESTIC_BIN, RESTIC_SFTP_COMMAND,
# RESTIC_REST_PASSWORD_FILE, ... belong in the config, where the exec and
# local-only rules apply to them) and its internal variables. The values reach
# restic through env(1) only (_restic_pf), so none of these could change what
# pbo runs anyway; the refusal names the mistake instead of ignoring it.
_restic_env_refused() {
    case "$1" in
        PATH|IFS|ENV|BASH_ENV|SHELLOPTS|BASHOPTS|CDPATH|GLOBIGNORE|PS4|GCONV_PATH|LD_*|BASH_FUNC_*) return 0 ;;
        RESTIC_REPOSITORY|RESTIC_REPOSITORY_FILE|RESTIC_PASSWORD|RESTIC_PASSWORD_FILE|RESTIC_PASSWORD_COMMAND) return 0 ;;
        RESTIC_FROM_*|RESTIC_CACHE_DIR|RESTIC_REST_USERNAME|RESTIC_REST_PASSWORD|RESTIC_HOST) return 0 ;;
        RESTIC_OPTS|PBO_*|CFG_*|RENV_*|_*|EX_*|EUID|UID) return 0 ;;
    esac
    if declare -F _cs_core >/dev/null; then _cs_core; else _cs_ensure core; fi
    [[ -n "${CS_FLAGS[$1]+x}" ]]
}

# _restic_env_read: read RESTIC_ENV_FILE → _RENV_VAL[K] (the
# values), RENV_KEYS (the names, in file order), RENV_ERRORS, RENV_WARNINGS
# ("file:line: message", never a value), RENV_PRESENT (1: the file exists).
# A missing file is no error: most backends need no environment. The rules are
# the config file's, tighter for a file that holds nothing but secrets: a
# regular file (no symlink), owned by root or the user pbo runs as (on a
# janitor also JANITOR_USER: root reads it before it drops to that user), not
# writable by group or others and not readable by others. Returns 1 on errors.
_restic_env_read() {
    local f="${RESTIC_ENV_FILE:-}" st mode owner k e ju
    declare -gA _RENV_VAL=()
    declare -ga RENV_KEYS=() RENV_ERRORS=() RENV_WARNINGS=()
    RENV_PRESENT=0
    [[ -n "$f" ]] || return 0
    [[ -e "$f" || -L "$f" ]] || return 0
    RENV_PRESENT=1
    if [[ -L "$f" ]]; then RENV_ERRORS+=("$f:0: a symlink: point RESTIC_ENV_FILE at the file itself"); return 1; fi
    [[ -f "$f" ]] || { RENV_ERRORS+=("$f:0: not a regular file"); return 1; }
    st="$(stat -c '%a %u' -- "$f" 2>/dev/null)" || { RENV_ERRORS+=("$f:0: cannot stat the file"); return 1; }
    mode="${st% *}" owner="${st#* }"
    if (( (8#$mode & 8#027) )); then
        RENV_ERRORS+=("$f:0: REFUSING a restic environment file with mode $(printf '%04o' "$((8#$mode))"): it holds credentials, others must not read it and only its owner may write it (chmod 600)")
    fi
    if [[ "$owner" != 0 && "$owner" != "$EUID" ]]; then
        ju=''; [[ "${PBO_ROLE:-host}" != janitor ]] || ju="$(id -u -- "${JANITOR_USER:-restic}" 2>/dev/null)" || ju=''
        [[ -n "$ju" && "$owner" == "$ju" ]] || RENV_ERRORS+=("$f:0: REFUSING a restic environment file owned by uid $owner (root or the user pbo runs as)")
    fi
    (( ${#RENV_ERRORS[@]} == 0 )) || return 1
    [[ -r "$f" ]] || { RENV_ERRORS+=("$f:0: cannot read the file as uid $EUID"); return 1; }
    # install.sh has loaded the reader and the schema itself (no lib/common.sh)
    declare -F _cfg_parse_file >/dev/null && declare -F _cs_core >/dev/null || _cfg_parse_ensure
    # the reader's own results, scoped to this function (dynamic scope): the
    # config's CFG_* stay as load_config left them. No CFG_ENV: a reference may
    # only name a variable an earlier line of this file set.
    local -A CFG_VAL=() CFG_RAW=() CFG_SRC=() CFG_LINE=() CFG_EXPORT=() CFG_ENV=()
    local -a CFG_UNKNOWN=() CFG_ERRORS=() CFG_WARNINGS=() CFG_IGNORED=()
    local _CFG_CS=0
    _cfg_parse_file "$f" envfile || true
    for e in "${CFG_ERRORS[@]+"${CFG_ERRORS[@]}"}"; do RENV_ERRORS+=("$e"); done
    for e in "${CFG_WARNINGS[@]+"${CFG_WARNINGS[@]}"}"; do RENV_WARNINGS+=("$e"); done
    while IFS= read -r k; do
        [[ -n "$k" ]] || continue
        k="${k#* }"
        if _restic_env_refused "$k"; then
            RENV_ERRORS+=("$f:${CFG_LINE[$k]}: $k may not be set here: it changes what runs, pbo sets it for restic itself, or it is one of pbo's own names (a config key belongs in the config)")
            continue
        fi
        RENV_KEYS+=("$k"); _RENV_VAL[$k]="${CFG_VAL[$k]}"
    done < <(for k in "${!CFG_LINE[@]}"; do printf '%s %s\n' "${CFG_LINE[$k]}" "$k"; done | sort -n)
    (( ${#RENV_ERRORS[@]} == 0 ))
}

# _restic_env_check: load_config's check of RESTIC_ENV_FILE (when this file is
# loaded). It keeps the key names and the findings and drops the values, which
# only the restic subshells read again. A bad file stops pbo like a config line
# it refuses (78), except for the commands that diagnose it (config, doctor,
# version, help, the status block of _post-install) and `catalog _umount`, pbo-mount.service's cleanup, which runs
# no restic and must lazily unmount a dead FUSE mount whatever the file says:
# they run, and _restic_pf refuses to start restic.
_restic_env_check() {
    _restic_env_read || true
    _RENV_VAL=()
    (( ${#RENV_ERRORS[@]} )) || return 0
    case "${PBO_COMMAND:-}" in config|doctor|version|help|_post-install) return 0 ;; esac
    [[ "${PBO_COMMAND:-}" == catalog && "${PBO_SUBCOMMAND:-}" == _umount ]] && return 0
    local e n=0
    printf 'pbo: RESTIC_ENV_FILE cannot be used:\n' >&2
    for e in "${RENV_ERRORS[@]}"; do (( n++ < 3 )) || break; printf '  %s\n' "$e" >&2; done
    printf "pbo: run 'pbo config check' or 'pbo doctor' for details\n" >&2
    exit "$EX_CONFIG"
}

# _restic_env_export: in the subshell of one restic call, read the file again
# (it may have changed since load_config checked it) → _RENV_ARGS, its
# variables as KEY=VALUE words for env(1). Never assigned in this shell: what
# the file holds reaches restic alone and cannot change a variable pbo expands
# for the call (RESTIC_BIN, the options, the rest-server password file).
_restic_env_export() {
    local k
    _RENV_ARGS=()
    if ! _restic_env_read; then
        printf 'pbo: restic not run: RESTIC_ENV_FILE: %s\n' "${RENV_ERRORS[0]}" >&2
        return "$EX_CONFIG"
    fi
    for k in "${RENV_KEYS[@]+"${RENV_KEYS[@]}"}"; do _RENV_ARGS+=("$k=${_RENV_VAL[$k]}"); done
    _RENV_VAL=()
    return 0
}

# _restic <repo> <args...>: restic against a repo with the configured password
# file. _restic_pf <password file> <repo> <args...>: the same with another one
# (rotate-key). Everything restic gets beyond the config's values (the
# rest-server login, RESTIC_ENV_FILE) is set inside the subshell only, the
# file's variables on restic's command (env) alone. Every restic call that
# opens a repo goes through _restic_pf; `restic version` and `--help`, which
# need no backend, go through _restic_bin (tests/portability.sh checks that
# nothing else runs RESTIC_BIN).
_restic() { _restic_pf "$RESTIC_PASSWORD_FILE" "$@"; }
_restic_pf() {
    local pf="$1"; shift
    _restic_opts "$1"
    # load_config found the file unusable (a command that diagnoses it runs on)
    if [[ -n "${RENV_ERRORS[0]+x}" ]]; then
        printf 'pbo: restic not run: RESTIC_ENV_FILE: %s\n' "${RENV_ERRORS[0]}" >&2
        return "$EX_CONFIG"
    fi
    # the program, its options and the cache, taken from the config before
    # anything of RESTIC_ENV_FILE is read
    local bin="$RESTIC_BIN" cache="$RESTIC_CACHE_DIR" opts=("${RESTIC_OPTS[@]+"${RESTIC_OPTS[@]}"}")
    # _RESTIC_WRAP: a command restic runs under (the probe's timeout); empty
    # for every other call
    ( _restic_env_export || exit "$EX_CONFIG"
      _restic_rest_env
      exec env -- "${_RENV_ARGS[@]+"${_RENV_ARGS[@]}"}" \
          RESTIC_PASSWORD_FILE="$pf" RESTIC_FROM_PASSWORD_FILE="$pf" RESTIC_CACHE_DIR="$cache" \
          "${_RESTIC_WRAP[@]+"${_RESTIC_WRAP[@]}"}" "$bin" -r "$1" "${opts[@]+"${opts[@]}"}" "${@:2}" )
}
_RESTIC_WRAP=()

# _restic_probe REPO [PASSWORD_FILE] → RPROBE, RPROBE_MSG: is there a restic
# repo at REPO, and does the key open it? RPROBE is
#   exists    the repo is there and PASSWORD_FILE opens it (without
#             PASSWORD_FILE: the repo is there; a throwaway key was tried)
#   wrongkey  the repo is there, PASSWORD_FILE does not open it
#   absent    there is no repo at REPO
#   unknown   it cannot be told (the target unreachable, a timeout, a
#             refused RESTIC_ENV_FILE); RPROBE_MSG says why
# Read only: `cat config` with --no-lock and --no-cache (no lock file in the
# repo, no cache directory made), under a timeout (a rest-server that is down
# is retried for minutes). restic >= 0.17 exits 10 for a missing repo and 12
# for a wrong password; 0.14 to 0.16 exit 1 for both and say which on stderr:
# "wrong password or no key found", or "unable to open config file:" (then
# "Is there a repository at the following location?") with the backend's
# not-exist error: a directory "stat <repo>/config: no such file or
# directory", SFTP "Lstat: file does not exist", a rest-server
# "<config/> does not exist" (or "404 Not Found"). The "Is there a
# repository" line alone decides nothing: restic prints it after a refused
# login or a network error too.
# When neither the exit status nor the message decides:
#  - a rest-server is asked itself: a HEAD of <url>/config with the login
#    restic gets; 404 is absent, any other answer leaves it unknown. With
#    restic older than 0.17 that is asked first, since its backend retries
#    the 404 until the probe's timeout;
#  - a directory repo is judged by its config file (restic writes it first on
#    init, removes it never), but only on a real ENOENT: the directory (or its
#    nearest existing parent) searchable and readable, and no access or
#    transport error from restic (permission denied, a stale NFS handle, an
#    I/O error, a dead mount). Anything else proves nothing: an NFS export
#    with root_squash fails the same stat for a repo that is there;
#  - another backend stays unknown, and the caller asks instead of guessing.
_restic_probe() {
    local repo="$1" pf="${2:-}" rc=0 err loc d v heads=0 tmo=0
    local -a wrap=()
    RPROBE=unknown RPROBE_MSG=''
    [[ -n "$repo" ]] || { RPROBE_MSG='no repo configured'; return 0; }
    if [[ "$repo" == rest:http://* || "$repo" == rest:https://* ]]; then
        v="$(_restic_version)"
        if [[ -n "$v" ]] && ! _version_ge "$v" 0.17; then
            heads=1
            [[ "$(_restic_rest_head_config "$repo")" != 404 ]] || { RPROBE=absent; return 0; }
        fi
    fi
    command -v timeout >/dev/null 2>&1 && wrap=(timeout -k 5 "$RESTIC_PROBE_TIMEOUT")
    if [[ -n "$pf" ]]; then
        err="$(_RESTIC_WRAP=("${wrap[@]+"${wrap[@]}"}"); _restic_pf "$pf" "$repo" --no-lock --no-cache cat config 2>&1 >/dev/null)" || rc=$?
    else
        # a key no repo has: restic gets as far as the key check only when the
        # repo's config file is there. Never written to a file.
        err="$(_RESTIC_WRAP=("${wrap[@]+"${wrap[@]}"}")
               _restic_pf <(printf 'pbo-probe-%s-%s-%s\n' "${SRANDOM:-$RANDOM}" "${SRANDOM:-$RANDOM}" "$$") \
                   "$repo" --no-lock --no-cache cat config 2>&1 >/dev/null)" || rc=$?
    fi
    # a found repo without a key to try is "exists": the throwaway key is
    # expected to fail
    local found=wrongkey; [[ -n "$pf" ]] || found=exists
    case "$rc" in
        0|11) RPROBE=exists; return 0 ;;   # 11: the lock failed, after the key opened the repo
        10) RPROBE=absent; return 0 ;;
        12) RPROBE="$found"; return 0 ;;
        124|137) tmo=1 ;;
    esac
    if (( ! tmo )); then
        if [[ "$err" == *"wrong password or no key found"* ]]; then RPROBE="$found"; return 0; fi
        if [[ "$err" == *"unable to open config file"* ]] \
           && [[ "$err" == *"no such file or directory"* || "$err" == *"file does not exist"* \
                 || "$err" == *"<config/> does not exist"* || "$err" == *"404 Not Found"* ]]; then
            RPROBE=absent; return 0
        fi
    fi
    case "$repo" in
        rest:http://*|rest:https://*)
            # also after a timeout: restic 0.14 to 0.16 retry the 404 until then
            if (( ! heads )) && [[ "$(_restic_rest_head_config "$repo")" == 404 ]]; then RPROBE=absent; return 0; fi ;;
        /*|local:/*)
            # not after a timeout (a hung mount hangs the stat as well), nor
            # after an access or transport error: the stat below would fail
            # the same way for a repo that is there
            loc="${repo#local:}"
            while [[ "$loc" == */ && "$loc" != / ]]; do loc="${loc%/}"; done
            if (( ! tmo )) && [[ "$err" != *[Pp]ermission\ denied* && "$err" != *[Ss]tale* && "$err" != *[Ii]nput/output\ error* \
                                 && "$err" != *"not connected"* && "$err" != *[Tt]ransport\ endpoint* && "$err" != *[Hh]ost\ is\ down* ]]; then
                # the nearest existing directory, climbing only past names
                # that are not there (ENOENT); another stat error proves nothing
                d="$loc"
                while [[ ! -e "$d" && ! -L "$d" ]]; do
                    _restic_enoent "$d" || { d=''; break; }
                    if [[ "$d" == /*/* ]]; then d="${d%/*}"; else d=/; fi
                done
                if [[ -n "$d" && -d "$d" && -x "$d" && -r "$d" ]] \
                   && { [[ "$d" != "$loc" ]] || { [[ ! -e "$loc/config" && ! -L "$loc/config" ]] && _restic_enoent "$loc/config"; }; }; then
                    RPROBE=absent; return 0
                fi
            fi ;;
    esac
    if (( tmo )); then RPROBE_MSG="restic did not answer within ${RESTIC_PROBE_TIMEOUT}s"; return 0; fi
    RPROBE_MSG="$(_mask_url "$(grep -m1 -v '^[[:space:]]*$' <<<"$err")")"
    [[ -n "$RPROBE_MSG" ]] || RPROBE_MSG="restic exited $rc"
    return 0
}

# _restic_enoent PATH: the stat of PATH fails with ENOENT (no such file or
# directory), not with EACCES, ESTALE, EIO or another error that says nothing
# about whether it is there. stat's message, in the C locale.
_restic_enoent() {
    local e
    e="$(LC_ALL=C stat -- "$1" 2>&1 >/dev/null)" && return 1
    [[ "$e" == *"No such file or directory"* ]]
}

# _restic_rest_head_config REPO → the HTTP status of a HEAD of <url>/config on
# the rest-server REPO names ("000": no answer). The REST API answers 404 for
# a repo without a config file. The login is the one restic gets: the
# configured RESTIC_REST_USERNAME and its password file, else the user and
# password in the URL; handed to curl on stdin (-K -), never on its command
# line (ps), and the URL curl gets carries none.
_restic_rest_head_config() {
    local url="${1#rest:}" base user='' pw='' ui q
    local -a args=(-s -o /dev/null -I -w '%{http_code}' -m 10)
    command -v curl >/dev/null 2>&1 || { printf '000'; return 0; }
    base="$(_rest_base_url "$1")"
    [[ -n "$base" ]] || { printf '000'; return 0; }
    [[ -n "${RESTIC_CACERT:-}" ]] && args+=(--cacert "$RESTIC_CACERT")
    if [[ -n "${RESTIC_REST_USERNAME:-}" ]]; then
        # _rest_password stops pbo on an unreadable file: here that is no answer
        [[ -z "${RESTIC_REST_PASSWORD_FILE:-}" || -r "$RESTIC_REST_PASSWORD_FILE" ]] || { printf '000'; return 0; }
        user="$RESTIC_REST_USERNAME"; pw="$(_rest_password)"
    elif [[ "$url" =~ ^https?://([^/@]+)@ ]]; then
        # percent-encoded in the URL, as restic decodes it (a backslash kept)
        ui="${BASH_REMATCH[1]//\\/\\\\}"; ui="$(printf '%b' "${ui//%/\\x}")"
        user="${ui%%:*}"; [[ "$ui" != *:* ]] || pw="${ui#*:}"
    fi
    if [[ -n "$user" ]]; then
        # a quoted value in curl's config: \ and " escaped
        q="$user:$pw"; q="${q//\\/\\\\}"; q="${q//\"/\\\"}"
        printf 'user = "%s"\n' "$q" | curl "${args[@]}" -K - "$base/config" 2>/dev/null || true
    else
        curl "${args[@]}" "$base/config" 2>/dev/null || true
    fi
    return 0
}
# how long the probe waits for restic (seconds): long enough for a slow SFTP
# login, short enough that a target that is down does not stall setup
readonly RESTIC_PROBE_TIMEOUT=60

# _restic_init_plan: `pbo --dry-run init --repos-only` (and the repos of `pbo
# init --plan`, lib/init.sh): what `pbo init` would do with each repo, from
# _restic_probe, and nothing written (main() starts it without ensure_dirs,
# log or audit files; restic runs with --no-lock and --no-cache).
# The exit status is the one init would end with where the probe can tell:
# 78 without a readable DR key or with a key that does not open a repo, 75
# while a cache move is unfinished or where its guard would refuse the
# repo, 69 when a repo cannot be checked, else 0.
_restic_init_plan() {
    _restic_init_plan_r
    if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then json_emit "$(_restic_init_plan_json)"; fi
    # each repo's line above says why: no "stopped unexpectedly" on top
    (( RIP_RC == 0 )) || PBO_ERROR_LOGGED=1
    return "$RIP_RC"
}

# _restic_init_plan_r → RIP_ROWS ("tier<US>repo<US>state<US>action" per repo),
# RIP_RC (the exit status above), RIP_HASKEY (1: the DR key file is readable);
# each repo's line logged (not with --json). RIP_KEY: a DR key that is to be
# written first (the plan of `pbo init`: generated, or given in the answers):
# the repos are probed with it, and a missing key file is no stop.
# RIP_OFFSITE_PENDING: the plan of `pbo init` only plans a file restic needs
# for the offsite repo (why, in words): that repo is not probed (state
# pending), init checks it when it runs. Both are set by lib/init.sh around
# the call only, never taken from the environment (reset here).
RIP_KEY='' RIP_OFFSITE_PENDING=''
_restic_init_plan_r() {
    declare -F _cm_block >/dev/null && _cm_block "restic init"
    local pf="$RESTIC_PASSWORD_FILE" haskey=1 rc=0 tier repo how act st newkey=0
    local -a tiers=()
    RIP_ROWS=()
    [[ -n "${RIP_KEY:-}" ]] && newkey=1
    [[ -r "$pf" ]] || haskey=0
    RIP_HASKEY="$haskey"
    [[ "${LOCAL_REPO:-true}" == true ]] && tiers+=(cache)
    [[ "${OFFSITE_ENABLED:-true}" == true && -n "${RESTIC_OFFSITE_REPO:-}" ]] && tiers+=(offsite)
    if (( ! haskey && ! newkey )); then log_warn "[dry-run] init: no readable DR key $pf: init would stop (exit $EX_CONFIG)"; rc=$EX_CONFIG; fi
    for tier in "${tiers[@]+"${tiers[@]}"}"; do
        if [[ "$tier" == cache ]]; then repo="$RESTIC_CACHE_REPO" how='restic init'
        else
            repo="$RESTIC_OFFSITE_REPO" how='restic init'
            [[ "${LOCAL_REPO:-true}" != true ]] || how+=" --copy-chunker-params --from-repo $(_mask_url "$RESTIC_CACHE_REPO")"
            if [[ -n "${RIP_OFFSITE_PENDING:-}" ]]; then
                act="checked when init runs, after the target step writes what restic needs for it (${RIP_OFFSITE_PENDING}): created there if absent ($how)"
                RIP_ROWS+=("$tier"$'\x1f'"$repo"$'\x1f'pending$'\x1f'"$act")
                [[ "${JSON_OUTPUT:-0}" == 1 ]] || log_info "[dry-run] init: $tier repo $(_mask_url "$repo"): $act"
                continue
            fi
        fi
        if (( newkey )); then _restic_probe "$repo" <(printf '%s\n' "$RIP_KEY")
        elif (( haskey )); then _restic_probe "$repo" "$pf"
        else _restic_probe "$repo"; fi
        st="$RPROBE"
        case "$st" in
            exists)   if (( haskey || newkey )); then act="kept (it exists, the DR key opens it)"
                      else act="a repo exists there: init needs its DR key in $pf"; fi ;;
            wrongkey) act="init would fail: a repo exists there, and the DR key in $pf does not open it"; rc=$EX_CONFIG ;;
            absent)
                act="would be created ($how)"
                # restic_init makes a missing CACHE_DIR first (_cache_dir_ensure)
                if [[ "$tier" == cache && "${repo#local:}" == "${CACHE_DIR%/}"/* && ! -d "$CACHE_DIR" ]]; then
                    act+=", after CACHE_DIR $CACHE_DIR (with the permission table's mode)"
                fi
                if declare -F _cm_init_guard >/dev/null && ! _cm_init_guard "$repo" >/dev/null 2>&1; then
                    act="would not be created: ${CM_INIT_MSG:-refused}"; st=refused; rc=$EX_TEMPFAIL
                fi ;;
            *)        act="cannot be checked: $RPROBE_MSG"; (( rc )) || rc=$EX_UNAVAILABLE ;;
        esac
        RIP_ROWS+=("$tier"$'\x1f'"$repo"$'\x1f'"$st"$'\x1f'"$act")
        [[ "${JSON_OUTPUT:-0}" == 1 ]] || log_info "[dry-run] init: $tier repo $(_mask_url "$repo"): $act"
    done
    (( ${#tiers[@]} )) || { [[ "${JSON_OUTPUT:-0}" == 1 ]] || log_info "[dry-run] init: no repo configured (LOCAL_REPO=${LOCAL_REPO:-true}, no offsite repo)"; }
    RIP_RC="$rc"
    return 0
}

# _restic_init_plan_json → the object of `pbo --dry-run --json init`: status,
# ok, engine, dr_key and a repos list (tier, repo, state, action), from
# _restic_init_plan_r
_restic_init_plan_json() {
    printf '%s\n' "${RIP_ROWS[@]+"${RIP_ROWS[@]}"}" | jq -R -s -c --argjson rc "$RIP_RC" --argjson key "$( ((RIP_HASKEY)) && echo true || echo false )" '
        split("\n") | map(select(length > 0) | split("\u001f") | {tier: .[0], repo: .[1], state: .[2], action: .[3]})
        | {status: (if $rc == 0 then "dry_run" else "failed" end), ok: ($rc == 0), engine: "restic", dr_key: $key, repos: .}'
}
# _restic_bin <args...>: restic without a repo (version, --help): no
# credentials, no backend environment.
_restic_bin() { "$RESTIC_BIN" "$@"; }

# _restic_version → the version of RESTIC_BIN ("0.18.0"; a "-dev" or other
# suffix dropped), empty when it does not run.
_restic_version() {
    local v
    v="$(_restic_bin version 2>/dev/null | awk '$1 == "restic" { print $2; exit }')" || v=''
    v="${v%%[-+~]*}"
    [[ "$v" =~ ^[0-9]+(\.[0-9]+)*$ ]] && printf '%s' "$v"
    return 0
}

# _restic_w: _restic for WRITE ops (backup/copy/forget/prune/init). Adds
# --retry-lock so a short overlap with another restic process (another node's
# backup, a manual check) waits instead of failing outright. Read paths keep
# plain _restic so status/list never hang behind a long prune.
# --retry-lock needs restic >= 0.16; older binaries just fail fast as before.
_restic_has_retry_lock() {
    if [[ -z "${_RESTIC_RETRY_LOCK_OK:-}" ]]; then
        if _restic_bin --help 2>/dev/null | grep -q -- '--retry-lock'; then _RESTIC_RETRY_LOCK_OK=1
        else _RESTIC_RETRY_LOCK_OK=0; fi
    fi
    [[ "$_RESTIC_RETRY_LOCK_OK" == 1 ]]
}
_restic_w() {                  # _restic_w <repo> <args...>
    if [[ -n "${RESTIC_RETRY_LOCK:-}" ]] && _restic_has_retry_lock; then
        _restic "$1" --retry-lock "$RESTIC_RETRY_LOCK" "${@:2}"
    else
        _restic "$@"
    fi
}

# _restic_lock_msg <file>: if restic's output says the repo was locked, print the
# holder line ("repository is already locked exclusively by PID ... on <host>").
# Lets a failure say "repo locked" instead of a misleading "init failed".
_restic_lock_msg() {
    grep -m1 -oE 'repository is already locked.*' "$1" 2>/dev/null
}

# Newest vzdump archive for a vmid in a dumpdir, .tar (lxc) or .vma (qemu).
# Uses find (returns 0 on no match) instead of a two-glob `ls` (which returns
# non-zero when one glob misses → trips set -e/pipefail on the assignment).
_newest_dump() {               # <dir> <vmid> → path (empty if none)
    find "$1" -maxdepth 1 -type f \
        \( -name "vzdump-*-$2-*.tar" -o -name "vzdump-*-$2-*.vma" \) \
        -printf '%T@\t%p\n' 2>/dev/null | sort -rn | head -1 | cut -f2-
}

# _restic_lock_die <jobfile> <what>: die with a "repo locked" reason if that is
# why the step failed; otherwise return and let the caller's generic die run.
# (`|| true`: no lock line is the normal case, and under errexit a failing
# assignment would end pbo here, before the caller's die says what failed.)
_restic_lock_die() {
    local lm; lm="$(_restic_lock_msg "$1")" || true
    [[ -n "$lm" ]] || return 0
    die "$EX_TEMPFAIL" "$2 failed: repo locked ($lm), see $1"
}

# Primary READ repo (list/restore/prune): offsite if enabled, otherwise cache.
# PBO_REPO=cache|offsite overrides the pick (used by `status` to query each tier
# separately); it is an env var, not a config key, so it survives load_config.
_restic_read_repo() {
    case "${PBO_REPO:-}" in
        cache)   printf '%s' "$RESTIC_CACHE_REPO";   return ;;
        offsite) printf '%s' "$RESTIC_OFFSITE_REPO"; return ;;
    esac
    if [[ "${OFFSITE_ENABLED:-true}" == "true" && -n "${RESTIC_OFFSITE_REPO:-}" ]]; then
        printf '%s' "$RESTIC_OFFSITE_REPO"
    else
        printf '%s' "$RESTIC_CACHE_REPO"
    fi
}

# --- the tier a restore reads (restore, fetch, test-restore, restore-host) ---
# READ_TIER: the tier `--tier` named; empty: the pick of _restic_read_repo.
# RX_STRICT=1: read that one tier and no other (test-restore proves the tier it
# reads; a fallback would record a passing test for the wrong one).
READ_TIER='' RX_STRICT=0

# _tier_on <cache|offsite>: the tier is part of this setup and has a repo: the
# cache tier when LOCAL_REPO keeps a local repo, offsite when it is enabled.
_tier_on() {
    case "$1" in
        cache)   [[ "${LOCAL_REPO:-true}" == true && -n "${RESTIC_CACHE_REPO:-}" ]] ;;
        offsite) [[ "${OFFSITE_ENABLED:-true}" == true && -n "${RESTIC_OFFSITE_REPO:-}" ]] ;;
        *) return 1 ;;
    esac
}
_tier_repo() {
    case "$1" in cache) printf '%s' "${RESTIC_CACHE_REPO:-}" ;; offsite) printf '%s' "${RESTIC_OFFSITE_REPO:-}" ;; esac
}
# _read_tier_set <value> <command>: take a --tier value (a usage error when the
# value is no tier, or names one this setup does not have)
_read_tier_set() {
    case "$1" in cache|offsite) ;; *) die "$EX_USAGE" "$2: --tier takes cache or offsite, not '${1}'" ;; esac
    if ! _tier_on "$1"; then
        if [[ "$1" == cache ]]; then die "$EX_USAGE" "$2: --tier cache: there is no cache tier (LOCAL_REPO=${LOCAL_REPO:-true}, RESTIC_CACHE_REPO=${RESTIC_CACHE_REPO:-<not set>})"
        else die "$EX_USAGE" "$2: --tier offsite: there is no offsite tier (OFFSITE_ENABLED=${OFFSITE_ENABLED:-true}, RESTIC_OFFSITE_REPO=$(_mask_url "${RESTIC_OFFSITE_REPO:-<not set>}"))"; fi
    fi
    READ_TIER="$1"
}
# _read_tiers_r → RT_R: the tiers to read a snapshot from, in order.
#  PBO_REPO=cache|offsite (environment): that tier alone, as it always was.
#  --tier T: T first. Otherwise the tier _restic_read_repo picks (offsite
#  when it is enabled, else the cache) first.
#  Then the other tier when it is on, unless RX_STRICT: a restore still
#  works while the offsite target is down (from the cache), or after the cache
#  retention dropped the snapshot (from offsite).
RT_R=()
_read_tiers_r() {
    local first other
    RT_R=()
    case "${PBO_REPO:-}" in cache|offsite) RT_R=("$PBO_REPO"); return 0 ;; esac
    if [[ -n "$READ_TIER" ]]; then first="$READ_TIER"
    elif _tier_on offsite; then first=offsite
    else first=cache; fi
    RT_R=("$first")
    (( RX_STRICT )) && return 0
    other=cache; [[ "$first" == cache ]] && other=offsite
    if _tier_on "$other" && [[ "$(_tier_repo "$other")" != "$(_tier_repo "$first")" ]]; then RT_R+=("$other"); fi
    return 0
}

# Primary WRITE repo (backup): cache in cached mode, otherwise offsite directly.
_restic_write_repo() {
    if [[ "${LOCAL_REPO:-true}" == "true" ]]; then printf '%s' "$RESTIC_CACHE_REPO"
    else printf '%s' "$RESTIC_OFFSITE_REPO"; fi
}

# Ensure repo (init if not present). Extra args → init.
# The existence check runs with --no-lock: `cat config` otherwise takes a repo
# lock, fails while a prune holds it, and the repo looked missing → a bogus init
# → "init failed". Returns 3 if the repo is locked, not missing.
_restic_ensure() {             # _restic_ensure <repo> [init-args...]
    local repo="$1"; shift
    _restic "$repo" --no-lock cat config >/dev/null 2>&1 && return 0
    # never an empty repo where a cache move left the cache, while one is
    # unfinished, or at a path the config no longer names (returns 4)
    if declare -F _cm_init_guard >/dev/null; then _cm_init_guard "$repo" || return $?; fi
    log_info "restic: init repo $repo"
    local errf rc=0; errf="$(mktemp)"
    _restic_w "$repo" init "$@" 2>"$errf" >&2 || rc=$?
    if (( rc != 0 )); then
        local lm; lm="$(_restic_lock_msg "$errf")"
        sed 's/^/    restic: /' "$errf" >&2
        rm -f "$errf"
        [[ -n "$lm" ]] && { RESTIC_LOCK_MSG="$lm"; return 3; }
        return "$rc"
    fi
    rm -f "$errf"
}

# _restic_init_die <tier> <rc>: tell "locked" apart from a real init failure.
_restic_init_die() {
    if [[ "$2" == 4 ]]; then
        die "$EX_TEMPFAIL" "restic: no $1 repo was created: ${CM_INIT_MSG:-refused}"
    fi
    if [[ "$2" == 3 ]]; then
        die "$EX_TEMPFAIL" "restic: $1 repo is locked by another process (${RESTIC_LOCK_MSG:-unknown}), not an init error. Is a prune or check running?"
    fi
    die "$EX_SOFTWARE" "restic: $1 repo init failed"
}

# ---------------------------------------------------------------------------
# The repository id per tier. Only `pbo init` (restic_init) creates a repo;
# backup, batch, ingest and the host backup open the one that is there
# (_restic_require) and stop when it is missing. A repo that does not open is
# never "new": it is a disk that is not mounted, a path that changed, a backend
# that is down, and a fresh empty repo there would take the night's backups
# (and, as the cache, give offsite new chunker parameters, so every copy
# uploads everything again). The id restic gives a repo at init
# (`cat config`) is kept in STATE_DIR/repo-id/<tier> when init creates or
# opens it, or when pbo first opens it after an upgrade (trust on first use: a
# host that works goes on working), together with the place (the repo as the
# config names it). A repo with another id at the SAME place is refused until
# `pbo init` is run for it: that is the disk that did not come up, the empty
# repo someone made there. A config that names another place was changed on
# purpose (`pbo config set`, an edit): the repo there is recorded, with a
# warning. A cache move takes the repo along, id and all.
# ---------------------------------------------------------------------------
_repo_id_file() { printf '%s/repo-id/%s' "${STATE_DIR%/}" "$1"; }

# _repo_id_recorded <tier> → the id recorded for <tier> (empty: none)
_repo_id_recorded() {
    local f; f="$(_repo_id_file "$1")"
    [[ -r "$f" ]] || return 0
    head -n 1 -- "$f" 2>/dev/null | tr -cd '0-9a-f'
}
# _repo_id_place <tier> → the place recorded with it (the masked repo string)
_repo_id_place() {
    local f; f="$(_repo_id_file "$1")"
    [[ -r "$f" ]] || return 0
    sed -n 2p -- "$f" 2>/dev/null
}

# _repo_id_write <tier> <repo> <id> <why>: record it (atomic, 0600)
_repo_id_write() {
    local f; f="$(_repo_id_file "$1")"
    # through the one atomic writer (lib/common.sh): flushed before and after
    # the rename, so a power cut right after init never leaves an empty
    # record that the next repo found there would fill
    # (input by process substitution, not a pipe: _AW_ERR must reach this shell)
    if _atomic_write --mkdir 0700 "$f" 0600 < <(printf '%s\n%s\n' "$3" "$(_mask_url "$2")"); then
        audit_log "repo: $1 repo id ${3:0:12} recorded ($4)"
        return 0
    fi
    log_warn "repo: could not record the $1 repo's id in $f ($_AW_ERR): pbo cannot tell this repo from another one at $(_mask_url "$2") until it can"
    return 0
}

# _restic_repo_id_r <repo> → RID_R (the repo's id) and RID_WHY (restic's last
# error line when the repo does not open). 1 = it does not open.
RID_R='' RID_WHY=''
_restic_repo_id_r() {
    local errf out rc=0
    RID_R='' RID_WHY='restic failed'
    errf="$(mktemp)"
    out="$(_restic "$1" --no-lock cat config 2>"$errf")" || rc=$?
    local last; last="$(grep -v '^[[:space:]]*$' "$errf" 2>/dev/null | tail -n 1)"
    [[ -z "$last" ]] || RID_WHY="$last"
    rm -f "$errf"
    (( rc == 0 )) || return 1
    RID_R="$(jq -r '.id // empty' <<<"$out" 2>/dev/null | tr -cd '0-9a-f')"
    [[ -n "$RID_R" ]] || { RID_WHY="its config has no id"; return 1; }
    return 0
}

# _repo_verify <tier> <repo> → 0: the repo opens and is the recorded one
# (recorded now when nothing was); 1: it does not open; 2: it has another id.
# RV_MSG says why. A repo once verified is not asked again in this process.
declare -gA RV_DONE=()
RV_MSG=''
_repo_verify() {
    local tier="$1" repo="$2" rec
    RV_MSG=''
    [[ "${RV_DONE[$tier]:-}" == "$repo" ]] && return 0
    if ! _restic_repo_id_r "$repo"; then
        local gone=''; [[ "$tier" == cache ]] && gone="$(_cache_repo_gone_msg "$repo")"
        if [[ -n "$gone" ]]; then RV_MSG="$gone"
        elif [[ "$tier" == cache ]]; then
            RV_MSG="the cache repo $(_mask_url "$repo") does not open ($RID_WHY): is the disk it is on mounted? pbo backs up into an existing repo only; 'pbo init' creates one"
            local rp="${repo#local:}"
            if [[ "$rp" == /* ]]; then
                _mount_missing_r "$rp"
                [[ -z "$MM_R" ]] || RV_MSG+=" ($MM_R is $MM_WHY)"
            fi
        else
            RV_MSG="the offsite repo $(_mask_url "$repo") does not open ($RID_WHY): unreachable, wrong password, or not there? pbo backs up into an existing repo only; 'pbo init' creates one"
        fi
        return 1
    fi
    rec="$(_repo_id_recorded "$tier")"
    if [[ -z "$rec" && "${DRY_RUN:-0}" == 1 ]]; then
        :   # a dry run writes nothing; the first real run records it
    elif [[ -z "$rec" ]]; then
        _repo_id_write "$tier" "$repo" "$RID_R" "first opened by pbo ${PBO_COMMAND:-}"
    elif [[ "$(_repo_id_place "$tier")" != "$(_mask_url "$repo")" ]]; then
        # the config names another place than the record: changed on purpose
        # (a cache move keeps the id, only the place is new)
        [[ "$rec" == "$RID_R" || "${DRY_RUN:-0}" == 1 ]] \
            || log_warn "repo: the $tier repo is $(_mask_url "$repo") now (the config changed), id ${RID_R:0:12}; it was $(_repo_id_place "$tier"), id ${rec:0:12}"
        [[ "${DRY_RUN:-0}" == 1 ]] || _repo_id_write "$tier" "$repo" "$RID_R" "the config names this place now"
    elif [[ "$rec" != "$RID_R" ]]; then
        RV_MSG="the $tier repo at $(_mask_url "$repo") has the id ${RID_R:0:12}, but pbo backed up to ${rec:0:12} at this place ($(_repo_id_file "$tier")): it is another repo (a disk that was replaced or not mounted, an empty repo made there). If it is the repo to use from now on, 'pbo init' takes it"
        return 2
    fi
    RV_DONE[$tier]="$repo"
    return 0
}

# _restic_require <op>: the write repo (the cache in cached mode, else
# offsite) opens and is the recorded one, or <op> stops: 69 when it does not
# open, 78 when it is another repo. Nothing is created (see above). Offsite in
# cached mode is not asked here: an offsite outage still leaves the backup in
# the cache, and the copy verifies it (_upload_copy).
_restic_require() {
    local op="$1" tier=offsite repo rc=0
    declare -F _cm_block >/dev/null && _cm_block "$op"
    [[ -r "$RESTIC_PASSWORD_FILE" ]] || die "$EX_CONFIG" "$op: missing password file $RESTIC_PASSWORD_FILE (0600)"
    repo="$(_restic_write_repo)"
    [[ "$repo" == "${RESTIC_CACHE_REPO:-}" && "${LOCAL_REPO:-true}" == true ]] && tier=cache
    [[ -n "$repo" ]] || die "$EX_CONFIG" "$op: no repo to back up to (RESTIC_OFFSITE_REPO is empty and LOCAL_REPO=false)"
    _repo_verify "$tier" "$repo" || rc=$?
    (( rc == 0 )) && return 0
    (( rc == 2 )) && die "$EX_CONFIG" "$op: refused: $RV_MSG"
    die "$EX_UNAVAILABLE" "$op: $RV_MSG"
}

# restic_init, init cache and/or offsite repo (onboarding, idempotent). The
# one place a repo is created; it records the id of each repo it created or
# opened (the operator's choice: a different one replaces the record, said
# in the log and the audit log).
restic_init() {
    declare -F _cm_block >/dev/null && _cm_block "restic init"
    [[ -r "$RESTIC_PASSWORD_FILE" ]] || die "$EX_CONFIG" "restic: missing password file $RESTIC_PASSWORD_FILE (0600)"
    if [[ "${LOCAL_REPO:-true}" == "true" ]]; then
        # a cache repo below CACHE_DIR: the cache with its permissions first,
        # not one restic would make on the way (0700, no ACL entry for a CT)
        local cr="${RESTIC_CACHE_REPO#local:}"
        [[ "$cr" != "${CACHE_DIR%/}"/* ]] || _cache_dir_ensure init
        _restic_ensure "$RESTIC_CACHE_REPO" || _restic_init_die cache $?
        _repo_id_take cache "$RESTIC_CACHE_REPO"
    fi
    if [[ "${OFFSITE_ENABLED:-true}" == "true" && -n "${RESTIC_OFFSITE_REPO:-}" ]]; then
        if [[ "${LOCAL_REPO:-true}" == "true" ]]; then
            _restic_ensure "$RESTIC_OFFSITE_REPO" --copy-chunker-params --from-repo "$RESTIC_CACHE_REPO" \
                || _restic_init_die offsite $?
        else
            _restic_ensure "$RESTIC_OFFSITE_REPO" || _restic_init_die offsite $?
        fi
        _repo_id_take offsite "$RESTIC_OFFSITE_REPO"
    fi
}

# _repo_id_take <tier> <repo>: init's record of the repo it made or opened
_repo_id_take() {
    local rec
    _restic_repo_id_r "$2" || { log_warn "restic: the $1 repo was set up but its id could not be read ($RID_WHY); the first backup records it"; return 0; }
    rec="$(_repo_id_recorded "$1")"
    [[ "$rec" == "$RID_R" && "$(_repo_id_place "$1")" == "$(_mask_url "$2")" ]] && return 0
    [[ -z "$rec" || "$rec" == "$RID_R" ]] || log_warn "restic: the $1 repo at $(_mask_url "$2") has the id ${RID_R:0:12}; pbo backed up to ${rec:0:12} until now. From now on it backs up to this one"
    _repo_id_write "$1" "$2" "$RID_R" "init"
    RV_DONE[$1]="$2"
}

# ---------------------------------------------------------------------------
# upload
# ---------------------------------------------------------------------------
# _upload_dumpdir <vmid> <gtype> <dumpdir> <base> <ts> <jobfile> [label]
# The upload half of a backup, shared by rdo_backup, rdo_run_batch and ingest
# (lib/ingest.sh): restic backup of the DIRECTORY <dumpdir> (= $CACHE_DIR/<vmid>,
# a stable path, so `forget --group-by paths` keeps per guest) into the write
# repo with the tags vmid/ts/type (+ keep= from the guest's Proxmox tags, + the
# guest's name from <base>.conf, lib/guest.sh) and --host <node>; in cached mode a restic copy of that one snapshot to offsite;
# then the loose archive is removed (it lives in the repo now). <label> prefixes
# the progress lines ("backup", "ingest"); empty = quiet (batch).
# Returns 0 on success. On failure returns 1 with UD_STAGE=backup|copy (the
# step that failed), UD_LOCK (the restic lock holder when the repo was locked,
# else empty) and UD_MSG (more on why, may be empty). backup: nothing is in a
# repo and the archive stays in <dumpdir>. copy: the snapshot is in the cache,
# not offsite; the loose archive is gone (it is in the cache repo, and a
# plaintext dump has no business staying) and the snapshot is recorded for the
# retry (_copy_pending_mark: `ingest --pending`, run-schedule). UD_KEEP = keep
# tag, UD_NAME = the guest name the snapshot records (name=/nameb64= tag, may
# be empty).
#
# restic's exit 3 ("snapshot created, but some files could not be read") is
# a failure here, never a warning: the snapshot holds one archive written just
# before, and one that was not read whole is no restore point. The snapshot
# restic made is forgotten again, so a retry does not leave two snapshots of
# one ts (retention would count both). The host backup (lib/host.sh) treats
# exit 3 as a warning on purpose: its files are independent, one unreadable
# file does not make the others worthless.
UD_STAGE="" UD_LOCK="" UD_KEEP="" UD_NAME="" UD_MSG=""
_upload_dumpdir() {
    local vmid="$1" gtype="$2" dumpdir="$3" base="$4" ts="$5" jobfile="$6" label="${7:-}"
    UD_STAGE="" UD_LOCK="" UD_KEEP="" UD_NAME="" UD_MSG=""
    local wrepo; wrepo="$(_restic_write_repo)"
    local keep; keep="$(_guest_keep_tag "$vmid")"
    local ktag=(); [[ -n "$keep" ]] && ktag=(--tag "keep=$keep")
    UD_KEEP="$keep"
    if [[ -n "$base" && ! -f "${dumpdir}/${base}" ]]; then
        UD_STAGE=backup; log_warn "upload $vmid: $base is not in $dumpdir"; return 1
    fi
    # the guest's name as backed up (the sidecar), for the views (lib/guest.sh);
    # display data only, no name is no tag
    local gname=""
    [[ -n "$base" ]] && gname="$(_conf_guest_name "$gtype" "${dumpdir}/${base}.conf")"
    [[ -n "$gname" ]] || gname="$(_guest_current_name "$vmid" "$gtype")"
    _guest_name_tag "$gname"
    local ntag=(); [[ -n "$GNT_TAG" ]] && ntag=(--tag "$GNT_TAG")
    UD_NAME="$GNT_NAME"
    [[ -n "$label" ]] && log_info "$label $vmid: restic backup → $wrepo (tags vmid=$vmid,ts=$ts${keep:+,keep=$keep}${GNT_TAG:+,$GNT_TAG})"
    local brc=0
    run_stream "$jobfile" "restic-backup[$vmid]" -- \
            _restic_w "$wrepo" backup "$dumpdir" \
                --tag "vmid=$vmid" --tag "ts=$ts" --tag "type=$gtype" "${ktag[@]+"${ktag[@]}"}" "${ntag[@]+"${ntag[@]}"}" \
                --host "$(_local_node)" || brc=$?
    if (( brc != 0 )); then
        UD_STAGE=backup; UD_LOCK="$(_restic_lock_msg "$jobfile")" || true
        (( brc == 3 )) && _ud_forget_partial "$wrepo" "$vmid" "$ts"
        return 1
    fi
    # cached mode: copy the new snapshot → offsite
    if ! _upload_copy "$vmid" "$ts" "$jobfile" "$label"; then
        UD_STAGE=copy
        rm -f "${dumpdir}"/vzdump-* 2>/dev/null || true
        _copy_pending_mark "$vmid" "$ts"
        return 1
    fi
    # clean up the loose archive (now lives in the repo)
    rm -f "${dumpdir}"/vzdump-* 2>/dev/null || true
    return 0
}

# _ud_forget_partial <repo> <vmid> <ts>: restic exited 3 (some files not
# read): forget the snapshot it made of this archive (see _upload_dumpdir).
# An append-only offsite (OFFSITE_APPEND_ONLY) is never forgotten in from this
# host (_forget_allowed): the incomplete snapshot stays there, and the
# janitor's retention removes it (it is the older of two snapshots of one ts
# once the retry succeeds).
_ud_forget_partial() {
    local repo="$1" vmid="$2" ts="$3" id
    id="$(_restic_snap_id "$repo" "$vmid" "$ts")"
    [[ -n "$id" ]] || return 0
    if ! _forget_allowed "$repo"; then
        UD_MSG="restic could not read every file (exit 3): the incomplete snapshot ${id:0:8} stays for the janitor (offsite is append-only); a retry does not count it as done"
        audit_log "upload vmid=$vmid ts=$ts: incomplete snapshot ${id:0:8} left for the janitor (restic exit 3, offsite append-only)"
        log_warn "upload $vmid: $UD_MSG"
        return 0
    fi
    if _restic_w "$repo" forget "$id" >/dev/null 2>&1; then
        UD_MSG="restic could not read every file (exit 3): the incomplete snapshot ${id:0:8} was forgotten again"
        audit_log "upload vmid=$vmid ts=$ts: incomplete snapshot ${id:0:8} forgotten (restic exit 3)"
    else
        UD_MSG="restic could not read every file (exit 3), and the incomplete snapshot ${id:0:8} could not be forgotten: remove it ('restic forget ${id:0:8}'); a retry does not count it as done"
    fi
    log_warn "upload $vmid: $UD_MSG"
}

# _upload_copy <vmid> <ts> <jobfile> [label] → 0: the snapshot vmid=,ts= was
# copied cache → offsite, or there is no offsite to copy to (not cached
# mode). 1: it was not (UD_LOCK, UD_MSG). The offsite repo must be the
# recorded one (_repo_verify): a copy never goes into another repo that
# happens to answer at that address.
_upload_copy() {
    local vmid="$1" ts="$2" jobfile="$3" label="${4:-}"
    _copy_offsite_on || return 0
    if ! _repo_verify offsite "$RESTIC_OFFSITE_REPO"; then
        UD_MSG="$RV_MSG"; log_warn "copy $vmid: $RV_MSG"
        return 1
    fi
    [[ -n "$label" ]] && log_info "$label $vmid: restic copy cache → offsite"
    if ! run_stream "$jobfile" "restic-copy[$vmid]" -- \
            _restic_w "$RESTIC_OFFSITE_REPO" copy --from-repo "$RESTIC_CACHE_REPO" --tag "vmid=$vmid,ts=$ts"; then
        UD_LOCK="$(_restic_lock_msg "$jobfile")" || true
        return 1
    fi
    return 0
}

# _copy_offsite_on: cached mode with an offsite tier (each new cache snapshot
# is copied there)
_copy_offsite_on() {
    [[ "${LOCAL_REPO:-true}" == "true" && "${OFFSITE_ENABLED:-true}" == "true" && -n "${RESTIC_OFFSITE_REPO:-}" ]]
}

# _restic_snap_id <repo> <vmid> <ts> → the id of the newest snapshot with those
# tags (empty when there is none or the repo cannot be read).
_restic_snap_id() {
    _restic_snap_id_r "$@" || true
    printf '%s' "$RSI_R"
}
# _restic_snap_id_r <repo> <vmid> <ts> → RSI_R (as above); 1 = the repo could
# not be read, which is not "no such snapshot"
RSI_R=''
_restic_snap_id_r() {
    local out
    RSI_R=''
    out="$(_restic "$1" --no-lock snapshots --json --tag "vmid=$2,ts=$3" 2>/dev/null)" || return 1
    jq -e 'type == "array"' >/dev/null 2>&1 <<<"$out" || return 1
    RSI_R="$(jq -r 'if length > 0 then (max_by(.time) | .id // empty) else empty end' <<<"$out" 2>/dev/null)" || RSI_R=''
    return 0
}

# _restic_snap_has <repo> <id> <name> <size>: 0 = the snapshot holds a file
# <name> of <size> bytes (an archive read whole), anywhere in it (the path
# depends on where CACHE_DIR was); 1 = it does not; 2 = the snapshot could not
# be listed (network, I/O, lock), which is not "absent": a caller must not
# forget a snapshot on that.
_restic_snap_has() {
    local out
    out="$(_restic "$1" --no-lock ls --json "$2" 2>/dev/null)" || return 2
    jq -e -s --arg n "$3" --argjson s "$4" 'any(.[]; .type? == "file" and .name? == $n and .size? == $s)' >/dev/null 2>&1 <<<"$out"
}

# _forget_allowed <repo>: this host may forget snapshots in <repo>. Not in an
# append-only offsite (OFFSITE_APPEND_ONLY, lib/appendonly.sh), which only the
# janitor prunes; the write repo is that offsite in offsite-only mode.
_forget_allowed() {
    ! { [[ -n "${RESTIC_OFFSITE_REPO:-}" && "$1" == "$RESTIC_OFFSITE_REPO" ]] && _offsite_append_only; }
}

# --- offsite copies that wait for a retry ------------------------------------
# A snapshot that reached the cache but not offsite is recorded as an empty
# file STATE_DIR/ingest-copy/<vmid>_<ts> (the name since 0.6, when only ingest
# recorded them; backup, batch and the host backup do too since then).
# `pbo ingest --pending` copies exactly the recorded snapshots (never an
# unfiltered copy: that would bring back what offsite retention removed on
# purpose), run-schedule runs it first, the cache retention keeps every
# recorded snapshot until it is offsite (_tier_forget), and doctor counts them.
_copy_pending_dir() { printf '%s/ingest-copy' "${STATE_DIR%/}"; }

# _copy_pending_mark <vmid> <ts>
_copy_pending_mark() {
    local d; d="$(_copy_pending_dir)"
    if ( umask 077; mkdir -p -- "$d" && : > "$d/${1}_${2}" ) 2>/dev/null; then
        log_info "upload $1: ts=$2 is in the cache, not offsite: recorded for the retry ('pbo ingest --pending', the next run-schedule)"
    else
        log_warn "upload $1: could not record ts=$2 for 'pbo ingest --pending' in $d; it is in the cache only: copy it by hand (restic copy --tag vmid=$1,ts=$2)"
    fi
}

# _copy_pending_list → the recorded <vmid>_<ts> names, oldest first.
_copy_pending_list() {
    local d; d="$(_copy_pending_dir)"
    [[ -d "$d" ]] || return 0
    find "$d" -maxdepth 1 -type f -name '*_*' -printf '%T@ %f\n' 2>/dev/null | sort -n | cut -d' ' -f2- || true
}

# _copy_pending_valid <name> → CPV_VMID, CPV_TS: a record's name is
# <vmid>_<ts>, vmid a guest's or host-<node>
_copy_pending_valid() {
    local tsre='^[0-9]{4}_[0-9]{2}_[0-9]{2}-[0-9]{2}_[0-9]{2}_[0-9]{2}$'
    CPV_VMID="${1%%_*}" CPV_TS="${1#*_}"
    [[ "$CPV_VMID" =~ ^([0-9]{1,9}|host-[A-Za-z0-9.-]{1,63})$ && "$CPV_TS" =~ $tsre ]]
}

# _copy_pending_protect_r → CPP_R: "vmid=X ts=Y" per recorded snapshot, one
# per line (empty: nothing recorded); what the cache retention must keep.
# With no offsite tier (_copy_offsite_on false) the records are inert: there
# is nothing to copy to, so they pin nothing (ingest --pending removes them).
_copy_pending_protect_r() {
    local m
    CPP_R=''
    _copy_offsite_on || return 0
    while IFS= read -r m; do
        [[ -n "$m" ]] && _copy_pending_valid "$m" || continue
        CPP_R+="vmid=$CPV_VMID ts=$CPV_TS"$'\n'
    done < <(_copy_pending_list)
}

# ---------------------------------------------------------------------------
# backup
# ---------------------------------------------------------------------------
rdo_backup() {
    local vmid="$1"
    local mode; mode="$(_effective_mode "$vmid")"
    local gtype; gtype="$(_guest_type "$vmid")" || gtype=""   # lxc | qemu; the archive decides (below)
    local dumpdir="${CACHE_DIR}/${vmid}"
    local job_id; job_id="backup-${vmid}-$(date +%Y%m%d-%H%M%S)"
    local jobfile="${JOBS_DIR}/${job_id}.log"

    if [[ "${DRY_RUN:-0}" == 1 ]]; then
        log_info "[dry-run] restic backup vmid $vmid (mode $mode)"
        [[ "${JSON_OUTPUT:-0}" == 1 ]] && json_result "dry_run" "true" "vmid" "$vmid" "engine" "restic"
        return "$EX_OK"
    fi

    # the repo must be there: a backup never creates one (_restic_require)
    _restic_require backup
    # A killed previous run can leave a stale restic lock; clear it if no live
    # pbo run holds it, so one crash doesn't wedge every future backup.
    _restic_stale_unlock "$(_restic_write_repo)"
    _copy_offsite_on && _restic_stale_unlock "$RESTIC_OFFSITE_REPO"
    # an ingest of this guest that was cut off after it took the archive out
    # of the spool: the archive goes back there before the dump dir is emptied.
    # When it cannot, the archive is the only copy of a dump that never reached
    # a repo: stop here rather than let the rm below delete it.
    _ingest_inflight_recover "$vmid" \
        || die "$EX_CANTCREAT" "backup $vmid: an interrupted ingest left an archive in $dumpdir that cannot go back to the spool (see above); it is not removed, move it by hand"
    # Clean dumpdir → snapshot content = exactly this run's archive+sidecar.
    rm -f "${dumpdir}"/vzdump-* 2>/dev/null || true
    mkdir -p "$dumpdir" "$JOBS_DIR"
    _cache_dir_protect "$vmid"   # the dump is plaintext; an unprivileged CT's tar still gets through

    # 1. vzdump UNCOMPRESSED (restic compresses itself → dedup works)
    # the chained hook (VZDUMP_CHAIN_HOOK, lib/backup.sh) runs through pbo's
    # own hook; one pbo refuses fails the guest here, before vzdump touches it
    _chain_hook_script_r || die "$EX_CONFIG" "backup $vmid: VZDUMP_CHAIN_HOOK refused: $CHK_WHY (pbo doctor)"
    log_info "backup $vmid: vzdump ($mode, uncompressed) → $dumpdir"
    # stop mode: a guest that runs now must run again afterwards (lib/guest.sh)
    _stopmode_begin "${gtype:-lxc}" "$vmid" "$mode"
    if ! run_stream "$jobfile" "vzdump[$vmid]" -- \
            vzdump "$vmid" --mode "$mode" --compress 0 --dumpdir "$dumpdir" "${VZS_R[@]+"${VZS_R[@]}"}"; then
        _stopmode_end "backup" || true
        # what a failed dump left (a partial archive, plaintext) goes
        rm -f "${dumpdir}"/vzdump-* 2>/dev/null || true
        die "$EX_SOFTWARE" "vzdump failed for vmid $vmid (see $jobfile)"
    fi
    _stopmode_end "backup" || true
    # lxc → .tar, qemu → .vma (both uncompressed via --compress 0)
    local archive; archive="$(_newest_dump "$dumpdir" "$vmid")"
    if [[ -z "$archive" || ! -f "$archive" ]]; then
        rm -f "${dumpdir}"/vzdump-* 2>/dev/null || true
        die "$EX_SOFTWARE" "no uncompressed vzdump archive (.tar/.vma) in $dumpdir after vzdump of vmid $vmid (see $jobfile)"
    fi
    local base; base="$(basename "$archive")"
    local ts; ts="$(_archive_ts "$base")"; [[ -n "$ts" ]] || ts="$(date +%Y_%m_%d-%H_%M_%S)"
    _archive_gtype_r "$vmid" "$base" "$gtype" "backup $vmid"; gtype="$AGT_R"
    # config sidecar for restore (lxc: unprivileged/bind-mounts; qemu: disks)
    _g_config "$gtype" "$vmid" > "${archive}.conf" 2>/dev/null || true

    # 2.-4. restic backup of the DIRECTORY, copy offsite, drop the loose archive
    # Per-guest retention from Proxmox tags travels with the snapshot (lib/policy.sh).
    _guest_skipped "$vmid" && log_warn "backup $vmid: guest is tagged pbo-skip; backing it up anyway (manual run)"
    _pve_jobs_load   # standalone: no-op
    local owner_job; owner_job="$(_pve_owner_job "$vmid")"
    [[ -n "$owner_job" ]] && log_warn "backup $vmid: guest $vmid is owned by PVE job $owner_job; this is an extra backup"
    if ! _upload_dumpdir "$vmid" "$gtype" "$dumpdir" "$base" "$ts" "$jobfile" backup; then
        if [[ "$UD_STAGE" == backup ]]; then
            # nothing reached a repo: the dump goes (plaintext; the next run makes a new one)
            rm -f "${dumpdir}"/vzdump-* 2>/dev/null || true
            [[ -n "$UD_LOCK" ]] && die "$EX_TEMPFAIL" "restic backup of $base failed: repo locked ($UD_LOCK), see $jobfile"
            die "$EX_SOFTWARE" "restic backup failed for $base${UD_MSG:+: $UD_MSG} (see $jobfile)"
        fi
        local why="the next run-schedule or 'pbo ingest --pending' copies it"
        [[ -n "$UD_LOCK" ]] && die "$EX_TEMPFAIL" "restic copy → offsite for vmid $vmid failed: repo locked ($UD_LOCK); ts=$ts is in the cache, $why (see $jobfile)"
        die "$EX_UNAVAILABLE" "restic copy → offsite failed for vmid $vmid${UD_MSG:+: $UD_MSG}; ts=$ts is in the cache, $why (see $jobfile)"
    fi

    local rrepo; rrepo="$(_restic_read_repo)"
    if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then
        json_result "uploaded" "true" "vmid" "$vmid" "ts" "$ts" "engine" "restic" \
            "archive" "$base" "repo" "$rrepo" "job" "$jobfile"
    else
        log_info "backup $vmid: DONE (restic), ts=$ts"
    fi
    return "$EX_OK"
}

# ---------------------------------------------------------------------------
# list: the guest snapshots as archives ({archives:[...]}, the JSON contract).
# ---------------------------------------------------------------------------
# _list_archives_json <repo> [vmid] [extra:0|1]: the repo's guest snapshots as a
# JSON array of archives (the `list` fields; name is the guest name the snapshot
# records, null when it has none, lib/guest.sh). extra=1 appends the fields the
# catalogue (lib/catalog.sh) needs: path (the snapshot's backed-up directory),
# epoch (snapshot time, seconds) and keep_tag (the per-guest keep= tag or null).
# LIST_NO_LOCK=1 reads with --no-lock (the catalogue never leaves a lock behind).
# Returns 1 when the repo is unreadable, 2 when it returned no snapshot list
# (both print nothing: an unreadable repo is never "no archives"), 3 when the
# snapshots could not be parsed (prints []).
_list_archives_json() {
    local repo="$1" only="${2:-}" extra="${3:-0}" nl=()
    [[ "${LIST_NO_LOCK:-0}" == 1 ]] && nl=(--no-lock)
    local snaps; snaps="$(_restic "$repo" "${nl[@]+"${nl[@]}"}" snapshots --json 2>/dev/null)" || return 1
    jq -e 'type=="array"' >/dev/null 2>&1 <<<"$snaps" || return 2
    local now; now="$(date +%s)"
    local xb=false; [[ "$extra" == 1 ]] && xb=true
    printf '%s' "$snaps" | jq -c --arg only "$only" --argjson now "$now" --argjson x "$xb" "$PBO_JQ_NAME"'
        def ts: (capture("^(?<d>[0-9-]+T[0-9:]+)(\\.[0-9]+)?(?<z>Z|(?<s>[+-])(?<h>[0-9]{2}):(?<m>[0-9]{2}))$")
                 | ((.d + "Z") | fromdateiso8601)
                   - (if .z == "Z" then 0 else ((if .s == "+" then 1 else -1 end) * ((.h|tonumber)*3600 + (.m|tonumber)*60)) end))? // null;
        [ .[]
          | ((.tags // []) | map(select(startswith("vmid="))) | .[0] // "" | sub("vmid=";"")) as $vmid
          | ((.tags // []) | map(select(startswith("ts=")))   | .[0] // "" | sub("ts=";""))   as $ts
          | ((.tags // []) | map(select(startswith("type="))) | .[0] // "type=lxc" | sub("type=";"")) as $typ
          | select($vmid != "" and ($only == "" or $vmid == $only))
          | { vmid:$vmid,
              archive:("vzdump-\($typ)-\($vmid)-\($ts)." + (if $typ=="qemu" then "vma" else "tar" end)),
              size_bytes:((.summary.total_bytes_processed) // (.summary.data_added) // 0),
              modtime:.time, age_seconds:((.time | ts) as $e | if $e then $now - $e else null end),
              snapshot:.short_id, id:.id, ts:$ts, type:$typ, name:pbo_name }
            + (if $x then { path:((.paths // [])[0] // null), epoch:(.time | ts),
                            keep_tag:((.tags // []) | map(select(startswith("keep="))) | .[0] // null | if . then sub("keep=";"") else null end) }
               else {} end) ]' 2>/dev/null || { printf '[]'; return 3; }
}

rdo_list() {
    local only="${1:-}"
    local repo; repo="$(_restic_read_repo)"
    command -v jq >/dev/null 2>&1 || die "$EX_UNAVAILABLE" "jq required for list"
    # an unreadable repo is an error, never "no archives" (that's the worst
    # moment to be told there is nothing to restore)
    local archives rc=0
    archives="$(_list_archives_json "$repo" "$only")" || rc=$?
    case "$rc" in
        1) die "$EX_UNAVAILABLE" "list: repo $(_mask_url "$repo") not readable" ;;
        2) die "$EX_UNAVAILABLE" "list: repo $(_mask_url "$repo") returned no snapshot list" ;;
    esac
    archives="$(_archives_name_fill "$archives")"
    # Optional: annotate each snapshot with the retention bucket(s) keeping it
    # (daily/weekly/monthly/…) and whether the next prune would drop it. Runs a
    # dry-run forget with THIS repo's policy (cache=keep-last, offsite=GFS) and
    # merges the reasons in by short_id. Off by default (extra round-trip).
    if [[ "${LIST_WITH_REASONS:-0}" == 1 ]]; then
        # The same runner prune uses (lib/policy.sh _forget_policy_runs), so the
        # plan shown is the plan pruned. Each group is marked with its pass.
        local fj fjf; fjf="$(mktemp)"
        _list_reasons_cb() {
            local out; out="$(_restic "$1" forget "${@:2}" --dry-run --json 2>/dev/null)"
            # the runner asked for the raw JSON (the cache tier's split-guest detection)
            if [[ -n "${_FORGET_RAW_FILE:-}" ]]; then printf '%s' "$out" > "$_FORGET_RAW_FILE"; fi
            printf '%s' "$out" \
                | jq -c --arg p "$_RET_PASS" 'if type == "array" then map(. + {pbo_pass: $p}) else . end' >> "$fjf" 2>/dev/null
            printf '\n' >> "$fjf"
        }
        if [[ "$repo" == "$RESTIC_CACHE_REPO" ]]; then
            _forget_policy_runs "$repo" _list_reasons_cb "${RESTIC_KEEP_LAST:-2}" || true
        else
            _FORGET_READONLY=1 _forget_policy_runs "$repo" _list_reasons_cb || true
        fi
        fj="$(jq -cs 'map(select(type=="array")) | add // []' "$fjf" 2>/dev/null || echo '[]')"; rm -f "$fjf"
        [[ -n "$fj" ]] || fj='[]'
        # Merge via --slurpfile over a process substitution: the forget JSON can be
        # hundreds of KB (every snapshot), which overflows argv with --argjson.
        # A split guest's snapshots are in its paths groups too: its reasons come
        # from its guest pass alone (a paths group may keep what the guest pass
        # drops), and keep=false for whatever any pass removes (what prune does).
        # A reason names its snapshot by short_id only since restic 0.17.0; on
        # 0.14-0.16 it is found by time and tree in the group's keep list, which
        # has short_id on every restic pbo runs with. A reason that matches
        # nothing is dropped, so the merge never fails (and never loses keep).
        archives="$(printf '%s' "$archives" | jq -c --slurpfile fj <(printf '%s' "$fj") '
            ($fj[0] // []) as $g
            | ( [ $g[]? | ((.keep // []) + (.remove // []))[]? | select(.short_id != null)
                  | {key:((.time // "") + "|" + (.tree // "")), value:.short_id} ] | from_entries ) as $byKey
            | ( [ $g[]? | select(.pbo_pass == "guest") | ((.keep // []) + (.remove // []))[]? | select(.short_id != null) | {key:.short_id, value:true} ] | from_entries ) as $gs
            | ( [ $g[]? | (.pbo_pass == "guest") as $gp | (.reasons // [])[]?
                  | (.snapshot.short_id // $byKey[((.snapshot.time // "") + "|" + (.snapshot.tree // ""))]) as $sid
                  | select($sid != null)
                  | select($gp or (($gs[$sid] // false) | not))
                  | {key:$sid, value:(.matches // [])} ] | from_entries ) as $why
            | ( [ $g[]? | (.remove // [])[]? | .short_id | select(. != null) ] ) as $rem
            | map( .snapshot as $sid | . + { reasons:($why[$sid // ""] // []), keep:(($rem | index($sid)) == null) } )
        ' 2>/dev/null || printf '%s' "$archives")"
    fi
    if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then
        # on stdin, not --argjson: a list of hundreds of snapshots overflows argv
        printf '%s' "$archives" | jq -c '{status:"ok", ok:true, archives:.}' | json_emit
    else
        # NAME last: it is the one column that may hold blanks
        printf '%-6s  %-42s  %12s  %-8s  %s\n' VMID ARCHIVE SIZE SNAP NAME
        printf '%s' "$archives" | jq -r '.[] | "\(.vmid)  \(.archive)  \(.size_bytes)  \(.snapshot)  \(.name // "-")"'
    fi
}

# _archives_name_fill <archives-json> → the same archives, where one records no
# guest name (a snapshot from before 0.6.2) with the name of the guest as it is
# now, when it still exists (lib/guest.sh _guest_names_fallback). Unchanged on
# any failure: a name is never worth a failed listing.
_archives_name_fill() {
    local fb; fb="$(_guest_names_fallback "$1")"
    if [[ -z "$fb" || "$fb" == '{}' ]]; then printf '%s' "$1"; return 0; fi
    printf '%s' "$1" | jq -c --argjson fb "$fb" \
        'map(if .name == null then . + {name: ($fb["\(.vmid)/\(.type)"] // null)} else . end)' 2>/dev/null \
        || printf '%s' "$1"
}

# ---------------------------------------------------------------------------
# extraction: fetch+verify a snapshot to <target>, echo the tar path.
# ---------------------------------------------------------------------------
# SCRATCH_RM: the directory this run extracts an archive into, as large as the
# guest. The exit handler (pbo _pbo_on_exit) removes it whatever ends the run:
# a die, an errexit, SIGTERM; the run itself clears it once it is done with
# it (_scratch_clear), or keeps it when it is the result (_scratch_keep: fetch).
SCRATCH_RM=''
_scratch_set()   { SCRATCH_RM="$1"; }
_scratch_clear() { [[ -z "$SCRATCH_RM" ]] || rm -rf -- "$SCRATCH_RM" 2>/dev/null || true; SCRATCH_RM=''; }
_scratch_keep()  { SCRATCH_RM=''; }

# _rx_err_tail <stderr> <rc>: the last lines restic wrote to stderr on one
# line, credentials masked: the cause of a failed read (a refused login, a
# network error, a lock, a damaged pack), which a bare "failed" hides.
_rx_err_tail() {
    local t
    # with --json restic (0.17 and later) writes its fatal error as a JSON
    # object on stderr: its message, not the object
    t="$(jq -Rr '(fromjson? // .) | if type == "object" then (.message // tostring) else tostring end' <<<"$1" 2>/dev/null)" || t="$1"
    t="$(awk 'NF { a[n++] = $0 } END { s = (n > 4) ? n - 4 : 0; for (i = s; i < n; i++) printf "%s%s", (i > s ? " | " : ""), a[i] }' <<<"$t")"
    [[ -n "$t" ]] || t="restic exited $2"
    _mask_url "$t"
}

# _restic_restore_tiers <vmid> <ts> <target|""> [restic restore args...]
# Restores the newest snapshot tagged vmid=<vmid>,ts=<ts> into <target>,
# reading the tiers of _read_tiers_r in turn; a <target> of "" only looks the
# snapshot up (a dry run). A tier whose repo does not open, that lacks the
# snapshot, or whose restore fails (restic checks every blob it reads: a
# damaged pack fails here) is logged with restic's own error, what the attempt
# left in <target> is removed, and the next tier is tried. Sets RX_TIER,
# RX_REPO and RX_ID (the snapshot read). On failure RX_EXIT is 69 when no tier
# could be read at all (a target that is down, a refused login: not "no such
# snapshot") and 65 otherwise, and RX_WHY says what each tier did; the caller
# reports it.
RX_TIER='' RX_REPO='' RX_ID='' RX_EXIT=0 RX_WHY=''
_restic_restore_tiers() {
    local vmid="$1" ts="$2" target="$3"; shift 3
    local t repo out err errf rc id i=0 readable=0 next
    local -a fails=()
    RX_TIER='' RX_REPO='' RX_ID='' RX_EXIT=0 RX_WHY=''
    _read_tiers_r
    for t in "${RT_R[@]}"; do
        repo="$(_tier_repo "$t")"
        i=$((i+1)); next=''; (( i < ${#RT_R[@]} )) && next="${RT_R[i]}"
        # the lookup; its stderr is the cause when the repo does not open
        errf="$(mktemp 2>/dev/null)" || errf=''
        rc=0; out="$(_restic "$repo" --no-lock snapshots --json --tag "vmid=$vmid,ts=$ts" 2>"${errf:-/dev/null}")" || rc=$?
        err=''; [[ -z "$errf" ]] || { err="$(cat -- "$errf" 2>/dev/null)"; rm -f -- "$errf"; }
        if (( rc != 0 )) || ! jq -e 'type == "array"' >/dev/null 2>&1 <<<"$out"; then
            fails+=("the $t tier ($(_mask_url "$repo")) could not be read: $(_rx_err_tail "$err" "$rc")")
        else
            readable=1
            id="$(jq -r 'if length > 0 then (max_by(.time) | .id // empty) else empty end' <<<"$out" 2>/dev/null)" || id=''
            if [[ -z "$id" ]]; then
                fails+=("no snapshot vmid=$vmid ts=$ts in the $t tier ($(_mask_url "$repo"))")
            elif [[ -z "$target" ]]; then
                RX_TIER="$t" RX_REPO="$repo" RX_ID="$id"; break
            else
                log_info "restic restore snapshot ${id:0:8} from the $t tier → $target (verifies on read-out)"
                mkdir -p "$target"
                rc=0; err="$(_restic "$repo" restore "$id" --target "$target" "$@" 2>&1 >/dev/null)" || rc=$?
                if (( rc == 0 )); then RX_TIER="$t" RX_REPO="$repo" RX_ID="$id"; break; fi
                fails+=("restic restore of snapshot ${id:0:8} from the $t tier failed: $(_rx_err_tail "$err" "$rc")")
                # what the failed attempt wrote: the next tier starts from an empty target
                find "$target" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + 2>/dev/null || true
            fi
        fi
        [[ -z "$next" ]] || log_warn "restore: ${fails[${#fails[@]}-1]}; trying the $next tier"
    done
    if [[ -n "$RX_ID" ]]; then
        if (( i > 1 )); then log_warn "restore: snapshot vmid=$vmid ts=$ts read from the $RX_TIER tier ($(_mask_url "$RX_REPO")), not the ${RT_R[0]} tier"
        else log_info "restore: snapshot vmid=$vmid ts=$ts read from the $RX_TIER tier ($(_mask_url "$RX_REPO"))"; fi
        return 0
    fi
    RX_EXIT="$EX_DATAERR"; (( readable )) || RX_EXIT="$EX_UNAVAILABLE"
    RX_WHY="$(printf '%s; ' "${fails[@]}")"; RX_WHY="${RX_WHY%; }"
    return 1
}

# Sets the GLOBAL RX_TAR (NOT via stdout, log_info goes to stdout in non-json
# mode and would pollute command substitution → broken pct-restore path), and
# RX_TIER and the rest as _restic_restore_tiers does.
RX_TAR=""
_restic_extract() {            # _restic_extract <vmid> <ts> <target> → RX_TAR
    local vmid="$1" ts="$2" target="$3"
    RX_TAR=""
    _restic_restore_tiers "$vmid" "$ts" "$target" || return 1
    RX_TAR="$(find "$target" -type f \( -name 'vzdump-*.tar' -o -name 'vzdump-*.vma' \) | head -1)"
    [[ -n "$RX_TAR" ]] || { RX_EXIT="$EX_DATAERR" RX_WHY="no vzdump archive (.tar/.vma) in snapshot ${RX_ID:0:8} of the $RX_TIER tier"; return 1; }
    return 0
}

# _conf_unpriv <tar> → 1 (unprivileged) or 0 (privileged) for an LXC archive.
# Proxmox writes "unprivileged: 1" for an unprivileged CT and leaves the key out
# for a privileged one (schema default 0), so a config without the line is a
# privileged CT. The config comes from the .conf sidecar next to the tar; when
# that is missing or empty, from the copy vzdump puts first in the archive
# (./etc/vzdump/pct.conf). Only the main section counts (a [snapshot] section
# ends it). With no readable config at all: 1, the safe guess.
_conf_unpriv() {
    local conf="${1}.conf" cfg="" u
    if [[ -s "$conf" ]]; then cfg="$(cat -- "$conf" 2>/dev/null)" || cfg=""
    else cfg="$(tar -xOf "$1" --occurrence=1 ./etc/vzdump/pct.conf 2>/dev/null)" || cfg=""; fi
    if [[ -z "$cfg" ]]; then printf 1; return 0; fi
    u="$(awk -F': *' '/^\[/{exit} /^unprivileged:/{print $2; exit}' <<<"$cfg")"
    [[ -n "$u" ]] || u=0
    [[ "$u" =~ ^[01]$ ]] || u=1
    printf '%s' "$u"
}

# ---------------------------------------------------------------------------
# restore, restic → pct restore to a NEW vmid (never overwrite).
# ---------------------------------------------------------------------------
# _restore_isolate <type> <vmid>: an isolated copy next to the running original,
# under the test-restore allowlist (lib/testrestore.sh) except that its NICs
# stay, disconnected. Done under a config lock so the copy cannot be started
# halfway (pct/qm set refuse a locked guest, so the edit is made in the config
# file itself, main section only), then unlocked and checked. If any step fails
# the copy is destroyed: it is a guest this run just created.
_restore_isolate() {
    local t="$1" id="$2" tool=pct f
    [[ "$t" == qemu ]] && tool=qm
    f="$(_tr_conf_file "$t" "$id")"
    _restore_isolate_fail() { "$tool" unlock "$id" >/dev/null 2>&1 || true; _tr_destroy "$id" "$t"; die "$EX_SOFTWARE" "restore: $1; the copy $id was destroyed"; }
    "$tool" set "$id" --lock create >/dev/null 2>&1 || _restore_isolate_fail "could not lock $id for isolation"
    # unsafe keys (NICs excluded: they are kept and taken down below)
    local -a strip=(); local k
    while read -r k; do [[ -n "$k" && ! "$k" =~ ^net[0-9]+$ ]] && strip+=("$k"); done < <(_tr_unsafe_keys "$t" "$id")
    for k in "${strip[@]+"${strip[@]}"}"; do
        [[ "$k" == "<unreadable>" || "$k" == "<section "* || "$k" == rootfs ]] && _restore_isolate_fail "cannot isolate $k"
    done
    local body
    body="$(STRIP=" ${strip[*]:-} " awk '
        BEGIN { main = 1 }
        /^\[/ { main = 0 }
        {
            if (!main || $0 ~ /^[[:space:]]*(#|$)/) { print; next }
            k = $0; sub(/[[:space:]]*[:=].*/, "", k)
            if (index(ENVIRON["STRIP"], " " k " ") > 0) next
            if (k == "onboot") next
            if (k ~ /^net[0-9]+$/) { v = $0; sub(/^[^:]*:[[:space:]]*/, "", v); gsub(/(^|,)link_down=[01]/, "", v); sub(/^,/, "", v)
                                     print k ": " v ",link_down=1"; next }
            print
        }
        END { print "onboot: 0" }' "$f")" || _restore_isolate_fail "could not read the config of $id"
    printf '%s\n' "$body" > "$f" || _restore_isolate_fail "could not write the config of $id"
    TR_STRIPPED=("${strip[@]+"${strip[@]}"}")
    RLD_STATE=disconnected; grep -qE '^net[0-9]+:' "$f" || RLD_STATE=none
    "$tool" unlock "$id" >/dev/null 2>&1 || _restore_isolate_fail "could not unlock $id"
    [[ -n "${TR_STRIPPED[*]:-}" ]] && log_info "restore: removed host-bound config from $id: ${TR_STRIPPED[*]}"
    TR_ALLOW_LINKDOWN_NET=1 _tr_isolated "$t" "$id" || _restore_isolate_fail "$id still had host-bound config after isolation"
    audit_log "restore isolate target=$id stripped=${TR_STRIPPED[*]:-none}"
}

# _vmid_in_cluster <vmid>: the guest exists on any node (cluster resources),
# or locally when there is no cluster view.
_vmid_in_cluster() {
    local j; j="$(pvesh get /cluster/resources --type vm --output-format json 2>/dev/null)" || j=""
    if jq -e 'type=="array" and length > 0' >/dev/null 2>&1 <<<"$j"; then
        jq -e --argjson v "$1" 'any(.[]; .vmid == $v)' >/dev/null 2>&1 <<<"$j"
    else
        _g_exists "$1"
    fi
}

rdo_restore() {
    local src="$1" ts="$2" newid="$3" storage="$4" yes="$5"
    _g_exists "$newid" && die "$EX_USAGE" "target vmid $newid already exists, refusing"
    _vmid_in_cluster "$newid" && die "$EX_USAGE" "vmid $newid exists in the cluster, refusing"
    # --keep-network gives the copy the original's MAC/IP, mounts and devices:
    # only for disaster recovery, never next to the original
    if [[ "${RESTORE_KEEP_NET:-0}" == 1 ]] && _vmid_in_cluster "$src"; then
        die "$EX_USAGE" "--keep-network: guest $src still exists in the cluster; restore isolated (the default), or remove $src first"
    fi
    if [[ "${DRY_RUN:-0}" == 1 ]]; then
        _read_tiers_r
        log_info "[dry-run] restic restore $src ($ts) from the ${RT_R[*]} tier → new vmid $newid"
        [[ "${JSON_OUTPUT:-0}" == 1 ]] && json_result "dry_run" "true" "vmid" "$src" "target_vmid" "$newid" "tiers" "${RT_R[*]}"
        return "$EX_OK"
    fi
    _cache_dir_ensure restore   # the archive is extracted below it (also for the preview)
    # The extracted archive is as large as the guest: removed on every way out,
    # a die or SIGTERM too (the exit handler, _scratch_set)
    local rdir="${CACHE_DIR}/restore-${newid}"; rm -rf "$rdir"
    _scratch_set "$rdir"
    _restic_extract "$src" "$ts" "$rdir" || die "$RX_EXIT" "restore of $src ($ts) failed: $RX_WHY"
    local tier="$RX_TIER"
    local tar="$RX_TAR"
    local gtype; gtype="$(_guest_type_from_archive "$tar")"
    [[ -n "$storage" ]] || storage="$(_default_storage "$gtype")"
    [[ -n "$storage" ]] || die "$EX_USAGE" "no --storage given and no $([[ "$gtype" == qemu ]] && echo images || echo rootdir)-capable storage found"
    local cmd=() unpriv=""
    if [[ "$gtype" == qemu ]]; then
        cmd=(qmrestore "$tar" "$newid" --storage "$storage")            # <archive> <vmid>; no --unprivileged
    else
        unpriv="$(_conf_unpriv "$tar")"
        cmd=(pct restore "$newid" "$tar" --storage "$storage" --unprivileged "$unpriv")
        # a privileged container is root on the host: Proxmox reserves creating one
        # for root; a wrapper acting for a Proxmox user passes --restricted unless
        # that user has Sys.Modify (pbo checks no permission itself: the flag is
        # the caller's own limit)
        if [[ "$unpriv" != 1 && "${RESTORE_RESTRICTED:-0}" == 1 ]]; then
            die "$EX_USAGE" "restore: $src is a privileged container; restoring it requires Sys.Modify on / (or the CLI)"
        fi
    fi
    if [[ "$yes" != "1" ]]; then
        log_info "restore (preview, run with --yes): ${cmd[*]}"
        [[ "${JSON_OUTPUT:-0}" == 1 ]] && json_result "planned" "true" "vmid" "$src" \
            "target_vmid" "$newid" "storage" "$storage" "restore_command" "${cmd[*]}" "tier" "$tier"
        _scratch_clear
        return "$EX_OK"
    fi
    local jobfile; jobfile="${JOBS_DIR}/restore-${newid}-$(date +%Y%m%d-%H%M%S).log"
    audit_log "restore src=$src ts=$ts target=$newid storage=$storage unprivileged=$unpriv engine=restic tier=$tier"
    if ! run_stream "$jobfile" "${gtype}-restore[$newid]" -- "${cmd[@]}"; then
        die "$EX_SOFTWARE" "${gtype} restore failed for target $newid (see $jobfile)"
    fi
    _scratch_clear
    # --start: boot the copy. Its network config is the original's (same
    # MAC/IP), so unless --keep-network every interface is set link_down=1 first:
    # the copy runs, but cannot clash with the guest it was taken from.
    local started=false network=unchanged stripped=""
    # Without --start the copy is isolated too (RESTORE_ISOLATE: the default,
    # unless --keep-network), so nobody can start it later with host bindings
    # a Proxmox user could not have created (pct restore ran as root).
    if [[ "${RESTORE_ISOLATE:-0}" == 1 || ( "${RESTORE_START:-0}" == 1 && "${RESTORE_KEEP_NET:-0}" != 1 ) ]]; then
        _restore_isolate "$gtype" "$newid"; network="$RLD_STATE"; stripped="${TR_STRIPPED[*]:-}"
    fi
    if [[ "${RESTORE_START:-0}" == 1 ]]; then
        if [[ "${RESTORE_KEEP_NET:-0}" == 1 ]]; then network=connected
        fi
        run_stream "$jobfile" "${gtype}-start[$newid]" -- _g_start "$gtype" "$newid" \
            || die "$EX_SOFTWARE" "restore: $newid restored but did not start (see $jobfile)"
        started=true
        audit_log "restore start target=$newid network=$network"
    fi
    if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then
        json_result "restored" "true" "vmid" "$src" "target_vmid" "$newid" "storage" "$storage" "type" "$gtype" "engine" "restic" \
            "tier" "$tier" "started:b" "$started" "network" "$network" "stripped" "$stripped"
    else
        log_info "restore: DONE → $( [[ "$gtype" == qemu ]] && echo VM || echo CT ) $newid (restic, $tier tier, $gtype, storage=$storage)$( [[ "$started" == true ]] && echo ", started, network $network")"
    fi
    return "$EX_OK"
}

# ---------------------------------------------------------------------------
# test-restore, full chain against a throwaway vmid (reuses _tr_* from testrestore.sh).
# ---------------------------------------------------------------------------
rdo_test_restore() {
    local vmid="$1"
    # One tier, and no fallback (RX_STRICT): the test proves the tier it reads
    # (offsite when it is enabled, or the one --tier names), and a fallback
    # would record a pass while that tier cannot be restored from.
    local RX_STRICT=1
    _read_tiers_r
    local tier="${RT_R[0]}" repo; repo="$(_tier_repo "$tier")"
    # newest snapshot of the guest (by its ts= tag), kept whole for the evidence record
    local snap ts out errf err rc=0
    errf="$(mktemp 2>/dev/null)" || errf=''
    out="$(_restic "$repo" snapshots --json --tag "vmid=$vmid" 2>"${errf:-/dev/null}")" || rc=$?
    err=''; [[ -z "$errf" ]] || { err="$(cat -- "$errf" 2>/dev/null)"; rm -f -- "$errf"; }
    (( rc == 0 )) || die "$EX_UNAVAILABLE" "test-restore: the $tier tier ($(_mask_url "$repo")) could not be read: $(_rx_err_tail "$err" "$rc")"
    snap="$(jq -c '[ .[] | . + {pbo_ts: ((.tags // []) | map(select(startswith("ts=")))[0] // "" | sub("ts=";""))}
                   | select(.pbo_ts != "") ] | sort_by(.pbo_ts) | last // empty' 2>/dev/null <<<"$out")" \
        || die "$EX_UNAVAILABLE" "test-restore: the $tier tier ($(_mask_url "$repo")) gave no snapshot list restic could parse"
    ts="$(jq -r '.pbo_ts // empty' <<<"$snap" 2>/dev/null)" || ts=""
    [[ -n "$ts" ]] || die "$EX_DATAERR" "test-restore: no restic snapshots for vmid $vmid"
    # not in a $(...): the target's lock must stay held by this shell
    _tr_pick_target || die "$EX_UNAVAILABLE" "no free throwaway vmid 9000-9099"
    local target="$TR_TARGET"
    audit_log "test-restore vmid=$vmid ts=$ts throwaway=$target engine=restic trigger=${TR_TRIGGER:-manual}"
    if [[ "${DRY_RUN:-0}" == 1 ]]; then
        log_info "[dry-run] test-restore $vmid ($ts, $tier tier) → throwaway-$target"
        [[ "${JSON_OUTPUT:-0}" == 1 ]] && json_result "dry_run" "true" "vmid" "$vmid" "throwaway" "$target"
        return "$EX_OK"
    fi
    acquire_cache_lock test-restore
    _cache_dir_ensure test-restore
    local rdir; rdir="$(mktemp -d "${CACHE_DIR}/testrestore-XXXXXX")" || die "$EX_CANTCREAT" "test-restore: no temp dir in $CACHE_DIR"
    _scratch_set "$rdir"
    local jobfile; jobfile="${JOBS_DIR}/testrestore-${vmid}-$(date +%Y%m%d-%H%M%S).log"
    local t_start t ok=1 stage="" rcmd=() storage="" bytes=0 created=0
    local gtype; gtype="$(jq -r '(.tags // []) | map(select(startswith("type=")))[0] // "type=lxc" | sub("type=";"")' <<<"$snap")" || gtype=lxc
    [[ "$gtype" =~ ^(lxc|qemu)$ ]] || gtype=lxc
    TR_STAGES=(); t_start="$(date +%s)"

    t="$(date +%s)"
    if _restic_extract "$vmid" "$ts" "$rdir"; then _tr_stage fetch true $(( $(date +%s) - t ))
    else _tr_stage fetch false $(( $(date +%s) - t )); ok=0; stage="fetch"; log_error "test-restore: $RX_WHY"; fi
    local tar="${RX_TAR:-}"
    if (( ok )); then
        gtype="$(_guest_type_from_archive "$tar")"
        bytes="$(stat -c %s "$tar" 2>/dev/null || echo 0)"
        storage="${TR_STORAGE:-$(_default_storage "$gtype")}"
        if [[ "$gtype" == lxc && "$(_conf_unpriv "$tar")" != 1 && "${TR_RESTRICTED:-0}" == 1 ]]; then
            log_error "test-restore: $vmid is a privileged container; testing it requires Sys.Modify on / (or the CLI)"
            ok=0; stage="restricted"
        elif [[ -z "$storage" ]]; then
            log_error "test-restore: no $([[ "$gtype" == qemu ]] && echo images || echo rootdir)-capable storage (set TR_STORAGE)"
            ok=0; stage="storage"
        fi
    fi
    if (( ok )); then
        if [[ "$gtype" == qemu ]]; then rcmd=(qmrestore "$tar" "$target" --storage "$storage")
        else rcmd=(pct restore "$target" "$tar" --storage "$storage" --unprivileged "$(_conf_unpriv "$tar")"); fi
        t="$(date +%s)"
        # created=1 only once our restore succeeded: never destroy a guest we did not make
        if run_stream "$jobfile" "${gtype}-restore[$target]" -- "${rcmd[@]}"; then _tr_stage restore true $(( $(date +%s) - t )); created=1
        else _tr_stage restore false $(( $(date +%s) - t )); ok=0; stage="restore"; fi
    fi
    # Isolate the throwaway before boot: tag it (a copy left behind by a crash shows
    # up in doctor), no autostart, no network (cloned MAC/IP would clash with the
    # running source), nothing bound to the host (_tr_strip_host). Then check the
    # result; anything left means no boot.
    TR_STRIPPED=()
    if (( ok )); then
        t="$(date +%s)"
        # each step may fail; _tr_isolated below is what decides
        _tr_mark_throwaway "$gtype" "$target" || true; _tr_isolate_net "$gtype" "$target" || true
        _tr_strip_host "$gtype" "$target" || true
        (( ${#TR_STRIPPED[@]} )) && log_info "test-restore: removed host-bound config from throwaway $target: ${TR_STRIPPED[*]}"
        if _tr_isolated "$gtype" "$target"; then _tr_stage isolate true $(( $(date +%s) - t ))
        else _tr_stage isolate false $(( $(date +%s) - t )); ok=0; stage="isolate"
             log_error "test-restore: throwaway $target could not be isolated from the host/network, not booting it"; fi
    fi
    if (( ok )); then
        t="$(date +%s)"
        if run_stream "$jobfile" "${gtype}-start[$target]" -- _g_start "$gtype" "$target"; then _tr_stage start true $(( $(date +%s) - t ))
        else _tr_stage start false $(( $(date +%s) - t )); ok=0; stage="start"; fi
    fi
    if (( ok )); then
        log_info "test-restore: waiting for $gtype $target to respond…"
        t="$(date +%s)"
        if _tr_wait "$target" "$gtype"; then _tr_stage respond true $(( $(date +%s) - t ))
            [[ "$TR_RESPOND_HOW" == running ]] && log_warn "test-restore: VM $vmid has no guest agent; only proven that it runs, not that the OS answered"
        else _tr_stage respond false $(( $(date +%s) - t )); ok=0; stage="respond"; fi
    fi
    # the guest's own checks (TR_CHECK, lib/testrestore.sh): a stage only for
    # a guest that has some
    TR_CHECKS=()
    if (( ok )) && [[ -n "$(_tr_checks_of "$vmid")" ]]; then
        log_info "test-restore: running the checks of vmid $vmid (TR_CHECK) in $gtype $target…"
        t="$(date +%s)"
        if _tr_run_checks "$gtype" "$target" "$vmid"; then _tr_stage check true $(( $(date +%s) - t ))
        else _tr_stage check false $(( $(date +%s) - t )); ok=0; stage="check"; fi
    fi
    local checks_json; checks_json="$(printf '%s\n' "${TR_CHECKS[@]+"${TR_CHECKS[@]}"}" | jq -cs 'map(select(type == "object"))' 2>/dev/null)" || checks_json='[]'
    [[ -n "$checks_json" ]] || checks_json='[]'
    local checks_txt; checks_txt="$(jq -r 'if length == 0 then "" else "checks " + (map("\(.check) \(if .ok then "OK" else "FAILED" end)") | join(", ")) end' <<<"$checks_json" 2>/dev/null)" || checks_txt=''
    _scratch_clear
    if (( created )); then
        t="$(date +%s)"
        _tr_destroy "$target" "$gtype"
        local clean=true; _g_exists "$target" && clean=false
        _tr_stage cleanup "$clean" $(( $(date +%s) - t ))
        [[ "$clean" == true ]] || { log_warn "test-restore: throwaway $target could not be destroyed, remove it by hand"
            notify_warning "test-restore of $vmid: throwaway guest $target could not be destroyed, remove it by hand"; }
    fi

    local name; name="$(_g_config "$gtype" "$vmid" 2>/dev/null | sed -nE 's/^(hostname|name):[[:space:]]*//p' | head -1)" || name=""
    _tr_record "$(printf '%s\n' "${TR_STAGES[@]}" | jq -cs --arg time "$(date --iso-8601=seconds)" --argjson epoch "$(date +%s)" \
        --arg node "$(_local_node 2>/dev/null)" --arg ver "${VERSION:-}" --arg user "$(_audit_who)" \
        --arg trigger "${TR_TRIGGER:-manual}" --arg vmid "$vmid" --arg name "$name" --arg type "$gtype" \
        --argjson snap "$snap" --arg tier "$tier" --arg url "$(sed -E 's#(://)[^/@]*@#\1#' <<<"$repo")" \
        --arg throwaway "$target" --arg storage "$storage" --argjson bytes "${bytes:-0}" \
        --argjson ok "$( ((ok)) && echo true || echo false )" --arg stage "$stage" \
        --arg how "${TR_RESPOND_HOW:-}" --argjson checks "$checks_json" \
        --argjson stripped "$(printf '%s\n' "${TR_STRIPPED[@]+"${TR_STRIPPED[@]}"}" | jq -cR 'select(length>0)' | jq -cs .)" \
        --argjson dur $(( $(date +%s) - t_start )) '
        def ep: (capture("^(?<d>[0-9-]+T[0-9:]+)(\\.[0-9]+)?(?<z>Z|(?<s>[+-])(?<h>[0-9]{2}):(?<m>[0-9]{2}))$")
                 | ((.d + "Z") | fromdateiso8601)
                   - (if .z == "Z" then 0 else ((if .s == "+" then 1 else -1 end) * ((.h|tonumber)*3600 + (.m|tonumber)*60)) end))? // null;
        { time:$time, epoch:$epoch, kind:"restore-test", node:$node, version:$ver, user:$user, trigger:$trigger,
          vmid:$vmid, name:$name, type:$type,
          snapshot: { id:$snap.id, short_id:$snap.short_id, time:$snap.time, ts:$snap.pbo_ts,
                      age_s: (($snap.time | ep) as $e | if $e then ($epoch - $e) else null end) },
          repo: { tier:$tier, url:$url }, throwaway:$throwaway, storage:$storage, archive_bytes:$bytes,
          stripped: $stripped, respond_check: (if $how == "" then null else $how end), checks: $checks, stages: ., ok:$ok, failed_stage: (if $ok then null else $stage end), duration_s:$dur,
          cleanup_ok: (map(select(.name=="cleanup"))[0] | if . == null then true else .ok end) }' 2>/dev/null)"

    if (( ok )); then
        notify_success "test-restore OK: vmid $vmid ($ts) booted on throwaway-$target (restic, $tier tier)${checks_txt:+; $checks_txt}"
        if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then json_result "test_ok" "true" "vmid" "$vmid" "ts" "$ts" "throwaway" "$target" "tier" "$tier"
        else log_info "test-restore: ✅ vmid $vmid booted from restic, $tier tier (throwaway-$target cleaned up)"; fi
        return "$EX_OK"
    fi
    [[ "${JSON_OUTPUT:-0}" == 1 ]] && json_result "test_failed" "false" "vmid" "$vmid" "stage" "$stage" "throwaway" "$target"
    [[ "$stage" != check ]] || die "$EX_SOFTWARE" "test-restore FAILED at step 'check' for vmid $vmid: it booted, but not every check passed ($checks_txt; TR_CHECK)"
    die "$EX_SOFTWARE" "test-restore FAILED at step '$stage' for vmid $vmid"
}

# ---------------------------------------------------------------------------
# prune, restic forget/prune. Envelope {cache_deleted,offsite_deleted} like the UI.
# offsite_deleted = removed snapshot ids (offsite/read repo). The grouping (per
# path, plus one pass per split guest) comes from lib/policy.sh _forget_policy_runs.
# ---------------------------------------------------------------------------
# _restic_forget_json <repo> <forget args...> → JSON array of removed short_id.
# The args carry the --group-by (the runner decides it).
_restic_forget_json() {
    local repo="$1"; shift
    # `forget --json` ALONE gives a clean remove list (one json value). Do NOT run
    # --prune here (it restructures the output); reclaim space separately below.
    local fflags=(forget "$@" --json)
    [[ "${DRY_RUN:-0}" == 1 ]] && fflags+=(--dry-run)
    # Distinguish a FAILED forget (repo unreachable, lock, auth) from "nothing to
    # remove". Swallowing the error made a failed offsite prune look like a clean
    # "removed 0", so retention could silently stop applying. Return 1 on failure.
    local out rc errf; errf="$(mktemp)"
    out="$(_restic_w "$repo" "${fflags[@]}" 2>"$errf")"; rc=$?
    if (( rc != 0 )); then
        local lm; lm="$(_restic_lock_msg "$errf")"
        if [[ -n "$lm" ]]; then
            log_warn "restic forget ($repo) FAILED: repo locked ($lm) — retention NOT applied this run"
        else
            log_warn "restic forget ($repo) FAILED (rc=$rc) — retention NOT applied this run"
        fi
        rm -f "$errf"
        printf '[]'
        return 1
    fi
    rm -f "$errf"
    # the runner asked for the raw JSON (the cache tier's split-guest detection)
    if [[ -n "${_FORGET_RAW_FILE:-}" ]]; then printf '%s' "$out" > "$_FORGET_RAW_FILE"; fi
    local removed; removed="$(printf '%s' "$out" | jq -cs '[ (.[0] // []) | .[]? | .remove[]?.short_id ]' 2>/dev/null || echo '[]')"
    # Real run that actually removed snapshots → reclaim pack files separately.
    # (_FORGET_NO_PRUNE=1: the caller runs several forgets and prunes once.)
    # A failed prune returns 3: the snapshots are forgotten, their space is not.
    if [[ "${DRY_RUN:-0}" != 1 && "${_FORGET_NO_PRUNE:-0}" != 1 && "$(printf '%s' "$removed" | jq 'length' 2>/dev/null || echo 0)" -gt 0 ]]; then
        _restic_reclaim "$repo" || { printf '%s' "$removed"; return 3; }
    fi
    printf '%s' "$removed"
    return 0
}

# _restic_reclaim <repo>: `restic prune` after a forget that removed
# snapshots. restic's output (its reason when it fails: a lock, a full disk,
# the network) goes through run_stream to a job log in STATE_DIR/jobs and to
# pbo's log, never to /dev/null. A failure is a warning here and returns 1:
# the caller reports the tier as failed (exit code, JSON, the one alert of
# rdo_prune), since the forgotten snapshots' space was not reclaimed and the
# repo keeps growing until a prune works. stdout stays clean (the callers
# run inside $(...)).
_restic_reclaim() {
    local repo="$1" jf
    mkdir -p "$JOBS_DIR" 2>/dev/null || true
    jf="${JOBS_DIR}/prune-$(date +%Y%m%d-%H%M%S).log"
    run_stream "$jf" "restic prune" -- _restic_w "$repo" prune >&2 && return 0
    log_warn "restic prune ($(_mask_url "$repo")) FAILED (see $jf): the forgotten snapshots are gone, but their space was not reclaimed; the next 'pbo prune' tries again" >&2
    return 1
}

# _tier_forget <repo> [<keep-last N>] → removed short_ids (JSON array). Every
# forget run of the retention runner (lib/policy.sh _forget_policy_runs), one
# prune at the end. Returns 1 when a forget failed, 3 when the forgets worked
# and the prune did not. Without N: offsite GFS per policy group (config default +
# per-guest keep= overrides); with N: the cache tier, keep-last N per guest.
_FORGET_REMOVED_FILE=""
_FORGET_PROTECT=""
_tier_forget_cb() {                # <repo> <forget args...>
    local r
    if _is_janitor && [[ -n "${_CHECKED_IDS_FILE:-}" ]]; then r="$(_janitor_bound_forget "$@")" || return 1
    elif [[ -n "${_FORGET_PROTECT:-}" ]]; then r="$(_protect_bound_forget "$@")" || return 1
    else r="$(_FORGET_NO_PRUNE=1 _restic_forget_json "$@")" || return 1; fi
    printf '%s\n' "$r" >> "$_FORGET_REMOVED_FILE"
}

# _protect_bound_forget <repo> <forget args...> → removed short_ids (JSON
# array): the cache tier while snapshots wait for their offsite copy
# (_FORGET_PROTECT, "vmid=X ts=Y" per line, _copy_pending_protect_r). The
# plan first (--dry-run), then forget exactly the planned ids except the
# waiting ones: keep-last must never take the only copy of a backup that is
# not offsite yet. They are kept on top of the N, until the retry copied them.
# Without a waiting snapshot the cache forget is the plain one (_tier_forget_cb).
_protect_bound_forget() {
    local repo="$1"; shift
    local plan prot held rm_ids=() h
    plan="$(_restic_w "$repo" forget "$@" --dry-run --json 2>/dev/null)" || { log_warn "retention: forget plan failed for $repo"; return 1; }
    jq -e 'type=="array"' >/dev/null 2>&1 <<<"$plan" || { log_warn "retention: forget plan for $repo is not JSON"; return 1; }
    [[ -z "${_FORGET_RAW_FILE:-}" ]] || printf '%s' "$plan" > "$_FORGET_RAW_FILE"
    prot="$(jq -Rcs 'split("\n") | map(select(length > 0) | split(" "))' <<<"$_FORGET_PROTECT")"
    local sel='def held($p): (.tags // []) as $t | any($p[]; . as $q | all($q[]; . as $x | $t | index($x)));'
    held="$(jq -r --argjson p "$prot" "$sel"' [.[] | (.remove // [])[] | select(held($p))] | .[] | "\(.short_id) \((.tags // []) | map(select(startswith("vmid=") or startswith("ts="))) | join(" "))"' <<<"$plan")" || held=''
    while IFS= read -r h; do
        [[ -n "$h" ]] && log_info "retention: keeping ${h%% *} in the cache (${h#* }): its offsite copy is still pending" >&2
    done <<<"$held"
    mapfile -t rm_ids < <(jq -r --argjson p "$prot" "$sel"' [.[] | (.remove // [])[] | select(held($p) | not) | .id] | .[]' <<<"$plan")
    if (( ${#rm_ids[@]} )) && [[ "${DRY_RUN:-0}" != 1 ]]; then
        _restic_w "$repo" forget "${rm_ids[@]}" >/dev/null 2>&1 || { log_warn "retention: forget of the planned ids failed in $repo"; return 1; }
    fi
    jq -c --argjson p "$prot" "$sel"' [.[] | (.remove // [])[] | select(held($p) | not) | .short_id]' <<<"$plan"
}
_tier_forget() {
    local repo="$1" rc=0 all
    _FORGET_REMOVED_FILE="$(mktemp)"
    # "${@:2}": the cache passes its N even when empty, so a bad value fails the
    # forget as in 0.5 instead of turning the cache into a GFS run
    _forget_policy_runs "$repo" _tier_forget_cb "${@:2}" || rc=1
    # a dry run plans a split guest's paths and guest passes on the same list,
    # so an id can come twice; keep the first, in order (no-op otherwise)
    all="$(jq -cs 'add // [] | reduce .[] as $x ({s: {}, o: []}; if .s[$x] then . else .s[$x] = true | .o += [$x] end) | .o' \
        "$_FORGET_REMOVED_FILE" 2>/dev/null || echo '[]')"; rm -f "$_FORGET_REMOVED_FILE"
    # 3: the forget worked, the prune after it did not (_restic_reclaim)
    if (( rc == 0 )) && [[ "${DRY_RUN:-0}" != 1 ]] && [[ "$(jq 'length' <<<"$all")" -gt 0 ]]; then
        _restic_reclaim "$repo" || rc=3
    fi
    printf '%s' "$all"
    return "$rc"
}

# prune, the cache repo is pruned keep-last, offsite is pruned PURE GFS. In cached mode
# BOTH are pruned. Envelope {cache_deleted, offsite_deleted} = removed ids per repo.
rdo_prune() {
    command -v jq >/dev/null 2>&1 || die "$EX_UNAVAILABLE" "jq required for prune"
    local cache_removed='[]' offsite_removed='[]'
    # failed: the tiers whose retention failed; reclaim: those of them whose
    # forget worked and whose prune did not (_tier_forget returns 3)
    local failed=() reclaim=() trc
    # Local cache repo: keep-last (fast restore tier).
    local gone; gone="$(_cache_repo_gone_msg "$RESTIC_CACHE_REPO")"
    # a repo that is not the one pbo backs up to is not pruned either
    # (_repo_verify: forget in a foreign repo deletes someone else's backups)
    if [[ "${LOCAL_REPO:-true}" == "true" && -n "$gone" ]]; then
        log_warn "prune: $gone"; failed+=("cache")
    elif [[ "${LOCAL_REPO:-true}" == "true" ]] && ! _repo_verify cache "$RESTIC_CACHE_REPO"; then
        log_warn "prune: $RV_MSG"; failed+=("cache")
    elif [[ "${LOCAL_REPO:-true}" == "true" ]]; then
        _restic_stale_unlock "$RESTIC_CACHE_REPO"
        # snapshots still waiting for their offsite copy are kept (_protect_bound_forget)
        _copy_pending_protect_r
        trc=0; cache_removed="$(_FORGET_PROTECT="$CPP_R" _tier_forget "$RESTIC_CACHE_REPO" "${RESTIC_KEEP_LAST}")" || trc=$?
        (( trc == 0 )) || failed+=("cache"); (( trc != 3 )) || reclaim+=("cache")
    fi
    # Offsite: pure GFS (daily/weekly/monthly), no keep-last (a cache concept).
    # Append-only offsite: the janitor owns retention. Running forget here would
    # get 403 per snapshot and still exit 0, a prune that looks fine and isn't.
    local offsite_skipped=""
    if [[ "${OFFSITE_ENABLED:-true}" == "true" && -n "${RESTIC_OFFSITE_REPO:-}" ]] && _offsite_append_only; then
        offsite_skipped="append_only"
        log_info "prune: offsite is append-only, retention there runs on the janitor"
    elif [[ "${OFFSITE_ENABLED:-true}" == "true" && -n "${RESTIC_OFFSITE_REPO:-}" ]] && ! _is_janitor && ! _repo_verify offsite "$RESTIC_OFFSITE_REPO"; then
        log_warn "prune: $RV_MSG"; failed+=("offsite")
    elif [[ "${OFFSITE_ENABLED:-true}" == "true" && -n "${RESTIC_OFFSITE_REPO:-}" ]]; then
        _restic_stale_unlock "$RESTIC_OFFSITE_REPO"
        trc=0; offsite_removed="$(_tier_forget "$RESTIC_OFFSITE_REPO")" || trc=$?
        (( trc == 0 )) || failed+=("offsite"); (( trc != 3 )) || reclaim+=("offsite")
    fi
    local dry; dry="$( [[ "${DRY_RUN:-0}" == 1 ]] && echo true || echo false )"
    local nc no; nc="$(printf '%s' "$cache_removed" | jq 'length' 2>/dev/null || echo 0)"
    no="$(printf '%s' "$offsite_removed" | jq 'length' 2>/dev/null || echo 0)"
    local ok=true status=ok
    (( ${#failed[@]} == 0 )) || { ok=false; status=partial; }
    if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then
        jq -e 'type=="array"' >/dev/null 2>&1 <<<"$cache_removed" || cache_removed='[]'
        jq -e 'type=="array"' >/dev/null 2>&1 <<<"$offsite_removed" || offsite_removed='[]'
        json_emit "$(jq -cn --arg st "$status" --argjson ok "$ok" --argjson c "${cache_removed:-[]}" --argjson o "${offsite_removed:-[]}" \
            --arg f "${failed[*]:-}" --arg rf "${reclaim[*]:-}" --arg sk "$offsite_skipped" \
            '{status:$st, ok:$ok, cache_deleted:$c, offsite_deleted:$o,
              failed_tiers:($f | split(" ") | map(select(length > 0))),
              reclaim_failed:($rf | split(" ") | map(select(length > 0))), offsite_skipped:$sk}')"
    elif (( ${#reclaim[@]} > 0 )); then
        log_warn "prune (restic): retention FAILED on ${failed[*]}: restic prune failed on ${reclaim[*]} after its forget (space not reclaimed) — cache removed $nc, offsite removed $no"
    elif (( ${#failed[@]} > 0 )); then
        log_warn "prune (restic): retention FAILED on ${failed[*]} (repo unreachable/locked?) — cache removed $nc, offsite removed $no"
    else
        log_info "prune (restic): cache removed $nc, offsite removed $no$( [[ "${DRY_RUN:-0}" == 1 ]] && echo ' (dry-run)')"
    fi
    # with the Proxmox integration on, the PVE storage view drops what was pruned
    # (also after a partial failure: one tier may have changed)
    _catalog_refresh_hook prune
    # the per-run logs of STATE_DIR/jobs older than JOB_LOG_DAYS (lib/jobs.sh;
    # on a janitor its prune logs are all there is)
    _job_logs_prune
    # A failed tier surfaces as a non-zero exit + ntfy, so a silent no-op (the
    # offsite forget that quietly did nothing) cannot recur.
    if (( ${#failed[@]} > 0 )); then
        # log_error, not notify_failure alone: the error is the run's one alert
        # (log_error alerts), and the exit handler adds no "stopped
        # unexpectedly" alert of its own for a run that logged its error
        log_error "pbo prune: retention FAILED on ${failed[*]}${reclaim[0]:+ (restic prune failed on ${reclaim[*]}: the space of the forgotten snapshots was not reclaimed)} — the repo may grow unbounded until fixed"
        return "$EX_UNAVAILABLE"
    fi
    return "$EX_OK"
}

# rotate-key: rotate the repo password (the DR key) on ALL configured repos to a
# new value. restic keys are wrapped copies of the master key, so this is instant
# and re-encrypts nothing. Adds the new key, verifies it opens the repo, then
# removes the old key, per repo, and finally repoints RESTIC_PASSWORD_FILE.
rdo_rotate_key() {
    command -v jq >/dev/null 2>&1 || die "$EX_UNAVAILABLE" "jq required for rotate-key"
    local newfile="$1" oldfile="$RESTIC_PASSWORD_FILE"
    [[ -r "$oldfile" ]] || die "$EX_CONFIG" "rotate-key: current password file $oldfile unreadable"
    [[ -r "$newfile" ]] || die "$EX_CONFIG" "rotate-key: new password file $newfile unreadable"
    [[ -s "$newfile" ]] || die "$EX_CONFIG" "rotate-key: new password file is empty"
    cmp -s "$newfile" "$oldfile" && die "$EX_USAGE" "rotate-key: the new password is the current one"
    local repos=()
    [[ "${LOCAL_REPO:-true}" == "true" ]] && repos+=("$RESTIC_CACHE_REPO")
    [[ "${OFFSITE_ENABLED:-true}" == "true" && -n "${RESTIC_OFFSITE_REPO:-}" ]] && repos+=("$RESTIC_OFFSITE_REPO")
    (( ${#repos[@]} )) || die "$EX_CONFIG" "rotate-key: no repos configured"
    # R <passfile> <repo> <args...>: restic against one repo with a given password
    # (the wrapper: backend options, rest-server login and RESTIC_ENV_FILE in
    # the restic subshell only)
    R() { _restic_pf "$@"; }
    _curkey() { R "$1" "$2" key list --json 2>/dev/null | jq -r '.[]|select(.current==true)|.id' 2>/dev/null; }
    # Three phases, so no failure can leave a repo that only the new (not yet
    # saved) key opens: 1. add + verify the new key everywhere (undo on failure),
    # 2. install the new password file, 3. remove the old keys.
    local repo i oldid newid
    local -a olds=() news=() done_repos=()
    rollback() {
        local j; for (( j=0; j < ${#done_repos[@]}; j++ )); do
            R "$oldfile" "${done_repos[$j]}" key remove "${news[$j]}" >/dev/null 2>&1 \
                || log_error "rotate-key: ROLLBACK FAILED on $(_mask_url "${done_repos[$j]}"): it also accepts the new key ${news[$j]}; keep $newfile"
        done
    }
    for repo in "${repos[@]}"; do
        oldid="$(_curkey "$oldfile" "$repo")" || oldid=""
        [[ -n "$oldid" ]] || { rollback; die "$EX_SOFTWARE" "rotate-key: cannot read the current key of $(_mask_url "$repo") (unreachable or wrong password); nothing changed"; }
        R "$oldfile" "$repo" key add --new-password-file "$newfile" >/dev/null 2>&1 \
            || { rollback; die "$EX_SOFTWARE" "rotate-key: 'key add' failed on $(_mask_url "$repo"); nothing changed"; }
        newid="$(_curkey "$newfile" "$repo")" || newid=""
        if [[ -z "$newid" || "$newid" == "$oldid" ]]; then
            rollback; die "$EX_SOFTWARE" "rotate-key: the new key does not open $(_mask_url "$repo"); nothing changed (an extra key may remain there: check 'restic key list')"
        fi
        olds+=("$oldid"); news+=("$newid"); done_repos+=("$repo")
    done
    # phase 2: from here every repo opens with the new key
    local keep_old; keep_old="${oldfile}.old-$(date +%Y%m%d-%H%M%S)"
    install -m 0600 "$oldfile" "$keep_old" || { rollback; die "$EX_CANTCREAT" "rotate-key: could not back up $oldfile; nothing changed"; }
    install -m 0600 "$newfile" "$oldfile" || { rollback; die "$EX_CANTCREAT" "rotate-key: could not write $oldfile; the old key is still active (backup in $keep_old)"; }
    audit_log "rotate-key new key installed repos=${#repos[@]}"
    # phase 3: retire the old keys
    local pending=() left=0
    for (( i=0; i < ${#done_repos[@]}; i++ )); do
        repo="${done_repos[$i]}"
        if [[ "$repo" == "${RESTIC_OFFSITE_REPO:-}" ]] && _offsite_append_only; then
            pending+=("${olds[$i]}")
            log_warn "rotate-key: $(_mask_url "$repo") is append-only, old key ${olds[$i]} is STILL VALID there. On the janitor: install the new password file, then: restic -r <repo> key remove ${olds[$i]}"
            notify_warning "rotate-key: the old key ${olds[$i]} still opens the append-only offsite repo; remove it on the janitor"
            continue
        fi
        if R "$oldfile" "$repo" key remove "${olds[$i]}" >/dev/null 2>&1; then
            log_info "rotate-key: $(_mask_url "$repo") rotated (removed old key ${olds[$i]})"
        else
            left=1; log_warn "rotate-key: could not remove old key ${olds[$i]} on $(_mask_url "$repo") (the new key works; remove it by hand)"
        fi
    done
    # the old password file is no longer needed once no repo accepts it
    if (( left == 0 && ${#pending[@]} == 0 )); then shred -u "$keep_old" 2>/dev/null || rm -f "$keep_old"
    else log_warn "rotate-key: the old password stays in $keep_old until its keys are removed everywhere"; fi
    log_info "rotate-key: DONE. Export the new DR key and update your password manager."
    [[ "${JSON_OUTPUT:-0}" == 1 ]] && json_result "ok" "true" "repos:n" "${#repos[@]}" "offsite_old_key_pending" "${pending[*]:-}"
    return "$EX_OK"
}

# usage, repo size/dedup from `restic stats` (for the Metrics tab/dashboard).
rdo_usage() {
    command -v jq >/dev/null 2>&1 || die "$EX_UNAVAILABLE" "jq required for usage"
    local repo raw rest
    repo="$(_restic_read_repo)"
    raw="$(_restic "$repo" stats --mode raw-data --json 2>/dev/null || echo '{}')"
    rest="$(_restic "$repo" stats --mode restore-size --json 2>/dev/null || echo '{}')"
    [[ "$raw" == \{* ]] || raw='{}'; [[ "$rest" == \{* ]] || rest='{}'
    if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then
        jq -cn --argjson raw "$raw" --argjson rest "$rest" --arg repo "$(_mask_url "$repo")" '
          {status:"ok",ok:true,repo:$repo,
           physical_bytes:($raw.total_size//0),
           logical_bytes:($rest.total_size//0),
           uncompressed_bytes:($raw.total_uncompressed_size//0),
           compression_ratio:(($raw.compression_ratio//1)*1000|floor/1000),
           snapshots:($raw.snapshots_count//0),
           files:($rest.total_file_count//0)}' | json_emit
    else
        log_info "usage: physical $(jq -r '.total_size//0' <<<"$raw") B, logical $(jq -r '.total_size//0' <<<"$rest") B, snapshots $(jq -r '.snapshots_count//0' <<<"$raw")"
    fi
    return "$EX_OK"
}

# verify: restic check on BOTH tiers (cache + offsite), so a silent cache
# corruption is caught too. Structure-only by default; VERIFY_READ_DATA=1 reads
# every pack (expensive over SFTP), VERIFY_SUBSET=<n%|size> reads a cheap sample
# (e.g. VERIFY_SUBSET=5% for an affordable periodic deep check).
_rdo_verify_one() {                # <repo> [tier] → 0 ok, 1 fail (empty repo = skip, ok)
    local repo="$1" tier="${2:-}" gone
    gone="$(_cache_repo_gone_msg "$repo")"
    [[ -z "$gone" ]] || { log_error "verify: $gone"; return 1; }
    # unreachable or the wrong password is a failed verify, never a skipped one
    # (a skip made the rotating deep read silently pass over offsite)
    _restic "$repo" --no-lock cat config >/dev/null 2>&1 || { log_error "verify: $(_mask_url "$repo") could not be opened (unreachable or wrong password)"; return 1; }
    # another repo than the one pbo backs up to is a failed verify too: a
    # passing check of the wrong repo says nothing about the backups
    if [[ -n "$tier" ]] && ! _is_janitor && ! _repo_verify "$tier" "$repo"; then log_error "verify: $RV_MSG"; return 1; fi
    local args=(check)
    if [[ "${VERIFY_READ_DATA:-0}" == 1 ]]; then args+=(--read-data)
    elif [[ -n "${VERIFY_SUBSET:-}" ]]; then args+=(--read-data-subset "${VERIFY_SUBSET}"); fi
    if _restic_w "$repo" "${args[@]}" >/dev/null 2>&1; then
        log_info "verify: OK ($repo${VERIFY_SUBSET:+, read $VERIFY_SUBSET})"; return 0
    fi
    log_error "verify: restic check FAILED for $repo"; return 1
}

# Scheduled deep verify: each scheduled run reads the next slice
# n/VERIFY_ROTATE of the data (restic --read-data-subset n/t), so every pack is
# read once per VERIFY_ROTATE runs without any single run reading it all. The
# slice counter lives in STATE_DIR so it advances run to run, whatever the timer.
_verify_next_slice() {
    local f="${STATE_DIR}/verify.slice" last=0 r="${VERIFY_ROTATE:-12}"
    [[ -r "$f" ]] && last="$(tr -cd '0-9' < "$f")"
    printf '%s' $(( (${last:-0} % r) + 1 ))
}
_verify_record() {                 # <ok:true|false> <subset> <tiers>
    local f="${STATE_DIR}/verify.last"
    _atomic_write "$f" 0644 < <(printf '{"time":"%s","epoch":%s,"ok":%s,"subset":"%s","tiers":"%s"}\n' \
        "$(date --iso-8601=seconds)" "$(date +%s)" "$1" "$2" "$3") \
        || log_warn "verify: could not record the result in $f: $_AW_ERR"
}

rdo_verify() {
    local scheduled=0 slice=""
    [[ "${1:-}" == "--scheduled" ]] && scheduled=1
    if (( scheduled )) && [[ "${VERIFY_READ_DATA:-0}" != 1 ]] && (( ${VERIFY_ROTATE:-12} > 0 )); then
        slice="$(_verify_next_slice)"
        VERIFY_SUBSET="${slice}/${VERIFY_ROTATE:-12}"
    fi
    local fail=0 checked=()
    if [[ "${LOCAL_REPO:-true}" == "true" ]]; then
        _rdo_verify_one "$RESTIC_CACHE_REPO" cache || fail=1; checked+=("cache")
    fi
    if [[ "${OFFSITE_ENABLED:-true}" == "true" && -n "${RESTIC_OFFSITE_REPO:-}" ]]; then
        _rdo_verify_one "$RESTIC_OFFSITE_REPO" offsite || fail=1; checked+=("offsite")
    fi
    local subset="${VERIFY_SUBSET:-}"; [[ "${VERIFY_READ_DATA:-0}" == 1 ]] && subset="all"
    if [[ "${DRY_RUN:-0}" != 1 ]]; then
        _verify_record "$( ((fail==0)) && echo true || echo false )" "${subset:-structure}" "${checked[*]:-none}"
        # Advance the slice only when this one passed, so a failed slice is re-read.
        [[ -n "$slice" ]] && (( fail == 0 )) && { _atomic_write "${STATE_DIR}/verify.slice" 0644 < <(printf '%s\n' "$slice") || log_warn "verify: could not record the next slice: $_AW_ERR"; }
    fi
    if (( fail == 0 )); then
        [[ "${JSON_OUTPUT:-0}" == 1 ]] && json_result "ok" "true" "engine" "restic" "tiers" "${checked[*]:-none}" "subset" "${subset:-structure}" || log_info "verify: OK (${checked[*]:-nothing to check}${subset:+, data read: $subset})"
        return "$EX_OK"
    fi
    [[ "${JSON_OUTPUT:-0}" == 1 ]] && json_result "failed" "false" "engine" "restic" "tiers" "${checked[*]:-none}" "subset" "${subset:-structure}"
    die "$EX_DATAERR" "restic check FAILED (${checked[*]:-}, data read: ${subset:-structure})"
}

# _doctor_verify: last verify age/result from STATE_DIR/verify.last.
_doctor_verify() {
    local ok="$1" bad="$2" warn="$3" f="${STATE_DIR}/verify.last"
    DV_LINE=""; DV_PROBLEM=0; DV_WARN=0
    local max="${VERIFY_MAX_AGE:-3456000}"   # 40 days
    if [[ ! -r "$f" ]]; then
        _sched_ensure
        # a janitor verifies in its own timer's run
        local vt=pbo-verify.timer vn=verify; _is_janitor && { vt=pbo-janitor.timer; vn=default; }
        DV_LINE="$warn  no verify recorded yet ($(_sched_next_text "$vt" "$vn" 'pbo verify'))"; DV_WARN=1; return
    fi
    local ep vok sub days; ep="$(jq -r '.epoch//0' "$f" 2>/dev/null)"; vok="$(jq -r '.ok' "$f" 2>/dev/null)"; sub="$(jq -r '.subset//""' "$f" 2>/dev/null)"
    days=$(( ( $(date +%s) - ${ep:-0} ) / 86400 ))
    if [[ "$vok" != true ]]; then DV_LINE="$bad  last verify FAILED ${days}d ago (data read: $sub)"; DV_PROBLEM=1
    elif (( $(date +%s) - ${ep:-0} > max )); then DV_LINE="$warn  last verify ${days}d ago (> $(( max/86400 ))d)"; DV_WARN=1
    else DV_LINE="$ok  last verify ${days}d ago, OK (data read: $sub)"; fi
}

# _doctor_json <problems> <warnings> <line...>: the findings as objects.
# Each line is "  <OK|WARN|FAIL>  <message>" (colour codes stripped); vmid is
# taken from "guest N" / "vmid N" in the message, null otherwise. After
# --fix, `changes` lists what the fix pass changed (or, in a dry run, would
# change): {name, path, change, from, to, applied} (DP_CHANGES_JSON).
_doctor_json() {
    local p="$1" w="$2"; shift 2
    printf '%s\n' "$@" | sed -E 's/\x1b\[[0-9;]*m//g' | jq -R -c '
        capture("^\\s*(?<lv>OK|WARN|FAIL)\\s+(?<msg>.*)$")?
        | { level: ({OK:"ok", WARN:"warn", FAIL:"fail"}[.lv]), message: .msg,
            vmid: ((.msg | capture("(guest|vmid) (?<v>[0-9]{1,9})\\b")? | .v) // null) }' \
      | jq -cs --argjson p "$p" --argjson w "$w" --argjson ch "$DP_CHANGES_JSON" '{status: (if $p == 0 then "ok" else "problems" end), ok: ($p == 0),
            problems: $p, warnings: $w, findings: .} + (if $ch == null then {} else {changes: $ch} end)' | json_emit
}

# fetch: extract+verify one snapshot into the cache WITHOUT restoring. Proves the
# snapshot restores to bytes on disk (restic verifies on read-out) and leaves
# the archive in CACHE_DIR/fetch-<vmid> for use by hand (a copy elsewhere, a
# restore on another host). It is as large as the guest and stays until it is
# removed (or the next fetch of the guest replaces it): the output says where,
# how large and how to remove it, and doctor warns about one older than a
# day. A failed fetch leaves nothing (the exit handler, _scratch_set).
# No global lock.
rdo_fetch() {
    local vmid="$1" ts="$2"
    local target="${CACHE_DIR}/fetch-${vmid}"
    if [[ "${DRY_RUN:-0}" == 1 ]]; then
        # changes nothing: an earlier fetch stays where it is
        _read_tiers_r
        log_info "[dry-run] would extract snapshot vmid=$vmid ts=$ts from the ${RT_R[*]} tier → $target$( [[ -e "$target" ]] && echo " (replacing the archive fetched there before)")"
        [[ "${JSON_OUTPUT:-0}" == 1 ]] && json_result "dry_run" "true" "vmid" "$vmid" "dir" "$target" "tiers" "${RT_R[*]}"
        return "$EX_OK"
    fi
    _cache_dir_ensure fetch
    rm -rf "$target"
    _scratch_set "$target"
    _restic_extract "$vmid" "$ts" "$target" || die "$RX_EXIT" "fetch of $vmid ($ts) failed: $RX_WHY"
    _scratch_keep
    local bytes; bytes="$(du -sb -- "$target" 2>/dev/null | cut -f1)"; [[ "$bytes" =~ ^[0-9]+$ ]] || bytes=0
    local hs; hs="$(numfmt --to=iec --suffix=B "$bytes" 2>/dev/null)" || hs="${bytes} bytes"
    if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then
        json_result "fetched" "true" "vmid" "$vmid" "ts" "$ts" "archive" "$RX_TAR" "verified" "restic" \
            "tier" "$RX_TIER" "dir" "$target" "bytes:n" "$bytes"
    else
        log_info "fetch $vmid: DONE, $RX_TAR (restic-verified on read-out, $RX_TIER tier)"
        log_info "fetch $vmid: $hs in $target stays in the cache until you remove it: rm -rf $target"
    fi
    return "$EX_OK"
}

# unlock: clear a stale restic lock left by a killed backup/prune. restic locks
# are held for the life of a process; a SIGKILL/OOM/reboot leaves one behind and
# the next run fails "repository is already locked". `unlock` removes stale (non-
# live) locks only; a genuinely concurrent run keeps its lock.
rdo_unlock() {
    local rc=0 repo repos=()
    [[ "${LOCAL_REPO:-true}" == "true" ]] && repos+=("$RESTIC_CACHE_REPO")
    [[ "${OFFSITE_ENABLED:-true}" == "true" && -n "${RESTIC_OFFSITE_REPO:-}" ]] && repos+=("$RESTIC_OFFSITE_REPO")
    for repo in "${repos[@]}"; do
        if [[ "${DRY_RUN:-0}" == 1 ]]; then log_info "[dry-run] restic unlock $repo"; continue; fi
        if _restic "$repo" unlock >/dev/null 2>&1; then log_info "unlock: cleared stale locks on $repo"
        else log_warn "unlock: could not unlock $repo (unreachable?)"; rc=1; fi
    done
    [[ "${JSON_OUTPUT:-0}" == 1 ]] && json_result "$( ((rc==0)) && echo ok || echo partial )" "$( ((rc==0)) && echo true || echo false )" "repos" "${repos[*]:-none}"
    (( rc == 0 )) || return "$EX_UNAVAILABLE"
    return "$EX_OK"
}

# _restic_stale_unlock <repo>: auto-clear a lock ONLY if no pbo backup/prune is
# actually running (our own global lock is free). Called before backup/prune so a
# crashed previous run doesn't wedge every future run.
_restic_stale_unlock() {
    local repo="$1"
    [[ "${DRY_RUN:-0}" == 1 ]] && return 0      # a dry run changes nothing, not even locks
    _restic "$repo" list locks 2>/dev/null | grep -q . || return 0   # no locks, nothing to do
    # If pbo itself is mid-operation the lock is legitimate; leave it.
    if [[ -f "$GLOBAL_HOLDER_FILE" ]]; then
        local pid; pid="$(cut -d'|' -f3 "$GLOBAL_HOLDER_FILE" 2>/dev/null)"
        [[ -n "$pid" && "$pid" != "$$" ]] && kill -0 "$pid" 2>/dev/null && return 0
    fi
    log_warn "restic: stale lock on $repo (no live pbo run) → unlocking"
    _restic "$repo" unlock >/dev/null 2>&1 || true
}

# _restic_need_r: the restic version this config needs into _RN_V, and why
# into _RN_WHY: RESTIC_MIN, raised for a feature the config uses that needs a
# newer restic (lib/config_schema.sh _restic_need_version, which install.sh
# shares).
_restic_need_r() {
    local out
    out="$(_restic_need_version "${RESTIC_MIN:-}" "${RESTIC_REST_USERNAME:-}")"
    _RN_V="${out%%|*}" _RN_WHY="${out#*|}"
}

# _doctor_runtime <ok> <bad> <warn> → DRT_LINES, DRT_PROBLEMS, DRT_WARNS: the
# restic binary against RESTIC_MIN (FAIL below it), RESTIC_ENV_FILE (FAIL when
# pbo refuses it; only the file and the names of its keys are shown, never a
# value) and, on a host, the tools the permission rules and the mount need,
# each with the Debian package that has it (a WARN: pbo runs without them, but
# CACHE_DIR stays open, the parents go unchecked, a dead mount stays).
_doctor_runtime() {
    local ok="$1" bad="$2" warn="$3" v t miss=()
    DRT_LINES=(); DRT_PROBLEMS=0; DRT_WARNS=0
    v="$(_restic_version)"
    _restic_need_r
    if [[ -z "$v" ]]; then
        DRT_LINES+=("$bad  restic does not run (RESTIC_BIN=${RESTIC_BIN:-restic}): install restic >= $_RN_V"); DRT_PROBLEMS=1
    elif ! _version_ge "$v" "$_RN_V"; then
        DRT_LINES+=("$bad  restic $v is older than $_RN_V, the oldest this config runs with ($_RN_WHY): install a newer restic or point RESTIC_BIN at one"); DRT_PROBLEMS=1
    else
        DRT_LINES+=("$ok  restic $v (>= $_RN_V)")
    fi
    if [[ -n "${RENV_ERRORS[0]+x}" ]]; then
        local e; for e in "${RENV_ERRORS[@]}"; do DRT_LINES+=("$bad  RESTIC_ENV_FILE $e (restic is not run)"); DRT_PROBLEMS=$((DRT_PROBLEMS+1)); done
    elif [[ "${RENV_PRESENT-0}" == 1 ]]; then
        DRT_LINES+=("$ok  RESTIC_ENV_FILE ${RESTIC_ENV_FILE}: ${#RENV_KEYS[@]} variable(s) for restic only (${RENV_KEYS[*]:-none})")
    fi
    if [[ "${RENV_PRESENT-0}" == 1 ]]; then
        local w; for w in "${RENV_WARNINGS[@]+"${RENV_WARNINGS[@]}"}"; do DRT_LINES+=("$warn  RESTIC_ENV_FILE $w"); DRT_WARNS=$((DRT_WARNS+1)); done
    fi
    # host only: a janitor has no CTs to let through and no catalogue mount
    if ! _is_janitor; then
        for t in setfacl getfacl setpriv findmnt; do
            _tool_present "$t" || miss+=("$t (apt install $(_tool_package "$t"))")
        done
    fi
    if (( ${#miss[@]} )); then
        DRT_LINES+=("$warn  missing tools: ${miss[*]}: the CACHE_DIR ACL, the check of its parents and the mount cleanup need them"); DRT_WARNS=$((DRT_WARNS+1))
    fi
}

# _tool_present <name>: a program on PATH (PBO_TOOLS_MISSING, a test hook,
# names tools to treat as missing).
_tool_present() {
    [[ " ${PBO_TOOLS_MISSING-} " != *" $1 "* ]] || return 1
    command -v "$1" >/dev/null 2>&1
}
# _tool_package <name> → the Debian package that ships it.
_tool_package() {
    case "$1" in
        setfacl|getfacl) printf acl ;;
        setpriv|findmnt|flock|runuser) printf util-linux ;;
        *) printf '%s' "$1" ;;
    esac
}

# doctor: a fast health check that surfaces the things that silently rot, repo
# reachability, permissions (the DR key, CACHE_DIR and the rest of the rule
# table in lib/perms.sh; `doctor --fix` applies it first), the timer and its
# schedule (lib/timers.sh; `doctor --fix` writes the drop-ins too), provider
# snapshots, and, per guest, how old the newest snapshot is (catches a guest
# that quietly stopped being backed up, e.g. one whose data lives on a backup=0
# mountpoint).
# _doctor_repo_ids <ok> <bad> → DRI_LINES, DRI_PROBLEMS: each tier pbo has
# recorded an id for (_repo_verify) still opens and has that id. A tier with
# no record yet is not asked (no backup has opened it; the repo line above
# says whether the read repo answers).
_doctor_repo_ids() {
    local ok="$1" bad="$2" tier repo rec
    DRI_LINES=() DRI_PROBLEMS=0
    for tier in cache offsite; do
        if [[ "$tier" == cache ]]; then
            [[ "${LOCAL_REPO:-true}" == true ]] || continue; repo="$RESTIC_CACHE_REPO"
        else
            [[ "${OFFSITE_ENABLED:-true}" == true && -n "${RESTIC_OFFSITE_REPO:-}" ]] || continue; repo="$RESTIC_OFFSITE_REPO"
        fi
        rec="$(_repo_id_recorded "$tier")"
        # nothing recorded, or recorded for another place (the config changed;
        # the next backup records this one)
        [[ -n "$rec" && -n "$repo" && "$(_repo_id_place "$tier")" == "$(_mask_url "$repo")" ]] || continue
        if ! _restic_repo_id_r "$repo"; then
            local why="$RID_WHY"
            [[ "$tier" == cache ]] && why+="; is the disk it is on mounted? Backups stop until it is back"
            DRI_LINES+=("$bad  the $tier repo $(_mask_url "$repo") does not open ($why)"); DRI_PROBLEMS=$((DRI_PROBLEMS+1))
        elif [[ "$RID_R" != "$rec" ]]; then
            DRI_LINES+=("$bad  the $tier repo $(_mask_url "$repo") has the id ${RID_R:0:12}, pbo backed up to ${rec:0:12}: backups refuse it ('pbo init' takes it if it is the repo to use now)"); DRI_PROBLEMS=$((DRI_PROBLEMS+1))
        else
            DRI_LINES+=("$ok  the $tier repo is the one pbo backs up to (id ${rec:0:12})")
        fi
    done
}

# _doctor_copies <ok> <bad> <warn> <read repo> <its snapshots JSON> →
# DCP_LINES, DCP_PROBLEMS, DCP_WARNS: offsite copies recorded for a retry
# (a FAIL once one is older than PVE_SPOOL_MAX_AGE), archives an interrupted
# ingest left in CACHE_DIR, and in cached mode the cache snapshots that are
# not offsite although they are newer (by ts) than their guest's newest offsite one
# (an older cache-only snapshot is normal: offsite keeps one per day, the
# cache its last N). Those with no record get one with --fix.
_doctor_copies() {
    local ok="$1" bad="$2" warn="$3" rrepo="$4" osnaps="$5" nc oldc smax n
    DCP_LINES=() DCP_PROBLEMS=0 DCP_WARNS=0
    _cfg_int_r PVE_SPOOL_MAX_AGE; smax="$_CI_R"
    nc="$(_copy_pending_list | grep -c . || true)"
    if (( nc > 0 )) && ! _copy_offsite_on; then
        # offsite copying was turned off after the copies failed: nothing to retry
        DCP_LINES+=("$warn  $nc copy record(s) in $(_copy_pending_dir) but offsite copying is off: they are ignored ('pbo ingest --pending' removes them)"); DCP_WARNS=$((DCP_WARNS+1))
    elif (( nc > 0 )); then
        oldc="$(find "$(_copy_pending_dir)" -maxdepth 1 -type f -name '*_*' -mmin +$(( smax / 60 )) 2>/dev/null | wc -l)"
        if (( oldc > 0 )); then
            DCP_LINES+=("$bad  $nc snapshot(s) are in the cache repo but not offsite, $oldc for more than $(( smax / 3600 ))h: run 'pbo ingest --pending' (records in $(_copy_pending_dir))"); DCP_PROBLEMS=$((DCP_PROBLEMS+1))
        else
            DCP_LINES+=("$warn  $nc snapshot(s) wait for their offsite copy (the next run-schedule or 'pbo ingest --pending' copies them)"); DCP_WARNS=$((DCP_WARNS+1))
        fi
    fi
    n="$(_ingest_inflight_list | grep -c . || true)"
    if (( n > 0 )); then
        DCP_LINES+=("$warn  $n archive(s) were left in CACHE_DIR by an ingest that was cut off (records in $(_ingest_inflight_dir)): 'pbo ingest --pending' puts them back into the spool and uploads them"); DCP_WARNS=$((DCP_WARNS+1))
    fi
    _copy_offsite_on || return 0
    [[ "$rrepo" == "$RESTIC_OFFSITE_REPO" ]] && jq -e 'type == "array"' >/dev/null 2>&1 <<<"$osnaps" || return 0
    local csnaps only m unrec=() fixed=0
    csnaps="$(_restic "$RESTIC_CACHE_REPO" --no-lock snapshots --json 2>/dev/null)" || return 0
    jq -e 'type == "array"' >/dev/null 2>&1 <<<"$csnaps" || return 0
    only="$(jq -r --argjson o "$osnaps" '
        def tag($p): ((.tags // []) | map(select(startswith($p + "="))) | .[0] // "" | sub("^" + $p + "="; ""));
        ($o | map({v: tag("vmid"), t: tag("ts")}) | map(select(.v != "" and .t != ""))) as $off
        | ($off | map("\(.v)_\(.t)") | INDEX(.)) as $have
        | ($off | group_by(.v) | map({key: .[0].v, value: (map(.t) | max)}) | from_entries) as $newest
        | .[] | {v: tag("vmid"), t: tag("ts")} | select(.v != "" and .t != "")
        | select($have["\(.v)_\(.t)"] == null and ($newest[.v] == null or .t > $newest[.v]))
        | "\(.v)_\(.t)"' <<<"$csnaps" 2>/dev/null | sort -u)" || only=''
    local cdir; cdir="$(_copy_pending_dir)"
    while IFS= read -r m; do
        [[ -n "$m" ]] && _copy_pending_valid "$m" || continue
        [[ -e "$cdir/$m" ]] && continue
        if (( ${DOCTOR_FIX:-0} )) && [[ "${DRY_RUN:-0}" != 1 ]]; then _copy_pending_mark "$CPV_VMID" "$CPV_TS" >/dev/null 2>&1; fixed=$((fixed+1)); fi
        unrec+=("$CPV_VMID ts=$CPV_TS")
    done <<<"$only"
    (( ${#unrec[@]} )) || return 0
    local list; list="$(printf '%s, ' "${unrec[@]:0:5}")"; list="${list%, }"
    (( ${#unrec[@]} > 5 )) && list+=", ..."
    if (( fixed )); then
        DCP_LINES+=("$warn  ${#unrec[@]} snapshot(s) were in the cache only, newer than their guest's newest offsite snapshot ($list): recorded now, the next run-schedule or 'pbo ingest --pending' copies them"); DCP_WARNS=$((DCP_WARNS+1))
    else
        DCP_LINES+=("$warn  ${#unrec[@]} snapshot(s) are in the cache only, newer than their guest's newest offsite snapshot, and no copy is recorded for them ($list): 'pbo doctor --fix' records them for the next run-schedule or 'pbo ingest --pending'"); DCP_WARNS=$((DCP_WARNS+1))
    fi
}

# --- the dead man's switch on the host -----------------------------------------
# A host that stops backing up makes no run fail: pbo.timer disabled, the node
# off at night, the PVE job that owns the guests (integrated mode) disabled, a
# pbo-skip tag set by mistake, a run that hangs. Doctor only warns, and on a
# host no timer runs doctor; run-schedule alerts only about the backups it
# tried. So two timers that run apart from the backup check every guest of
# this node's backup set (_backup_set, as doctor): `verify --scheduled`
# (pbo-verify.timer, from the repo backups are read from) and, with the
# Proxmox integration on, `catalog refresh --alert-stale` (pbo-catalog.timer,
# from the index it has just written: no extra repo read). A guest whose newest
# snapshot is older than DOCTOR_MAX_AGE, or that has none once doctor's grace
# for a new setup is over, is named in one failure alert: the janitor's doctor
# does the same for an append-only setup. The same list alerts once a day
# (STATE_DIR/freshness-alert holds the day and the vmids); a guest that turns
# stale alerts at once; all fresh again clears it. FRESHNESS_ALERT=false turns
# it off; the janitor (its doctor alerts) and a dry run never alert here.
# HEARTBEAT_URL (lib/notify.sh) covers what no check on this host can: a node
# that is down.

# _freshness_newest_r <restic snapshots JSON> → FN_R: {vmid: epoch of its
# newest snapshot}; {} for anything that is no snapshot list.
FN_R='{}'
_freshness_newest_r() {
    FN_R="$(jq -c '
        def ts: (capture("^(?<d>[0-9-]+T[0-9:]+)(\\.[0-9]+)?(?<z>Z|(?<s>[+-])(?<h>[0-9]{2}):(?<m>[0-9]{2}))$")
                 | ((.d + "Z") | fromdateiso8601)
                   - (if .z == "Z" then 0 else ((if .s == "+" then 1 else -1 end) * ((.h|tonumber)*3600 + (.m|tonumber)*60)) end))? // null;
        if type != "array" then {} else
        [ .[] | {v: ((.tags // []) | map(select(type == "string" and startswith("vmid="))) | .[0] // "" | sub("^vmid="; "")),
                 t: ((.time // "") | ts)}
          | select((.v | test("^[0-9]{1,9}$")) and .t != null) ]
        | group_by(.v) | map({key: .[0].v, value: (map(.t) | max | floor)}) | from_entries end' <<<"$1" 2>/dev/null)" || FN_R='{}'
    [[ -n "$FN_R" ]] || FN_R='{}'
}

# _freshness_alert <caller> <newest>: <newest> as _freshness_newest_r gives
# it. 0: every guest is fresh (or the check is off), 1: stale guests (logged,
# and alerted as above).
_freshness_alert() {
    local caller="$1" newest="$2" now max id t ids stamp day line
    local -a stale=()
    [[ "${FRESHNESS_ALERT:-true}" == true && "${DRY_RUN:-0}" != 1 ]] || return 0
    { declare -F _is_janitor >/dev/null && _is_janitor; } && return 0
    jq -e 'type == "object"' >/dev/null 2>&1 <<<"$newest" || return 0
    now="$(date +%s)"; max="${DOCTOR_MAX_AGE:-172800}"; [[ "$max" =~ ^[0-9]+$ ]] || max=172800
    _guest_meta_load; _pve_jobs_load
    _doctor_grace_init
    while read -r id; do
        [[ "$id" =~ ^[0-9]{1,9}$ ]] || continue
        t="$(jq -r --arg v "$id" '.[$v] // empty' <<<"$newest" 2>/dev/null)"
        if [[ ! "$t" =~ ^[0-9]+$ ]]; then
            # a guest of a new setup whose first backup is not due yet
            _doctor_grace_r "$id" && continue
            stale+=("$id (no snapshot)")
        elif (( now - t > max )); then
            stale+=("$id ($(( (now - t) / 3600 ))h)")
        fi
    done < <(_backup_set)
    stamp="${STATE_DIR%/}/freshness-alert"
    if (( ${#stale[@]} == 0 )); then
        rm -f -- "$stamp" 2>/dev/null || true
        return 0
    fi
    ids="$(printf '%s\n' "${stale[@]%% *}" | sort -n | paste -sd' ' -)"
    day="$(date +%F)"
    log_warn "$caller: no backup newer than DOCTOR_MAX_AGE ($(( max / 3600 ))h) for guest(s) ${stale[*]}"
    line="$(cat -- "$stamp" 2>/dev/null || true)"
    if [[ "$line" != "$day $ids" ]]; then
        notify_failure "$(_local_node): no backup newer than $(( max / 3600 ))h for guest(s) ${stale[*]}. Is pbo.timer enabled and running, the node up, the PVE backup job enabled? ('pbo guests', 'pbo doctor')"
        # a check run by hand on a terminal sends nothing: the next timer run alerts
        _notify_attended || { printf '%s\n' "$day $ids" > "$stamp"; } 2>/dev/null || true
    fi
    return 1
}

# _freshness_check <caller>: _freshness_alert on the snapshots of the repo
# backups are read from (--no-lock). A repo that does not answer is left to
# whatever reads it (verify fails and alerts on it): no freshness verdict.
_freshness_check() {
    local repo snaps
    [[ "${FRESHNESS_ALERT:-true}" == true && "${DRY_RUN:-0}" != 1 ]] || return 0
    { declare -F _is_janitor >/dev/null && _is_janitor; } && return 0
    repo="$(_restic_read_repo)"
    snaps="$(_restic "$repo" --no-lock snapshots --json 2>/dev/null)" \
        && jq -e 'type == "array"' >/dev/null 2>&1 <<<"$snaps" \
        || { log_warn "$1: the freshness check could not read $(_mask_url "$repo")"; return 0; }
    _freshness_newest_r "$snaps"
    _freshness_alert "$1" "$FN_R" || true
    return 0
}

# _doctor_prune_owner <ok> <warn> → DPO_LINE, DPO_WARN: PRUNE_OWNER against
# pmxcfs' member list (lib/cluster.sh _prune_owner_known). A name no node has
# makes every node's prune timer skip, so no retention runs anywhere: a WARN
# here (the prune timer itself fails with 78 and alerts). Nothing to say when
# it is empty.
_doctor_prune_owner() {
    DPO_LINE='' DPO_WARN=0
    [[ -n "${PRUNE_OWNER:-}" ]] || return 0
    if ! _prune_owner_known; then
        DPO_LINE="$2  PRUNE_OWNER=$PRUNE_OWNER is not a node of this cluster (nodes: $(_cluster_node_names | paste -sd' ' -)): no node applies retention, the repos grow without end ('pbo config set PRUNE_OWNER <node>', or unset it)"
        DPO_WARN=1
    elif _is_prune_owner; then DPO_LINE="$1  PRUNE_OWNER=$PRUNE_OWNER: this node applies retention"
    else DPO_LINE="$1  PRUNE_OWNER=$PRUNE_OWNER: that node applies retention, this one skips it"; fi
}

# _doctor_sftp_keepalive <ok> <warn> → DSK_LINE, DSK_WARN: an sftp offsite
# whose ssh has no keepalive (ServerAliveInterval) or may prompt (BatchMode):
# a connection that dies mid-upload hangs restic, the run and the next nights'
# runs for hours, without an alert. What ssh would use comes from `ssh -G`
# with the command's own options (the user's ssh config counts, as it does
# when restic runs it), else from the command's words. `pbo init` writes both
# options since this pbo; an older command gets them by hand.
_doctor_sftp_keepalive() {
    local scmd="${RESTIC_SFTP_COMMAND:-}" g=() t=() i n w dest='' out sai='' bm='' miss=()
    DSK_LINE='' DSK_WARN=0
    [[ "${OFFSITE_ENABLED:-true}" == true && "${RESTIC_OFFSITE_REPO:-}" == sftp:* ]] || return 0
    declare -F _setup_sftp_parse >/dev/null || return 0
    _setup_sftp_parse "$RESTIC_OFFSITE_REPO" "$scmd"
    if [[ -n "$scmd" ]]; then
        read -r -a t <<<"$scmd"
        [[ "${t[0]##*/}" == ssh ]] || return 0   # another program: nothing to tell
        # the options up to the destination and after it, never -s, the
        # remote command or -E (a log file -G would open)
        n="${#t[@]}"; i=1
        while (( i < n )); do
            w="${t[i]}"
            if [[ "$w" != -* ]]; then [[ -z "$dest" ]] || break; dest="$w"; g+=("$w"); i=$((i+1)); continue; fi
            case "$w" in
                -s|-G|-V|-E?*) ;;
                -E) i=$((i+2)); continue ;;
                -[BbcDeFIiJLlmOopQRSWw]) g+=("$w" "${t[i+1]-}"); i=$((i+2)); continue ;;
                *) g+=("$w") ;;
            esac
            i=$((i+1))
        done
    elif [[ -n "$_SP_HOST" ]]; then
        [[ -z "$_SP_USER" ]] || g+=(-l "$_SP_USER")
        [[ -z "$_SP_PORT" ]] || g+=(-p "$_SP_PORT")
        g+=("$_SP_HOST")
    fi
    if (( ${#g[@]} )) && command -v ssh >/dev/null 2>&1 && out="$(ssh -G "${g[@]}" </dev/null 2>/dev/null)"; then
        sai="$(awk '$1 == "serveraliveinterval" {print $2; exit}' <<<"$out")"
        bm="$(awk '$1 == "batchmode" {print $2; exit}' <<<"$out")"
    else
        if [[ "${scmd,,}" =~ serveraliveinterval[=[:space:]]+([0-9]+) ]]; then sai="${BASH_REMATCH[1]}"; fi
        if [[ "${scmd,,}" =~ batchmode[=[:space:]]+yes ]]; then bm=yes; fi
    fi
    [[ "$sai" =~ ^[1-9][0-9]*$ ]] || miss+=("-o ServerAliveInterval=30 -o ServerAliveCountMax=4")
    [[ "$bm" == yes ]] || miss+=("-o BatchMode=yes")
    if (( ${#miss[@]} == 0 )); then DSK_LINE="$1  the sftp connection has keepalives and BatchMode"; return 0; fi
    local what="no keepalive (ServerAliveInterval)" none=''
    [[ ! "$sai" =~ ^[1-9] ]] || what="keepalives but no BatchMode"
    [[ -n "$scmd" ]] || none=" (none is set and restic runs plain ssh: set one, or the options for this host in root's ~/.ssh/config)"
    DSK_LINE="$2  the sftp connection to the offsite repo has $what: a connection that dies mid-upload can hang the nightly run for hours. Add ${miss[*]} to RESTIC_SFTP_COMMAND$none"
    DSK_WARN=1
    return 0
}

# _doctor_key_export <ok> <warn> → DKE_LINE, DKE_WARN: when and where `pbo key
# export` last wrote the DR export (STATE_DIR/key-export.json, lib/key.sh). No
# export at all, or a DR key file that changed after it (rotate-key installs
# a new one), is a WARN: the copy kept off the host is the only way back to
# the offsite backups once the host is lost, and one with an old key opens
# nothing. Nothing to say without a DR key file.
_doctor_key_export() {
    local f kf="${RESTIC_PASSWORD_FILE:-}" st when to mt cur
    DKE_LINE='' DKE_WARN=0
    [[ -n "$kf" && -f "$kf" ]] || return 0
    f="$(_key_export_stamp_file)"
    if ! st="$(cat -- "$f" 2>/dev/null)" || ! jq -e 'type == "object"' >/dev/null 2>&1 <<<"$st"; then
        DKE_LINE="$2  the DR key was never exported ('pbo key export --to <file>', keep it off this host): without it the backups cannot be read once this host is lost"
        DKE_WARN=1; return 0
    fi
    when="$(jq -r '.time // "?"' <<<"$st")"; to="$(jq -r '.to // "?"' <<<"$st")"
    mt="$(jq -r '.key_mtime // empty' <<<"$st")"
    cur="$(stat -c %Y -- "$kf" 2>/dev/null || true)"
    if [[ -n "$cur" && "$mt" != "$cur" ]]; then
        DKE_LINE="$2  the DR key file $kf changed after its last export ($when, to $to): rotate-key? Export it again ('pbo key export --to <file>') and replace the copy kept off this host, which no longer opens the repos"
        DKE_WARN=1; return 0
    fi
    DKE_LINE="$1  DR key exported $when (to $to)"
}

rdo_doctor() {
    command -v jq >/dev/null 2>&1 || die "$EX_UNAVAILABLE" "jq required for doctor"
    _guest_meta_load    # once, in this shell: the $(...) calls below inherit it
    _is_janitor || _pve_jobs_load   # the same for guest ownership (no-op in standalone)
    local problems=0 warns=0 lines=()
    local ok="  ${C_G:-}OK${C_0:-}" bad="  ${C_R:-}FAIL${C_0:-}" warn="  ${C_Y:-}WARN${C_0:-}"

    # Permissions: the rule table (lib/perms.sh), after `doctor --fix` applied
    # it. The DR key line comes first, as it always did.
    _doctor_perms "$ok" "$bad" "$warn"
    lines+=("${DP_DR[@]+"${DP_DR[@]}"}"); problems=$((problems+DP_PROBLEMS)); warns=$((warns+DP_WARNS))

    # A cache move (lib/cachemove.sh) that did not finish blocks every backup.
    _cm_doctor
    case "$CMD_LEVEL" in
        fail) lines+=("$bad  $CMD_LINE"); problems=$((problems+1)) ;;
        ok)   lines+=("$ok  $CMD_LINE") ;;
    esac
    # restic's version, RESTIC_ENV_FILE and the tools the permission checks use
    _doctor_runtime "$ok" "$bad" "$warn"
    lines+=("${DRT_LINES[@]+"${DRT_LINES[@]}"}"); problems=$((problems+DRT_PROBLEMS)); warns=$((warns+DRT_WARNS))

    # Repo reachable.
    local repo; repo="$(_restic_read_repo)"
    if _restic "$repo" --no-lock cat config >/dev/null 2>&1; then lines+=("$ok  repo $(_mask_url "$repo") reachable")
    else lines+=("$bad  repo $(_mask_url "$repo") not reachable"); problems=$((problems+1)); fi

    # Timer enabled (the janitor's own timer on a janitor).
    local timer=pbo.timer what="nightly backup"
    _is_janitor && { timer=pbo-janitor.timer; what="offsite retention + verify"; }
    if systemctl is-enabled "$timer" >/dev/null 2>&1; then lines+=("$ok  $timer enabled")
    else lines+=("$warn  $timer not enabled (no $what)"); warns=$((warns+1)); fi
    # Proxmox integration: the catalogue the storage plugin reads
    if ! _is_janitor && ! _integration_standalone; then
        if systemctl is-enabled pbo-catalog.timer >/dev/null 2>&1; then lines+=("$ok  pbo-catalog.timer enabled")
        else lines+=("$warn  pbo-catalog.timer not enabled (the PVE storage view goes stale; 'pbo integrate enable' turns it on)"); warns=$((warns+1)); fi
    fi
    # The timer schedules (SCHEDULE_*): the drop-ins as the config says
    # (lib/timers.sh; `doctor --fix` writes them)
    _sched_ensure
    _doctor_schedule "$ok" "$bad" "$warn"
    lines+=("${DSC_LINES[@]+"${DSC_LINES[@]}"}"); problems=$((problems+DSC_PROBLEMS)); warns=$((warns+DSC_WARNS))

    # Append-only offsite (host side): prove the server refuses deletes.
    _doctor_append_only "$ok" "$bad" "$warn"
    lines+=("${AO_LINES[@]+"${AO_LINES[@]}"}"); problems=$((problems+AO_PROBLEMS)); warns=$((warns+AO_WARNS))

    # Host only: PRUNE_OWNER names a node, the sftp connection cannot hang
    # for hours, the DR key was exported since it last changed
    if ! _is_janitor; then
        _doctor_prune_owner "$ok" "$warn"
        [[ -z "$DPO_LINE" ]] || lines+=("$DPO_LINE"); warns=$((warns+DPO_WARN))
        _doctor_sftp_keepalive "$ok" "$warn"
        [[ -z "$DSK_LINE" ]] || lines+=("$DSK_LINE"); warns=$((warns+DSK_WARN))
        _doctor_key_export "$ok" "$warn"
        [[ -z "$DKE_LINE" ]] || lines+=("$DKE_LINE"); warns=$((warns+DKE_WARN))
    fi

    # Ransomware backstop: a verified append-only server, or provider snapshots.
    if _is_janitor; then :
    elif (( AO_VERIFIED )); then :
    elif [[ "${STORAGE_BOX_SNAPSHOTS_CONFIRMED:-false}" == "true" ]]; then lines+=("$ok  provider snapshots confirmed")
    else lines+=("$warn  no ransomware backstop: offsite is not append-only and no snapshots of the target's provider are confirmed (STORAGE_BOX_SNAPSHOTS_CONFIRMED=false)"); warns=$((warns+1)); fi

    # Janitor: repo files must stay owned by the rest-server user.
    if _is_janitor && [[ "$repo" != *:* ]]; then
        local own
        if own="$(_doctor_janitor_ownership "$repo")"; then lines+=("$ok  repo file ownership consistent")
        else lines+=("$bad  $own"); problems=$((problems+1)); fi
    fi

    # The other permission findings: CACHE_DIR closed with an ACL entry per
    # unprivileged CT, the directories above it, LOCK_DIR, logs, state, config.
    lines+=("${DP_LINES[@]+"${DP_LINES[@]}"}")
    # A CACHE_DIR that does not exist (no rule above checks a missing path)
    _doctor_cache_dir "$warn"
    [[ -z "$DCD_LINE" ]] || { lines+=("$DCD_LINE"); warns=$((warns+1)); }
    # Archives a fetch left on purpose, or a killed restore could not remove
    DSC_SCRATCH_LINE=''; _is_janitor || _doctor_scratch "$warn"
    [[ -z "$DSC_SCRATCH_LINE" ]] || { lines+=("$DSC_SCRATCH_LINE"); warns=$((warns+1)); }

    # Config: unknown keys (typos) and a config newer than this pbo. Before
    # the ntfy blocks below: _ntfy_configured fills NTFY_URL, NTFY_TOKEN and
    # NTFY_TOPIC from NTFY_CREDS_FILE, and _config_check checks the values in
    # the shell, so it would report the file's values as the config's.
    _config_check "${PBO_CONFIG_LOADED:-}" "${PBO_CONFIG_SHARED_LOADED:-}"
    local cl; for cl in "${CC_LINES[@]+"${CC_LINES[@]}"}"; do lines+=("$warn  $cl"); done
    warns=$((warns+CC_WARNS))
    # What the strict reader found (load_config already stopped on its errors):
    # a key pbo ignores in the cluster-shared file is a FAIL, the rest warnings.
    _config_doctor_lines
    for cl in "${CDL_FAIL[@]+"${CDL_FAIL[@]}"}"; do lines+=("$bad  $cl"); problems=$((problems+1)); done
    for cl in "${CDL_WARN[@]+"${CDL_WARN[@]}"}"; do lines+=("$warn  $cl"); warns=$((warns+1)); done

    # ntfy's credentials file (lib/notify.sh): one pbo does not use, or one
    # that lacks a key. Not under PBO_NO_NOTIFY: this is the config, nothing
    # is sent.
    _ntfy_doctor "$ok" "$bad" "$warn"
    lines+=("${NTD_LINES[@]+"${NTD_LINES[@]}"}"); warns=$((warns+NTD_WARNS))

    # The Proxmox notification templates pbo ships (lib/notify.sh; --fix
    # installs them again), then alerting: someone has to hear about a failed
    # backup.
    _doctor_templates "$ok" "$bad" "$warn"
    lines+=("${DTP_LINES[@]+"${DTP_LINES[@]}"}"); warns=$((warns+DTP_WARNS))
    if [[ "${PBO_NO_NOTIFY:-0}" != 1 ]]; then
        local nb=(); _ntfy_configured && nb+=(ntfy); _notify_use_pve && nb+=(proxmox)
        if (( ${#nb[@]} == 0 )); then lines+=("$warn  no alerting: no ntfy configured and Proxmox notifications unavailable (NOTIFY_PVE=${NOTIFY_PVE:-auto})"); warns=$((warns+1))
        elif [[ " ${nb[*]} " == *" proxmox "* && "$DTP_STATE" == skip ]] && ! _pve_templates_installed; then lines+=("$warn  Proxmox notifications on but pbo templates missing in $PVE_TEMPLATE_DIR (pbo doctor --fix installs them)"); warns=$((warns+1))
        else lines+=("$ok  alerts via ${nb[*]}"); fi
    fi

    # Integrity: when did verify last run, and did it pass.
    _doctor_verify "$ok" "$bad" "$warn"
    lines+=("$DV_LINE"); problems=$((problems+DV_PROBLEM)); warns=$((warns+DV_WARN))

    # Proxmox integration: the mode, and who owns each guest (lib/ownership.sh).
    if ! _is_janitor; then
        _doctor_integration "$ok" "$bad" "$warn"
        lines+=("${DI_LINES[@]+"${DI_LINES[@]}"}"); problems=$((problems+DI_PROBLEMS)); warns=$((warns+DI_WARNS))
    fi

    # Restore tests: the proof that a backup boots, not just that its bytes are intact.
    if ! _is_janitor; then
        _doctor_testrestore "$ok" "$bad" "$warn"
        lines+=("${TRD_LINES[@]}"); problems=$((problems+TRD_PROBLEMS)); warns=$((warns+TRD_WARNS))
    fi

    # Per-guest freshness: newest snapshot age vs DOCTOR_MAX_AGE, for every guest
    # on this node. A live guest with NO snapshot at all is a hard finding.
    # On a janitor there are no local guests: check every vmid seen in the repo,
    # which catches a host that quietly stopped sending backups.
    local now; now="$(date +%s)"
    local snaps; snaps="$(_restic "$repo" snapshots --json 2>/dev/null || echo '[]')"
    # Snapshots claiming a time in the future: clock trouble, or a writer trying
    # to take over the retention buckets. The janitor refuses to prune while any exist.
    local fut; fut="$(_future_snapshots "$snaps")"
    if [[ -n "$fut" ]]; then lines+=("$bad  snapshots dated in the future: $fut$(_is_janitor && echo ' (janitor prune is blocked until they are gone)')"); problems=$((problems+1)); fi
    # the repos are the ones pbo backs up to; offsite copies that wait, ingests
    # that were cut off, snapshots that are in the cache only
    if ! _is_janitor; then
        _doctor_repo_ids "$ok" "$bad"
        lines+=("${DRI_LINES[@]+"${DRI_LINES[@]}"}"); problems=$((problems+DRI_PROBLEMS))
        _doctor_copies "$ok" "$bad" "$warn" "$repo" "$snaps"
        lines+=("${DCP_LINES[@]+"${DCP_LINES[@]}"}"); problems=$((problems+DCP_PROBLEMS)); warns=$((warns+DCP_WARNS))
    fi
    # Guests with snapshots under several path sets (CACHE_DIR moved, host paths
    # changed): retention keeps each as one guest (lib/policy.sh _split_guests).
    # From the list just loaded, no extra round-trip. Informational, unless
    # RETENTION_GROUP_BY is anything but guest: then the old path groups are
    # never pruned. The local setting only says how retention runs where this
    # machine owns the repo's retention: on an append-only offsite the janitor
    # prunes with its own RETENTION_GROUP_BY, which only its doctor can see.
    local sg_id sg_n sg_kind sg_split="" sg_shared="" sg_ns=0 sg_nh=0
    while IFS=$'\t' read -r sg_id sg_n sg_kind; do
        [[ -n "$sg_id" ]] || continue
        if [[ "$sg_kind" == split ]]; then sg_split+="${sg_split:+, }$sg_id ($sg_n paths)"; sg_ns=$((sg_ns+1))
        else sg_shared+="${sg_shared:+, }$sg_id ($sg_n paths)"; sg_nh=$((sg_nh+1)); fi
    done < <(_split_guests "$snaps")
    local sg_ao=0; [[ "$repo" == "${RESTIC_OFFSITE_REPO:-}" ]] && _offsite_append_only && sg_ao=1
    if (( sg_ns && sg_ao )); then
        lines+=("$ok  $sg_ns guest(s) have snapshots under more than one path (CACHE_DIR moved / host paths changed); offsite is append-only, so the janitor's RETENTION_GROUP_BY decides how they are retained (run doctor on the janitor): $sg_split")
    elif (( sg_ns )) && [[ "${RETENTION_GROUP_BY:-guest}" != guest ]]; then
        lines+=("$warn  $sg_ns guest(s) have snapshots under more than one path (CACHE_DIR moved / host paths changed), and RETENTION_GROUP_BY=${RETENTION_GROUP_BY} retains each path on its own, so the old ones are never pruned: $sg_split"); warns=$((warns+1))
    elif (( sg_ns )); then
        lines+=("$ok  $sg_ns guest(s) have snapshots under more than one path (CACHE_DIR moved / host paths changed); retained as one guest each: $sg_split")
    fi
    if (( sg_nh )); then
        lines+=("$warn  $sg_nh guest(s) have snapshots under more than one path, one of them shared with another vmid or with snapshots without a vmid tag: retained per path as in 0.5: $sg_shared"); warns=$((warns+1))
    fi
    if _is_janitor; then
        local back brc=0; back="$(_backdated_snapshots "$snaps" "$repo")" || brc=$?
        (( brc == 0 )) || { lines+=("$bad  janitor baseline $(_janitor_seen_file "$repo") unreadable or malformed (prune blocked)"); problems=$((problems+1)); }
        if [[ -n "$back" ]]; then lines+=("$bad  backdated snapshots (arrived after the last janitor run, claim an earlier time): $back (prune blocked)"); problems=$((problems+1)); fi
        [[ -r "$(_janitor_seen_file "$repo")" ]] || { lines+=("$warn  janitor has no baseline of seen snapshots yet (set on the first prune)"); warns=$((warns+1)); }
    fi
    local id newest age hrs guests
    if _is_janitor; then
        guests="$(printf '%s' "$snaps" | jq -r '[.[].tags[]? | select(startswith("vmid=") and (startswith("vmid=host-")|not)) | sub("^vmid=";"") | select(test("^[0-9]{1,9}$"))] | unique | .[]' 2>/dev/null || true)"
    else
        guests="$(_backup_set || true)"
        local sk; for sk in $(_backup_set_skipped); do lines+=("$warn  guest $sk is not backed up (Proxmox tag pbo-skip)"); warns=$((warns+1)); done
        # a guest of this node that nothing backs up: BACKUP_ORDER is a list
        # that does not name it (a guest created after the list was written),
        # no PVE job owns it, and no pbo-skip tag says it is meant to be so
        local unc; unc="$(_backup_set_uncovered | paste -sd' ' -)"
        if [[ -n "$unc" ]]; then
            lines+=("$warn  guest(s) $unc NOT COVERED: on this node, but not in BACKUP_ORDER, owned by no PVE job and not tagged pbo-skip; add them to BACKUP_ORDER (or BACKUP_ORDER=auto), or tag them pbo-skip if that is meant (pbo guests)")
            warns=$((warns+1))
        fi
        # own retention below the default: visible, since anyone who can edit the
        # guest's tags can set it (the floor is KEEP_OVERRIDE_MIN_LAST snapshots)
        local g kt p n def low
        while read -r g; do
            [[ -n "$g" ]] || continue
            kt="$(_guest_keep_tag "$g")"; [[ -n "$kt" ]] || continue
            low=""
            for p in ${kt//./ }; do
                n=$((10#${p:1})); case "${p:0:1}" in d) def="${KEEP_OFFSITE_DAILY:-7}";; w) def="${KEEP_OFFSITE_WEEKLY:-4}";; m) def="${KEEP_OFFSITE_MONTHLY:-6}";; y) def="${KEEP_OFFSITE_YEARLY:-0}";; esac
                [[ "$def" =~ ^[0-9]+$ ]] && (( n < def )) && low+="${low:+, }${p:0:1} $n < $def"
            done
            [[ -n "$low" ]] && { lines+=("$warn  guest $g keeps less than the default ($low; tag pbo-keep-*)"); warns=$((warns+1)); }
        done <<<"$guests"
    fi
    # a new setup (lib/init.sh): no snapshot yet is a WARN until the first
    # scheduled backup was due; without the stamp a FAIL, as it always was
    _doctor_grace_init
    while read -r id; do
        [[ -n "$id" ]] || continue
        newest="$(printf '%s' "$snaps" | jq -r --arg v "$id" '[ .[] | select((.tags//[])|any(.=="vmid=\($v)")) | .time ] | sort | last // empty' 2>/dev/null)"
        if [[ -z "$newest" ]]; then
            if _doctor_grace_r "$id"; then lines+=("$warn  $DG_LINE"); warns=$((warns+1))
            else lines+=("$bad  guest $id has NO snapshot in the repo"); problems=$((problems+1)); fi
            continue
        fi
        age=$(( now - $(date -d "$newest" +%s 2>/dev/null || echo "$now") )); hrs=$(( age/3600 ))
        if (( age > ${DOCTOR_MAX_AGE:-172800} )) && _is_janitor; then
            # on the janitor this is the only sign that a host stopped sending: a problem, and an alert
            lines+=("$bad  guest $id newest snapshot ${hrs}h old (> $(( ${DOCTOR_MAX_AGE:-172800}/3600 ))h): its host stopped sending backups?"); problems=$((problems+1))
            notify_failure "janitor: guest $id has no new snapshot for ${hrs}h, its host may have stopped sending backups"
        elif (( age > ${DOCTOR_MAX_AGE:-172800} )); then lines+=("$warn  guest $id newest snapshot ${hrs}h old (> $(( ${DOCTOR_MAX_AGE:-172800}/3600 ))h)"); warns=$((warns+1))
        else lines+=("$ok  guest $id newest snapshot ${hrs}h old"); fi
    done <<<"$guests"
    _doctor_grace_note
    [[ -z "$DG_NOTE" ]] || lines+=("$ok  $DG_NOTE")
    # the host's own configuration (pbo backup-host): its age is checked only
    # when pbo-host-backup.timer is enabled (a host that backs itself up by
    # hand, or not at all, gets an OK line that says so)
    if ! _is_janitor; then
        local hid hnew hage hb_on=0 hmax="${HOST_BACKUP_MAX_AGE:-259200}"
        [[ "$hmax" =~ ^[0-9]+$ ]] && (( 10#$hmax > 0 )) || hmax=259200
        hmax=$((10#$hmax))
        hid="$(_host_id)"; _sched_ensure
        _sched_systemctl is-enabled --quiet pbo-host-backup.timer </dev/null >/dev/null 2>&1 && hb_on=1
        hnew="$(printf '%s' "$snaps" | jq -r --arg v "$hid" '[ .[] | select((.tags//[])|any(.=="vmid=\($v)")) | .time ] | sort | last // empty' 2>/dev/null)"
        hage=''; [[ -z "$hnew" ]] || hage=$(( now - $(date -d "$hnew" +%s 2>/dev/null || echo "$now") ))
        if (( hb_on )); then
            if [[ -z "$hage" ]]; then
                lines+=("$warn  host backup: pbo-host-backup.timer is enabled, but there is no host snapshot ($hid) in the repo yet ($(_sched_next_text pbo-host-backup.timer host-backup 'pbo backup-host'); a failed run: journalctl -u pbo-host-backup.service)"); warns=$((warns+1))
            elif (( hage > hmax )); then
                lines+=("$warn  host backup: newest host snapshot ($hid) $(( hage/3600 ))h old (> $(( hmax/3600 ))h, HOST_BACKUP_MAX_AGE): see 'journalctl -u pbo-host-backup.service'"); warns=$((warns+1))
            else
                lines+=("$ok  host backup: newest host snapshot ($hid) $(( hage/3600 ))h old (pbo-host-backup.timer)")
            fi
        elif [[ -n "$hage" ]]; then
            lines+=("$ok  host backup: by hand only, newest host snapshot $(( hage/3600 ))h old ('pbo timers enable host-backup' schedules it)")
        else
            lines+=("$ok  host backup: none yet, by hand only ('pbo backup-host'; 'pbo timers enable host-backup' schedules it)")
        fi
    fi

    if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then
        _doctor_json "$problems" "$warns" "${lines[@]}"
    else
        printf '%s\n' "${lines[@]}"
        log_info "doctor: ${problems} problem(s), ${warns} warning(s)"
    fi
    (( problems == 0 )) || return "$EX_UNAVAILABLE"
    return "$EX_OK"
}

# ---------------------------------------------------------------------------
# BATCH mode: dump ALL guests to cache first, then upload all → the SAME repo.
# (BACKUP_MODE=batch). Fuse downtime is clumped in phase 1; a single upload phase in phase 2.
# Falls back to stream if the dumps don't fit in CACHE_DIR.
# ---------------------------------------------------------------------------

# The estimate of a guest's dump: _guest_bytes (lib/preflight.sh).

# Do all dumps fit in the cache? They may use BATCH_FIT_PCT % of its free space
# (85 by default: the estimate is rough, and the cache repo grows meanwhile).
_batch_fits() {
    local free need=0 v pct
    free="$(df -PB1 "$CACHE_DIR" 2>/dev/null | awk 'NR==2{print $4}')"
    [[ "$free" =~ ^[0-9]+$ ]] || return 1
    _cfg_int_r BATCH_FIT_PCT; pct="$_CI_R"; (( pct > 0 )) || pct=85
    for v in "$@"; do need=$(( need + $(_guest_bytes "$v") )); done
    (( need > 0 && free > need * 100 / pct ))
}

# _batch_vmid_lock <vmid>: the guest's own lock (the file acquire_vmid_lock
# uses), non-blocking, on a new fd → BL_FD. Batch holds it from the dump to the
# end of that guest's upload, so `pbo ingest` (a PVE job backing up the same
# guest) or a manual `pbo backup` fails fast instead of emptying $CACHE_DIR/<vmid>
# between the two phases. 1 = busy or not openable.
BL_FD=""
_batch_vmid_lock() {
    local fd
    BL_FD=""
    exec {fd}>"${LOCK_DIR}/pbo.vmid-${1}.lock" || return 1
    if ! flock -n "$fd"; then exec {fd}>&-; return 1; fi
    BL_FD="$fd"
}
_batch_vmid_unlock() { local fd="${1:-}"; [[ "$fd" =~ ^[0-9]+$ ]] && exec {fd}>&-; return 0; }

# rdo_run_batch <vmid...> → 0 ok/partial, 2 = doesn't fit (ask caller to run stream).
rdo_run_batch() {
    local vmids=("$@")
    # the repo must be there (a batch never creates one, _restic_require); then
    # CACHE_DIR, before the fit check, which measures its filesystem's free space
    _restic_require batch
    _cache_dir_ensure batch
    if ! _batch_fits "${vmids[@]}"; then
        log_warn "batch: dumps don't fit in CACHE_DIR ($CACHE_DIR) → falling back to stream (one-by-one)"
        return 2
    fi
    acquire_global_lock "queue" "batch" "all"
    acquire_cache_lock batch
    local start; start="$(date +%s)"

    # --- PHASE 1: dump all → cache ---
    log_info "batch: PHASE 1, dumping ${#vmids[@]} guests to cache…"
    local dumped=() v mode dumpdir base ts jobfile gt p1fail=() deferred=()
    declare -A TS_OF=() GT_OF=() BASE_OF=() LK_OF=()
    for v in "${vmids[@]}"; do
        [[ -n "$v" ]] || continue
        # the backup window (lib/schedule.sh): no new dump once it ended; the
        # dumps made are still uploaded
        if (( ${#deferred[@]} )) || _window_closed "${RS_WINDOW_END:-}"; then deferred+=("$v"); continue; fi
        if ! run_preflight "$v"; then log_warn "batch: preflight failed for $v, skipping"; p1fail+=("$v"); continue; fi
        if ! _batch_vmid_lock "$v"; then
            log_warn "batch: vmid $v is busy (a backup or ingest of it runs), skipping"; p1fail+=("$v"); continue
        fi
        LK_OF[$v]="$BL_FD"
        mode="$(_effective_mode "$v")"; dumpdir="${CACHE_DIR}/${v}"
        gt="$(_guest_type "$v")" || gt=""
        # an ingest of this guest cut off after its move: back to the spool
        # first. When that fails the archive is the only copy of a dump that
        # never reached a repo, so the guest is skipped and nothing is removed.
        if ! _ingest_inflight_recover "$v"; then
            log_warn "batch: $v: an interrupted ingest left an archive in $dumpdir that cannot go back to the spool, skipping (it is not removed)"
            p1fail+=("$v"); _batch_vmid_unlock "${LK_OF[$v]}"; unset 'LK_OF[$v]'; continue
        fi
        rm -f "$dumpdir"/vzdump-* 2>/dev/null; mkdir -p "$dumpdir" "$JOBS_DIR"
        jobfile="${JOBS_DIR}/batch-dump-${v}-$(date +%Y%m%d-%H%M%S).log"
        if ! _chain_hook_script_r; then
            log_warn "batch: $v: VZDUMP_CHAIN_HOOK refused: $CHK_WHY, skipping"
            p1fail+=("$v"); _batch_vmid_unlock "${LK_OF[$v]}"; unset 'LK_OF[$v]'; continue
        fi
        log_info "batch: vzdump $v ($mode${gt:+, $gt})…"
        _stopmode_begin "${gt:-lxc}" "$v" "$mode"
        if run_stream "$jobfile" "vzdump[$v]" -- vzdump "$v" --mode "$mode" --compress 0 --dumpdir "$dumpdir" "${VZS_R[@]+"${VZS_R[@]}"}"; then
            _stopmode_end "batch" || true
            base="$(_newest_dump "$dumpdir" "$v")"
            if [[ -n "$base" && -f "$base" ]]; then
                ts="$(_archive_ts "$(basename "$base")")"; [[ -n "$ts" ]] || ts="$(date +%Y_%m_%d-%H_%M_%S)"
                # the type is the archive's (lib/guest.sh _archive_gtype_r)
                _archive_gtype_r "$v" "$(basename -- "$base")" "$gt" "batch: $v"; gt="$AGT_R"
                _g_config "$gt" "$v" > "${base}.conf" 2>/dev/null || true
                dumped+=("$v"); TS_OF[$v]="$ts"; GT_OF[$v]="$gt"; BASE_OF[$v]="$(basename -- "$base")"
            else
                rm -f "$dumpdir"/vzdump-* 2>/dev/null
                log_warn "batch: no archive found for $v after vzdump, skipping"; p1fail+=("$v")
            fi
        else
            _stopmode_end "batch" || true
            # a partial dump is plaintext and no use: it goes
            rm -f "$dumpdir"/vzdump-* 2>/dev/null
            log_warn "batch: vzdump $v FAILED, skipping"; p1fail+=("$v")
        fi
        [[ -n "${BASE_OF[$v]:-}" ]] || { _batch_vmid_unlock "${LK_OF[$v]}"; unset 'LK_OF[$v]'; }
    done

    # --- PHASE 2: upload all dumps → ONE repo ---
    log_info "batch: PHASE 2, uploading ${#dumped[@]} dumps → $(_restic_read_repo)…"
    # phase-1 failures count: a guest that was not dumped is a failed backup
    local okc=0 failc=${#p1fail[@]} failed=("${p1fail[@]+"${p1fail[@]}"}")
    for v in "${dumped[@]}"; do
        ts="${TS_OF[$v]}"; dumpdir="${CACHE_DIR}/${v}"
        jobfile="${JOBS_DIR}/backup-${v}-$(date +%Y%m%d-%H%M%S).log"
        # the per-guest retention travels with the snapshot, as in stream mode
        # (_upload_dumpdir); the archive name makes a missing dump a failure, never
        # an empty snapshot
        if ! _upload_dumpdir "$v" "${GT_OF[$v]:-lxc}" "$dumpdir" "${BASE_OF[$v]}" "$ts" "$jobfile"; then
            failc=$((failc+1)); failed+=("$v")
            if [[ "$UD_STAGE" == backup ]]; then
                # nothing reached a repo: the plaintext dump goes, the next run makes a new one
                rm -f "$dumpdir"/vzdump-* 2>/dev/null
                log_warn "batch: restic backup $v FAILED${UD_LOCK:+: repo locked ($UD_LOCK)}${UD_MSG:+: $UD_MSG}"
            else log_warn "batch: copy→offsite $v FAILED${UD_LOCK:+: repo locked ($UD_LOCK)}${UD_MSG:+: $UD_MSG}; ts=$ts is in the cache, recorded for the retry ('pbo ingest --pending', the next run-schedule)"; fi
            _batch_vmid_unlock "${LK_OF[$v]:-}"
            continue
        fi
        _batch_vmid_unlock "${LK_OF[$v]:-}"
        okc=$((okc+1))
    done
    local dur=$(( $(date +%s) - start ))
    # the run's warnings (lib/schedule.sh: guests no backup covers), and the
    # guests the window left
    local wtext="${RS_WARN_TEXT:-}"
    if (( ${#deferred[@]} )); then
        local dtext="${#deferred[@]} deferred by the backup window (BACKUP_WINDOW_END=${BACKUP_WINDOW_END:-}): ${deferred[*]}"
        log_warn "batch: $dtext; the next run takes them"
        wtext="$dtext${wtext:+; $wtext}"
    fi

    if (( failc > 0 )); then notify_failure "batch: ${failc} failed (${failed[*]}) in ${dur}s${wtext:+. Also: $wtext.}"
    elif [[ -n "$wtext" ]]; then notify_warning "batch: ${okc} backups OK in ${dur}s, but: $wtext"
    else notify_success "batch: ${okc} backups OK in ${dur}s"; fi
    if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then
        json_result "$( ((failc==0)) && echo ok || echo partial )" "$( ((failc==0)) && echo true || echo false )" \
            "mode" "batch" "backups_ok:n" "$okc" "backups_failed:n" "$failc" "duration_s:n" "$dur" "failed_vmids" "${failed[*]:-}" \
            "backups_deferred:n" "${#deferred[@]}" "deferred_vmids" "${deferred[*]:-}"
    else
        log_info "batch: done, ${okc} ok, ${failc} failed, ${#deferred[@]} deferred, ${dur}s (all in one repo)"
    fi
    RS_FAILED="$failc" RS_DEFERRED="${#deferred[@]}"
    (( failc == 0 )) || return "$EX_SOFTWARE"
    return "$EX_OK"
}
