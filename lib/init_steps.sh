# shellcheck shell=bash
# lib/init_steps.sh: the step bodies of `pbo init` (lib/init.sh runs them in
# its order; `pbo setup` is its alias): the prompts and their checks, the
# offsite target (SFTP with its key and pinned host key, rest-server, a
# directory, other backends and RESTIC_ENV_FILE), the DR key, the cache, the
# guests, the advanced settings, the schedule, the Proxmox integration and the
# health check. The menu (lib/menu.sh) only starts `pbo init`; it shares its
# small terminal helpers (the colours, PBO_BIN, _hsize, _pause,
# _menu_guests_tsv) with these steps, so it is loaded first.
#
# Plan mode (`pbo init --plan`) is one switch, read through _init_planning.
# A step decides as it would and leaves the side effects to a few effect
# functions, which check the switch themselves and record a plan row instead:
# the config writer (_cfg_change_local, lib/config.sh), the pbo sub-commands
# (_setup_pbo, and _setup_effect for one with its own row), other commands
# (_init_cmd, lib/init.sh), the files of the guide's own (_setup_write_file),
# the DR key (_setup_drkey_write), the SSH key pair (_setup_keygen), the
# pinned host key (_setup_sftp_pin), the login test (_setup_sftp_test) and
# init's stamps (_init_mark_*). Below them the plan is enforced, not trusted:
# in a plan _atomic_write (lib/common.sh) and _setup_pbo_run refuse, so a
# step that forgot to go through an effect function fails its plan instead
# of writing.
#
# A step's result reaches the step runner (_init_run_step, lib/init.sh)
# through its return status and two functions, _setup_stop_why and
# _setup_fail_why, which set that runner's locals: nothing a step decides
# outlives the step in a global. The answers of the ask functions go into a
# variable the caller names (a local of the caller); whether this is a rerun
# is an argument of the steps that need it.

# --- SETUP: prompts and checks (unit-tested in tests/menu.sh) ---
# `pbo init` (the guide, lib/init.sh; `pbo setup` is its alias) is safe to
# run again (ADR 0009, "Wizard"): every default is the effective config,
# Enter keeps it, an offsite repo is shown and kept unless the operator
# chooses to change it, and a value the operator keeps is not written again.
# Config changes go through the writer (_cfg_set, and `pbo config set
# CACHE_DIR` for the cache move); the files of its own the guide writes (the
# DR key, a rest-server password, RESTIC_ENV_FILE, the pinned host keys) go
# through _setup_write_file. Every question reads through _setup_read (yes/no,
# a value, a choice, a secret), in this shell, with a stable answer key (a
# schema key or an INIT_* name, the table in lib/init.sh): the answers path of
# init answers it from a file or a flag (_init_answer), a terminal from the
# operator. On a terminal the end of the input stops the guide there
# (_setup_eof, exit 64): an answer nobody gave is never taken as the default,
# and nothing after that question is written.

# _init_planning: init runs as a plan (`pbo init --plan`, lib/init.sh
# _init_plan_run sets INIT_PLAN in its subshell, and nothing else does): the
# steps decide as they would, record what they would do (_init_row) and
# change nothing. Every step and effect function asks here, never the
# variable itself.
_init_planning() { (( ${INIT_PLAN:-0} )); }
# _init_note ACTION WHAT [COMMAND]: a row of the plan (_init_row, lib/init.sh),
# only in a plan; nothing when init runs
_init_note() { _init_planning || return 0; declare -F _init_row >/dev/null && _init_row "$@"; return 0; }

# _setup_stop_why MSG: why the step stops and what to do about it (the step
# runner prints it again under the stop, a plan's stop row carries it).
# _setup_fail_why WHAT: how init's closing list names the step's failure.
# Both set the step runner's locals (lib/init.sh _init_run_step): outside a
# step, as when a test calls a step itself, they set nothing.
_setup_stop_why() { [[ ! -v INIT_STOP_MSG ]] || INIT_STOP_MSG="$1"; }
_setup_fail_why() { [[ ! -v INIT_FAIL_WHAT ]] || INIT_FAIL_WHAT="$1"; }

# _setup_effect ACTION WHAT COMMAND FUNC [ARGS...]: a side effect of a step
# with a plan row of its own: in a plan the row (ACTION WHAT, COMMAND) and
# nothing runs; otherwise FUNC ARGS (_setup_pbo, _setup_pbo_run) and its
# status.
_setup_effect() {
    local act="$1" what="$2" cmd="$3"; shift 3
    if _init_planning; then _init_note "$act" "$what" "$cmd"; return 0; fi
    "$@"
}

SETUP_EOF=0 SETUP_FIX_PARENTS=0 SETUP_PARENTS_HINT=0 SETUP_STEP='' SETUP_RC=0
SETUP_FAILS=()
_SP_EXTRA=()
# filesystems the cache step suggests: disk filesystems (mount types as findmnt
# and df print them); everything else (tmpfs, network, FUSE, vfat, ...) is
# left out of the list (the cache move refuses or warns about most of them)
SETUP_FS_DISK=' ext2 ext3 ext4 xfs btrfs zfs f2fs jfs reiserfs bcachefs '

# _setup_eof PROMPT: the input ended at PROMPT. The guide stops here with 64
# (a usage error: the answers were short), in this shell: a default is never
# taken for an answer nobody gave. What earlier questions wrote stays (each
# step writes as it goes), nothing after PROMPT is changed.
_setup_eof() {
    printf '\n  %sThe input ended at the question "%s": init stops in the %s step (exit 64).%s\n' \
        "$C_R" "$1" "${SETUP_STEP:-first}" "$C_0"
    printf '  What the answers before it set is written; nothing after this question was changed. Run pbo init again to go on.\n'
    PBO_ERROR_LOGGED=1
    exit "${EX_USAGE:-64}"
}

# _setup_interactive: the questions are read from the operator (the guide on a
# terminal); 1 on the answers path and in a plan (lib/init.sh), where every
# question takes its answer or its default and none is asked again.
_setup_interactive() { (( ${INIT_INTERACTIVE:-1} )); }

# _setup_given KEY...: the answers (a file or a flag) give one of the KEYs
_setup_given() { declare -F _init_given >/dev/null && _init_given "$@"; }

# _setup_plan_pending WHY: in a plan (lib/init.sh) the target step only plans
# a file that restic needs to reach the new offsite target (WHY names it: a
# host key it would pin, an SSH key pair, the rest-server password file,
# RESTIC_ENV_FILE). A probe now would fail for want of it (or, with
# accept-new, record a host key), so the plan's probes leave that target out
# (INIT_PLAN_PENDING) and init checks it when it runs, after the file is
# written. Nothing outside a plan.
_setup_plan_pending() {
    _init_planning || return 0
    [[ -n "${INIT_PLAN_PENDING:-}" ]] || INIT_PLAN_PENDING="$1"
    return 0
}

# _setup_read [-s] KEY PROMPT [DEFAULT] → _A (the answer, DEFAULT for an empty
# one), _A_RAW (as given), _A_SRC (typed, answers ..., flag ..., default or
# current): THE question of the guide. KEY is the question's stable answer key
# (a schema key or an INIT_* name: lib/init.sh). The answers path and a plan
# take it from the answers or the default (_init_answer); on a terminal it is
# read here, -s without echo (a secret), and the end of the input stops the
# guide (_setup_eof). A last line without a newline is still an answer: the
# question after it stops.
_setup_read() {
    local sec=0 a rc=0
    if [[ "$1" == -s ]]; then sec=1; shift; fi
    local key="$1" p="$2" d="${3:-}"
    _A_SRC=typed
    if declare -F _init_answer >/dev/null && _init_answer "$key" "$p" "$d" "$sec"; then return 0; fi
    (( ! SETUP_EOF )) || _setup_eof "$p"
    if (( sec )); then
        read -r -s -p "$p: " a || rc=1
        echo >&2
    else
        read -r -p "$p${d:+ [$d]}: " a || rc=1
    fi
    if (( rc )); then [[ -n "$a" ]] || _setup_eof "$p"; SETUP_EOF=1; fi
    _A_RAW="$a" _A="${a:-$d}"
    declare -F _init_decided >/dev/null && _init_decided "$key" "$_A" typed "$sec"
    return 0
}

# _setup_askpw KEY PROMPT → _A: a secret, read without echo (as _setup_read).
_setup_askpw() { _setup_read -s "$1" "$2" ""; }

# _setup_noanswer KEY PROMPT WHY: a question without a usable answer where none
# can be asked (the answers path, a plan): a plan lists it (it needs an answer)
# and returns 2; the answers path stops: 78 for an answer it refuses, 64 when
# the answers give none (the default does not do).
_setup_noanswer() {
    if _init_planning; then
        INIT_STEP_ASK=1
        declare -F _init_row >/dev/null && _init_row ask "$1: $3 (needs an answer)"
        return 2
    fi
    case "${_A_SRC:-}" in
        answers*|flag*) PBO_ERROR_LOGGED=1; die "${EX_CONFIG:-78}" "init: $1 ($_A_SRC): $3; nothing after the $SETUP_STEP step was changed" ;;
    esac
    PBO_ERROR_LOGGED=1
    die "${EX_USAGE:-64}" "init: no usable answer for $1 ('$2'): $3; give one in the answers ($1=...) or with --set $1=...; nothing after the $SETUP_STEP step was changed"
}

