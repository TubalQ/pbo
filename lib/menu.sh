# shellcheck shell=bash
# lib/menu.sh: interactive prompt-CLI (rclone config style). Pure bash, zero
# dependencies, no alternate-screen → behaves identically over SSH/serial/tmux.
# Launched with `pbo menu`. This is the primary interactive interface.
#
# No business logic lives here; the menu shells out to `$PBO_BIN` (or reads
# --json). Config changes go through the config writer (_cfg_set,
# lib/config.sh). Setup is `pbo init`, whose steps are in lib/init_steps.sh.

PBO_BIN="${PBO_SELF_BIN:-${SELF_DIR}/pbo}"

# --- colors (off when not a tty) ---
if [[ -t 1 ]]; then
    C_B=$'\033[1m'; C_D=$'\033[2m'; C_G=$'\033[32m'; C_C=$'\033[36m'
    C_Y=$'\033[33m'; C_R=$'\033[31m'; C_0=$'\033[0m'
else
    C_B=""; C_D=""; C_G=""; C_C=""; C_Y=""; C_R=""; C_0=""
fi

_ask()   { local p="$1" d="${2:-}" a; read -r -p "$p${d:+ [$d]}: " a; printf '%s' "${a:-$d}"; }
_askpw() { local p="$1" a; read -r -s -p "$p: " a; echo >&2; printf '%s' "$a"; }
_pause() { read -r -p "${C_D}press Enter to continue${C_0} " _; }
_yn()    { local a; a="$(_ask "$1 (y/n)" "${2:-n}")"; [[ "$a" == [yYjJ]* ]]; }

