# shellcheck shell=bash
# lib/complete.sh: `pbo _complete`, the bash completion of pbo. Hidden and
# stateless, as Proxmox's own commands do it:
#
#   complete -o default -C '/usr/sbin/pbo _complete' pbo
#
# bash runs it with the command's name, the word being completed and the word
# before it, the line in COMP_LINE and the cursor in COMP_POINT; it prints one
# candidate per line. It reads no config, writes nothing, starts no restic and
# needs no privilege (main() runs it before anything else). Where the words
# come from:
#   - commands, subcommands and their flags: pbo's own help text (usage()),
#     the one list of what pbo takes;
#   - config keys and their values: the schema (bool, enum);
#   - timer names: the timer catalogue (lib/timers.sh, TIMER_NAMES);
#   - vmids: the guest config directories of this node (PBO_PVE_LXC_DIR,
#     PBO_PVE_QEMU_DIR); storage ids: storage.cfg (PVE_STORAGE_CFG);
#   - snapshot times and archives: the catalogue (PBO_CATALOG), which exists
#     with the Proxmox integration; job ids: STATE_DIR/runs.
# The paths are the schema's defaults (or the environment, as the test hooks
# set them): a host whose config moves them loses that part of the
# completion, nothing else. What cannot be read gives no candidate, and -o default then offers
# file names (the flags that take a file).

# _cmp_usage_entries: the synopsis lines of usage()'s command list, one per
# line, without the description
_cmp_usage_entries() {
    usage | awk '
        /^Commands:/ { on = 1; next }
        on && /^[^ ]/ { on = 0 }
        on && /^  [a-z]/ { s = substr($0, 3); sub(/  .*/, "", s); print s }'
}

# _cmp_words CMD: the literal words that may follow CMD (its subcommands):
# the first word of each alternative of CMD's synopsis lines, [optional] ones
# included
_cmp_subs() {
    _cmp_usage_entries | awk -v c="$1" '
        $1 == c {
            line = substr($0, length(c) + 2); n = split(line, alt, /[[:space:]]+\|[[:space:]]+/)
            for (i = 1; i <= n; i++) {
                split(alt[i], w, /[[:space:]]+/); x = w[1]; gsub(/^\[|\]$/, "", x)
                if (x ~ /^[a-z][a-z-]*$/ && x != c) print x
            }
        }' | sort -u
}

# _cmp_flags CMD [SUB]: the --flags of CMD's synopsis lines (of SUB's, when
# CMD has subcommands and SUB is one)
_cmp_flags() {
    _cmp_usage_entries | awk -v c="$1" -v s="${2:-}" '
        $1 == c && (s == "" || $2 == s || $2 == "[" s "]" || index($0, "| " s " ")) {
            while (match($0, /--[a-z][a-z-]*/)) { print substr($0, RSTART, RLENGTH); $0 = substr($0, RSTART + RLENGTH) }
        }' | sort -u
}

_cmp_vmids() {
    local d f dirs=()
    _cs_value_r PBO_PVE_LXC_DIR; dirs+=("$_CS_R"); _cs_value_r PBO_PVE_QEMU_DIR; dirs+=("$_CS_R")
    for d in "${dirs[@]}"; do
        for f in "$d"/*.conf; do [[ -e "$f" ]] || continue; f="${f##*/}"; printf '%s\n' "${f%.conf}"; done
    done 2>/dev/null | sort -n -u
}
_cmp_storages() {
    _cs_value_r PVE_STORAGE_CFG
    sed -nE 's/^[a-z][a-z0-9_-]*:[[:space:]]+([A-Za-z0-9][A-Za-z0-9._-]*)[[:space:]]*$/\1/p' "$_CS_R" 2>/dev/null
}
# _cmp_times VMID: the snapshot times of VMID in the catalogue (newest first)
_cmp_times() {
    local c; _cs_value_r PBO_CATALOG; c="$_CS_R"
    [[ -r "$c" ]] || return 0
    jq -r --arg v "$1" '.entries[]? | select((.vmid | tostring) == $v) | .ts // empty' "$c" 2>/dev/null | sort -r -u
}
_cmp_archives() {
    local c; _cs_value_r PBO_CATALOG; c="$_CS_R"
    [[ -r "$c" ]] || return 0
    jq -r '.entries[]? | .volname // empty | sub("^backup/"; "")' "$c" 2>/dev/null | sort -u
}
_cmp_jobs() {
    local d j; _cs_value_r STATE_DIR; d="$_CS_R/runs"
    for j in "$d"/*; do [[ -d "$j" && "${j##*/}" =~ ^[0-9]+$ ]] && printf '%s\n' "${j##*/}"; done 2>/dev/null | sort -n -r
}
_cmp_keys() {
    _cs_load
    local k
    for k in "${CS_ORDER[@]}"; do _cs_flag "$k" internal >/dev/null && continue; printf '%s\n' "$k"; done
}
_cmp_values() {   # KEY: the values its type allows (bool, enum)
    _cs_load
    case "${CS_TYPE[$1]-}" in
        bool) printf '%s\n' true false ;;
        enum:*) _cs_enum_values "$1" | tr '|' '\n' ;;
    esac
}