# _setup_pick KEY PROMPT DEFAULT NAME|LABEL... → _PI: a numbered list of the
# labels, then the chosen 1-based index (Enter: DEFAULT). An answer is the
# number or the NAME (the answers give names). Returns 1 on an answer that is
# no choice. It reads in this shell, so the end of the input stops the guide
# instead of choosing the default.
_setup_pick() {
    local key="$1" prompt="$2" def="$3" i=1 lbl
    local -a names=()
    shift 3
    for lbl in "$@"; do
        names+=("${lbl%%|*}")
        printf '    %s[%d]%s %s\n' "$C_B" "$i" "$C_0" "${lbl#*|}"; i=$((i+1))
    done
    _setup_read "$key" "$prompt" "$def"
    _PI="$_A"
    if [[ ! "$_PI" =~ ^[0-9]+$ ]]; then
        for i in "${!names[@]}"; do [[ "${_PI,,}" == "${names[i]}" ]] && { _PI=$((i+1)); break; }; done
    fi
    [[ "$_PI" =~ ^[0-9]+$ ]] && (( 10#$_PI >= 1 && 10#$_PI <= $# )) || return 1
    # the decision by its name (a plan lists it so)
    declare -F _init_decided_name >/dev/null && _init_decided_name "$key" "${names[10#$_PI-1]}"
    return 0
}

# _setup_yn KEY[=VALUE] PROMPT DEFAULT(y|n): yes or no. An answer y/yes or
# true (a schema bool) is yes. KEY=VALUE: the answer of the source is the
# schema key's value, and yes means it is VALUE (BACKUP_ORDER=auto). An empty
# answer there (KEY= in the answers: the step's default) is no value: the
# default y/n decides, as on Enter.
_setup_yn() {
    local key="${1%%=*}" want=''
    [[ "$1" != *=* ]] || want="${1#*=}"
    _setup_read "$key" "$2 (y/n)" "${3:-n}"
    if [[ -n "$want" ]] && [[ "$_A_SRC" == answers* || "$_A_SRC" == flag* ]] && [[ -n "$(_init_given_value "$key")" ]]; then
        [[ "$_A" == "$want" ]]; return
    fi
    [[ "$_A" == [yYjJ]* || "${_A,,}" == true ]]
}

# _setup_ask VAR KEY PROMPT DEFAULT CHECK: ask until `CHECK ANSWER` accepts it
# (it prints why not), the answer then in the caller's variable VAR (a local
# of the caller: a step's answers never outlive it). Without a terminal there
# is no second try (_setup_noanswer).
_setup_ask() {
    local _sa_var="$1" _sa_key="$2" _sa_p="$3" _sa_d="$4" _sa_chk="$5" _sa_msg
    while true; do
        _setup_read "$_sa_key" "$_sa_p" "$_sa_d"
        if _sa_msg="$("$_sa_chk" "$_A")"; then printf -v "$_sa_var" '%s' "$_A"; return 0; fi
        _setup_interactive || { _setup_noanswer "$_sa_key" "$_sa_p" "$_sa_msg"; return; }
        printf '  %s%s: try again%s\n' "$C_Y" "$_sa_msg" "$C_0"
    done
}

# _setup_ask_keep VAR KEY PROMPT CURRENT CHECK: as _setup_ask for a secret:
# read without echo, CURRENT is not shown, Enter keeps it.
_setup_ask_keep() {
    local _sa_var="$1" _sa_key="$2" _sa_p="$3" _sa_cur="$4" _sa_chk="$5" _sa_msg
    [[ -z "$_sa_cur" ]] || _sa_p+=" (not shown; Enter keeps the current one)"
    while true; do
        _setup_read -s "$_sa_key" "$_sa_p" ""
        [[ -n "$_A" ]] || _A="$_sa_cur"
        if _sa_msg="$("$_sa_chk" "$_A")"; then printf -v "$_sa_var" '%s' "$_A"; return 0; fi
        _setup_interactive || { _setup_noanswer "$_sa_key" "$_sa_p" "$_sa_msg"; return; }
        printf '  %s%s: try again%s\n' "$C_Y" "$_sa_msg" "$C_0"
    done
}

# _setup_ask_key VAR KEY PROMPT [DEFAULT]: into VAR, a value the schema accepts
# for KEY (type, bounds, enum values: _cs_validate), asked until it is one;
# KEY is the answer key too. DEFAULT: KEY's effective value.
_setup_ask_key() {
    local _sk_var="$1" _sk_k="$2" _sk_p="$3" _sk_d
    if (( $# >= 4 )); then _sk_d="$4"; else _sk_d="${!_sk_k-}"; fi
    _SETUP_K="$_sk_k"
    _setup_ask "$_sk_var" "$_sk_k" "$_sk_p" "$_sk_d" _setup_chk_key
}
_setup_chk_key() { _cs_validate "$_SETUP_K" "$1"; }
_setup_chk_key_set() { [[ -n "$1" ]] || { printf 'a value, please'; return 1; }; _cs_validate "$_SETUP_K" "$1"; }

# the checks _setup_ask runs on an answer (each prints why it refuses one)
_setup_chk_abs() { [[ "$1" == /* ]] || { printf "'%s' is not an absolute path" "$1"; return 1; }; }
# a path that goes into the ssh command line (split on blanks)
_setup_chk_abs_nb() { _setup_chk_abs "$1" || return 1; [[ "$1" != *[[:space:]]* ]] || { printf 'a path without blanks, please'; return 1; }; }
_setup_chk_abs_opt() { [[ -z "$1" ]] || _setup_chk_abs_nb "$1"; }
_setup_chk_host() {
    [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9._-]*[A-Za-z0-9])?$ ]] && return 0
    _setup_is_v6 "$1" && return 0
    printf "'%s' is not a host name, IPv4 or IPv6 address" "$1"; return 1
}
# _setup_is_v6 HOST: an IPv6 literal, bare or in brackets (2001:db8::5, [2001:db8::5])
_setup_is_v6() {
    local re='^(\[[0-9A-Fa-f:.]*:[0-9A-Fa-f:.]*\]|[0-9A-Fa-f:.]*:[0-9A-Fa-f:.]*)$'
    [[ "$1" =~ $re ]]
}
# _setup_unbracket HOST: HOST without the brackets of an IPv6 literal
_setup_unbracket() { local h="$1"; [[ "$h" == \[*\] ]] && { h="${h#\[}"; h="${h%\]}"; }; printf '%s' "$h"; }
_setup_chk_port() { [[ "$1" =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )) || { printf "'%s' is not a port (1-65535)" "$1"; return 1; }; }
_setup_chk_user() { [[ "$1" =~ ^[A-Za-z0-9._][A-Za-z0-9._-]*$ ]] || { printf "'%s' is not a user name" "$1"; return 1; }; }
_setup_chk_user_opt() { [[ -z "$1" ]] || _setup_chk_user "$1"; }
_setup_chk_set() { [[ -n "$1" ]] || { printf 'a value, please'; return 1; }; }
_setup_chk_rpath() { [[ -n "$1" && "$1" != *[[:space:]]* ]] || { printf 'a path without blanks, please'; return 1; }; }
_setup_chk_rest_url() {
    [[ "$1" =~ ^https?://[^[:space:]/]+(/[^[:space:]]*)?$ ]] || { printf "'%s' is not an http(s) URL" "$1"; return 1; }
    # the login goes into RESTIC_REST_USERNAME and a password file, so that it
    # is in no repo string pbo logs or shows
    [[ ! "$1" =~ ^https?://[^/]*@ ]] || { printf 'give the URL without the login: the wizard asks for the user and keeps the password in a file'; return 1; }
}
_setup_chk_repo_other() {
    [[ "$1" =~ ^[A-Za-z][A-Za-z0-9+.-]*:[^[:space:]]+$ ]] || { printf "'%s' is not a restic repository string (<backend>:<location>)" "$1"; return 1; }
    case "$1" in
        sftp:*|rest:*) printf "choose the %s type for it (the wizard sets up its login)" "${1%%:*}"; return 1 ;;
        local:*) printf 'choose the directory type for it'; return 1 ;;
    esac
}
_setup_chk_envname() {
    [[ "$1" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || { printf "'%s' is not a variable name" "$1"; return 1; }
    if declare -F _restic_env_refused >/dev/null && _restic_env_refused "$1"; then
        printf "%s cannot be set there: pbo sets it for restic itself, it changes what runs, or it is a config key" "$1"; return 1
    fi
}
_setup_chk_ntfy_url() { [[ -n "$1" ]] || { printf 'a URL, please'; return 1; }; _cs_validate NTFY_URL "$1"; }

# _setup_cfg_rc RC: what a config change's exit code means for the step that
# made it (_cfg_change_local returns what `pbo config set` exits with). 69:
# the file was written, but a follow-up step failed (the timer drop-ins, the
# mount): recorded with _setup_fail, so init ends with "not everything worked"
# and that code, and the step goes on (the value is in place). Any other code
# is the step's own: 1 (refused; init's 78), 75 (another change held the
# config lock: try again), 73.
_setup_cfg_rc() {
    local rc="$1"
    (( rc )) || return 0
    if (( rc == EX_UNAVAILABLE )); then
        _setup_fail "$rc" "the $SETUP_STEP step: the config was written, but a follow-up step failed (exit $rc; see above)"
        return 0
    fi
    return "$rc"
}

# _setup_set KEY VALUE [KEY VALUE...]: _cfg_set the pairs whose value differs
# from the effective one, so that keeping an answer writes nothing. Returns as
# _setup_cfg_rc.
_setup_set() {
    local -a pairs=()
    local rc=0
    while (( $# >= 2 )); do
        [[ "${!1-}" == "$2" ]] || pairs+=("$1" "$2")
        shift 2
    done
    (( ${#pairs[@]} )) || return 0
    _cfg_set "${pairs[@]}" || rc=$?
    _setup_cfg_rc "$rc"
}

# _setup_change OP...: as _setup_set for `set KEY VALUE` and `unset KEY` ops,
# in one transaction; an unset of a key that already has its default value is
# left out (there is nothing to remove). The writer only removes lines from the
# local file, so a key that another config file (the cluster-shared one) or
# the environment sets is written back to its default there instead: a local
# line wins over both (load_config), and removing nothing would leave the
# other value in effect while the wizard says it is off.
_setup_change() {
    local -a ops=() unsets=()
    local k d
    while (( $# )); do
        case "$1" in
            set)   [[ "${!2-}" == "$3" ]] || ops+=(set "$2" "$3"); shift 3 ;;
            unset) k="$2"; shift 2
                   _cs_default_r "$k"; d="$_CS_R"
                   [[ "${!k-}" != "$d" ]] || continue
                   unsets+=("$k")
                   if _cfg_key_elsewhere "$k" "${PBO_CONFIG_LOCAL:-}"; then ops+=(set "$k" "$d"); else ops+=(unset "$k"); fi ;;
            *) shift ;;
        esac
    done
    (( ${#ops[@]} )) || return 0
    _cfg_change_local "${ops[@]}" || { _setup_cfg_rc "$?" || return; }
    # the safety net: a key still not at its default is said, not hidden
    for k in "${unsets[@]+"${unsets[@]}"}"; do
        _cs_default_r "$k"
        [[ "${!k-}" == "$_CS_R" ]] || { printf 'pbo: %s is still %s (set outside the local config): change it there\n' "$k" "$(_mask_url "${!k-}")" >&2; return 1; }
    done
    return 0
}

# _setup_cfg_has KEY: the config files or the environment give KEY its value
# (load_config's CFG_SRC, CFG_ENV), i.e. it is not at its default.
_setup_cfg_has() {
    declare -p CFG_SRC >/dev/null 2>&1 && [[ -n "${CFG_SRC[$1]+x}" ]] && return 0
    declare -p CFG_ENV >/dev/null 2>&1 && [[ -n "${CFG_ENV[$1]:-}" ]]
}

# _setup_rerun_check: an earlier setup exists: the config (or the environment)
# names an offsite repo, the DR key exists, or the local cache repo does. Taken
# once, before the first step changes any of them (INIT_RERUN): a re-run's
# defaults keep what is there (the cache step's suggestion is a hint only, a
# timer that is off stays off on Enter).
_setup_rerun_check() {
    _setup_cfg_has RESTIC_OFFSITE_REPO && return 0
    [[ -n "${RESTIC_PASSWORD_FILE:-}" && -s "$RESTIC_PASSWORD_FILE" ]] && return 0
    [[ -n "${RESTIC_CACHE_REPO:-}" && -e "$RESTIC_CACHE_REPO/config" ]]
}

# _setup_pbo ARGS...: run pbo (no input: the guide's own stdin carries the
# answers), its output indented as it comes and kept in _SETUP_OUT; pbo's
# exit status. In a plan (lib/init.sh) nothing runs: a change is listed with
# its command, a --dry-run (only shown to the operator) is left out. The
# child does not hold init's lock (INIT_LOCK_FD): one that outlived init would
# keep a second init out.
_setup_pbo() {
    local l
    _SETUP_OUT=''
    if _init_planning; then
        [[ "${1:-}" == --dry-run ]] || _init_row run "pbo $*" "pbo $*"
        return 0
    fi
    while IFS= read -r l; do printf '    %s\n' "$l"; _SETUP_OUT+="$l"$'\n'; done < <(_setup_pbo_run "$@" </dev/null 2>&1)
    wait "$!"
}
# _setup_pbo_run ARGS...: pbo itself, without init's lock fd. Never in a
# plan: an effect function records the row instead, so a call here from a
# plan is a step that bypassed them, refused (70) before pbo runs.
_setup_pbo_run() {
    if _init_planning; then
        printf 'pbo: init --plan runs nothing, not pbo %s (a step without its plan row: a bug)\n' "$*" >&2
        return "$EX_SOFTWARE"
    fi
    if [[ "${INIT_LOCK_FD:-}" =~ ^[0-9]+$ ]]; then ( exec {INIT_LOCK_FD}>&-; exec "$PBO_BIN" "$@" ); else "$PBO_BIN" "$@"; fi
}

# _setup_refresh: the effective values of every key that is not a secret, as a
# pbo of its own reads them after a change it made (the cache move): this
# shell still holds the old ones. Secrets keep the values this shell has.
# pbo's JSON masks a login in any value (sftp:***@host:path, https://***@...):
# a value that is only the masked form of the one this shell holds is that one
# (_mask_url is the shell twin of the JSON mask), so the shell keeps it. A key
# the move really changed (CACHE_DIR, a path that follows it) holds no login.
_setup_refresh() {
    local out k v
    ! _init_planning || return 0   # a plan ran nothing: the shell holds what it planned
    out="$(_setup_pbo_run --json config list --all </dev/null 2>/dev/null)" || return 1
    while IFS=$'\x1f' read -r -d $'\x1e' k v; do
        [[ "$k" =~ ^[A-Z][A-Z0-9_]*$ ]] || continue
        [[ "$v" == *'***'* && -n "${!k-}" && "$(_mask_url "${!k}")" == "$v" ]] && continue
        printf -v "$k" '%s' "$v" 2>/dev/null || true
    done < <(jq -j '.keys[]? | select(.known and (.secret | not)) | .key + "\u001f" + (.value // "") + "\u001e"' <<<"$out" 2>/dev/null)
    return 0
}

# _setup_write_file FILE MODE [CHECK]: FILE replaced by what stdin holds,
# through the one atomic writer (_atomic_write, lib/common.sh: a temp file in
# FILE's directory with MODE, `CHECK TEMP` run on it first, flushed, renamed
# over FILE); a missing directory is created 0700. A symlink or anything but
# a regular file at FILE is refused: root would write where it points. In a
# plan (lib/init.sh) the file is listed and nothing is written.
_setup_write_file() {
    local f="$1" mode="$2" chk="${3:-}"
    local -a ck=()
    [[ -z "$chk" ]] || ck=(--check "$chk")
    if _init_planning; then
        cat >/dev/null
        if [[ -e "$f" ]]; then _init_row change "$f (mode $mode)"; else _init_row create "$f (mode $mode)"; fi
        return 0
    fi
    [[ "$f" == /* ]] || { printf 'pbo: %s is not an absolute path, not written\n' "$f" >&2; return 1; }
    if [[ -L "$f" ]] || [[ -e "$f" && ! -f "$f" ]]; then printf 'pbo: %s is a symlink or not a regular file, not written\n' "$f" >&2; return 1; fi
    _atomic_write --mkdir 0700 "${ck[@]+"${ck[@]}"}" "$f" "$mode" || { printf 'pbo: %s\n' "$_AW_ERR" >&2; return 1; }
}

# --- the cache step's view of the local filesystems ---

# _setup_fs_raw: one line per mount of a disk filesystem (SETUP_FS_DISK),
# "target fstype size avail options source" (sizes in bytes; findmnt -r writes
# a blank in a name as \x20). df when there is no findmnt (no options there:
# every mount counts as read-write). The tool filters by type itself: the sizes
# need a statfs of each mount it lists, and one of a hard NFS mount whose
# server is gone never returns (PVE mounts its NFS storages hard), so setup
# would hang before its first question. findmnt fills the columns only for the
# rows that match -t; GNU df drops the other types (and with -l every remote
# filesystem) before it calls statfs.
_setup_fs_raw() {
    local l="${SETUP_FS_DISK# }" t
    local -a dt=()
    l="${l% }"
    if command -v findmnt >/dev/null 2>&1; then
        findmnt -rn -b -t "${l// /,}" -o TARGET,FSTYPE,SIZE,AVAIL,OPTIONS,SOURCE 2>/dev/null
    else
        for t in $l; do dt+=(-t "$t"); done
        df -P -T -B1 -l "${dt[@]}" 2>/dev/null | awk 'NR > 1 { print $7, $2, $3, $5, "rw", $1 }'
    fi
}

# _setup_mount_points: every mount point, one per line (findmnt -r escapes a
# blank as \x20, /proc/self/mounts as \040). Only names: neither source calls
# statfs, so a dead network mount cannot hang it, and a path on a network
# mount is still mapped to that mount, not to the disk mount above it.
_setup_mount_points() {
    if command -v findmnt >/dev/null 2>&1; then
        findmnt -rn -o TARGET 2>/dev/null
    else
        awk '{ print $2 }' /proc/self/mounts 2>/dev/null
    fi
}

# _setup_fs_rows: the filesystems a cache could live on, "target<TAB>fstype<TAB>
# size<TAB>avail", the most free space first: disk filesystems
# (SETUP_FS_DISK), mounted read-write, and not a guest's own volume (the
# subvol-/basevol- datasets PVE mounts for containers) nor a file (a
# container's /etc/hosts, /etc/hostname and /etc/resolv.conf are files bind
# mounted from the host's disk, often the one with the most free space; a
# cache below a file cannot be made, and restic retries such a path for
# minutes instead of saying that there is no repo). One row per
# filesystem: the datasets of a ZFS pool share its free space, and a bind
# mount is its source again (the row with the shortest mount point stays).
_setup_fs_rows() {
    local t fs sz av op src key
    local -A seen=()
    while read -r t fs sz av op src; do
        printf -v t '%b' "$t"
        [[ "$sz" =~ ^[0-9]+$ && "$av" =~ ^[0-9]+$ ]] || continue
        [[ "$SETUP_FS_DISK" == *" $fs "* && ",$op," != *,ro,* ]] || continue
        case "$t" in */subvol-*-disk-*|*/basevol-*) continue ;; esac
        # a disk filesystem's mount point: a stat cannot hang here
        if [[ -e "$t" && ! -d "$t" ]]; then continue; fi
        if [[ "$fs" == zfs ]]; then key="zfs:${src%%/*}"; else key="$fs:${src%%\[*}"; fi
        [[ -z "${seen[$key]+x}" ]] || continue
        seen[$key]=1
        printf '%s\t%s\t%s\t%s\n' "$t" "$fs" "$sz" "$av"
    done < <(_setup_fs_raw | awk '{ print length($1), $0 }' | sort -s -n -k1,1 | cut -d' ' -f2-) | sort -t $'\t' -k4,4nr
}

# _setup_mount_of PATH: the mount point PATH lies on (the longest mount point
# that contains it).
_setup_mount_of() {
    local p="$1" t best=''
    while read -r t; do
        printf -v t '%b' "$t"
        if [[ "$p" == "$t" || "$t" == / || "$p" == "${t%/}"/* ]] && (( ${#t} > ${#best} )); then best="$t"; fi
    done < <(_setup_mount_points)
    printf '%s' "$best"
}

# _setup_cache_suggest ROWS CURRENT: the CACHE_DIR to offer: on the filesystem
# with the most free space (the first of ROWS), CURRENT when it is on that one
# already, the schema default when that lies on that filesystem (a separate,
# smaller /var mount does not count as the root filesystem), else
# <mount>/pbo-cache.
_setup_cache_suggest() {
    local rows="$1" cur="$2" t
    t="${rows%%$'\t'*}"
    [[ -n "$rows" && -n "$t" ]] || return 0
    if [[ -n "$cur" && "$(_setup_mount_of "$cur")" == "$t" ]]; then printf '%s' "$cur"; return 0; fi
    _cs_default_r CACHE_DIR
    if [[ -n "$_CS_R" && "$(_setup_mount_of "$_CS_R")" == "$t" ]]; then printf '%s' "$_CS_R"; return 0; fi
    printf '%s/pbo-cache' "${t%/}"
}

# _setup_largest_guest: the estimated size (bytes) of the largest dump among
# this node's guests (_guest_bytes): every disk of a VM, a container's rootfs
# plus the mpN volumes it backs up. PVE's maxdisk is only a VM's boot disk, the
# lowest estimate exactly for the multi-disk guests the warning is for. Empty
# when the node has no guests.
_setup_largest_guest() {
    local v b max=0
    declare -F _guest_bytes >/dev/null && declare -F _all_local_vmids >/dev/null || return 0
    while read -r v; do
        [[ "$v" =~ ^[0-9]+$ ]] || continue
        b="$(_guest_bytes "$v" </dev/null 2>/dev/null)"
        [[ "$b" =~ ^[0-9]+$ ]] && (( b > max )) && max=$b
    done < <(_all_local_vmids </dev/null 2>/dev/null)
    (( max > 0 )) && printf '%s' "$max"
    return 0
}

# _setup_root_small ROOTSIZE GUEST: the root filesystem (bytes) is smaller than
# 1.5 times the largest guest's dump (bytes): a cache there fills it. Neither
# known (or no guest): no.
_setup_root_small() {
    [[ "$1" =~ ^[0-9]+$ && "$2" =~ ^[0-9]+$ ]] && (( $2 > 0 && $1 * 2 < $2 * 3 ))
}

# _setup_cache_step RERUN: LOCAL_REPO and CACHE_DIR. The local filesystems with
# their free space are listed and the one with the most is suggested. The
# suggestion is the default only on a first setup (RERUN 0) when the config names
# no CACHE_DIR and the current one holds no data; otherwise the effective
# CACHE_DIR is the default and the suggestion a hint (an offsite-only host has
# an empty cache between backups: Enter must not move it). A warning when the
# root filesystem is smaller than 1.5 times the largest guest: a cache there
# fills it.
_setup_cache_step() {
    local rerun="${1:-0}"
    printf '\n%s— Cache —%s\n' "$C_B" "$C_0"
    printf '%sCACHE_DIR holds the dump of a running backup and, with a local cache repo, that repo (fast local restores).%s\n' "$C_D" "$C_0"
    local rows t fs sz av rootsz big cur def sug lr=n
    rows="$(_setup_fs_rows | head -n 8)"
    if [[ -n "$rows" ]]; then
        printf '  Local filesystems, the most free space first:\n'
        while IFS=$'\t' read -r t fs sz av; do
            printf '    %-32s %9s free of %-9s %s\n' "$t" "$(_hsize "$av")" "$(_hsize "$sz")" "$fs"
        done <<<"$rows"
    fi
    rootsz="$(_setup_fs_raw | awk '$1 == "/" { print $3; exit }')"
    big="$(_setup_largest_guest)"
    if _setup_root_small "$rootsz" "$big"; then
        printf '  %sWARN the root filesystem (%s) is smaller than 1.5 x the largest guest (%s): keep the cache off it.%s\n' \
            "$C_Y" "$(_hsize "$rootsz")" "$(_hsize "$big")" "$C_0"
    fi
    [[ "${LOCAL_REPO:-true}" == true ]] && lr=y
    while true; do
        if _setup_yn LOCAL_REPO "Keep a local cache repo (fast local restores; needs room for a copy of the backups)?" "$lr"; then
            _setup_set LOCAL_REPO true || return
            break
        fi
        if [[ "${OFFSITE_ENABLED:-true}" == true && -n "${RESTIC_OFFSITE_REPO:-}" ]]; then
            _setup_set LOCAL_REPO false || return
            printf '  Offsite only: CACHE_DIR holds a dump only while it is uploaded.\n'
            break
        fi
        # no offsite repo (the target step chose none): the cache repo is the
        # only place backups go, so a no is refused before it is written
        if ! _setup_interactive; then
            _setup_stop_why "no local cache repo and no offsite repo: there is nothing to back up into; LOCAL_REPO was not changed"
            printf '  %s%s.%s\n' "$C_R" "no local cache repo and no offsite repo: there is nothing to back up into; LOCAL_REPO was not changed" "$C_0"
            return "${EX_CONFIG:-78}"
        fi
        printf '  %sNo offsite repo is set up: without the local cache repo there is nothing to back up into. Keep it, or set up an offsite target first (pbo init again).%s\n' "$C_Y" "$C_0"
    done
    cur="${CACHE_DIR:-}"
    while [[ "$cur" == */ && "$cur" != / ]]; do cur="${cur%/}"; done
    sug="$(_setup_cache_suggest "$rows" "$cur")"
    def="$cur"
    if (( ! rerun )) && [[ -n "$sug" ]] && ! _setup_cfg_has CACHE_DIR \
       && [[ -z "$(find "$cur" -mindepth 1 ! -type d -print -quit 2>/dev/null)" ]]; then
        def="$sug"
    fi
    [[ -z "$sug" || "$sug" == "$def" ]] || printf '  Suggestion: %s (on the filesystem with the most free space)\n' "$sug"
    _setup_cache_dir "$cur" "$def"
}

# _setup_cache_dir CURRENT DEFAULT: ask for CACHE_DIR and set it through `pbo
# config set CACHE_DIR` (the writer's move-cache hook: an empty cache gets the
# new directory with the permission table's rules, one with data is moved).
# Another path than CURRENT first shows the dry run of that change and runs it
# on a yes; when the plan says an unprivileged CT cannot pass a directory
# above it, --fix-parents is offered (the dry run again with it); doctor --fix
# gets it too (SETUP_FIX_PARENTS) only once the move with it went through. The
# same path writes nothing: a re-run never pins a default, and a CACHE_DIR the
# cluster-shared file sets is not overridden on this node for good (pbo config
# set CACHE_DIR with the same path moves nothing anyway). Without a terminal a
# change the dry run refuses stops the step with its status, and a move that
# fails stops it too (75 while another move holds the cache).
_setup_cache_dir() {
    local cur="$1" def="$2" p rc again=0
    local -a fp=()
    while true; do
        if (( ! again )); then
            _setup_ask p CACHE_DIR "Cache directory (CACHE_DIR)" "$def" _setup_chk_abs || return 1
            while [[ "$p" == */ && "$p" != / ]]; do p="${p%/}"; done
        fi
        again=0
        if [[ "$p" == "$cur" ]]; then
            printf '  CACHE_DIR stays %s.\n' "$cur"
            return 0
        fi
        # a plan: the change and its command; the shell follows it
        if _init_planning; then _init_plan_cache_dir "$cur" "$p"; return 0; fi
        printf '  %sWhat changing CACHE_DIR to %s does (dry run, nothing changed yet):%s\n' "$C_B" "$p" "$C_0"
        _setup_pbo --dry-run config set CACHE_DIR "$p" --yes "${fp[@]+"${fp[@]}"}"; rc=$?
        if (( ${#fp[@]} == 0 )) && [[ "$_SETUP_OUT" == *--fix-parents* ]]; then
            if _setup_yn INIT_CACHE_FIX_PARENTS "A directory above $p does not let an unprivileged CT through. Add a traverse-only ACL entry there (--fix-parents)?" y; then
                fp=(--fix-parents); again=1; continue
            fi
        fi
        if (( rc != 0 )); then
            printf '  %spbo would not change CACHE_DIR to %s (see above).%s\n' "$C_Y" "$p" "$C_0"
            _setup_interactive || return "$rc"
            if _setup_yn INIT_CACHE_RETRY "Choose another directory?" y; then fp=(); continue; fi
            printf '  CACHE_DIR stays %s.\n' "$cur"; return 0
        fi
        if ! _setup_yn INIT_CACHE_MOVE "Change CACHE_DIR to $p as shown?" y; then printf '  CACHE_DIR stays %s.\n' "$cur"; return 0; fi
        rc=0
        if _setup_pbo config set CACHE_DIR "$p" --yes "${fp[@]+"${fp[@]}"}" || { rc=$?; false; }; then
            # (an empty cache: the permission table may name a parent the
            # dry run did not check; doctor --fix offers it at the end)
            (( ${#fp[@]} )) || [[ "$_SETUP_OUT" != *--fix-parents* ]] || SETUP_PARENTS_HINT=1
            # the operator agreed to the ACL entries for this path, and it is
            # the CACHE_DIR now (not for one declined or refused above)
            (( ! ${#fp[@]} )) || SETUP_FIX_PARENTS=1
            printf '  %sCACHE_DIR is %s.%s\n' "$C_G" "$p" "$C_0"
        else
            printf "  %sCACHE_DIR was not changed, or the move did not finish (see above: 'pbo config set CACHE_DIR %s --resume' or --abort).%s\n" "$C_Y" "$p" "$C_0"
        fi
        _setup_refresh
        return "$rc"
    done
}

# --- the offsite target ---

# Build the ssh command restic uses as its sftp.command. When <khfile> is given
# the host key is pinned (StrictHostKeyChecking=yes); otherwise it is trust-on-
# first-use (accept-new). EXTRA: more ssh options of an existing command the
# wizard keeps (_SP_EXTRA: a ProxyJump, -F, keep-alives), as words, before the
# remote command. The bare command line: _cfg_set quotes it. An IPv6 host goes
# in bare: the port is in -p, so ssh needs no brackets.
# After the extras: keepalives (ServerAliveInterval=30, ServerAliveCountMax=4:
# a connection that died mid-upload ends after about two minutes instead of
# hanging restic, the nightly run and the next nights' runs for hours) and
# BatchMode=yes (a lost key fails at once instead of waiting at a password
# prompt nobody answers). Each only when the extras do not set it: ssh takes
# the first value it reads for an option, so the operator's own one wins.
_pbo_sftp_command() {   # <user> <host> <port> <key> [khfile] [extra...]
    local user="$1" host="$2" port="$3" key="$4" kh="${5:-}" x='' o k
    (( $# > 5 )) && { shift 5; x=" $*"; }
    for o in ServerAliveInterval=30 ServerAliveCountMax=4 BatchMode=yes; do
        k="${o%%=*}"
        [[ "${x,,}" == *"${k,,}"* ]] || x+=" -o $o"
    done
    if [[ -n "$kh" ]]; then
        printf 'ssh %s@%s -p %s -i %s -o UserKnownHostsFile=%s -o StrictHostKeyChecking=yes%s -s sftp' \
            "$user" "$host" "$port" "$key" "$kh" "$x"
    else
        printf 'ssh %s@%s -p %s -i %s -o StrictHostKeyChecking=accept-new%s -s sftp' \
            "$user" "$host" "$port" "$key" "$x"
    fi
}

# Probe the SFTP target with the sftp client, using the same key and known_hosts
# restic will use. Returns 0 on a successful login. Pure network I/O, no writes.
# EXTRA: the ssh options the command keeps (_pbo_sftp_command), those that
# change how or where ssh connects in the form sftp takes them (sftp has its
# own meaning for some of ssh's letters: -b, -B, -D, -l, -R, -S); the others
# (forwardings, logging) do not change the login and are left out.
_pbo_sftp_probe() {     # <user> <host> <port> <key> [khfile] [extra...]
    local user="$1" host="$2" port="$3" key="$4" kh="${5:-}" w dest
    local opts=(-P "$port" -i "$key" -o BatchMode=yes -o ConnectTimeout=15)
    if [[ -n "$kh" ]]; then opts+=(-o "UserKnownHostsFile=$kh" -o StrictHostKeyChecking=yes)
    else opts+=(-o StrictHostKeyChecking=accept-new); fi
    if (( $# > 5 )); then
        shift 5
        while (( $# )); do
            w="$1"; shift
            case "$w" in
                -o|-F|-J|-c) (( $# )) && { opts+=("$w" "$1"); shift; } ;;
                -b) (( $# )) && { opts+=(-o "BindAddress=$1"); shift; } ;;
                -B) (( $# )) && { opts+=(-o "BindInterface=$1"); shift; } ;;
                -m) (( $# )) && { opts+=(-o "MACs=$1"); shift; } ;;
                -S) (( $# )) && { opts+=(-o "ControlPath=$1"); shift; } ;;
                -[DEeILOQRWw]) (( $# )) && shift ;;
                -4|-6|-C|-A) opts+=("$w") ;;
            esac
        done
    fi
    # sftp takes an IPv6 destination in brackets
    dest="$host"; [[ "$host" != *:* ]] || dest="[$host]"
    printf 'bye\n' | sftp "${opts[@]}" "${user}@${dest}" >/dev/null 2>&1
}

# _setup_sftp_parse REPO COMMAND → _SP_USER _SP_HOST _SP_PORT _SP_KEY _SP_KH _SP_PATH
# _SP_LABEL: what an sftp repo (sftp:[user@]host:path, sftp://[user@]host[:port]/path)
# and its RESTIC_SFTP_COMMAND say, for the wizard's defaults. restic connects
# with the command when there is one, so its destination, -p, -i, -l and -o
# (Port, User, IdentityFile, UserKnownHostsFile) win; the repo's host is then
# only a label (_SP_LABEL, as 0.5's sftp:storagebox:pbo). Empty where neither
# says: ssh's default (port 22, the default keys). An IPv6 host is given in
# brackets in the repo (sftp:user@[2001:db8::5]:path) and may be bare in the
# command's destination; _SP_HOST holds it without brackets. Every other
# option of the command (-F, -J, -o ProxyJump=, keep-alives, -4, -C, ...)
# goes to _SP_EXTRA as words (an -o option as `-o` and its value), so that a
# rebuilt command keeps it; StrictHostKeyChecking is the wizard's own (set by
# the pinning), the remote command (-s sftp) restic's.
_setup_sftp_parse() {
    local repo="$1" cmd="$2" ru='' rh='' rp='' w dest='' lu='' i=1 n
    local -a t=()
    _SP_USER='' _SP_HOST='' _SP_PORT='' _SP_KEY='' _SP_KH='' _SP_PATH='' _SP_LABEL='' _SP_OUSER=''
    _SP_EXTRA=()
    if [[ "$repo" =~ ^sftp://(([^@/]+)@)?\[([0-9A-Fa-f:.]+)\](:([0-9]+))?/(.*)$ ]]; then
        ru="${BASH_REMATCH[2]}" rh="${BASH_REMATCH[3]}" rp="${BASH_REMATCH[5]}" _SP_PATH="${BASH_REMATCH[6]}"
    elif [[ "$repo" =~ ^sftp:(([^@/]+)@)?\[([0-9A-Fa-f:.]+)\]:(.*)$ ]]; then
        ru="${BASH_REMATCH[2]}" rh="${BASH_REMATCH[3]}" _SP_PATH="${BASH_REMATCH[4]}"
    elif [[ "$repo" =~ ^sftp:(//)?([^@/]+@)?\[ ]]; then
        :   # a bracket that does not close: nothing is guessed from it
    elif [[ "$repo" =~ ^sftp://(([^@/]+)@)?([^/:]+)(:([0-9]+))?/(.*)$ ]]; then
        ru="${BASH_REMATCH[2]}" rh="${BASH_REMATCH[3]}" rp="${BASH_REMATCH[5]}" _SP_PATH="${BASH_REMATCH[6]}"
    elif [[ "$repo" =~ ^sftp:(([^@:/]+)@)?([^:/]+):(.*)$ ]]; then
        ru="${BASH_REMATCH[2]}" rh="${BASH_REMATCH[3]}" _SP_PATH="${BASH_REMATCH[4]}"
    fi
    read -r -a t <<<"$cmd"
    n="${#t[@]}"
    # word 0 is ssh itself. OpenSSH reads options before and after the
    # destination (the wizard writes them after it); the first word that is no
    # option is the destination, later ones the remote command (sftp)
    while (( i < n )); do
        w="${t[i]}"
        if [[ -n "$dest" && "$w" != -* ]]; then i=$((i+1)); continue; fi   # the remote command
        case "$w" in
            -p) _SP_PORT="${t[i+1]-}"; i=$((i+2)); continue ;;
            -p*) _SP_PORT="${w#-p}" ;;
            -i) _SP_KEY="${t[i+1]-}"; i=$((i+2)); continue ;;
            -i*) _SP_KEY="${w#-i}" ;;
            -l) lu="${t[i+1]-}"; i=$((i+2)); continue ;;
            -l*) lu="${w#-l}" ;;
            -o) _setup_sftp_opt "${t[i+1]-}"; i=$((i+2)); continue ;;
            -o*) _setup_sftp_opt "${w#-o}" ;;
            -[BbcDEeFIJLmOQRSWw])                            # options with an argument
                (( i + 1 < n )) && _SP_EXTRA+=("$w" "${t[i+1]}"); i=$((i+2)); continue ;;
            -[BbcDEeFIJLmOQRSWw]*) _SP_EXTRA+=("${w:0:2}" "${w:2}") ;;
            -s) ;;                                           # restic's subsystem
            -*) _SP_EXTRA+=("$w") ;;                         # flags (-4, -C, -A, ...)
            *) dest="$w" ;;
        esac
        i=$((i+1))
    done
    if [[ -n "$dest" ]]; then
        dest="${dest#ssh://}"
        if [[ "$dest" == *@* ]]; then lu="${dest%@*}"; dest="${dest##*@}"; fi
        # [v6] or [v6]:port; a bare IPv6 address has more than one colon and no
        # port in it (a port goes in -p); host:port only with exactly one colon
        if [[ "$dest" =~ ^\[([^]]+)\](:([0-9]+))?$ ]]; then
            dest="${BASH_REMATCH[1]}"; [[ -n "$_SP_PORT" || -z "${BASH_REMATCH[3]}" ]] || _SP_PORT="${BASH_REMATCH[3]}"
        elif [[ "$dest" != *:*:* && "$dest" =~ ^(.+):([0-9]+)$ ]]; then
            dest="${BASH_REMATCH[1]}"; [[ -n "$_SP_PORT" ]] || _SP_PORT="${BASH_REMATCH[2]}"
        fi
        _SP_HOST="$dest"
        [[ "$rh" == "$dest" ]] || _SP_LABEL="$rh"
    else
        _SP_HOST="$rh"
    fi
    _SP_USER="${lu:-${_SP_OUSER:-$ru}}"
    [[ -n "$_SP_PORT" ]] || _SP_PORT="$rp"
    return 0
}
# _setup_sftp_opt NAME=VALUE: one -o option of the command, for _setup_sftp_parse.
_setup_sftp_opt() {
    local k="${1%%[= ]*}" v="${1#*[= ]}"
    case "${k,,}" in
        userknownhostsfile) _SP_KH="$v" ;;
        port) _SP_PORT="$v" ;;
        identityfile) _SP_KEY="$v" ;;
        user) _SP_OUSER="$v" ;;
        stricthostkeychecking) ;;
        *)  # the keepalive and BatchMode values _pbo_sftp_command adds itself
            # are no extras of the operator's: it adds them again (another
            # value of the same option is theirs, and kept)
            case "${1,,}" in
                serveraliveinterval=30|serveralivecountmax=4|batchmode=yes) ;;
                *) [[ -z "$1" ]] || _SP_EXTRA+=(-o "$1") ;;
            esac ;;
    esac
}

# _setup_sftp_needs_cmd PORT KEY KHFILE HOST: restic needs RESTIC_SFTP_COMMAND:
# a port other than 22, a key ssh does not try by itself, a pinned host key
# file, or (nothing pinned) a host whose key ssh has not recorded in
# ~/.ssh/known_hosts yet: restic's default (`ssh <user>@<host> -s sftp`) runs
# with StrictHostKeyChecking=ask, which fails without a terminal (the timers),
# so trust on first use needs the command with accept-new. Also when more than
# one of ssh's default keys exists: the command's -i is then the only record
# of which one logs in (`pbo key export` exports that one, and on a Proxmox
# node id_rsa is the cluster's root key).
_setup_sftp_needs_cmd() {
    [[ "$1" != 22 || -n "$3" ]] && return 0
    local d known=1 nd=0
    for d in id_rsa id_ecdsa id_ecdsa_sk id_ed25519 id_ed25519_sk; do
        [[ "$2" == "${HOME-}/.ssh/$d" ]] && known=0
        [[ ! -f "${HOME-}/.ssh/$d" ]] || nd=$((nd+1))
    done
    (( known == 0 && nd <= 1 )) || return 0
    command -v ssh-keygen >/dev/null 2>&1 && [[ -n "${4:-}" && -s "${HOME-}/.ssh/known_hosts" ]] \
        && ssh-keygen -F "$4" -f "${HOME-}/.ssh/known_hosts" </dev/null >/dev/null 2>&1 && return 1
    return 0
}

# _setup_is_storagebox HOST: a Storage Box (its checks: port 23, the
# user is the (sub-)account, a chrooted relative path, the provider's snapshots).
_setup_is_storagebox() { [[ "${1,,}" == *.your-storagebox.de ]]; }

# _setup_repo_kind REPO: sftp, rest, dir, other, or nothing for no repo.
_setup_repo_kind() {
    case "$1" in
        '') ;;
        sftp:*) printf sftp ;;
        rest:*) printf rest ;;
        /*|local:*) printf dir ;;
        *:*) printf other ;;
        *) printf dir ;;
    esac
}

# _setup_env_names FILE: the names of the variables FILE sets (never a value).
_setup_env_names() {
    local l
    [[ -f "$1" && -r "$1" && ! -L "$1" ]] || return 0
    while IFS= read -r l; do
        [[ "$l" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)= ]] && printf '%s\n' "${BASH_REMATCH[2]}"
    done < "$1"
}

# _setup_repo_describe: the configured offsite repo in one line, its login
# masked (the user in a URL, the rest-server password: never shown).
_setup_repo_describe() {
    local r="${RESTIC_OFFSITE_REPO:-}" names
    case "$(_setup_repo_kind "$r")" in
        sftp)
            _setup_sftp_parse "$r" "${RESTIC_SFTP_COMMAND:-}"
            printf 'SFTP %s, user %s, port %s, key %s, path %s, %s%s' "${_SP_HOST:-?}" "${_SP_USER:-<ssh default>}" "${_SP_PORT:-22}" \
                "${_SP_KEY:-<ssh default>}" "${_SP_PATH:-?}" "$( [[ -n "$_SP_KH" ]] && printf 'host key pinned in %s' "$_SP_KH" || printf 'host key not pinned')" \
                "$( (( ${#_SP_EXTRA[@]} )) && printf ', more ssh options: %s' "${_SP_EXTRA[*]}")" ;;
        rest)
            printf 'rest-server %s%s, %s' "$(_mask_url "${r#rest:}")" "${RESTIC_REST_USERNAME:+, user $RESTIC_REST_USERNAME}" \
                "$( [[ "${OFFSITE_APPEND_ONLY:-false}" == true ]] && printf 'append-only (retention runs on the janitor)' || printf 'not append-only')" ;;
        dir) printf 'directory %s' "${r#local:}" ;;
        other)
            names="$(_setup_env_names "${RESTIC_ENV_FILE:-}" | paste -sd' ' -)"
            printf '%s backend %s, credentials in %s (%s)' "${r%%:*}" "$(_mask_url "$r")" "${RESTIC_ENV_FILE-}" "${names:-no variables}" ;;
    esac
}

# _setup_offsite_step: the offsite target. A configured repo is shown and kept
# (the next steps skipped) unless the operator chooses to change it; then the
# type of target: SFTP, rest-server, a local or mounted directory, another
# restic backend, or (with a local cache repo) none. The answers path: keep
# unless the answers give a key of this step; the kind of target they name
# (INIT_SFTP_HOST, INIT_REST_URL, RESTIC_OFFSITE_REPO) is then the default
# type, else the configured one, whose values stay the defaults (a
# RESTIC_CACERT or OFFSITE_APPEND_ONLY alone changes just that).
_setup_offsite_step() {
    printf '\n%s— Offsite target —%s\n' "$C_B" "$C_0"
    local cur="${RESTIC_OFFSITE_REPO:-}" kind def=1 tdef=1 given=''
    local -a labels=()
    kind="$(_setup_repo_kind "$cur")"
    if _setup_given INIT_TARGET_TYPE RESTIC_OFFSITE_REPO INIT_SFTP_HOST INIT_SFTP_PORT INIT_SFTP_USER INIT_SFTP_KEY INIT_SFTP_PATH \
         INIT_REST_URL RESTIC_REST_USERNAME RESTIC_REST_PASSWORD_FILE INIT_REST_PASS_FILE RESTIC_CACERT OFFSITE_APPEND_ONLY \
         STORAGE_BOX_SNAPSHOTS_CONFIRMED RESTIC_ENV_FILE INIT_ENV_FILE; then
        tdef=2
        if _setup_given INIT_SFTP_HOST; then given=sftp
        elif _setup_given INIT_REST_URL; then given=rest
        elif _setup_given RESTIC_OFFSITE_REPO; then given="$(_setup_repo_kind "$(_init_given_value RESTIC_OFFSITE_REPO)")"; fi
    fi
    if [[ -n "$cur" ]]; then
        printf '  Configured: %s\n' "$(_setup_repo_describe)"
        [[ "${OFFSITE_ENABLED:-true}" == true ]] || printf '  %s(OFFSITE_ENABLED=false: nothing is copied there now)%s\n' "$C_Y" "$C_0"
        _setup_pick INIT_TARGET "Offsite" "$tdef" "keep|keep it (the offsite steps are skipped)" "change|change the target" || _PI=1
        if [[ "$_PI" == 1 ]]; then
            printf '  Keeping the offsite repo.\n'
            _init_note keep "$(_setup_repo_describe)"
            return 0
        fi
    elif [[ "${OFFSITE_ENABLED:-true}" != true ]]; then
        printf '  None (OFFSITE_ENABLED=false: the local cache repo only).\n'
    fi
    labels=("sftp|SFTP server (any host; the port, user and key you choose)"
            "rest|rest-server (restic's REST server, optionally append-only)"
            "dir|a local or mounted directory (a second disk, an NFS share)"
            "other|another restic backend (s3:, b2:, azure:, gs:, swift:, rclone:)")
    [[ "${LOCAL_REPO:-true}" == true ]] && labels+=("none|none: the local cache repo only")
    case "${given:-$kind}" in rest) def=2 ;; dir) def=3 ;; other) def=4 ;; esac
    [[ -n "$given" || -n "$cur" || "${OFFSITE_ENABLED:-true}" == true || "${LOCAL_REPO:-true}" != true ]] || def=5
    if ! _setup_pick INIT_TARGET_TYPE "Type of target" "$def" "${labels[@]}"; then
        _setup_interactive || { _setup_noanswer INIT_TARGET_TYPE "Type of target" "'$_A' is no type of target here (sftp, rest, dir, other$( [[ "${LOCAL_REPO:-true}" == true ]] && printf ', none'))"; return; }
        printf '  %sNo such choice: the offsite target is unchanged.%s\n' "$C_Y" "$C_0"; return 0
    fi
    case "$((10#$_PI))" in
        1) _setup_offsite_sftp "$kind" ;;
        2) _setup_offsite_rest "$kind" ;;
        3) _setup_offsite_dir "$kind" ;;
        4) _setup_offsite_other "$kind" ;;
        5) _setup_change set OFFSITE_ENABLED false && printf '  Offsite off: backups go to the local cache repo only.\n' ;;
    esac
}

# _setup_offsite_confirm REPO: a configured offsite repo is replaced only after
# a yes (pbo moves no snapshot: those in the old repo stay there).
_setup_offsite_confirm() {
    local cur="${RESTIC_OFFSITE_REPO:-}" bare="${RESTIC_OFFSITE_REPO:-}"
    # a rest-server login written into the URL moves to its own keys
    # (_setup_offsite_rest): the repo is the same without it
    [[ ! "$bare" =~ ^(rest:https?://)[^/@]*@(.*)$ ]] || bare="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
    [[ -n "$cur" && "$1" != "$cur" && "$1" != "$bare" ]] || return 0
    printf '  The offsite repo changes: %s -> %s\n' "$(_mask_url "$cur")" "$(_mask_url "$1")"
    printf '  %spbo moves no snapshot: the ones in the old repo stay there.%s\n' "$C_D" "$C_0"
    _setup_yn INIT_REPLACE_REPO "Use the new repo?" y && return 0
    printf '  Kept %s.\n' "$(_mask_url "$cur")"
    return 1
}

# _setup_prev_unsets OPS KIND NEWKIND: appended to the caller's array OPS
# (the step's own list of config ops), the keys of the previous type of
# target, removed when the type changes (a stale rest-server login, an sftp
# command restic would no longer use).
_setup_prev_unsets() {
    local -n _pu_ops="$1"
    [[ "$2" != "$3" ]] || return 0
    case "$2" in
        sftp) _pu_ops+=(unset RESTIC_SFTP_COMMAND) ;;
        rest) _pu_ops+=(unset RESTIC_REST_USERNAME unset RESTIC_REST_PASSWORD_FILE unset RESTIC_CACERT unset OFFSITE_APPEND_ONLY) ;;
    esac
}

# _setup_offsite_sftp KIND: any SFTP server. The repo is sftp:<user>@<host>:<path>;
# RESTIC_SFTP_COMMAND only when the port, the key or the pinned host key needs
# it (_setup_sftp_needs_cmd). The defaults come from the configured repo and
# its command (_setup_sftp_parse). A Storage Box gets its own defaults, hints
# and the question about its snapshots (STORAGE_BOX_SNAPSHOTS_CONFIRMED). The
# other ssh options of the configured command (_SP_EXTRA) stay in the command
# as long as the host stays: a ProxyJump or an -F config the wizard does not
# ask about must not vanish because the operator pressed Enter. An SFTP repo
# the answers give (RESTIC_OFFSITE_REPO) is the source of the defaults
# instead; the configured command's port, key and options stay only while its
# host is the same.
_setup_offsite_sftp() {
    local kind="$1" host port user key path repo sb=0 dport=22 duser='' sc=n kh g ch='' cport='' ckey=''
    local -a extra=() cextra=() ops=()
    _SP_USER='' _SP_HOST='' _SP_PORT='' _SP_KEY='' _SP_KH='' _SP_PATH='' _SP_LABEL='' _SP_EXTRA=()
    [[ "$kind" == sftp ]] && _setup_sftp_parse "$RESTIC_OFFSITE_REPO" "${RESTIC_SFTP_COMMAND:-}"
    g="$(_setup_given RESTIC_OFFSITE_REPO && _init_given_value RESTIC_OFFSITE_REPO)"
    if [[ "$(_setup_repo_kind "$g")" == sftp ]]; then
        ch="$_SP_HOST" cport="$_SP_PORT" ckey="$_SP_KEY" cextra=("${_SP_EXTRA[@]+"${_SP_EXTRA[@]}"}")
        _setup_sftp_parse "$g" ''
        if [[ -n "$ch" && "$_SP_HOST" == "$ch" ]]; then
            [[ -n "$_SP_PORT" ]] || _SP_PORT="$cport"
            _SP_KEY="$ckey" _SP_EXTRA=("${cextra[@]+"${cextra[@]}"}")
        fi
        # the answer is taken: its values are the defaults of the questions below
        declare -F _init_consumed >/dev/null && _init_consumed RESTIC_OFFSITE_REPO
    fi
    _setup_ask host INIT_SFTP_HOST "SFTP server (host name, IPv4 or IPv6 address)" "$_SP_HOST" _setup_chk_host || return 1
    host="$(_setup_unbracket "$host")"
    if (( ${#_SP_EXTRA[@]} )); then
        if [[ "$host" == "$_SP_HOST" ]]; then
            extra=("${_SP_EXTRA[@]}")
            printf '  %sThe current RESTIC_SFTP_COMMAND also has: %s (kept).%s\n' "$C_D" "${extra[*]}" "$C_0"
        else
            printf '  %sThe current RESTIC_SFTP_COMMAND also has: %s; the command for %s does not carry them.%s\n' "$C_Y" "${_SP_EXTRA[*]}" "$host" "$C_0"
        fi
    fi
    if _setup_is_storagebox "$host"; then
        sb=1 dport=23 duser="${host%%.*}"
        printf '  %sA Storage Box: port 23, the user is the (sub-)account, the path is relative (the box is chrooted).%s\n' "$C_D" "$C_0"
    fi
    if [[ "$host" == "$_SP_HOST" ]]; then dport="${_SP_PORT:-$dport}" duser="${_SP_USER:-$duser}"; fi
    _setup_ask port INIT_SFTP_PORT "SFTP port" "$dport" _setup_chk_port || return 1; port="$((10#$port))"
    _setup_ask user INIT_SFTP_USER "SFTP user" "$duser" _setup_chk_user || return 1
    _setup_ask key INIT_SFTP_KEY "SSH key file on this host" "${_SP_KEY:-${HOME-}/.ssh/id_ed25519}" _setup_chk_abs_nb || return 1
    _setup_ask path INIT_SFTP_PATH "Repo path on the server$( (( sb )) && printf ' (relative)')" "${_SP_PATH:-pbo}" _setup_chk_rpath || return 1
    # restic takes an IPv6 host in brackets (the path follows a colon)
    if [[ "$host" == *:* ]]; then repo="sftp:${user}@[${host}]:${path}"; else repo="sftp:${user}@${host}:${path}"; fi
    _setup_offsite_confirm "$repo" || return 0
    _setup_sftp_key "$key" "$user" "$host" "$port" "$sb" || return 1
    _setup_sftp_pin "$host" "$port"
    kh="$_SETUP_KH"
    # a failed login stops init here: the repo and its command are not written
    _setup_sftp_test "$user" "$host" "$port" "$key" "$kh" "${extra[@]+"${extra[@]}"}" || return
    ops=(set OFFSITE_ENABLED true set RESTIC_OFFSITE_REPO "$repo")
    # the kept options need the command even where the defaults would do
    if (( ${#extra[@]} )) || _setup_sftp_needs_cmd "$port" "$key" "$kh" "$host"; then
        ops+=(set RESTIC_SFTP_COMMAND "$(_pbo_sftp_command "$user" "$host" "$port" "$key" "$kh" "${extra[@]+"${extra[@]}"}")")
        # trust on first use: a probe would record the host key (accept-new)
        [[ -n "$kh" ]] || _setup_plan_pending "its host key is trusted on first use (accept-new) only when init runs"
        printf '  RESTIC_SFTP_COMMAND: ssh with port %s, the key %s, %s%s.\n' "$port" "$key" \
            "$( [[ -n "$kh" ]] && printf 'the host key pinned in %s' "$kh" || printf 'the host key trusted on first use (accept-new)')" \
            "$( (( ${#extra[@]} )) && printf ', and %s' "${extra[*]}")"
    else
        ops+=(unset RESTIC_SFTP_COMMAND)
        printf '  No RESTIC_SFTP_COMMAND: restic runs ssh %s@%s with its defaults (port 22, the default key, the host key ssh recorded in ~/.ssh/known_hosts).\n' "$user" "$host"
    fi
    _setup_prev_unsets ops "$kind" sftp
    _setup_change "${ops[@]}" || return
    printf '  %sOffsite: %s%s\n' "$C_G" "$(_mask_url "$repo")" "$C_0"
    if (( sb )); then
        [[ "${STORAGE_BOX_SNAPSHOTS_CONFIRMED:-false}" == true ]] && sc=y
        printf '  %sThe snapshots the box takes itself (its snapshot plan) are the backstop against a host that deletes its backups: this host cannot remove them.%s\n' "$C_D" "$C_0"
        if _setup_yn STORAGE_BOX_SNAPSHOTS_CONFIRMED "Does the Storage Box take automatic snapshots?" "$sc"; then
            _setup_set STORAGE_BOX_SNAPSHOTS_CONFIRMED true || return
        else
            _setup_set STORAGE_BOX_SNAPSHOTS_CONFIRMED false || return
            printf '  %sTurn them on in the console of the provider, then run pbo init again (doctor warns until then).%s\n' "$C_Y" "$C_0"
        fi
    fi
    return 0
}

# _setup_keygen KEY TYPE: a new key pair at KEY (no passphrase: the timers use it).
_setup_keygen() {
    local d; d="$(dirname -- "$1")"
    if _init_planning; then
        _init_row create "$1 (+ $1.pub): a new $2 key pair" "ssh-keygen -q -t $2 -N '' -f $1"
        _setup_plan_pending "its SSH key $1 is only planned"
        return 0
    fi
    [[ -d "$d" ]] || ( umask 077; mkdir -p -- "$d" ) || return 1
    ssh-keygen -q -t "$2" -N '' -C "pbo@$(hostname -s 2>/dev/null || echo host)" -f "$1" </dev/null >/dev/null
}

# _setup_sftp_key KEY USER HOST PORT SB: the key restic logs in with (made when
# missing) and how to install its public half on the server.
_setup_sftp_key() {
    local key="$1" user="$2" host="$3" port="$4" sb="$5" kt=ed25519
    printf '\n%s— SSH key —%s\n' "$C_B" "$C_0"
    if [[ ! -f "$key" ]]; then
        case "$key" in *rsa*) kt=rsa ;; *ecdsa*) kt=ecdsa ;; esac
        if ! _setup_yn INIT_SFTP_KEYGEN "No key at $key. Generate a new $kt key pair now?" y; then
            printf '  %sPoint pbo init at an existing key, or generate one and run pbo init again.%s\n' "$C_Y" "$C_0"; return 1
        fi
        _setup_keygen "$key" "$kt" || { printf '  %sssh-keygen failed, init stops here.%s\n' "$C_R" "$C_0"; return 1; }
        printf '  %screated %s (+ %s.pub)%s\n' "$C_G" "$key" "$key" "$C_0"
    else
        printf '  Using the existing key %s.\n' "$key"
    fi
    [[ -f "$key.pub" ]] || return 0
    ! _init_planning || return 0
    printf '\n  %sInstall this public key on the server, so that pbo logs in without a password:%s\n\n' "$C_B" "$C_0"
    printf '  %s%s%s\n\n' "$C_C" "$(cat -- "$key.pub")" "$C_0"
    if (( sb )); then
        printf '  %sStorage Box%s (asks for the box password once):\n' "$C_D" "$C_0"
        printf '      ssh-copy-id -s -p %s -i %s.pub %s@%s\n' "$port" "$key" "$user" "$host"
        printf '  %sor:%s  cat %s.pub | ssh -p%s %s@%s install-ssh-key\n' "$C_D" "$C_0" "$key" "$port" "$user" "$host"
    else
        printf '      ssh-copy-id -p %s -i %s.pub %s@%s\n' "$port" "$key" "$user" "$host"
        printf '  %sor append the line above to ~/.ssh/authorized_keys of %s on the server.%s\n' "$C_D" "$user" "$C_0"
    fi
    # a person reads the key; answers have no line for it
    _setup_interactive && [[ -t 0 ]] && _pause
    return 0
    return 0
}

# _setup_sftp_pin HOST PORT → _SETUP_KH: the known_hosts file restic's ssh is
# pinned to (PBO_KNOWN_HOSTS), or empty for trust on first use (the command
# then gets accept-new, unless ssh's own known_hosts has the key already:
# _setup_sftp_needs_cmd). A host key the file holds already is kept; a new one
# is added to it.
_setup_sftp_pin() {
    local host="$1" port="$2" kh="${PBO_KNOWN_HOSTS:-}" hk="$1" scan
    _SETUP_KH=''
    printf '\n%s— Host key —%s\n' "$C_B" "$C_0"
    [[ -n "$kh" ]] || { printf '  PBO_KNOWN_HOSTS is empty: not pinned, trust on first use.\n'; return 0; }
    [[ "$port" == 22 ]] || hk="[$host]:$port"
    if [[ -s "$kh" ]] && command -v ssh-keygen >/dev/null 2>&1 && ssh-keygen -F "$hk" -f "$kh" </dev/null >/dev/null 2>&1; then
        printf '  The host key of %s is pinned in %s.\n' "$hk" "$kh"; _SETUP_KH="$kh"; return 0
    fi
    if ! _setup_yn INIT_SFTP_PIN "Pin the server's host key (recommended: no trust on first use)?" y; then
        printf '  Not pinned: trust on first use (ssh accepts the key it sees first).\n'; return 0
    fi
    if _init_planning; then
        # the command planned below names this file; the plan's probes leave
        # the target out until init has written the key into it
        _init_row change "$kh: the host key of $hk added (ssh-keyscan -p $port $host)"; _SETUP_KH="$kh"
        _setup_plan_pending "its host key is pinned in $kh only when init runs"
        return 0
    fi
    # the keys only: OpenSSH 10's ssh-keyscan also prints the server's banner
    # as a "# host:port SSH-2.0-..." line on stdout
    scan="$(ssh-keyscan -p "$port" -H "$host" </dev/null 2>/dev/null | grep -v '^#' || true)"
    if [[ -z "$scan" ]]; then
        printf '  %sssh-keyscan returned nothing (is the server reachable?): not pinned, trust on first use.%s\n' "$C_Y" "$C_0"; return 0
    fi
    # added to what the file holds (other servers, an earlier run), once each
    if _setup_write_file "$kh" 644 < <({ [[ ! -f "$kh" ]] || cat -- "$kh"; printf '%s\n' "$scan"; } | sort -u); then
        printf '  %spinned %s in %s%s\n' "$C_G" "$hk" "$kh" "$C_0"; _SETUP_KH="$kh"
    else
        printf '  %scould not write %s: not pinned, trust on first use.%s\n' "$C_Y" "$kh" "$C_0"
    fi
    return 0
}

# _setup_sftp_test USER HOST PORT KEY KHFILE [EXTRA...]: log in once with the
# sftp client, before the repo is written. A failure may be retried on a
# terminal; otherwise (a no, or no terminal) init stops here with 69 and
# writes neither the repo nor its command: the server side needs fixing
# first (_setup_stop_why says so). A plan only lists the login it would try.
_setup_sftp_test() {
    printf '\n%s— Connection test —%s\n' "$C_B" "$C_0"
    if _init_planning; then
        _init_row run "log in once to $2 (port $3) with the sftp client" "sftp -P $3 -i $4 $1@$2"; return 0
    fi
    while true; do
        printf '  probing sftp://%s@%s:%s … ' "$1" "$( [[ "$2" != *:* ]] && printf '%s' "$2" || printf '[%s]' "$2")" "$3"
        if _pbo_sftp_probe "$@" </dev/null; then printf '%sOK%s\n' "$C_G" "$C_0"; return 0; fi
        printf '%sFAILED%s\n' "$C_R" "$C_0"
        printf '  The key is not accepted yet, or the host, port or key is wrong.\n'
        if ! _setup_interactive || ! _setup_yn INIT_SFTP_RETRY "Retry the connection?" y; then
            local why="the SFTP login to $2 (port $3) failed: fix the server side (the key in authorized_keys, the host, the port) and run pbo init again; the offsite repo was not written"
            _setup_stop_why "$why"
            printf '  %s%s.%s\n' "$C_R" "$why" "$C_0"
            return "${EX_UNAVAILABLE:-69}"
        fi
    done
}

# _setup_offsite_rest KIND: a rest-server: its URL, the user and a password
# file (0600), a pinned certificate, and whether it is append-only (the host
# then never forgets or prunes offsite; the janitor does).
_setup_offsite_rest() {
    local kind="$1" url user='' pf='' pw ca ao=n aov=false dpf g
    local durl='' duser="${RESTIC_REST_USERNAME:-}" uuser='' dpw=''
    [[ "$kind" == rest ]] && durl="${RESTIC_OFFSITE_REPO#rest:}"
    # a rest-server repo the answers give is the default URL (its login, if
    # it has one, moves to the user and the password file as below)
    g="$(_setup_given RESTIC_OFFSITE_REPO && _init_given_value RESTIC_OFFSITE_REPO)"
    if [[ "$(_setup_repo_kind "$g")" == rest ]]; then
        durl="${g#rest:}"
        declare -F _init_consumed >/dev/null && _init_consumed RESTIC_OFFSITE_REPO
    fi
    # a login written into the URL (restic's user:pass@ form) moves to the user
    # prompt and the password file: it is never shown as a default, and the
    # default passes the URL check
    if [[ "$durl" =~ ^(https?://)([^/@]*)@(.*)$ ]]; then
        durl="${BASH_REMATCH[1]}${BASH_REMATCH[3]}" uuser="${BASH_REMATCH[2]%%:*}"
        [[ "${BASH_REMATCH[2]}" != *:* ]] || dpw="${BASH_REMATCH[2]#*:}"
        [[ -n "$duser" ]] || duser="$uuser"
        # restic reads the URL's login percent-decoded (%40 is @)
        if [[ "$dpw" == *%* ]]; then dpw="${dpw//\\/\\\\}"; printf -v dpw '%b' "${dpw//%/\\x}"; fi
    fi
    _setup_ask url INIT_REST_URL "rest-server URL (https://<host>:<port>/<user>/<repo>)" "$durl" _setup_chk_rest_url || return 1
    _setup_offsite_confirm "rest:$url" || return 0
    _setup_ask user RESTIC_REST_USERNAME "rest-server user (empty: none)" "$duser" _setup_chk_user_opt || return 1
    if [[ -n "$user" ]]; then
        dpf="${RESTIC_REST_PASSWORD_FILE:-}"
        [[ -n "$dpf" ]] || dpf="$(dirname -- "${RESTIC_PASSWORD_FILE-}")/rest-pass"
        _setup_ask pf RESTIC_REST_PASSWORD_FILE "File with that user's password" "$dpf" _setup_chk_abs_nb || return 1
        # --rest-pass-file (INIT_REST_PASS_FILE): that password goes into the
        # file, read by the shell, written only when it differs
        if _setup_given INIT_REST_PASS_FILE; then
            _setup_askpw INIT_REST_PASS "Password of $user on the rest-server (not shown)"; pw="$_A"
            if [[ -s "$pf" && "$(head -n 1 -- "$pf" 2>/dev/null)" == "$pw" ]]; then
                printf '  %s holds that password already.\n' "$pf"
            elif [[ -n "$pw" ]] && _setup_write_file "$pf" 600 < <(printf '%s\n' "$pw"); then
                printf '  %swritten: %s (0600)%s\n' "$C_G" "$pf" "$C_0"
                _setup_plan_pending "the rest-server password file $pf is written only when init runs"
            else
                return 1
            fi
        elif [[ -s "$pf" ]]; then
            printf '  Using the password in %s.\n' "$pf"
        elif [[ -n "$dpw" && "$user" == "$uuser" ]] \
             && _setup_yn INIT_REST_MOVE_PASS "The configured URL holds the password of $user: move it to $pf (0600)?" y; then
            _setup_write_file "$pf" 600 < <(printf '%s\n' "$dpw") || return 1
            printf '  %swritten: %s (0600)%s\n' "$C_G" "$pf" "$C_0"
            _setup_plan_pending "the rest-server password file $pf is written only when init runs"
        else
            _setup_askpw INIT_REST_PASS "Password of $user on the rest-server (not shown)"; pw="$_A"
            if [[ -z "$pw" ]]; then
                printf '  %sNo password given: put it in %s (0600) before the first backup.%s\n' "$C_Y" "$pf" "$C_0"
            elif _setup_write_file "$pf" 600 < <(printf '%s\n' "$pw"); then
                printf '  %swritten: %s (0600)%s\n' "$C_G" "$pf" "$C_0"
                _setup_plan_pending "the rest-server password file $pf is written only when init runs"
            else
                return 1
            fi
        fi
    fi
    _setup_ask ca RESTIC_CACERT "The server's certificate, for a self-signed one (RESTIC_CACERT; empty: none)" "${RESTIC_CACERT:-}" _setup_chk_abs_opt || return 1
    [[ -z "$ca" || -f "$ca" ]] || printf '  %s%s does not exist (yet): copy the certificate there before the first backup.%s\n' "$C_Y" "$ca" "$C_0"
    printf '  %sAppend-only (rest-server --append-only): this host can add snapshots but never delete them; retention runs on a janitor next to the repo (install.sh --janitor).%s\n' "$C_D" "$C_0"
    [[ "${OFFSITE_APPEND_ONLY:-false}" == true ]] && ao=y
    _setup_yn OFFSITE_APPEND_ONLY "Is the server append-only?" "$ao" && aov=true
    local -a ops=(set OFFSITE_ENABLED true set RESTIC_OFFSITE_REPO "rest:$url" set OFFSITE_APPEND_ONLY "$aov")
    if [[ -n "$user" ]]; then ops+=(set RESTIC_REST_USERNAME "$user" set RESTIC_REST_PASSWORD_FILE "$pf")
    else ops+=(unset RESTIC_REST_USERNAME unset RESTIC_REST_PASSWORD_FILE); fi
    if [[ -n "$ca" ]]; then ops+=(set RESTIC_CACERT "$ca"); else ops+=(unset RESTIC_CACERT); fi
    _setup_prev_unsets ops "$kind" rest
    _setup_change "${ops[@]}" || return
    printf '  %sOffsite: %s%s\n' "$C_G" "$(_mask_url "rest:$url")" "$C_0"
}

# _setup_offsite_dir KIND: a directory restic writes to directly (a second disk,
# a mounted share).
_setup_offsite_dir() {
    local kind="$1" d='' p
    [[ "$kind" == dir ]] && d="${RESTIC_OFFSITE_REPO#local:}"
    _setup_ask p RESTIC_OFFSITE_REPO "Repo directory (a second disk or a mounted share)" "$d" _setup_chk_abs || return 1
    _setup_offsite_confirm "$p" || return 0
    # one disk, whatever mount shows it (_same_fs: a bind mount counts)
    if [[ -n "${CACHE_DIR-}" ]] && _same_fs "$p" "$CACHE_DIR"; then
        printf '  %s%s is on the filesystem of CACHE_DIR: a disk that fails takes both copies with it.%s\n' "$C_Y" "$p" "$C_0"
    fi
    local -a ops=(set OFFSITE_ENABLED true set RESTIC_OFFSITE_REPO "$p")
    _setup_prev_unsets ops "$kind" dir
    _setup_change "${ops[@]}" || return
    printf '  %sOffsite: %s%s\n' "$C_G" "$p" "$C_0"
}

# _setup_backend_vars SCHEME: "NAME|required|optional|what" per environment
# variable restic's SCHEME backend reads (restic's documentation, "Preparing a
# new repository"); nothing for a backend pbo knows no variables of.
_setup_backend_vars() {
    case "$1" in
        s3)     printf '%s\n' 'AWS_ACCESS_KEY_ID|required|the access key id' 'AWS_SECRET_ACCESS_KEY|required|the secret access key' \
                    'AWS_DEFAULT_REGION|optional|the region, when the service needs one' ;;
        b2)     printf '%s\n' 'B2_ACCOUNT_ID|required|the application key id' 'B2_ACCOUNT_KEY|required|the application key' ;;
        azure)  printf '%s\n' 'AZURE_ACCOUNT_NAME|required|the storage account' 'AZURE_ACCOUNT_KEY|optional|its access key (or a SAS token below)' \
                    'AZURE_ACCOUNT_SAS|optional|a SAS token instead of the key' ;;
        gs)     printf '%s\n' 'GOOGLE_PROJECT_ID|required|the project id' 'GOOGLE_APPLICATION_CREDENTIALS|required|the path of the service account JSON file' ;;
        swift)  printf '%s\n' 'OS_AUTH_URL|required|the Keystone URL' 'OS_USERNAME|required|the user' 'OS_PASSWORD|required|its password' \
                    'OS_PROJECT_NAME|optional|the project (tenant)' 'OS_USER_DOMAIN_NAME|optional|the user domain (Keystone v3)' \
                    'OS_PROJECT_DOMAIN_NAME|optional|the project domain (Keystone v3)' 'OS_REGION_NAME|optional|the region' ;;
        rclone) printf '%s\n' "RCLONE_CONFIG|optional|the rclone config file, when it is not rclone's default" ;;
    esac
}

# _setup_offsite_other KIND: another restic backend: the repository string as
# restic takes it, and the environment variables it needs in RESTIC_ENV_FILE
# (_setup_envfile).
_setup_offsite_other() {
    local kind="$1" d='' repo
    [[ "$kind" == other ]] && d="$RESTIC_OFFSITE_REPO"
    printf '  %sThe repository as restic takes it: s3:<endpoint>/<bucket>/<path>, b2:<bucket>:<path>, azure:<container>:/<path>, gs:<bucket>:/<path>, swift:<container>:/<path>, rclone:<remote>:<path>%s\n' "$C_D" "$C_0"
    _setup_ask repo RESTIC_OFFSITE_REPO "Repository" "$d" _setup_chk_repo_other || return 1
    _setup_offsite_confirm "$repo" || return 0
    _setup_envfile "${repo%%:*}" || return 1
    local -a ops=(set OFFSITE_ENABLED true set RESTIC_OFFSITE_REPO "$repo")
    _setup_prev_unsets ops "$kind" other
    _setup_change "${ops[@]}" || return
    printf '  %sOffsite: %s%s\n' "$C_G" "$(_mask_url "$repo")" "$C_0"
}

# _setup_envfile SCHEME: the backend's credentials in RESTIC_ENV_FILE. The
# variables the backend reads are named with what each is; every value is
# read without echo and never shown; a variable the file has is kept on Enter.
# The file is written whole (the lines of other variables and the comments
# kept), 0600, and only when pbo's reader takes it back with every value as
# given (_setup_envfile_check).
_setup_envfile() {
    local scheme="$1" f n need what v row msg l
    local -a bvars=() order=() lines=()
    local -A have=()
    declare -gA _SETUP_ENV_WANT=()
    printf '\n%s— Backend credentials —%s\n' "$C_B" "$C_0"
    printf '  %srestic reads them from its environment. pbo keeps them in RESTIC_ENV_FILE (0600) and gives them to restic only.\n  Values are read without echo and never shown.%s\n' "$C_D" "$C_0"
    _setup_ask f RESTIC_ENV_FILE "Credentials file (RESTIC_ENV_FILE)" "${RESTIC_ENV_FILE:-}" _setup_chk_abs_nb || return 1
    while IFS= read -r n; do [[ -z "$n" ]] || have[$n]=1; done < <(_setup_env_names "$f")
    (( ${#have[@]} == 0 )) || printf '  %s sets: %s\n' "$f" "$(printf '%s\n' "${!have[@]}" | sort | paste -sd' ' -)"
    mapfile -t bvars < <(_setup_backend_vars "$scheme")
    if (( ${#bvars[@]} == 0 )); then
        printf '  pbo knows no variables of the %s backend: add the ones the restic documentation names for it below.\n' "$scheme"
    else
        printf '  The %s backend reads:\n' "$scheme"
        for row in "${bvars[@]}"; do IFS='|' read -r n need what <<<"$row"; printf '    %-32s %s, %s\n' "$n" "$need" "$what"; done
    fi
    for row in "${bvars[@]}"; do
        IFS='|' read -r n need what <<<"$row"
        # INIT_ENV_FILE:<name>: the answers path takes the value from the
        # file --env-file names (lib/init.sh)
        if [[ -n "${have[$n]+x}" ]]; then _setup_askpw "INIT_ENV_FILE:$n" "  $n (Enter keeps the value in the file)"
        else _setup_askpw "INIT_ENV_FILE:$n" "  $n ($need)"; fi
        v="$_A"
        if [[ -n "$v" ]]; then
            [[ -n "${_SETUP_ENV_WANT[$n]+x}" ]] || order+=("$n")
            _SETUP_ENV_WANT[$n]="$v"
        elif [[ -z "${have[$n]+x}" && "$need" == required ]]; then
            printf '  %s%s is not set: restic cannot open the repo without it (add it to %s, or run pbo init again).%s\n' "$C_Y" "$n" "$f" "$C_0"
        fi
    done
    # without a terminal the other variables are those of the --env-file
    if ! _setup_interactive; then
        for n in $(declare -F _init_env_names >/dev/null && _init_env_names); do
            [[ " ${bvars[*]%%|*} " != *" $n "* ]] && _setup_chk_envname "$n" >/dev/null || continue
            _setup_askpw "INIT_ENV_FILE:$n" "  $n"; v="$_A"
            if [[ -n "$v" ]]; then
                [[ -n "${_SETUP_ENV_WANT[$n]+x}" ]] || order+=("$n")
                _SETUP_ENV_WANT[$n]="$v"
            fi
        done
    fi
    while _setup_interactive; do
        _setup_read INIT_ENV_VAR "Another variable for restic (its name; Enter when done)" ""
        n="$_A"
        [[ -n "$n" ]] || break
        if ! msg="$(_setup_chk_envname "$n")"; then
            printf '  %s%s%s\n' "$C_Y" "$msg" "$C_0"
        else
            _setup_askpw "INIT_ENV_FILE:$n" "  $n"; v="$_A"
            if [[ -n "$v" ]]; then
                [[ -n "${_SETUP_ENV_WANT[$n]+x}" ]] || order+=("$n")
                _SETUP_ENV_WANT[$n]="$v"
            fi
        fi
    done
    if (( ${#order[@]} == 0 )); then
        printf '  %s is not changed.\n' "$f"
    else
        # the lines that set another variable stay as they are
        if [[ -f "$f" && -r "$f" ]]; then
            while IFS= read -r l; do
                if [[ "$l" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)= && -n "${_SETUP_ENV_WANT[${BASH_REMATCH[2]}]+x}" ]]; then continue; fi
                lines+=("$l")
            done < "$f"
        else
            lines+=("# restic's environment (pbo init): KEY=VALUE lines pbo gives to restic only, 0600")
        fi
        for n in "${order[@]}"; do _cfg_qval "${_SETUP_ENV_WANT[$n]}"; lines+=("$n=$_CFG_Q"); done
        _setup_write_file "$f" 600 _setup_envfile_check < <(printf '%s\n' "${lines[@]}") || { _SETUP_ENV_WANT=(); return 1; }
        printf '  %swritten: %s (0600): %s%s\n' "$C_G" "$f" "${order[*]}" "$C_0"
        _setup_plan_pending "RESTIC_ENV_FILE $f is written only when init runs"
    fi
    _SETUP_ENV_WANT=()
    _setup_set RESTIC_ENV_FILE "$f"
}

# _setup_envfile_check TEMP: pbo's reader of RESTIC_ENV_FILE (lib/restic.sh)
# takes TEMP and reads each value the wizard was given back as given. Names
# what is wrong, never a value.
_setup_envfile_check() {
    local RESTIC_ENV_FILE="$1" n
    _restic_env_read >/dev/null 2>&1
    if (( ${#RENV_ERRORS[@]} )); then printf 'pbo would refuse the file: %s' "${RENV_ERRORS[0]}"; return 1; fi
    for n in "${!_SETUP_ENV_WANT[@]}"; do
        [[ "${_RENV_VAL[$n]-}" == "${_SETUP_ENV_WANT[$n]}" ]] || { printf '%s would not read back as given' "$n"; return 1; }
    done
    return 0
}

# --- the other steps ---

# _setup_repo_targets: the repos `pbo init` creates or opens, "tier<TAB>repo"
# per line (the cache repo with LOCAL_REPO, the offsite one when it is on).
_setup_repo_targets() {
    [[ "${LOCAL_REPO:-true}" != true || -z "${RESTIC_CACHE_REPO:-}" ]] || printf 'cache\t%s\n' "$RESTIC_CACHE_REPO"
    [[ "${OFFSITE_ENABLED:-true}" != true || -z "${RESTIC_OFFSITE_REPO:-}" ]] || printf 'offsite\t%s\n' "$RESTIC_OFFSITE_REPO"
    return 0
}

# _setup_probe_all MODE [VALUE] → SETUP_PROBE: what the targets hold, from a
# read-only probe of each repo (_restic_probe, lib/restic.sh). MODE: none (no
# key: is a repo there?), file VALUE (a password file), key VALUE (a key, held
# in no file). SETUP_PROBE is wrongkey (the key does not open a repo there:
# SETUP_PROBE_BAD names it), exists (a repo is there; with a key: each one
# opens with it), unknown (a target cannot be checked: SETUP_PROBE_MSG), or
# absent (no repo anywhere). A plan whose target step only plans a file the
# new offsite target needs (INIT_PLAN_PENDING, _setup_plan_pending) leaves
# that target out, and lists once that init probes it when it runs: there
# the DR key step stops if a repo there needs a key it was not given.
_setup_probe_all() {
    local mode="$1" val="${2:-}" tier repo any=0 unk='' bad='' what
    SETUP_PROBE=absent SETUP_PROBE_MSG='' SETUP_PROBE_BAD=''
    if ! declare -F _restic_probe >/dev/null; then SETUP_PROBE=unknown SETUP_PROBE_MSG='no probe loaded'; return 0; fi
    while IFS=$'\t' read -r tier repo; do
        [[ -n "$repo" ]] || continue
        if [[ "$tier" == offsite && -n "${INIT_PLAN_PENDING:-}" ]] && _init_planning; then
            printf '  %s repo %s: not probed in the plan (%s)\n' "$tier" "$(_mask_url "$repo")" "$INIT_PLAN_PENDING"
            if (( ! ${INIT_PLAN_PENDING_SAID:-0} )); then
                INIT_PLAN_PENDING_SAID=1
                _init_row skip "the offsite repo $(_mask_url "$repo"): not probed in the plan ($INIT_PLAN_PENDING); init probes it when it runs, before it writes a DR key, and stops there if a repo there needs its own key"
            fi
            continue
        fi
        case "$mode" in
            file) _restic_probe "$repo" "$val" </dev/null ;;
            key)  _restic_probe "$repo" <(printf '%s\n' "$val") </dev/null ;;
            *)    _restic_probe "$repo" "" </dev/null ;;
        esac
        case "$RPROBE" in
            exists)   any=1; what='a repo is there'; [[ "$mode" == none ]] || what='a repo is there, the key opens it' ;;
            wrongkey) any=1; bad+="${bad:+, }the $tier repo $(_mask_url "$repo")"; what='a repo is there, the key does NOT open it' ;;
            absent)   what='no repo yet' ;;
            *)        unk+="${unk:+; }$tier: $RPROBE_MSG"; what="cannot tell ($RPROBE_MSG)" ;;
        esac
        printf '  %s repo %s: %s\n' "$tier" "$(_mask_url "$repo")" "$what"
    done < <(_setup_repo_targets)
    if [[ -n "$bad" ]]; then SETUP_PROBE=wrongkey SETUP_PROBE_BAD="$bad"
    elif (( any )); then SETUP_PROBE=exists
    elif [[ -n "$unk" ]]; then SETUP_PROBE=unknown SETUP_PROBE_MSG="$unk"
    fi
    return 0
}

# _setup_key_from_file FILE: the DR key FILE holds: the value of its
# RESTIC_PASSWORD= line (an export of the menu), else the whole file (a
# password file, as restic reads one).
_setup_key_from_file() {
    local l
    # || [[ -n $l ]]: an edited export may lack its final newline, and read
    # fails on that last line although it filled l
    while IFS= read -r l || [[ -n "$l" ]]; do
        l="${l#"${l%%[![:space:]]*}"}"
        if [[ "$l" == RESTIC_PASSWORD=* ]]; then printf '%s' "${l#RESTIC_PASSWORD=}"; return 0; fi
    done < "$1"
    cat -- "$1"
}

# _setup_drkey_existing: the key of the repo the target holds already: from a
# file (a password file or an export) or typed without echo. It is written to
# RESTIC_PASSWORD_FILE (0600) only once it opens every repo the target holds;
# a key that does not is refused and asked again, and nothing is written.
# When the target cannot be reached, the key is taken unchecked only when the
# operator picks that (init then checks it before it creates anything).
# _setup_drkey_existing unknown: called after the operator said a target that
# cannot be checked holds a repo; a key that cannot be checked then also
# offers the way back ("there is no repo there"), returning 3 with nothing
# written so the caller generates a key (3, not 2: a plan's question that
# needs an answer returns 2, _setup_noanswer, and must never lead to a new
# key). Without it (a repo was found) a new key is never offered: no new key
# opens that repo.
_setup_drkey_existing() {
    local pf="${RESTIC_PASSWORD_FILE:-}" src key how="${1:-}"
    printf '  %sGive the DR key that repo was made with (the export of the first host, or its password file).%s\n' "$C_D" "$C_0"
    while true; do
        _setup_ask src INIT_DR_KEY_FILE "File with the DR key (Enter: type the key instead)" "" _setup_chk_abs_opt || return 1
        if [[ -n "$src" && ( "$_A_SRC" == answers* || "$_A_SRC" == flag* ) ]] && declare -F _init_secret_of >/dev/null \
           && _init_secret_of INIT_DR_KEY_FILE; then
            # the file of the answers: read once when they were loaded, its
            # path never opened again (lib/init.sh _init_secret_read)
            key="$_ISV"
        elif [[ -n "$src" ]]; then
            if [[ ! -f "$src" || ! -r "$src" ]]; then
                _setup_interactive || { _setup_noanswer INIT_DR_KEY_FILE "File with the DR key" "$src is not a readable file"; return; }
                printf '  %s%s is not a readable file: try again%s\n' "$C_Y" "$src" "$C_0"; continue
            fi
            key="$(_setup_key_from_file "$src")"
        else
            _setup_askpw INIT_DR_KEY "The DR key (the repo password; not shown)"; key="$_A"
        fi
        if [[ -z "$key" ]]; then
            _setup_interactive || { _setup_noanswer INIT_DR_KEY "The DR key" "a repo exists there, and only its own DR key opens it: give it with --password-file FILE or --dr-key-stdin"; return; }
            printf '  %san empty key: try again%s\n' "$C_Y" "$C_0"; continue
        fi
        _setup_probe_all key "$key"
        case "$SETUP_PROBE" in
            exists|absent) break ;;
            wrongkey)
                _setup_interactive || { _setup_noanswer INIT_DR_KEY "The DR key" "the key given does not open $SETUP_PROBE_BAD"; return; }
                printf '  %sThat key does not open %s: not written, try again.%s\n' "$C_Y" "$SETUP_PROBE_BAD" "$C_0" ;;
            *)
                if [[ "$how" != unknown ]] || ! _setup_interactive; then
                    if _setup_yn INIT_DR_KEY_UNCHECKED "The key cannot be checked now ($SETUP_PROBE_MSG). Use it unchecked (pbo init checks it before it creates anything)?" n; then break; fi
                    _setup_interactive || { _setup_noanswer INIT_DR_KEY_UNCHECKED "Use the key unchecked" "the key cannot be checked now ($SETUP_PROBE_MSG)"; return; }
                    continue
                fi
                printf '  %sThe key cannot be checked now (%s).%s\n' "$C_Y" "$SETUP_PROBE_MSG" "$C_0"
                _setup_pick INIT_DR_KEY_UNKNOWN "What now" 1 "another|give another key" "unchecked|use this key unchecked (pbo init checks it before it creates anything)" \
                    "new|there is no repo there: make a new key instead" || _PI=1
                case "$_PI" in
                    2) break ;;
                    3) return 3 ;;
                esac ;;
        esac
    done
    _setup_drkey_write "$pf" "$key" "the DR key given, which opens the repo there"
}

# _setup_drkey_write FILE KEY WHAT [COMMAND]: the DR key written to FILE
# (0600), the effect function of the DR key step: in a plan the row (WHAT,
# COMMAND) and the key the plan's probes use (INIT_PLAN_KEY), nothing written.
_setup_drkey_write() {
    if _init_planning; then
        INIT_PLAN_KEY="$2"
        _init_row create "$1 (0600): $3" "${4:-}"
        return 0
    fi
    _setup_write_file "$1" 600 < <(printf '%s\n' "$2") || return 1
    printf '  %swritten: %s (0600)%s\n' "$C_G" "$1" "$C_0"
}

# _setup_drkey_step: the repo password (DR key). The targets are probed first
# (read only): a repo that is there already has a key, and only that key opens
# it, so a new one is never offered for it (the second node of a cluster, a
# host restoring after a loss); the guide asks for that key and checks it.
# A new target: generating one is the default (not when the answers give a
# key: --password-file, --dr-key-stdin). A probe that cannot tell (the target
# unreachable) asks whether a repo is there, yes by default; a key that cannot
# be checked there either can still be dropped for a new one (the operator
# says there is no repo after all). An existing key file is never replaced
# (the repos it opens would be lost without it; menu → Rotate DR key changes
# it); init stops (78) when it does not open a repo the target holds.
_setup_drkey_step() {
    printf '\n%s— DR key (repo password) —%s\n' "$C_B" "$C_0"
    local pass='' pf="${RESTIC_PASSWORD_FILE:-}" gdef=y
    if [[ -s "$pf" ]]; then
        _setup_probe_all file "$pf"
        if [[ "$SETUP_PROBE" == wrongkey ]]; then
            _setup_stop_why "the DR key in $pf does not open $SETUP_PROBE_BAD: only the key it was made with does. Put that key in $pf, or choose the target this key belongs to; nothing was changed"
            printf '  %sThe DR key in %s does not open %s: only the key it was made with does. Put that key in %s, or choose the target this key belongs to; nothing was changed.%s\n' \
                "$C_R" "$pf" "$SETUP_PROBE_BAD" "$pf" "$C_0"
            return "${EX_CONFIG:-78}"
        fi
        printf '  %sKeeping the existing DR key in %s%s (to change it: menu → Rotate DR key).\n' "$C_G" "$pf" "$C_0"
        _init_note keep "the DR key in $pf$( [[ "$SETUP_PROBE" == exists ]] && printf ' (it opens the repo there)')"
        return 0
    fi
    _setup_probe_all none
    case "$SETUP_PROBE" in
        exists)
            printf '  %sA repo exists there already: it has its DR key, and no new key can open it.%s\n' "$C_Y" "$C_0"
            _setup_drkey_existing; return ;;
        unknown)
            printf '  %sWhether a repo exists there cannot be told now (%s).%s\n' "$C_Y" "$SETUP_PROBE_MSG" "$C_0"
            if _setup_yn INIT_REPO_EXISTS "Does the target hold a repo already (made by another node, or an earlier install)?" y; then
                # 3: the operator took that back (no repo there): a new key
                # below; anything else (2: a plan's question without an
                # answer) ends the step here
                local rc=0
                _setup_drkey_existing unknown || rc=$?
                (( rc == 3 )) || return "$rc"
            fi ;;
    esac
    _setup_given INIT_DR_KEY_FILE INIT_DR_KEY && gdef=n
    if _setup_yn INIT_DR_KEY_GENERATE "Generate a random repo password (recommended)?" "$gdef"; then
        # (a plan's stand-in key: the plan never shows or keeps a real one)
        if _init_planning; then pass="pbo-plan-new-key-$$"
        else
            pass="$(openssl rand -base64 30 2>/dev/null || head -c22 /dev/urandom | base64)"
            printf '  Generated: export it afterwards (the export step below, pbo key export --to FILE, or menu → Export DR key) and store it safely.\n'
        fi
        _setup_drkey_write "$pf" "$pass" "a new random DR key" "openssl rand -base64 30"
        return
    else
        while true; do
            _setup_askpw INIT_DR_KEY "Enter the restic repo password (this IS your DR key)"; pass="$_A"
            [[ -z "$pass" ]] || break
            _setup_interactive || { _setup_noanswer INIT_DR_KEY "the DR key" "no key given: --password-file FILE or --dr-key-stdin (or INIT_DR_KEY_GENERATE=y)"; return; }
            printf '  %san empty password: try again%s\n' "$C_Y" "$C_0"
        done
        _setup_drkey_write "$pf" "$pass" "the DR key given"
    fi
}

_setup_mode_step() {
    printf '\n%s— Backup mode —%s\n' "$C_B" "$C_0"
    local mode
    _setup_ask_key mode BACKUP_MODE "Back up all guests one by one (stream) or all at once (batch)" || return 1
    _setup_set BACKUP_MODE "$mode"
}

# _setup_retention_step: the KEEP_* keys of the tiers in use, each checked
# against the schema and asked again until valid. "Change it?" is yes by
# default when the answers give a KEEP_* key.
_setup_retention_step() {
    printf '\n%s— Retention —%s (what prune keeps, per guest)\n' "$C_B" "$C_0"
    local k v def=n
    local -a ops=() keys=()
    [[ "${LOCAL_REPO:-true}" == true ]] && printf '  local cache repo: the last %s\n' "${KEEP_LOCAL:-}"
    [[ "${OFFSITE_ENABLED:-true}" == true ]] && printf '  offsite: %s daily, %s weekly, %s monthly, %s yearly\n' \
        "${KEEP_OFFSITE_DAILY:-}" "${KEEP_OFFSITE_WEEKLY:-}" "${KEEP_OFFSITE_MONTHLY:-}" "${KEEP_OFFSITE_YEARLY:-}"
    _setup_given KEEP_LOCAL KEEP_OFFSITE_DAILY KEEP_OFFSITE_WEEKLY KEEP_OFFSITE_MONTHLY KEEP_OFFSITE_YEARLY && def=y
    _setup_yn INIT_RETENTION "Change it?" "$def" || return 0
    [[ "${LOCAL_REPO:-true}" == true ]] && keys+=(KEEP_LOCAL)
    [[ "${OFFSITE_ENABLED:-true}" == true ]] && keys+=(KEEP_OFFSITE_DAILY KEEP_OFFSITE_WEEKLY KEEP_OFFSITE_MONTHLY KEEP_OFFSITE_YEARLY)
    for k in "${keys[@]}"; do
        case "$k" in
            KEEP_LOCAL) _setup_ask_key v "$k" "Local cache: keep the last N" ;;
            KEEP_OFFSITE_DAILY) _setup_ask_key v "$k" "Offsite: keep N daily" ;;
            KEEP_OFFSITE_WEEKLY) _setup_ask_key v "$k" "Offsite: keep N weekly" ;;
            KEEP_OFFSITE_MONTHLY) _setup_ask_key v "$k" "Offsite: keep N monthly" ;;
            KEEP_OFFSITE_YEARLY) _setup_ask_key v "$k" "Offsite: keep N yearly (0: none)" ;;
        esac || return 1
        ops+=("$k" "$v")
    done
    _setup_set "${ops[@]}"
}

# _setup_ntfy_step: ntfy. A configured server is shown (masked) and kept,
# changed or turned off; nothing is written when the operator keeps it. The
# server and the topic are secrets (on a public server the topic is the
# password): read without echo, never shown, and never an answer of a file
# or a flag. So the answers path keeps ntfy or turns it off (INIT_NTFY=off),
# and sets NOTIFY_LEVEL; a server is set up on a terminal, or in
# NTFY_CREDS_FILE (0600), which pbo reads as well.
_setup_ntfy_step() {
    printf '\n%s— Notifications —%s\n' "$C_B" "$C_0"
    local url topic lvl
    lvl="$(_notify_level)"
    if [[ -n "${NTFY_URL:-}" ]]; then
        printf '  ntfy: %s, topic %s, notify on: %s\n' "$(_mask_url "$NTFY_URL")" \
            "$( [[ -n "${NTFY_TOPIC:-}" ]] && printf '<set>' || printf '<none>')" "$lvl"
        _setup_pick INIT_NTFY "ntfy" 1 "keep|keep it" "on|change it" "off|turn ntfy off" || _PI=1
        case "$((10#$_PI))" in
            1) _setup_ntfy_level "$lvl"; return ;;
            3) _setup_change unset NTFY_URL unset NTFY_TOPIC || return; printf '  ntfy off.\n'; return 0 ;;
        esac
    else
        [[ ! -f "${NTFY_CREDS_FILE:-}" ]] || printf '  (pbo reads ntfy settings from %s too.)\n' "$NTFY_CREDS_FILE"
        if ! _setup_yn INIT_NTFY=on "Enable ntfy notifications (an alert on failure)?" n; then
            printf '  ntfy stays off.\n'; _setup_ntfy_level "$lvl"; return
        fi
    fi
    if ! _setup_interactive; then
        _setup_noanswer INIT_NTFY "ntfy" "the ntfy server and topic are secrets, which no answer carries: set ntfy up on a terminal (pbo init), or put NTFY_URL and NTFY_TOPIC in NTFY_CREDS_FILE (0600)"
        return
    fi
    _setup_ask_keep url NTFY_URL "ntfy server (https://<server>)" "${NTFY_URL:-}" _setup_chk_ntfy_url || return 1
    _setup_ask_keep topic NTFY_TOPIC "ntfy topic" "${NTFY_TOPIC:-}" _setup_chk_set || return 1
    _setup_ask_key lvl NOTIFY_LEVEL "Notify on: fail, warn (and warnings) or all (and every success)" "$lvl" || return 1
    _setup_set NTFY_URL "$url" NTFY_TOPIC "$topic" NOTIFY_LEVEL "$lvl" || return
    printf '  ntfy on (a server that needs a token: NTFY_TOKEN, or NTFY_CREDS_FILE).\n'
}
# _setup_ntfy_level LEVEL: NOTIFY_LEVEL from the answers, when they give one
# (ntfy kept or off: it also says what Proxmox notifications pbo sends)
_setup_ntfy_level() {
    _setup_given NOTIFY_LEVEL || return 0
    local lvl
    _setup_ask_key lvl NOTIFY_LEVEL "Notify on: fail, warn (and warnings) or all (and every success)" "$1" || return 1
    _setup_set NOTIFY_LEVEL "$lvl"
}

# _setup_guests_step: BACKUP_ORDER (the answer BACKUP_ORDER=auto, or a list).
_setup_guests_step() {
    printf '\n%s— Guests —%s (this node backs up its own guests into the shared repo)\n' "$C_B" "$C_0"
    local ln ao=y; ln="$(_local_node 2>/dev/null)"
    printf '  Discovered on %s:\n' "${ln:-this node}"
    _menu_guests_tsv | awk -F'\t' -v n="$ln" 'n=="" || $4==n {printf "    %-6s %-22s %-4s %s\n",$1,$2,$3,$5}'
    # the integration step comes later; with the storage plugin here a PVE
    # backup job may take the guests, and this list still shapes that job
    if [[ -f "$(_integ_plugin_path)" ]]; then
        printf '  %sWith the Proxmox integration (asked below) a PVE backup job can own guests: in integrated mode the\n' "$C_D"
        printf '  job chooses them all, and this list only shapes the job init prints and the guest a first backup offers.%s\n' "$C_0"
    fi
    [[ "${BACKUP_ORDER:-auto}" == auto ]] || ao=n
    if _setup_yn BACKUP_ORDER=auto "Back up ALL of this node's guests automatically (BACKUP_ORDER=auto)?" "$ao"; then
        _setup_set BACKUP_ORDER auto || return
        printf '  %sBACKUP_ORDER=auto%s (new guests are picked up automatically).\n' "$C_G" "$C_0"
    else
        _SETUP_K=BACKUP_ORDER
        local order
        _setup_ask order BACKUP_ORDER "Explicit vmid list (comma-separated, critical first)" "$( [[ "${BACKUP_ORDER:-auto}" == auto ]] || printf '%s' "$BACKUP_ORDER")" _setup_chk_key_set || return 1
        _setup_set BACKUP_ORDER "$order" || return
        printf '  BACKUP_ORDER=%s\n' "$order"
    fi
}

# _setup_schedule_step: the timer schedules (SCHEDULE_*, systemd calendar
# expressions checked by the schema and asked again until valid; the writer's
# apply-schedule hook writes the drop-ins). "Change when the timers run?" is
# yes by default when the answers give a SCHEDULE_* key. Which timers run is
# init's timers step (lib/init.sh, `pbo timers enable`).
_setup_schedule_step() {
    printf '\n%s— Schedule —%s\n' "$C_B" "$C_0"
    local k v mode def=n
    local -a ops=()
    mode="$(_integration_mode 2>/dev/null)"
    printf '  nightly backup %s · prune %s · verify %s · restore test %s\n' \
        "${SCHEDULE_BACKUP:-}" "${SCHEDULE_PRUNE:-}" "${SCHEDULE_VERIFY:-}" "${SCHEDULE_TEST_RESTORE:-}"
    _setup_given SCHEDULE_BACKUP SCHEDULE_PRUNE SCHEDULE_VERIFY SCHEDULE_TEST_RESTORE && def=y
    if _setup_yn INIT_SCHEDULE "Change when the timers run (systemd calendar expressions, man systemd.time)?" "$def"; then
        for k in SCHEDULE_BACKUP SCHEDULE_PRUNE SCHEDULE_VERIFY SCHEDULE_TEST_RESTORE; do
            _setup_ask_key v "$k" "  $k" || return 1
            ops+=("$k" "$v")
        done
        _setup_set "${ops[@]}" || return
    fi
    if [[ "$mode" == integrated ]]; then
        printf '  %sIntegrated mode: PVE backup jobs back up the guests. pbo.timer backs up nothing itself;\n  it runs the only scheduled sweep of spool leftovers (ingest --pending) and refreshes the catalogue, so it stays on.%s\n' "$C_D" "$C_0"
    elif [[ "$mode" == both ]]; then
        printf '  %sBoth: pbo.timer backs up the guests no PVE backup job to pbo selects.%s\n' "$C_D" "$C_0"
    fi
    return 0
}

# _setup_doctor_step: `pbo doctor --fix` (the permission table applied: the
# config, the DR key, the cache, the credentials files) and its report; its
# exit status (69: doctor found a problem).
_setup_doctor_step() {
    printf '\n%s— Health check (pbo doctor --fix) —%s\n' "$C_B" "$C_0"
    local -a fp=()
    if (( SETUP_FIX_PARENTS )); then fp=(--fix-parents)
    elif (( SETUP_PARENTS_HINT )) && _setup_yn INIT_CACHE_FIX_PARENTS "Let doctor add the traverse-only ACL entries the cache step named (--fix-parents)?" y; then fp=(--fix-parents); fi
    _setup_effect run "the health check, the permission table applied" "pbo doctor --fix${fp[*]:+ ${fp[*]}}" \
        _setup_pbo_run doctor --fix "${fp[@]+"${fp[@]}"}" </dev/null
}

# _setup_fail RC WHAT: a step that failed but let init go on: named in the
# closing text, and init's exit status is the first such RC.
_setup_fail() {
    (( SETUP_RC != 0 )) || SETUP_RC="$1"
    SETUP_FAILS+=("$2")
}

# _setup_stopped STEP: what a stop in STEP leaves (each step wrote its own
# changes, nothing after it ran).
_setup_stopped() {
    printf '\n  %sinit stopped in the %s step: what the steps before it set is written, nothing after it changed. Run pbo init again to go on.%s\n' "$C_R" "$1" "$C_0"
}

# _setup_integration_step: init's Proxmox integration step (ADR 0007), in the
# mode standalone | both | integrated. It is offered when the storage plugin
# is installed; without it the step says how to install it on this layout
# (_integ_install_hint) and standalone stays (a host on both or integrated
# whose plugin is gone is still offered the way back). The default: on a
# first setup both when the plugin is there, else the mode in use. both and
# integrated go in two sub-steps through `pbo integrate`: prepare (its dry run
# shown, then `pbo integrate prepare <mode> [--catalog-only] --yes` on a yes),
# then register: the storage added now (`pbo integrate register`: pvesm add)
# or in the GUI (`--gui`: what to enter there); register prints the PVE backup
# job to create. A node prepared and registered for that mode already is left
# as it is, and no command runs. standalone from another mode: `pbo integrate
# disable` after its dry run and a yes (no by default). Returns non-zero
# (SETUP_INTEG_FAIL says which sub-step) when a sub-step failed, or the plugin
# is missing for the mode chosen; a no is no failure.
_setup_integration_step() {
    local rerun="${1:-0}"
    printf '\n%s— Proxmox integration —%s\n' "$C_B" "$C_0"
    printf '%sstandalone: pbo.timer backs up every guest (as before).\n' "$C_D"
    printf 'both:       a PVE backup job (Datacenter -> Backup) to the pbo storage owns the guests it selects, pbo.timer backs up the rest.\n'
    printf 'integrated: only PVE backup jobs back up guests; pbo still prunes, verifies and tests restores.%s\n' "$C_0"
    local cur want def=1 m rc plugin=1 co=0 codef=n sid stok=0 present=0 pdef=y rdef=1 sj
    local -a cof=() gui=()
    SETUP_INTEG_FAIL=''
    cur="$(_integration_mode)"
    [[ -f "$(_integ_plugin_path)" ]] || plugin=0
    if (( ! plugin )) && [[ "$cur" == standalone ]]; then
        echo "  The pbo storage plugin is not installed ($(_integ_plugin_path)): standalone, pbo.timer backs up every guest."
        echo "  For the Proxmox integration install it ($(_integ_install_hint both)), then run pbo init again."
        _init_note skip "standalone: the storage plugin is not installed ($(_integ_install_hint both))"
        return 0
    fi
    want="$cur"
    (( rerun )) || [[ "$cur" != standalone ]] || want=both
    case "$want" in both) def=2 ;; integrated) def=3 ;; esac
    if ! _setup_pick INIT_INTEGRATION "Mode" "$def" "standalone|standalone$([[ $cur == standalone ]] && echo ' (current)')" \
            "both|both$([[ $cur == both ]] && echo ' (current)')" "integrated|integrated$([[ $cur == integrated ]] && echo ' (current)')"; then
        _setup_interactive || { _setup_noanswer INIT_INTEGRATION "Mode" "'$_A' is no mode (standalone, both, integrated)"; return; }
        echo "  ${C_Y}No such choice, keeping $cur.${C_0}"; return 0
    fi
    case "$((10#$_PI))" in 1) m=standalone ;; 2) m=both ;; *) m=integrated ;; esac
    if [[ "$m" == standalone ]]; then
        if [[ "$cur" == standalone ]]; then
            echo "  Standalone: pbo.timer backs up every guest."
            _init_note keep "standalone"
            return 0
        fi
        _setup_pbo --dry-run integrate disable
        if _setup_yn INIT_DISABLE "Turn the Proxmox integration off (as shown above)?" n; then
            _setup_pbo integrate disable --yes; rc=$?
            if (( rc == 0 )); then PBO_INTEGRATION=standalone; echo "  ${C_G}Standalone.${C_0}"
            else
                echo "  ${C_Y}'pbo integrate disable' did not finish, still $cur (see above).${C_0}"
                SETUP_INTEG_FAIL="'pbo integrate disable' did not finish, still $cur"; return "$rc"
            fi
        else
            echo "  Still $cur."
        fi
        return 0
    fi
    if (( ! plugin )); then
        echo "  ${C_Y}The pbo storage plugin is not installed ($(_integ_plugin_path)), staying $cur.${C_0}"
        echo "  Install it, then run 'pbo init' again:"
        echo "    $(_integ_install_hint "$m")"
        SETUP_INTEG_FAIL="the storage plugin is not installed, still $cur"
        return "${EX_UNAVAILABLE:-69}"
    fi
    # what is in place: this node's readiness stamp and the storage in storage.cfg
    sid="$(_pve_storage_id)"
    sj="$(_integ_storage_json "$sid" 2>/dev/null)"
    [[ "$(jq -r '.present and .type == "pbo"' <<<"$sj" 2>/dev/null)" == true ]] && present=1
    if [[ "$m" == both ]]; then
        # a storage without a path is catalogue only (`enable both --catalog-only`)
        if (( present )) && [[ "$(jq -r '(.path // "") == ""' <<<"$sj")" == true ]]; then codef=y
        elif _integ_stamp_read "$(_integ_stamp_file "$sid")" && [[ "${_IST[catalog_only]:-}" == true ]]; then codef=y; fi
        _setup_yn INIT_CATALOG_ONLY "Catalogue only (browse and restore pbo's snapshots in the GUI; no PVE backup job writes to it)?" "$codef" && co=1
    fi
    (( co )) && cof=(--catalog-only)
    # vzdump.conf runs a hook of its own: pbo's hook line would replace it.
    # prepare refuses that unless it is moved into the chain (VZDUMP_CHAIN_HOOK,
    # run by pbo's hook in every phase): a question, no by default
    local foreign; foreign="$(jq -r '.foreign_script // empty' <<<"$(_integ_hook_json 2>/dev/null)" 2>/dev/null)" || foreign=''
    if (( ! co )) && [[ -n "$foreign" ]]; then
        echo "  ${VZDUMP_CONF:-/etc/vzdump.conf} runs its own hook script ($foreign). vzdump runs only one, and the integration needs pbo's."
        echo "  pbo can run it as the next link of its hook, in every phase of every backup (VZDUMP_CHAIN_HOOK=$foreign)."
        _setup_yn INIT_CHAIN_HOOK "Move $foreign into the chain (pbo integrate prepare --chain-hook)?" n && cof+=(--chain-hook)
    fi
    if _integ_stamp_check "$sid" && [[ "${_IST[mode]:-}" == "$m" && "${_IST[catalog_only]:-}" == "$( (( co )) && echo true || echo false)" ]]; then stok=1; fi
    if (( stok && present )) && [[ "$cur" == "$m" ]]; then
        echo "  $m: this node is prepared and the storage '$sid' is in storage.cfg; nothing to change."
        _init_note keep "$m: this node is prepared, the storage '$sid' is in storage.cfg"
        return 0
    fi
    # a re-run that keeps the mode in use changes nothing unless asked
    if (( rerun )) && [[ "$cur" == "$m" ]]; then pdef=n rdef=2; fi
    if (( stok )); then
        echo "  Sub-step 1 of 2, prepare: this node is prepared for the storage '$sid' ($m) already."
    else
        echo "  Sub-step 1 of 2, prepare (dry run, nothing changed yet):"
        _setup_pbo --dry-run integrate prepare "$m" "${cof[@]+"${cof[@]}"}"
        if ! _setup_yn INIT_PREPARE "Prepare this node as shown (the catalogue, the spool, the vzdump hook line, pbo-catalog.timer, the readiness stamp)?" "$pdef"; then
            echo "  Not prepared: still $cur."; return 0
        fi
        _setup_pbo integrate prepare "$m" "${cof[@]+"${cof[@]}"}" --yes; rc=$?
        if (( rc )); then
            echo "  ${C_Y}Sub-step prepare: 'pbo integrate prepare $m' did not finish, still $cur (see above); the storage is not added.${C_0}"
            SETUP_INTEG_FAIL="sub-step prepare: 'pbo integrate prepare $m' did not finish (exit $rc), still $cur"; return "$rc"
        fi
    fi
    echo "  Sub-step 2 of 2, register: the storage '$sid' in Proxmox VE."
    if ! _setup_pick INIT_REGISTER "Add the storage now, or in the GUI" "$rdef" "now|now: pbo integrate register (pvesm add)" \
            "gui|in the GUI (Datacenter -> Storage -> Add -> pbo): pbo integrate register --gui prints what to enter"; then
        _setup_interactive || { _setup_noanswer INIT_REGISTER "Add the storage" "'$_A' is no choice (now, gui)"; return; }
        echo "  ${C_Y}No such choice: the storage is not added (pbo integrate register).${C_0}"; return 0
    fi
    [[ "$_PI" == 2 ]] && gui=(--gui)
    _setup_pbo integrate register "${gui[@]+"${gui[@]}"}" --yes; rc=$?
    if (( rc )); then
        echo "  ${C_Y}Sub-step register: 'pbo integrate register${gui[*]:+ ${gui[*]}}' did not finish, still $cur (see above).${C_0}"
        SETUP_INTEG_FAIL="sub-step register: 'pbo integrate register${gui[*]:+ ${gui[*]}}' did not finish (exit $rc), still $cur"; return "$rc"
    fi
    PBO_INTEGRATION="$m"
    echo "  ${C_G}Proxmox integration: $m.${C_0} Create the backup job shown above (Datacenter -> Backup, storage '$sid', compression none)."
    return 0
}