# _pick_index <prompt> <default-num> <label...>: print a numbered list of labels,
# read a choice, echo ONLY the chosen 1-based index on stdout. Fails (non-zero, no
# output) on an empty/invalid/out-of-range answer so callers can abort. The list is
# printed to stderr so callers can capture the index with $(...) without swallowing it.
_pick_index() {
    local prompt="$1" def="$2"; shift 2
    local i=1 lbl
    for lbl in "$@"; do printf '    %s[%d]%s %s\n' "$C_B" "$i" "$C_0" "$lbl" >&2; ((i++)); done
    local n; n="$(_ask "$prompt" "$def")"
    [[ "$n" =~ ^[0-9]+$ ]] && (( n >= 1 && n <= $# )) && { printf '%s' "$n"; return 0; }
    return 1
}

# _ago <iso-time|epoch> <now-epoch>: coarse relative age, e.g. "5m ago", "8h ago".
_ago() {
    local t="$1" now="$2" s
    [[ "$t" =~ ^[0-9]+$ ]] && s="$t" || s="$(date -d "$t" +%s 2>/dev/null || echo 0)"
    local d=$(( now - s )); (( d < 0 )) && d=0
    (( d < 3600  )) && { printf '%dm ago' $(( d/60 ));   return; }
    (( d < 86400 )) && { printf '%dh ago' $(( d/3600 )); return; }
    printf '%dd ago' $(( d/86400 ))
}

# _hsize <bytes>: human-readable size, falls back to raw bytes without numfmt.
_hsize() { numfmt --to=iec --suffix=B "${1:-0}" 2>/dev/null || printf '%sB' "${1:-0}"; }

# Cluster guests as TSV: vmid \t name \t type \t node \t status
_menu_guests_tsv() {
    pvesh get /cluster/resources --type vm --output-format json 2>/dev/null \
        | jq -r 'sort_by(.vmid)[] | "\(.vmid)\t\(.name // "-")\t\(.type)\t\(.node)\t\(.status)"' 2>/dev/null
}
# The menu's rows are fields joined with a tab by hand, never jq's @tsv: @tsv
# escapes a backslash (and tab, newline) that `read -r` keeps, so a name such
# as db\prod would arrive with its backslash doubled. A field that may hold a
# tab or newline has them blanked first, so it cannot split the row; null is
# an empty field, as @tsv made it.
PBO_JQ_ROW='def row: map(if . == null then "" else tostring end) | join("\t");'
# _menu_archive_guests <list-json> → one line per guest in a `pbo --json list`:
# vmid, number of snapshots, newest modtime, and the name its newest snapshot
# records (last: may be empty), tab-separated. The newest is the youngest by
# age_seconds, which list computes from the time with its UTC offset: the
# modtime strings do not sort by time when the offset changed between
# snapshots (a timezone change, the end of DST). An age it could not compute
# sorts last; among those (and on equal ages) the larger modtime wins.
_menu_archive_guests() {
    jq -r "$PBO_JQ_ROW"' .archives | group_by(.vmid)[]
        | (sort_by(.modtime) | reverse | sort_by(.age_seconds // 1e18) | .[0]) as $n
        | [ .[0].vmid, length, $n.modtime, (($n.name // "") | tostring | gsub("[\t\n\r]"; " ")) ] | row' <<<"$1" 2>/dev/null
}
# _menu_guest_snapshots <list-json> <vmid> → the snapshots of one guest for the
# restore picker, tab-separated: ts, size, modtime, short id, the retention
# code ("-" for none: an empty field would let read shift the name into it),
# and the name the snapshot records (last: may be empty). Sorted by modtime,
# newest first.
_menu_guest_snapshots() {
    jq -r --arg v "$2" "$PBO_JQ_ROW"' .archives[] | select(.vmid==$v)
        | (.reasons // []) as $r
        | ( [ (if any($r[];test("daily"))   then "d" else empty end),
              (if any($r[];test("weekly"))  then "w" else empty end),
              (if any($r[];test("monthly")) then "m" else empty end),
              (if any($r[];test("yearly"))  then "y" else empty end),
              (if any($r[];test("last"))    then "L" else empty end) ] | join("") ) as $code
        | [ (.archive|capture("(?<t>[0-9]{4}_[0-9]{2}_[0-9]{2}-[0-9]{2}_[0-9]{2}_[0-9]{2})").t),
            .size_bytes, .modtime, .snapshot, ($code | if . == "" then "-" else . end),
            ((.name // "") | tostring | gsub("[\t\n\r]"; " ")) ] | row' <<<"$1" | sort -t $'\t' -rk3,3
}
# _menu_taken_as <snapshot name> <guest name> <vmid> → " · as <name>" when a
# guest's snapshot records another name than the one the picker shows (the
# guest was renamed since), else nothing. Not for a host backup.
_menu_taken_as() {
    [[ -n "$1" && "$1" != "$2" && "$3" != host-* ]] && printf ' · as %s' "$1"
    return 0
}
# _menu_guest_name <vmid> <names-tsv> <recorded name> → the name to show: the
# guest's current one (the resource view, <names-tsv> from _menu_guests_tsv),
# else the one its newest snapshot records (a guest that is gone, or a host
# restoring after a loss), else empty. A host backup is "host config".
_menu_guest_name() {
    local nm
    if [[ "$1" == host-* ]]; then printf 'host config'; return 0; fi
    nm="$(awk -F'\t' -v v="$1" '$1==v{print $2; exit}' <<<"$2")"
    [[ -n "$nm" && "$nm" != - ]] || nm="$3"
    printf '%s' "$nm"
}
# What BACKUP_ORDER selects (lib/cluster.sh _backup_set_all): `auto`, or an
# empty value, which means auto, is every guest of the node; anything else is
# the list of vmids it names. A guest tagged pbo-skip is left out either way.
# _menu_order_auto: BACKUP_ORDER is auto (or empty)
_menu_order_auto() { local o="${BACKUP_ORDER:-}"; o="${o//[[:space:]]/}"; [[ -z "$o" || "$o" == auto ]]; }
# _is_protected VMID: an explicit BACKUP_ORDER lists VMID
_is_protected() { local v="$1"; _menu_order_auto && return 1; [[ ",${BACKUP_ORDER//[[:space:]]/}," == *",$v,"* ]]; }
# _menu_order_list → the vmids of an explicit BACKUP_ORDER, one per line
_menu_order_list() { local x; _menu_order_auto && return 0; for x in ${BACKUP_ORDER//,/ }; do [[ -n "$x" ]] && printf '%s\n' "$x"; done; return 0; }
# _menu_guest_state VMID TAGS → listed, auto (BACKUP_ORDER=auto covers it),
# skip (tagged pbo-skip) or no. TAGS as /cluster/resources gives them
# (separated by ; , or blanks).
_menu_guest_state() {
    local t="${2//[,[:space:]]/;}"
    if [[ ";$t;" == *";pbo-skip;"* ]]; then printf skip
    elif _menu_order_auto; then printf auto
    elif _is_protected "$1"; then printf listed
    else printf no; fi
}
# _menu_guest_rows → vmid, name, type, node, status and tags of every guest of
# the cluster, tab-separated (the tags last: they may be empty)
_menu_guest_rows() {
    pvesh get /cluster/resources --type vm --output-format json 2>/dev/null \
        | jq -r "$PBO_JQ_ROW"' sort_by(.vmid)[] | [.vmid, (.name // "-"), .type, .node, .status, ((.tags // "") | gsub("[\t\n\r]"; " "))] | row' 2>/dev/null
}

# --- header ---
_menu_header() {
    clear 2>/dev/null || printf '\n'
    local repo="${RESTIC_OFFSITE_REPO:-none}" prot
    if _menu_order_auto; then prot='auto (every guest)'; else prot="$(_menu_order_list | wc -l)"; fi
    printf '%s┌─ %sPBO%s%s · Proxmox Backup Offsite ────────────────────────┐%s\n' "$C_C" "$C_B" "$C_0$C_C" "" "$C_0"
    printf '%s│%s engine %srestic%s · offsite %s%s%s · protected %s%s%s\n' \
        "$C_C" "$C_0" "$C_B" "$C_0" "$C_C" "$repo" "$C_0" "$C_B" "$prot" "$C_0"
    printf '%s└───────────────────────────────────────────────────────────┘%s\n' "$C_C" "$C_0"
}

# _menu_guest_add VMID: VMID into an explicit BACKUP_ORDER. With auto every
# guest of the node is backed up already, and a guest tagged pbo-skip stays
# out whatever the list says: nothing is written then. Says what happened;
# "protected" only after the writer wrote it.
_menu_guest_add() {
    local id="$1" tags state new
    tags="$(_menu_guest_rows | awk -F'\t' -v v="$id" '$1==v{print $6; exit}')"
    state="$(_menu_guest_state "$id" "$tags")"
    case "$state" in
        skip)   echo "  $id is tagged pbo-skip, which leaves it out of every backup: remove the tag in Proxmox. Nothing changed." ;;
        auto)   echo "  already protected: BACKUP_ORDER=auto backs up every guest of its node. Nothing changed." ;;
        listed) echo "  already protected." ;;
        *)      new="$(_menu_order_list | paste -sd,)"; new="${new:+$new,}$id"
                if _cfg_set BACKUP_ORDER "$new"; then echo "  ${C_G}protected: $id${C_0}"
                else echo "  ${C_R}not changed: BACKUP_ORDER could not be written (see above).${C_0}"; fi ;;
    esac
}

# _menu_guest_remove VMID: VMID out of BACKUP_ORDER. With auto the order
# becomes the list of this node's other guests, after a yes (a guest added
# later is then not backed up until it is listed; the pbo-skip tag leaves one
# guest out and keeps auto). The last guest of a list is never removed: an
# empty BACKUP_ORDER means auto, which backs up every guest.
_menu_guest_remove() {
    local id="$1" rest x
    if _menu_order_auto; then
        rest="$(_backup_set_all | grep -vx -- "$id" | paste -sd,)"
        if ! _backup_set_all | grep -qx -- "$id"; then
            echo "  $id is not a guest of this node: BACKUP_ORDER=auto backs up the guests of the node it runs on. Nothing changed."; return 0
        fi
        if [[ -z "$rest" ]]; then
            echo "  $id is the only guest of this node: an empty list means auto. Tag it pbo-skip in Proxmox to leave it out. Nothing changed."; return 0
        fi
        printf '  BACKUP_ORDER is auto: every guest of this node is backed up. Leaving %s out turns it into a list\n' "$id"
        printf '  of the others (%s): a guest added later is not backed up until it is listed.\n' "$rest"
        printf '  The pbo-skip tag in Proxmox leaves one guest out and keeps auto.\n'
        if ! _yn "  Set BACKUP_ORDER=$rest?" n; then echo "  Nothing changed."; return 0; fi
    else
        if ! _is_protected "$id"; then echo "  $id is not in BACKUP_ORDER. Nothing changed."; return 0; fi
        rest=''
        while read -r x; do [[ "$x" == "$id" ]] || rest+="${rest:+,}$x"; done < <(_menu_order_list)
        if [[ -z "$rest" ]]; then
            echo "  $id is the last guest in BACKUP_ORDER, and an empty list means auto, which backs up every guest. Nothing changed (list another guest first, or tag $id pbo-skip in Proxmox)."
            return 0
        fi
    fi
    if _cfg_set BACKUP_ORDER "$rest"; then echo "  ${C_Y}removed from backup: $id${C_0} (BACKUP_ORDER=$rest)"
    else echo "  ${C_R}not changed: BACKUP_ORDER could not be written (see above).${C_0}"; fi
}

# --- 2. GUESTS: scan / add / delete (manage BACKUP_ORDER) ---
menu_guests() {
    while true; do
        _menu_header
        printf '%s Guests, scan the cluster, add/remove from backup%s\n\n' "$C_B" "$C_0"
        printf '  %-6s %-22s %-5s %-9s %-9s %s\n' "VMID" "NAME" "TYPE" "NODE" "STATUS" "PROTECTED"
        printf '  %s\n' "-------------------------------------------------------------------"
        local v n t nd st tg mark
        while IFS=$'\t' read -r v n t nd st tg; do
            [[ -n "$v" ]] || continue
            case "$(_menu_guest_state "$v" "$tg")" in
                listed) mark="${C_G}✓ yes${C_0}" ;;
                auto)   mark="${C_G}✓ yes${C_0} ${C_D}(auto)${C_0}" ;;
                skip)   mark="${C_D}- pbo-skip${C_0}" ;;
                *)      mark="${C_D}-${C_0} ${C_Y}(new)${C_0}" ;;
            esac
            printf '  %-6s %-22s %-5s %-9s %-9s %b\n' "$v" "${n:0:22}" "$t" "$nd" "$st" "$mark"
        done < <(_menu_guest_rows)
        printf '\n  %s[a]%s protect (add)   %s[d]%s remove from backup   %s[r]%s refresh   %s[0]%s back\n' \
            "$C_B" "$C_0" "$C_B" "$C_0" "$C_B" "$C_0" "$C_B" "$C_0"
        local c id; c="$(_ask "Choice" )"
        case "$c" in
            a) id="$(_ask "VMID to protect")"
               if [[ "$id" =~ ^[0-9]+$ ]] && _menu_guest_rows | grep -q "^$id	"; then _menu_guest_add "$id"
               else echo "  ${C_R}unknown vmid $id${C_0}"; fi; _pause ;;
            d) id="$(_ask "VMID to remove from backup")"
               if [[ "$id" =~ ^[0-9]+$ ]]; then _menu_guest_remove "$id"
               else echo "  ${C_R}unknown vmid $id${C_0}"; fi; _pause ;;
            r) : ;;
            0|"") return ;;
            *) : ;;
        esac
    done
}