_pbo_complete() {
    local cur="${2-}" prev="${3-}" line="${COMP_LINE-}" point="${COMP_POINT-}" x
    [[ "$point" =~ ^[0-9]+$ ]] && line="${line:0:point}"
    local -a w=() a=()
    read -r -a w <<<"$line"
    # the word being completed is not one of the words before it
    if [[ -n "$cur" && "${line: -1}" != [[:space:]] ]] && (( ${#w[@]} )); then unset 'w[${#w[@]}-1]'; fi
    # without the program and the global flags
    for x in "${w[@]:1}"; do
        case "$x" in --json|--dry-run|-h|--help|-V|--version) ;; *) a+=("$x") ;; esac
    done
    local -a c=()
    if (( ${#a[@]} == 0 )); then
        if [[ "$cur" == -* ]]; then c=(--json --dry-run --help --version)
        else mapfile -t c < <(_cmp_usage_entries | awk '$1 != "pbo" { print $1 }' | sort -u); fi
        compgen -W "${c[*]}" -- "$cur"; return 0
    fi
    local cmd="${a[0]}" sub='' subs
    subs="$(_cmp_subs "$cmd")"
    if [[ -n "$subs" && ${#a[@]} -ge 2 ]] && grep -qx -- "${a[1]}" <<<"$subs"; then sub="${a[1]}"; fi
    # the positional words after the command (and subcommand), flags left out
    local -a p=(); local i=1; [[ -n "$sub" ]] && i=2
    for x in "${a[@]:i}"; do [[ "$x" == -* ]] || p+=("$x"); done
    # a flag's value
    case "$prev" in
        --role) c=(host janitor) ;;
        --storage) mapfile -t c < <(_cmp_storages) ;;
        --skip|--stop) c=(on off) ;;
        --tier) c=(cache offsite) ;;
        --keep) c=(default) ;;
        --to|--answers|--password-file|--rest-pass-file|--env-file|--ssh-key|--file|--out|--from|--limit|--days|--path|--set) return 0 ;;
    esac
    if (( ${#c[@]} )); then compgen -W "${c[*]}" -- "$cur"; return 0; fi
    if [[ "$cur" == -* ]]; then
        mapfile -t c < <(_cmp_flags "$cmd" "$sub")
        compgen -W "${c[*]}" -- "$cur"; return 0
    fi
    # a subcommand
    if [[ -n "$subs" && -z "$sub" && ${#a[@]} -eq 1 ]]; then
        compgen -W "$(tr '\n' ' ' <<<"$subs")" -- "$cur"; return 0
    fi
    local n=${#p[@]}
    case "$cmd${sub:+ $sub}" in
        backup|preflight|test-restore|list|"policy get"|"policy set")
            (( n == 0 )) && mapfile -t c < <(_cmp_vmids) ;;
        restore|fetch)
            if (( n == 0 )); then mapfile -t c < <(_cmp_vmids); elif (( n == 1 )); then mapfile -t c < <(_cmp_times "${p[0]}"); fi ;;
        "config get"|"config unset") mapfile -t c < <(_cmp_keys) ;;
        "config set")
            if (( n % 2 == 0 )); then mapfile -t c < <(_cmp_keys); else mapfile -t c < <(_cmp_values "${p[n-1]}"); fi ;;
        # the timer names from the catalogue (lib/timers.sh), never a copy
        "timers enable") mapfile -t c < <(printf 'default\n'; cut -d'|' -f1 <<<"$TIMER_NAMES") ;;
        "timers disable") mapfile -t c < <(printf 'all\ndefault\n'; cut -d'|' -f1 <<<"$TIMER_NAMES") ;;
        "integrate prepare"|"integrate enable") (( n == 0 )) && c=(both integrated) ;;
        "job start") (( n == 0 )) && mapfile -t c < <(_cmp_usage_entries | awk '$1 != "pbo" && $1 !~ /^(job|menu|help)$/ { print $1 }' | sort -u) ;;
        "job show"|"job log"|"job cancel") (( n == 0 )) && mapfile -t c < <(_cmp_jobs) ;;
        "catalog materialize") (( n == 0 )) && mapfile -t c < <(_cmp_archives) ;;
    esac
    (( ${#c[@]} )) && compgen -W "${c[*]}" -- "$cur"
    return 0
}