# --- 3. BACKUP ---
menu_backup() {
    _menu_header
    printf '%s Back up%s\n\n' "$C_B" "$C_0"
    printf '  %s[1]%s All protected, one by one (stream)\n' "$C_B" "$C_0"
    printf '  %s[2]%s All protected, all at once (batch)\n' "$C_B" "$C_0"
    printf '  %s[3]%s Pick a single guest\n' "$C_B" "$C_0"
    printf '  %s[4]%s This host (config + rebuild metadata)\n' "$C_B" "$C_0"
    printf '  %s[0]%s back\n\n' "$C_B" "$C_0"
    local c; c="$(_ask "Choice")"
    case "$c" in
        1) _yn "Back up all protected guests (stream)?" y && { "$PBO_BIN" run-schedule --stream; _pause; } ;;
        2) _yn "Back up all protected guests (batch)?" y && { "$PBO_BIN" run-schedule --batch; _pause; } ;;
        3) local id; id="$(_ask "VMID to back up")"
           [[ "$id" =~ ^[0-9]+$ ]] && _yn "Back up $id now?" y && { "$PBO_BIN" backup "$id"; _pause; } ;;
        4) printf '  %sSSH keys and the DR key are excluded for security — keep your own\n' "$C_Y"
           printf '  offline copy; they will NOT be in this backup.%s\n' "$C_0"
           _yn "Back up this host now?" y && { "$PBO_BIN" backup-host; _pause; } ;;
        *) : ;;
    esac
}

# --- 5. STATUS ---
# Render one restic tier (cache|offsite): guests, snapshots, size, newest. Reads
# via the PBO_REPO override so `list`/`usage` target that exact repo. On an
# unreachable repo (e.g. Storage Box offline) it says so instead of failing.
_menu_status_tier() {           # <label> <cache|offsite>
    local label="$1" which="$2" ls
    printf '  %s%s%s\n' "$C_B" "$label" "$C_0"
    ls="$(PBO_REPO="$which" "$PBO_BIN" --json list 2>/dev/null)"
    if [[ -z "$ls" ]] || ! printf '%s' "$ls" | jq -e '.archives' >/dev/null 2>&1; then
        printf '    %s(unreachable)%s\n\n' "$C_R" "$C_0"; return
    fi
    printf '%s' "$ls" | jq -r '
        .archives as $a
        | "    guests:    \($a|map(.vmid)|unique|length)\n    snapshots: \($a|length)"' 2>/dev/null
    PBO_REPO="$which" "$PBO_BIN" --json usage 2>/dev/null | jq -r '
        (.physical_bytes // 0) as $p | (.logical_bytes // 0) as $l | (.uncompressed_bytes // 0) as $u
        | ($p/1e9*10|floor/10) as $pg | ($l/1e9*10|floor/10) as $lg
        | (if $p>0 then ($l/$p*10|floor/10) else 0 end) as $tot
        | (if $u>0 then ($l/$u*10|floor/10) else 0 end) as $dd
        | ((.compression_ratio // 0)*10|floor/10) as $cc
        | "    size:      \($pg) GB physical, \($lg) GB logical (\($tot)× total: dedup \($dd)× · compress \($cc)×)"' 2>/dev/null
    printf '%s' "$ls" | jq -r '
        (.archives | map(.modtime) | max) as $m
        | if $m then "    newest:    \($m | sub("\\..*";"") | sub("T";" "))" else empty end' 2>/dev/null
    printf '\n'
}

# One tier, DETAILED: every snapshot listed individually, grouped by guest
# (newest first within each guest). Reads the tier via the PBO_REPO override.
# No field of a row may be empty: read splits on tabs, which count as
# whitespace, so an empty retention code would shift keep into its place and
# "(prunes next)" would go missing ("-" stands for no code). keep is false
# only when list says so (jq's `//` would take a false for missing).
_menu_status_detail_tier() {    # <label> <cache|offsite>
    local label="$1" which="$2" ls
    printf '  %s%s%s\n' "$C_B" "$label" "$C_0"
    ls="$(PBO_REPO="$which" "$PBO_BIN" --json list --reasons 2>/dev/null)"
    if [[ -z "$ls" ]] || ! printf '%s' "$ls" | jq -e '.archives' >/dev/null 2>&1; then
        printf '    %s(unreachable)%s\n\n' "$C_R" "$C_0"; return
    fi
    if ! printf '%s' "$ls" | jq -e '.archives|length>0' >/dev/null 2>&1; then
        printf '    %s(no snapshots)%s\n\n' "$C_D" "$C_0"; return
    fi
    local now; now="$(date +%s)"
    local names; names="$(_menu_guests_tsv | awk -F'\t' '{print $1"\t"$2}')"
    local vmid nsnap nm modt size snap code keep newest aname
    while IFS=$'\t' read -r vmid nsnap newest aname; do
        [[ -n "$vmid" ]] || continue
        nm="$(_menu_guest_name "$vmid" "$names" "$aname")"
        printf '    %s%-14s%s %-18s %s(%s)%s\n' "$C_C" "$vmid" "$C_0" "${nm:-–}" "$C_D" "$nsnap" "$C_0"
        while IFS=$'\t' read -r modt size snap code keep; do
            [[ -n "$modt" ]] || continue
            [[ "$code" != - ]] || code=''
            local tag; tag="[${code:-?}]"
            local row; row="$(printf '        %-19s  %-8s  %8s  %-6s %s' \
                "$(sed 's/T/ /;s/\..*//' <<<"$modt")" "$(_ago "$modt" "$now")" "$(_hsize "$size")" "$tag" "${snap:0:8}")"
            if [[ "$keep" == "false" ]]; then
                printf '%s%s%s %s(prunes next)%s\n' "$C_D" "$row" "$C_0" "$C_Y" "$C_0"
            else
                printf '%s\n' "$row"
            fi
        done < <(printf '%s' "$ls" | jq -r --arg v "$vmid" '
            .archives[]|select(.vmid==$v)
            | (.reasons // []) as $r
            | ( [ (if any($r[];test("daily"))   then "d" else empty end),
                  (if any($r[];test("weekly"))  then "w" else empty end),
                  (if any($r[];test("monthly")) then "m" else empty end),
                  (if any($r[];test("yearly"))  then "y" else empty end),
                  (if any($r[];test("last"))    then "L" else empty end) ] | join("") ) as $code
            | [.modtime,(.size_bytes // 0),.snapshot,($code | if . == "" then "-" else . end),(if .keep == false then false else true end)]|@tsv' | sort -r)
    done < <(_menu_archive_guests "$ls" | sort)
    printf '\n'
}

# Run over the enabled tiers with a per-tier renderer (summary or detail).
_menu_status_tiers() {          # <renderer-fn>
    local render="$1"
    if [[ "${LOCAL_REPO:-true}" == "true" ]]; then
        "$render" "Local  (cache: ${CACHE_DIR:-?})" cache
    else
        printf '  %sLocal%s\n    %s(offsite-only mode, no local cache repo)%s\n\n' "$C_B" "$C_0" "$C_D" "$C_0"
    fi
    if [[ "${OFFSITE_ENABLED:-true}" == "true" && -n "${RESTIC_OFFSITE_REPO:-}" ]]; then
        "$render" "Offsite (${RESTIC_OFFSITE_REPO})" offsite
    fi
    printf '  %snext scheduled run:%s\n' "$C_B" "$C_0"
    systemctl list-timers pbo.timer --no-pager 2>/dev/null | sed -n '2p' | sed 's/^/    /'
    echo
}

_menu_status_summary() {
    _menu_header
    printf '%s Status — summary%s\n\n' "$C_B" "$C_0"
    printf '  %sReading both tiers…%s\n\n' "$C_D" "$C_0"
    _menu_status_tiers _menu_status_tier
    _pause
}

_menu_status_detailed() {
    _menu_header
    printf '%s Status — every snapshot%s\n\n' "$C_B" "$C_0"
    printf '  %sretention: d=daily w=weekly m=monthly y=yearly L=last · %sdimmed = prunes next run%s\n' "$C_D" "$C_Y" "$C_0"
    printf '  %sReading both tiers…%s\n\n' "$C_D" "$C_0"
    _menu_status_tiers _menu_status_detail_tier
    _pause
}

menu_status() {
    _menu_header
    printf '%s Status%s\n\n' "$C_B" "$C_0"
    printf '  %s[1]%s Summary (sizes, dedup, newest)\n' "$C_B" "$C_0"
    printf '  %s[2]%s Detailed (every snapshot, both tiers)\n' "$C_B" "$C_0"
    printf '  %s[0]%s back\n\n' "$C_B" "$C_0"
    local c; c="$(_ask "View" "1")"
    case "$c" in
        2)     _menu_status_detailed ;;
        1|"")  _menu_status_summary ;;
        *)     : ;;
    esac
}

# Menu choice 1 → `pbo init`: the guide on this terminal (its own lock,
# its own exit status), then back to the menu
menu_setup() { "$PBO_BIN" init; _pause; }

# --- 4. EXPORT DR KEY ---
# The menu's face of `pbo key export` (lib/key.sh), which decides what goes in
# and how the file is written (0600, atomic, never through a symlink) and
# audits it: shown on screen (--to -), or written to a file the operator
# names (an existing one replaced only after a yes, --force).
menu_export() {
    _menu_header
    printf '%s Export DR key%s\n\n' "$C_B" "$C_0"
    printf '  The export holds the repo password (the DR key) and what a new host needs to reach\n'
    printf '  the repos: the repo, a rest-server login, the SFTP command with the SSH key it uses and\n'
    printf "  the server's host keys, RESTIC_ENV_FILE. Without it a restore on a new host is impossible.\n"
    printf '  (The same from the shell: pbo key export --to FILE)\n\n'
    printf '  %s[1]%s show it on screen   %s[2]%s write it to a file   %s[0]%s back\n\n' "$C_B" "$C_0" "$C_B" "$C_0" "$C_B" "$C_0"
    local c f
    local -a force=()
    c="$(_ask "Choice" "2")"
    case "$c" in
        1)  _yn "This shows SECRETS (the repo password) on screen. Continue?" n || return
            echo
            "$PBO_BIN" key export --to - ;;
        2)  f="$(_ask "File (written 0600)" "$(_menu_export_default)")"
            [[ -n "$f" ]] || return
            if [[ -e "$f" || -L "$f" ]]; then
                _yn "$f exists. Replace it?" n || { _pause; return; }
                force=(--force)
            fi
            "$PBO_BIN" key export --to "$f" "${force[@]}" ;;
        *)  return ;;
    esac
    _pause
}
# _menu_export_default → the file the menu suggests for the export
_menu_export_default() { printf '/root/pbo-dr-key-%s.txt' "$(_local_node)"; }

# --- 6. RESTORE ---
menu_restore() {
    _menu_header
    printf '%s Restore%s\n\n' "$C_B" "$C_0"
    # The listing reads the tier `pbo list` reads (PBO_REPO, else offsite
    # while it is enabled). When that is the offsite tier and it cannot be
    # read or holds nothing, a separate cache tier is listed instead, and the
    # restore reads the cache first (--tier cache), as the CLI would fall back
    # to it: an offsite target that is down must not hide the local archives.
    local first=offsite tier='' listing lrc=0 why
    case "${PBO_REPO:-}" in
        cache|offsite) first="$PBO_REPO" ;;
        *) _tier_on offsite || first=cache ;;
    esac
    echo "  Fetching $first archives…"
    listing="$("$PBO_BIN" --json list --reasons 2>/dev/null)" || lrc=$?
    if ! jq -e '.archives|length>0' <<<"$listing" >/dev/null 2>&1; then
        why="No $first archives"; (( lrc == 0 )) || why="The $first tier could not be read (exit $lrc)"
        if [[ "$first" == offsite && -z "${PBO_REPO:-}" ]] && _tier_on cache \
            && [[ "$(_tier_repo cache)" != "$(_tier_repo offsite)" ]]; then
            echo "  ${C_Y}${why}; listing the cache tier instead…${C_0}"
            tier=cache
            listing="$(PBO_REPO=cache "$PBO_BIN" --json list --reasons 2>/dev/null)" || listing=''
            jq -e '.archives|length>0' <<<"$listing" >/dev/null 2>&1 \
                || { echo "  ${C_R}No archives in the cache tier either.${C_0}"; _pause; return; }
        else
            echo "  ${C_R}${why}.${C_0}"; _pause; return
        fi
    fi
    # the tier the archives were listed from, named in the confirmation, and
    # passed on when it is not the one restore reads first anyway
    local rtier="${tier:-$first}" tflag=()
    [[ -z "$tier" ]] || tflag=(--tier "$tier")

    local now; now="$(date +%s)"
    local names; names="$(_menu_guests_tsv | awk -F'\t' '{print $1"\t"$2}')"

    # --- STEP 1: pick a guest (vmid · name · #snapshots · newest age) ---
    local gv=() glabel=() gname=() vmid nsnap newest nm aname
    while IFS=$'\t' read -r vmid nsnap newest aname; do
        [[ -n "$vmid" ]] || continue
        nm="$(_menu_guest_name "$vmid" "$names" "$aname")"
        gv+=("$vmid"); gname+=("$nm")
        glabel+=("$(printf '%-14s %-18s %2d snapshots · newest %s' \
            "$vmid" "${nm:-–}" "$nsnap" "$(_ago "$newest" "$now")")")
    done < <(_menu_archive_guests "$listing")

    printf '\n  %sGuests with backups:%s\n' "$C_B" "$C_0"
    local gi; gi="$(_pick_index "Guest" 1 "${glabel[@]}")" || { _pause; return; }
    local src="${gv[gi-1]}"

    # --- STEP 2: pick a snapshot of that guest (newest first) ---
    # The [code] shows which retention bucket keeps it: d/w/m/y=daily/weekly/
    # monthly/yearly, L=keep-last. Empty = the next prune would drop it.
    # A snapshot whose recorded name differs from the guest's (renamed since)
    # says which name it was taken under.
    local sv=() slabel=() ts size modt snap code sname gnm="${gname[gi-1]}"
    while IFS=$'\t' read -r ts size modt snap code sname; do
        [[ -n "$ts" ]] || continue
        [[ "$code" == - ]] && code=""   # "-": no bucket (an empty field would let read shift the name into it)
        sv+=("$ts")
        local was; was="$(_menu_taken_as "$sname" "$gnm" "$src")"
        slabel+=("$(printf '%-9s · %7s · %s · %s%s' \
            "$(_ago "$modt" "$now")" "$(_hsize "$size")" "$(sed 's/T/ /;s/\..*//' <<<"$modt")" "[${code:-–}]" "$was")")
    done < <(_menu_guest_snapshots "$listing" "$src")
    [[ ${#sv[@]} -gt 0 ]] || { echo "  ${C_R}No snapshots for $src.${C_0}"; _pause; return; }

    printf '\n  %sSnapshots of %s · %s (newest first):%s\n' \
        "$C_B" "$src" "${gnm:-–}" "$C_0"
    local si; si="$(_pick_index "Snapshot" 1 "${slabel[@]}")" || { _pause; return; }
    local ts="${sv[si-1]}"

    # Host snapshots restore to a directory (file restore), never pct/qmrestore.
    if [[ "$src" == host-* ]]; then
        local dir; dir="$(_ask "Extract to directory" "/var/tmp/pbo-restore-${src}-${ts}")"
        local onefile; onefile="$(_ask "Single path to restore (blank = everything)" "")"
        _yn "Restore host snapshot $src ($ts) from the $rtier tier → files under $dir?" y || return
        if [[ -n "$onefile" ]]; then
            "$PBO_BIN" restore-host "$src" "$ts" --to "$dir" --path "$onefile" ${tflag[@]+"${tflag[@]}"}
        else
            "$PBO_BIN" restore-host "$src" "$ts" --to "$dir" ${tflag[@]+"${tflag[@]}"}
        fi
        _pause; return
    fi

    local used free=9100
    used="$(pvesh get /cluster/resources --type vm --output-format json 2>/dev/null | jq -r '.[].vmid')"
    while grep -qx "$free" <<<"$used"; do free=$((free+1)); done
    local newid; newid="$(_ask "New VMID (never overwrites)" "$free")"
    # Storage must match the guest type: a VM needs images, a container needs rootdir.
    local arch content; arch="$(jq -r --arg v "$src" --arg t "$ts" '.archives[]|select(.vmid==$v and (.archive|test($t)))|.archive' <<<"$listing" | head -1)"
    case "$arch" in *qemu*) content=images ;; *) content=rootdir ;; esac
    local stores; stores="$(pvesh get /storage --output-format json 2>/dev/null | jq -r --arg c "$content" '.[]|select((.content//"")|test($c))|.storage')"
    echo "  Storage: ${C_C}$(echo $stores | tr '\n' ' ')${C_0}"
    local storage; storage="$(_ask "Storage" "$(echo "$stores" | head -1)")"
    _yn "Restore $src ($ts) from the $rtier tier → NEW vmid $newid on $storage?" y || return
    "$PBO_BIN" restore "$src" "$ts" --to "$newid" --storage "$storage" --yes ${tflag[@]+"${tflag[@]}"}
    _pause
}

# --- 7. MAINTENANCE ---
menu_maint() {
    _menu_header
    printf '%s Maintenance%s\n\n' "$C_B" "$C_0"
    printf '  %s[1]%s Prune (dry run)          %s[2]%s Prune (for real)\n' "$C_B" "$C_0" "$C_B" "$C_0"
    printf '  %s[3]%s Verify (restic check)    %s[4]%s Test-restore\n' "$C_B" "$C_0" "$C_B" "$C_0"
    printf '  %s[5]%s Health check (doctor)    %s[6]%s Rotate DR key\n' "$C_B" "$C_0" "$C_B" "$C_0"
    printf '  %s[7]%s Unlock repo (stale lock) %s[8]%s Restore-test report\n' "$C_B" "$C_0" "$C_B" "$C_0"
    printf '  %s[0]%s back\n\n' "$C_B" "$C_0"
    local c; c="$(_ask "Choice")"
    case "$c" in
        1) "$PBO_BIN" --dry-run prune; _pause ;;
        2) _yn "Run a REAL prune (deletes snapshots outside the policy)?" n && { "$PBO_BIN" prune; _pause; } ;;
        3) echo "  Verifying (this can take a while)…"; "$PBO_BIN" verify; _pause ;;
        4) local id; id="$(_ask "VMID to test-restore")"
           [[ "$id" =~ ^[0-9]+$ ]] && _yn "Test-restore $id (fetch→boot→destroy a throwaway copy)?" y && { "$PBO_BIN" test-restore "$id"; _pause; } ;;
        5) "$PBO_BIN" doctor; _pause ;;
        6) menu_rotate_key ;;
        7) _yn "Remove stale restic locks (only if no backup is running)?" n && { "$PBO_BIN" unlock; _pause; } ;;
        8) "$PBO_BIN" restore-report; _pause ;;
        *) : ;;
    esac
}

# Rotate the repo password (DR key): generate or type a new one, rotate every
# repo, then offer to export the new key. The old key stops working afterwards.
menu_rotate_key() {
    _menu_header
    printf '%s Rotate DR key%s\n\n' "$C_B" "$C_0"
    echo "  This changes the repo password on ALL repos. restic re-encrypts nothing"
    echo "  (keys wrap the master key), but the OLD key stops working afterwards."
    echo "  ${C_Y}Export the new key and update your password manager immediately.${C_0}"
    echo
    _yn "Rotate the DR key now?" n || return
    local newpass tmp
    if _yn "Generate a random new password (recommended)?" y; then
        newpass="$(openssl rand -base64 30 2>/dev/null || head -c22 /dev/urandom | base64)"
    else
        newpass="$(_askpw "Enter the NEW repo password")"
        [[ -n "$newpass" ]] || { echo "  ${C_R}empty password, aborted.${C_0}"; _pause; return; }
    fi
    tmp="$(mktemp)"; ( umask 077; printf '%s\n' "$newpass" > "$tmp" )
    if "$PBO_BIN" rotate-key "$tmp"; then
        echo "  ${C_G}rotation complete.${C_0} The new DR key:"
        echo "    ${C_B}RESTIC_PASSWORD=${newpass}${C_0}"
        echo "  Store it now, then export it: pbo key export --to FILE (or menu → Export DR key)."
        shred -u "$tmp" 2>/dev/null || rm -f "$tmp"
    else
        # never throw the new key away on a failure: if a rollback did not complete,
        # a repo may accept it. The log says which.
        echo "  ${C_R}rotation failed.${C_0} Normally nothing changed and the OLD key is still the one in use."
        echo "  The new key was NOT discarded, in case the log reports a failed rollback:"
        echo "    ${C_B}RESTIC_PASSWORD=${newpass}${C_0}   (also in $tmp, root only)"
        echo "  Check the log, then delete $tmp."
    fi
    _pause
}

# --- HELP: what every menu action does ---
menu_help() {
    _menu_header
    printf '%s Help — what each action does%s\n\n' "$C_B" "$C_0"
    local B="$C_B" D="$C_D" Z="$C_0"
    printf '  %sConcepts%s\n' "$B" "$Z"
    printf '    %sTiers%s     Local = a cache repo on fast local disk; Offsite = the remote\n' "$D" "$Z"
    printf '              restic repo (SFTP, rest-server, ...). Cached mode backs up locally, then copies offsite.\n'
    printf '    %sDR key%s    The restic repo password (%s%s%s). It is the ONLY\n' "$D" "$Z" "$D" "${RESTIC_PASSWORD_FILE-}" "$Z"
    printf '              thing that can decrypt the offsite data. Lose it and the backup is gone.\n'
    printf '    %sSnapshot%s  One backup of one guest at one time, tagged by vmid. Restores never\n' "$D" "$Z"
    printf '              overwrite: a guest is always restored to a NEW vmid.\n\n'

    printf '  %sMain menu%s\n' "$B" "$Z"
    printf '    %s1 Setup%s        pbo init, the guided setup: the offsite target (SFTP, rest-server, a\n' "$B" "$Z"
    printf '                  directory or another restic backend), the DR key (the key of a repo that\n'
    printf '                  exists already), the cache, the repos, guests, mode, retention and ntfy,\n'
    printf '                  the Proxmox integration, the timers, the DR key export, a first backup,\n'
    printf '                  doctor --fix. Safe to run again: Enter keeps each setting.\n'
    printf '    %s2 Guests%s       Scan the cluster and choose which guests are backed up\n' "$B" "$Z"
    printf '                  (writes BACKUP_ORDER). "protected" = included in the nightly run.\n'
    printf '    %s3 Back up%s      Run a backup now: all protected guests (stream/batch), a single\n' "$B" "$Z"
    printf '                  guest, or THIS host (its config + rebuild metadata).\n'
    printf '    %s4 Export DR key%s Show or save the repo password and what a new host needs to reach\n' "$B" "$Z"
    printf '                  the repos (pbo key export), to store offline. Do this once after setup;\n'
    printf '                  without it a restore on a new host is impossible.\n'
    printf '    %s5 Status%s       Both tiers at a glance: guests, snapshots, size, dedup, newest\n' "$B" "$Z"
    printf '                  backup, and the next scheduled run.\n'
    printf '    %s6 Restore%s      Pick a guest, then a snapshot (newest first), then a new vmid and\n' "$B" "$Z"
    printf '                  storage. A host snapshot instead extracts its files to a directory.\n'
    printf '                  When the offsite tier cannot be read or holds no archive, it lists\n'
    printf '                  and restores from the cache tier.\n'
    printf '    %s7 Maintenance%s  See below.\n\n' "$B" "$Z"

    printf '  %sMaintenance%s\n' "$B" "$Z"
    printf '    %sPrune%s         Apply retention (KEEP_* policy). Dry run shows what would go.\n' "$B" "$Z"
    printf '    %sVerify%s        restic check on both tiers: proves the repo is intact.\n' "$B" "$Z"
    printf '    %sTest-restore%s  Restore a guest to a throwaway copy, boot it, destroy it — proves\n' "$B" "$Z"
    printf '                  a restore actually works.\n'
    printf '    %sDoctor%s        Health check: repo reachable, DR key perms, timer, provider\n' "$B" "$Z"
    printf '                  snapshots, and per-guest snapshot age (catches a silently missed guest).\n'
    printf '    %sRotate DR key%s Change the repo password (old one stops working). Export it after.\n' "$B" "$Z"
    printf '    %sUnlock%s        Clear a stale repo lock left by a killed run.\n\n' "$B" "$Z"

    printf '  %sHost backup%s excludes SSH keys and the DR key on purpose — keep your own\n' "$B" "$Z"
    printf '  offline copy. Everything here is also a CLI command: run %spbo help%s.\n\n' "$D" "$Z"
    _pause
}

# --- main menu ---
menu_main() {
    # Interactive: read/grep/[[ ]] often return !=0, the dispatcher's set -Eeuo
    # must NOT kill the menu. (CLI actions run as their own subprocesses with their own set -e.)
    set +e +u
    command -v jq >/dev/null 2>&1 || { printf 'jq is required for the menu (apt install jq)\n' >&2; return 1; }
    while true; do
        _menu_header
        printf '\n'
        printf '  %s[1]%s Setup / onboarding        %s[4]%s Export DR key\n' "$C_B" "$C_0" "$C_B" "$C_0"
        printf '  %s[2]%s Guests (scan/add/delete)  %s[5]%s Status\n' "$C_B" "$C_0" "$C_B" "$C_0"
        printf '  %s[3]%s Back up                    %s[6]%s Restore\n' "$C_B" "$C_0" "$C_B" "$C_0"
        printf '  %s[7]%s Maintenance (prune/verify) %s[8]%s Help\n' "$C_B" "$C_0" "$C_B" "$C_0"
        printf '  %s[0]%s Quit\n\n' "$C_B" "$C_0"
        local c; c="$(_ask "Choice")"
        case "$c" in
            1) menu_setup ;;
            2) menu_guests ;;
            3) menu_backup ;;
            4) menu_export ;;
            5) menu_status ;;
            6) menu_restore ;;
            7) menu_maint ;;
            8|h|H|help|\?) menu_help ;;
            0|q|"") clear 2>/dev/null || true; return "$EX_OK" ;;
            *) : ;;
        esac
    done
}
