# shellcheck shell=bash
# lib/integrate.sh: the one switch for the Proxmox integration (ADR 0006/0007).
#
#   pbo integrate status [--json]
#   pbo integrate prepare [both|integrated] [--catalog-only] [--chain-hook] [--yes]
#   pbo integrate register [--gui] [--yes]
#   pbo integrate enable <both|integrated> [--catalog-only] [--chain-hook] [--yes]
#   pbo integrate disable [--yes]
#
# install.sh puts the plugin, the hook and the units in place; it never creates
# the storage. This does, because the repo must exist first. install.sh, the
# guide of `pbo init` and the operator all use these commands. Every command is
# idempotent (a second run changes nothing), honours the global --dry-run (the
# planned commands and file diffs, nothing changed) and is audited.
#
# Two sub-steps, in this order: prepare makes this node ready for a pbo
# storage, register adds the storage to PVE. The storage plugin (0.7.1) refuses
# `pvesm add` and the GUI's Add on a node that is not ready, by the readiness
# stamp alone (STATE_DIR/pve-ready.<storage id>, never PBO_INTEGRATION), and
# `pvesm add` goes through the same API as the GUI: so the hook line and the
# stamp exist before `pvesm add`, and PBO_INTEGRATION is written last.
# prepare, in this order (the mode, both by default, goes into the stamp):
#   1. preflight (all read-only): PVE versions, the plugin present and loadable,
#      the repo(s) readable, spool and staging on CACHE_DIR's filesystem, no
#      storage with that id of another type or of another node; unless
#      --catalog-only also the hook executable and no foreign `script:` in
#      vzdump.conf
#   2. catalogue refresh (must succeed: the plugin lists nothing without it)
#   3. the spool (<spool>/dump, 0755: vzdump of an unprivileged CT runs tar as
#      the CT's mapped root with its tmpdir inside the dump dir) and staging (0700)
#   4. the hook line in vzdump.conf, after a marker comment (--catalog-only:
#      our line is removed instead; a foreign line is never touched)
#   5. pbo-catalog.timer, through the switch of `pbo timers enable` (lib/timers.sh)
#   6. the readiness stamp (0600, atomic): node, storage id, mode, the spool,
#      hook, catalogue and staging paths, the pbo version. No time in it: a
#      second prepare writes nothing
# register, in this order (it refuses with 78, before any change, when the
# stamp of this node and storage id is missing or no longer matches):
#   1. `pvesm add pbo <id> --content backup --nodes <this node> [--path <spool>]`,
#      or `pvesm set` to converge an existing pbo storage; --gui: nothing in
#      storage.cfg, the GUI path to add (or edit) it is printed instead
#   2. a warning when a non-root principal has Datastore.* on the storage
#   3. PBO_INTEGRATION=<mode> in the config, LAST (also with --gui: doctor
#      warns until the storage is in storage.cfg): a failed step leaves pbo in
#      the mode it was in
#   4. the backup job to create in Datacenter -> Backup (pbo never writes jobs.cfg)
# enable is prepare, then register, after one preflight and one question. A
# step that fails stops it with its own exit status, and the message says
# which sub-step stopped, what is in place already and what is not
# (_integ_die_note): each piece left is one doctor names.
# disable, in this order:
#   1. refuse while an enabled PVE job writes to a pbo storage (pbo never edits
#      jobs.cfg)
#   2. PBO_INTEGRATION=standalone, FIRST: from here pbo.timer backs up every guest
#   3. the readiness stamp goes: from here the plugin refuses to add the
#      storage again on this node
#   4. ingest --pending; refuse while spool archives remain
#   5. remove our hook line(s) only
#   6. stop pbo-mount.service, empty the staging directory
#   7. pvesm remove <id>
#   8. pbo-catalog.timer off, through the switch of `pbo timers disable`
#   9. say how to remove the plugin
#
# Test hooks (env or config): PBO_PVE_PLUGIN_PATH, PBO_PVE_PLUGIN_CHECK (a shell
# command that must succeed when the plugin loads), PBO_VZDUMP_HOOK, VZDUMP_CONF,
# PVE_STORAGE_CFG; PBO_INTEGRATE_ALLOW_NONROOT=1 lets enable/disable run without
# root (the test suite only, like PBO_JANITOR_ALLOW_ROOT).

# The minimums and the set the plugin was tested with: lib/pve_versions.sh,
# the one place for them (%TESTED in pve-plugin/PboPlugin.pm is held to it by
# tests/integrate.sh)
# shellcheck source=lib/pve_versions.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/pve_versions.sh"
# what pbo reads of the PVE side (versions, the plugin load test, storage.cfg,
# vzdump.conf, its hook): lib/pve_state.sh, the copy install.sh reads too
# shellcheck source=lib/pve_state.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/pve_state.sh"
readonly INTEG_MIN_PVE_MANAGER="$PVE_MIN_MANAGER"
readonly INTEG_MIN_LIBPVE_STORAGE="$PVE_MIN_STORAGE"
readonly INTEG_TESTED="$PVE_TESTED"
readonly INTEG_PACKAGES="pve-manager libpve-storage-perl qemu-server pve-container"
readonly INTEG_HOOK_MARKER="# pbo: added by 'pbo integrate enable' (remove with 'pbo integrate disable')"
readonly PBO_CATALOG_TIMER=pbo-catalog.timer
# doctor's spool age limit (PVE_SPOOL_MAX_AGE) and job window (PVE_JOB_WINDOW_MIN)
# are config keys since 0.6. The pbo timers a PVE job is compared with for the
# window warning are the host's default set (lib/timers.sh, the catalogue);
# their schedules are config keys too (SCHEDULE_*).
declare -gA _INTEG_TM=()   # timer -> the minutes of the day it runs (once per process)

INTEG_STEPS=()     # what enable/disable changed (with --dry-run: would change)
INTEG_DIFFS=()     # unified diffs of file changes
INTEG_WARNINGS=()
INTEG_LOCK_FD=""

# --- small helpers ------------------------------------------------------------
# _integ_pkg_version <package> → the installed version, empty when not installed.
_integ_pkg_version() { _pve_pkg_version "$1"; }

# _integ_ver_ge <a> <b>: a >= b in Debian version order.
_integ_ver_ge() { _pve_ver_ge "$1" "$2"; }

# _integ_tested_version <package> → the version in INTEG_TESTED, or empty.
_integ_tested_version() {
    local kv
    for kv in $INTEG_TESTED; do [[ "${kv%%=*}" == "$1" ]] && { printf '%s' "${kv#*=}"; return 0; }; done
    return 0
}

# _integ_min_version <package> → the minimum pbo needs, empty when none.
_integ_min_version() {
    case "$1" in
        pve-manager) printf '%s' "$INTEG_MIN_PVE_MANAGER" ;;
        libpve-storage-perl) printf '%s' "$INTEG_MIN_LIBPVE_STORAGE" ;;
    esac
}

# _integ_versions_json → [{package, installed, minimum, ok, tested, newer_than_tested}]
_integ_versions_json() {
    local p v min t ok newer out=''
    for p in $INTEG_PACKAGES; do
        v="$(_integ_pkg_version "$p")"; min="$(_integ_min_version "$p")"; t="$(_integ_tested_version "$p")"
        ok=null
        if [[ -n "$min" ]]; then
            if [[ -n "$v" ]] && _integ_ver_ge "$v" "$min"; then ok=true; else ok=false; fi
        fi
        newer=false
        [[ -n "$v" && -n "$t" ]] && ! _integ_ver_ge "$t" "$v" && newer=true
        out+="$(jq -cn --arg p "$p" --arg v "$v" --arg min "$min" --arg t "$t" --argjson ok "$ok" --argjson newer "$newer" \
            'def nz: if . == "" then null else . end;
             {package:$p, installed:($v|nz), minimum:($min|nz), ok:$ok, tested:($t|nz), newer_than_tested:$newer}')"$'\n'
    done
    printf '%s' "$out" | jq -cs .
}

# _integ_versions_refusal <versions-json> → the refusal text, empty when the minimums hold.
_integ_versions_refusal() {
    jq -e '[.[] | select(.minimum != null) | .ok] | all' >/dev/null 2>&1 <<<"$1" && return 0
    local pm ls
    pm="$(jq -r '.[] | select(.package == "pve-manager") | .installed // "not installed"' <<<"$1")"
    ls="$(jq -r '.[] | select(.package == "libpve-storage-perl") | .installed // "not installed"' <<<"$1")"
    printf 'Proxmox integration needs pve-manager >= %s and libpve-storage-perl >= %s (installed: %s, %s)' \
        "$INTEG_MIN_PVE_MANAGER" "$INTEG_MIN_LIBPVE_STORAGE" "$pm" "$ls"
}

_integ_plugin_path() { printf '%s' "${PBO_PVE_PLUGIN_PATH:-/usr/share/perl5/PVE/Storage/Custom/PboPlugin.pm}"; }

# _integ_plugin_loads: PVE::Storage knows the storage type pbo (the plugin loaded).
# PBO_PVE_PLUGIN_CHECK (a test hook) replaces the perl load test.
_integ_plugin_loads() { _pve_plugin_loads "${PBO_PVE_PLUGIN_CHECK:-}"; }

# _plugin_check [--quiet] (hidden `pbo _plugin-check`): pbo-pve-storage's
# postinst runs it after an install or upgrade of the package (configure) and
# when a PVE upgrade replaced PVE::Storage (its file trigger). It asks whether
# PVE::Storage loads the plugin; if not, a loud warning on stderr and an alert
# at error level (ntfy and/or Proxmox notifications, as configured): PVE then
# skips the plugin, so the pbo storage is gone from the GUI and its backup jobs
# fail. It always returns 0: a postinst that fails would leave apt half done
# in the middle of a PVE upgrade. doctor reports the same as a FAIL.
_plugin_check() {
    local quiet=0 pp msg
    [[ "${1:-}" == --quiet ]] && quiet=1
    pp="$(_integ_plugin_path)"
    [[ -f "$pp" ]] || { (( quiet )) || echo "pbo: no storage plugin at $pp: nothing to check"; return 0; }
    if _integ_plugin_loads; then
        (( quiet )) || echo "pbo: the storage plugin loads into PVE::Storage ($pp)"
        return 0
    fi
    msg="PVE::Storage does not load the pbo storage plugin ($pp): PVE skips it, so the pbo storage is not available and the PVE backup jobs to it fail. Check: journalctl -u pvedaemon; pbo doctor; after a fix: systemctl reload-or-restart pvedaemon pveproxy pvestatd pvescheduler"
    printf 'pbo: WARNING: %s\n' "$msg" >&2
    log_error "plugin check: $msg"
    _notify high error "pbo: the storage plugin does not load on $(_local_node 2>/dev/null || hostname -s)" "$msg"
    return 0
}

# _integ_id_valid ID: a storage id PVE takes: PVE::JSONSchema::parse_id (the
# check behind the pve-storage-id format): at least 2 characters, a letter
# first, then letters, digits, '-', '_' and '.', and a letter or digit last,
# in either case (so pbo.node1 is one, pbo- and pbo. are not).
readonly INTEG_ID_RULE='at least 2 characters: a letter, then letters, digits, - _ or ., and a letter or digit last'
_integ_id_valid() { [[ ${#1} -ge 2 && "$1" =~ ^[A-Za-z][A-Za-z0-9_.-]*[A-Za-z0-9]$ ]]; }

# _integ_layout → how this pbo is installed, from where it runs: deb (the
# package, /usr/lib/pbo), install.sh (/usr/local/lib/pbo), or source (a
# checkout). The next steps pbo prints are the ones of that layout.
_integ_layout() {
    case "${SELF_DIR:-}" in
        */usr/lib/pbo) printf deb ;;
        */usr/local/lib/pbo) printf install.sh ;;
        *) printf source ;;
    esac
}
# _integ_install_hint MODE → how to install the integration's files (the
# storage plugin, the vzdump hook, the units) on this layout
_integ_install_hint() {
    case "$(_integ_layout)" in
        deb) printf 'apt install pbo-pve-storage' ;;
        install.sh) printf 'run install.sh --integration %s from the pbo source tree' "$1" ;;
        *) printf '%s/install.sh --integration %s' "${SELF_DIR:-.}" "$1" ;;
    esac
}
# _integ_remove_hint → how to remove the storage plugin on this layout
_integ_remove_hint() {
    case "$(_integ_layout)" in
        deb) printf 'apt remove pbo-pve-storage' ;;
        install.sh) printf 'run install.sh --integration standalone from the pbo source tree' ;;
        *) printf '%s/install.sh --integration standalone' "${SELF_DIR:-.}" ;;
    esac
}

# _integ_hook_path → the hook vzdump.conf should name: PBO_VZDUMP_HOOK, else the
# one next to this pbo (install.sh: /usr/local/lib/pbo, package: /usr/lib/pbo),
# else the repo's lib/vzdump-hook.
_integ_hook_path() {
    if [[ -n "${PBO_VZDUMP_HOOK:-}" ]]; then printf '%s' "$PBO_VZDUMP_HOOK"
    elif [[ -e "${SELF_DIR}/vzdump-hook" ]]; then printf '%s' "${SELF_DIR}/vzdump-hook"
    else printf '%s' "${SELF_DIR}/lib/vzdump-hook"; fi
}

# _integ_is_our_hook <path>: one of pbo's hook paths.
_integ_is_our_hook() { _pve_is_our_hook "$1" "$(_integ_hook_path)"; }

# _integ_is_our_line <line>: the marker, or a `script:` line naming one of our hooks.
_integ_is_our_line() {
    [[ "$1" == "$INTEG_HOOK_MARKER" ]] && return 0
    [[ "$1" =~ ^script:[[:space:]]*(.*[^[:space:]])[[:space:]]*$ ]] && _integ_is_our_hook "${BASH_REMATCH[1]}"
}

# _integ_conf_get <key> → the last value of <key> in vzdump.conf (as PVE parses it).
_integ_conf_get() {
    local f="${VZDUMP_CONF:-/etc/vzdump.conf}"
    [[ -r "$f" ]] || return 0
    sed -nE "s/^${1}:[[:space:]]*(.*[^[:space:]])[[:space:]]*\$/\\1/p" "$f" | tail -1
}

# _integ_conf_scripts → every `script:` value in vzdump.conf, in file order.
_integ_conf_scripts() { _pve_conf_scripts "${VZDUMP_CONF:-/etc/vzdump.conf}"; }

# _integ_conf_strip <file>: print <file> without our lines, byte for byte
# otherwise (a last line without a newline stays without one).
_integ_conf_strip() {
    local f="$1" line nl
    [[ -f "$f" ]] || return 0
    while true; do
        if IFS= read -r line; then nl=$'\n'
        else [[ -n "$line" ]] || break; nl=""; fi
        if ! _integ_is_our_line "$line"; then printf '%s%s' "$line" "$nl"; fi
        [[ -n "$nl" ]] || break
    done < "$f"
}

# _integ_conf_drop_script <file> <path>: print <file> without its `script:`
# lines that name <path> (the hook that went into VZDUMP_CHAIN_HOOK), byte
# for byte otherwise, as _integ_conf_strip
_integ_conf_drop_script() {
    local f="$1" p="$2" line nl
    [[ -f "$f" ]] || return 0
    while true; do
        if IFS= read -r line; then nl=$'\n'
        else [[ -n "$line" ]] || break; nl=""; fi
        if ! [[ "$line" =~ ^script:[[:space:]]*(.*[^[:space:]])[[:space:]]*$ && "${BASH_REMATCH[1]}" == "$p" ]]; then
            printf '%s%s' "$line" "$nl"
        fi
        [[ -n "$nl" ]] || break
    done < "$f"
}

# _integ_conf_with_hook <file> <hook>: <file> with exactly one marker + script
# line for <hook>: appended, or put first when the file does not end in a
# newline (so `disable` gives back the same bytes).
_integ_conf_with_hook() {
    local f="$1" hook="$2" tmp
    tmp="$(mktemp)"
    _integ_conf_strip "$f" > "$tmp"
    if [[ ! -s "$tmp" || -z "$(tail -c1 "$tmp")" ]]; then
        cat "$tmp"; printf '%s\nscript: %s\n' "$INTEG_HOOK_MARKER" "$hook"
    else
        printf '%s\nscript: %s\n' "$INTEG_HOOK_MARKER" "$hook"; cat "$tmp"
    fi
    rm -f "$tmp"
}

# _integ_storage_json <id> → {id, present, type, nodes, path, content, disabled, stanza}
# straight from storage.cfg (no pvesh: it is also read in standalone mode, and it
# still shows the stanza when the plugin does not load).
_integ_storage_json() {
    local id="$1" st
    st="$(_pve_cfg_stanza "${PVE_STORAGE_CFG:-/etc/pve/storage.cfg}" "$id")"
    jq -cn --arg id "$id" --arg st "$st" '
        ($st | split("\n") | map(select(test("\\S")))) as $l
        | if ($l | length) == 0 then
            {id:$id, present:false, type:null, nodes:null, path:null, content:null, disabled:false, stanza:null}
          else ($l[0] | sub(":.*$"; "")) as $t
            | ($l[1:] | map(sub("^\\s+"; "") | capture("^(?<k>\\S+)(\\s+(?<v>.*\\S))?\\s*$") | {key:.k, value:(.v // "")}) | from_entries) as $o
            | {id:$id, present:true, type:$t, nodes:($o.nodes // null), path:($o.path // null),
               content:($o.content // null), disabled:(($o | has("disable")) and $o.disable != "0"), stanza:($l | join("\n"))}
          end'
}

# _integ_cfg_pbo_ids → ids of the pbo storages in storage.cfg (no pvesh).
_integ_cfg_pbo_ids() { _pve_cfg_pbo_ids "${PVE_STORAGE_CFG:-/etc/pve/storage.cfg}"; }

# _integ_hook_json → {configured, path, expected, ours, current, foreign_script, executable}
_integ_hook_json() {
    local cur s last="" foreign="" n=0
    cur="$(_integ_hook_path)"
    while IFS= read -r s; do
        [[ -n "$s" ]] || continue
        n=$((n+1)); last="$s"
        _integ_is_our_hook "$s" || [[ -n "$foreign" ]] || foreign="$s"
    done < <(_integ_conf_scripts)
    local ours=false exe=false
    [[ -n "$last" ]] && _integ_is_our_hook "$last" && ours=true
    [[ -n "$last" && -x "$last" ]] && exe=true
    jq -cn --arg conf "${VZDUMP_CONF:-/etc/vzdump.conf}" --arg p "$last" --arg cur "$cur" --arg f "$foreign" \
        --argjson ours "$ours" --argjson exe "$exe" --argjson n "$n" '
        {conf:$conf, configured:($n > 0), path:(if $p == "" then null else $p end), expected:$cur,
         ours:$ours, current:($p == $cur), foreign_script:(if $f == "" then null else $f end), executable:$exe}'
}

# _integ_spool_json → {dir, dump_dir, exists, same_fs_as_cache, staging_dir, staging_same_fs,
#                      files, oldest_age, free_bytes}
_integ_spool_json() {
    local dir="${PVE_SPOOL_DIR%/}" dump now files=0 oldest="" t free same=false ssame=false ex=false
    dump="$dir/dump"; now="$(date +%s)"
    # ingest and the staging rename into the cache: one filesystem and one
    # mount (_same_mount, lib/common.sh: a bind mount of it is not enough)
    _same_mount "$dir" "$CACHE_DIR" && same=true
    _same_mount "$PVE_STAGING_DIR" "$CACHE_DIR" && ssame=true
    if [[ -d "$dump" ]]; then
        ex=true
        while read -r t; do
            [[ -n "$t" ]] || continue
            files=$((files+1)); t="${t%%.*}"
            [[ -z "$oldest" ]] || (( t < oldest )) && oldest="$t"
        done < <(find "$dump" -maxdepth 1 -type f -name 'vzdump-*' ! -name '*.log' ! -name '*.notes' -printf '%T@\n' 2>/dev/null)
    fi
    free="$(df -B1 --output=avail -- "$(_existing_path "$dir")" 2>/dev/null | tail -1 | tr -dc '0-9')"
    jq -cn --arg d "$dir" --arg dd "$dump" --arg sd "$PVE_STAGING_DIR" --argjson ex "$ex" --argjson same "$same" --argjson ssame "$ssame" \
        --argjson files "$files" --arg oldest "$oldest" --arg free "$free" --argjson now "$now" '
        {dir:$d, dump_dir:$dd, exists:$ex, same_fs_as_cache:$same, staging_dir:$sd, staging_same_fs_as_cache:$ssame,
         files:$files, oldest_age:(if $oldest == "" then null else ($now - ($oldest | tonumber)) end),
         free_bytes:(if $free == "" then null else ($free | tonumber) end)}'
}

# _integ_catalog_json → {path, present, age_s, entries, largest_bytes}
_integ_catalog_json() {
    if _catalog_valid "$PBO_CATALOG"; then
        jq -c --arg p "$PBO_CATALOG" --argjson now "$(date +%s)" \
            '{path:$p, present:true, age_s:($now - (.generated // $now)), entries:(.entries | length),
              largest_bytes:([.entries[].size // 0] | max // 0)}' "$PBO_CATALOG"
    else
        jq -cn --arg p "$PBO_CATALOG" '{path:$p, present:false, age_s:null, entries:null, largest_bytes:null}'
    fi
}

# _integ_minute_of_day <job> → the minute of the day the job runs (from next_run,
# else the HH:MM in its schedule), empty when unknown.
_integ_minute_of_day() {
    local nr sch hm
    nr="$(jq -r '.next_run // empty' <<<"$1")"
    if [[ "$nr" =~ ^[0-9]+$ ]]; then hm="$(date -d "@$nr" +%H:%M 2>/dev/null)"
    else
        sch="$(jq -r '.schedule // empty' <<<"$1")"
        [[ "$sch" =~ (^|[[:space:]])([0-9]{1,2}):([0-9]{2})$ ]] && hm="${BASH_REMATCH[2]}:${BASH_REMATCH[3]}"
    fi
    [[ "${hm:-}" =~ ^([0-9]{1,2}):([0-9]{2})$ ]] || return 0
    printf '%s' $(( 10#${BASH_REMATCH[1]} * 60 + 10#${BASH_REMATCH[2]} ))
}

# _integ_near_timers <minute> → "pbo.timer (HH:MM)" etc. for every pbo timer
# of the host's default set (_timers_default_units host: the backup, prune and
# verify) that runs within PVE_JOB_WINDOW_MIN minutes of <minute>
# (around midnight too), at the run closest to it. The times come from the
# configured schedule (SCHEDULE_BACKUP, ...: lib/timers.sh _sched_minutes_r);
# a schedule whose times cannot be worked out is left out. Minutes of the local
# day, as a job's next run is compared (the weekday is not: a weekly prune
# still meets a daily job on its day).
_integ_near_timers() {
    local m="$1" u row ck v tm d best bd out=() win e all rest
    _cfg_int_r PVE_JOB_WINDOW_MIN; win="$_CI_R"
    _sched_ensure
    for u in $(_timers_default_units host); do
        if [[ -z "${_INTEG_TM[$u]+x}" ]]; then
            # what systemd runs, when it says (an override.conf, a pending
            # reload can make it differ from the config), else the config
            _sched_effective_r "$u"
            if [[ -n "$_SE_R" ]]; then
                all='' rest="$_SE_R"
                while [[ -n "$rest" ]]; do
                    e="${rest%%; *}"; [[ "$rest" == *"; "* ]] && rest="${rest#*; }" || rest=''
                    _sched_minutes_r "$e"; all+="${all:+ }$_SM_R"
                done
                _INTEG_TM[$u]="$all"
            else
                row="$(_sched_row_of "$u")"; ck="${row#*|}"; ck="${ck%%|*}"
                _sched_val_r "$ck"; v="$_CS_R"; _SM_R=''
                # a value pbo refuses runs nowhere (the drop-in is not written): no guess
                _cs_validate "$ck" "$v" >/dev/null && _sched_minutes_r "$v"
                _INTEG_TM[$u]="$_SM_R"
            fi
        fi
        best='' bd=''
        for tm in ${_INTEG_TM[$u]}; do
            d=$(( m > tm ? m - tm : tm - m )); (( d > 720 )) && d=$(( 1440 - d ))
            (( d < win )) && [[ -z "$bd" || "$d" -lt "$bd" ]] && { best="$tm"; bd="$d"; }
        done
        [[ -n "$best" ]] && out+=("$u ($(_sched_hm "$best"))")
    done
    (( ${#out[@]} )) && printf '%s' "${out[*]}"
    return 0
}

# _integ_stop_spool_need <vmid...> → bytes: the newest archive of each vmid in the
# catalogue, summed (unknown vmids count 0). A stop-mode job keeps every guest's
# archive in the spool until job-end, so this is what its spool must hold.
_integ_stop_spool_need() {
    (( $# )) && [[ -r "$PBO_CATALOG" ]] || { echo 0; return 0; }
    local ids sz sum=0; ids="$(printf '%s\n' "$@" | jq -Rc 'tonumber? // empty' | jq -cs .)"
    # one size per vmid, summed here: jq prints a large sum as 4e+18, which bash cannot add
    while IFS= read -r sz; do
        [[ "$sz" =~ ^[0-9]+$ ]] && sum=$(( sum + sz ))
    done < <(jq -r --argjson ids "$ids" '[.entries[] | select(.vmid as $v | $ids | index($v))]
        | group_by(.vmid) | .[] | (max_by(.ts).size // 0)' "$PBO_CATALOG" 2>/dev/null)
    echo "$sum"
}

# _integ_jobs_json → the PVE jobs that target a pbo storage on this node, with
# what is wrong with them:
#   [{id, enabled, storage, schedule, next_run, mode, compress, notification_mode,
#     guests[], owns[], problems[], warnings[]}]
# Needs _pve_jobs_load (and _guest_meta_load) in the calling shell. Values a job
# leaves out come from vzdump.conf, then vzdump's defaults.
_integ_jobs_json() {
    local raw dmode dcomp dnm own='{}' id j jout='' mode g stopg near min win
    raw="$(_pve_jobs_json)"
    _cfg_int_r PVE_JOB_WINDOW_MIN; win="$_CI_R"
    dmode="$(_integ_conf_get mode)"; dcomp="$(_integ_conf_get compress)"; dnm="$(_integ_conf_get notification-mode)"
    for id in "${!_PVE_OWNER[@]}"; do own="$(jq -c --arg k "$id" --arg v "${_PVE_OWNER[$id]}" '. + {($k): $v}' <<<"$own")"; done
    while IFS= read -r j; do
        [[ -n "$j" ]] || continue
        mode="$(jq -r --arg d "$dmode" '.mode // (if $d == "" then "snapshot" else $d end)' <<<"$j")"
        stopg=""
        if [[ "$mode" != stop ]]; then
            for g in $(jq -r '.guests[]' <<<"$j"); do [[ "$(_effective_mode "$g")" == stop ]] && stopg+="${stopg:+ }$g"; done
        fi
        near=""; min="$(_integ_minute_of_day "$j")"; [[ -n "$min" ]] && near="$(_integ_near_timers "$min")"
        jout+="$(jq -c --arg mode "$mode" --arg dc "$dcomp" --arg dn "$dnm" --arg stopg "$stopg" --arg near "$near" --arg win "$win" --argjson own "$own" '
            def truthy: . != null and . != false and ((tostring) as $e | $e != "" and $e != "0");
            ((.compress // (if $dc == "" then "0" else $dc end)) | tostring) as $comp
            # GET /cluster/backup returns prune-backups as an object (API2/Backup.pm:158-173);
            # a property string is accepted too. keep-all=1 alone is harmless (vzdump prunes nothing).
            | (.prune_backups | if type == "object" then (to_entries | map("\(.key)=\(.value | if type == "boolean" then (if . then 1 else 0 end) else . end)") | join(","))
                              elif . == null then "" else tostring end) as $pb
            | (.notification_mode // (if $dn == "" then "auto" else $dn end)) as $nm
            | . as $j
            | {id, enabled, storage, schedule, next_run, mode:$mode, compress:$comp, notification_mode:$nm,
               guests, owns:[.guests[] | select($own[.] == $j.id)],
               problems:[
                 (if (.script // "") != "" then "its own hook script (script: \(.script)) replaces pbo'"'"'s vzdump hook: nothing it writes is ingested; to keep that hook, set VZDUMP_CHAIN_HOOK=\(.script) (pbo'"'"'s hook runs it in every phase) and remove the script from the job (pbo never edits jobs.cfg)" else empty end),
                 (if ($comp | IN("0", "none")) | not then "compression \($comp): pbo needs compression none (the hook refuses every guest)" else empty end),
                 (if $pb != "" and $pb != "keep-all=1" then "prune-backups \($pb): retention belongs to pbo (remove it from the job)" else empty end),
                 (if .protected | truthy then "protected: the pbo storage cannot protect a backup (pbo-keep-* tags do)" else empty end),
                 (if $stopg != "" then "guest(s) \($stopg) must be backed up in stop mode (fuse, VZDUMP_STOP_VMIDS or pbo-stop), the job runs \($mode) mode: the hook refuses them" else empty end)],
               warnings:[
                 (if .enabled | not then "disabled" else empty end),
                 (if $nm == "none" then "notification-mode none: nobody hears about a failed job" else empty end),
                 (if $near != "" then "runs within \($win) min of \($near) (PVE_JOB_WINDOW_MIN, SCHEDULE_*): they share the vzdump and repo locks" else empty end)]}' <<<"$j")"$'\n'
    done < <(jq -c '.[]' <<<"$raw")
    printf '%s' "$jout" | jq -cs .
}

# _integ_jobs_json_any → _integ_jobs_json in any mode, in a subshell: standalone
# computes nothing on its own, so the job list is read as if the integration
# were on, without touching this shell's ownership cache.
_integ_jobs_json_any() {
    (
        if _integration_standalone; then _pve_jobs_reset; PBO_INTEGRATION=both _pve_jobs_load; fi
        _pve_jobs_load
        _pve_owner_known || { printf 'null'; exit 0; }
        _integ_jobs_json
    )
}

# _integ_acl_lines <storage id> → one line per ACL entry that gives a principal
# other than root@pam a role with Datastore.* privileges on the storage (on
# /storage/<id>, or propagated from / or /storage). A role pbo cannot look up
# counts. Empty when pveum is missing or fails.
_integ_acl_lines() {
    command -v pveum >/dev/null 2>&1 || return 0
    local acl roles
    acl="$(pveum acl list --output-format json 2>/dev/null)" || return 0
    jq -e 'type == "array"' >/dev/null 2>&1 <<<"$acl" || return 0
    roles="$(pveum role list --output-format json 2>/dev/null)" || roles='[]'
    jq -e 'type == "array"' >/dev/null 2>&1 <<<"$roles" || roles='[]'
    jq -r --arg id "$1" --argjson roles "$roles" '
        ($roles | map(select(type == "object")) | map({key:(.roleid // ""), value:(.privs // "" | tostring)}) | from_entries) as $rp
        | .[] | select(type == "object") | select((.ugid // "") != "root@pam")
        | select(.path == "/storage/\($id)" or ((.path == "/" or .path == "/storage") and (((.propagate // 1) | tostring) != "0")))
        | select(($rp[.roleid] // null) as $p | $p == null or ($p | test("Datastore\\.")))
        | "\(.type // "user") \(.ugid) has role \(.roleid) on \(.path)"' <<<"$acl" 2>/dev/null || true
}

# _integ_recipe_json <storage-json> → {storage_cfg, vzdump_conf, source}: what the
# host's recipe (kept in version control) should hold. The live stanza when
# there is one, else the one `enable` writes.
_integ_recipe_json() {
    jq -c --arg node "$(_local_node)" --arg spool "${PVE_SPOOL_DIR%/}" --arg hook "$(_integ_hook_path)" '
        (if .present and .type == "pbo" then {storage_cfg: .stanza, source: "storage.cfg"}
         else {storage_cfg: ("pbo: \(.id)\n\tcontent backup\n\tnodes \($node)\n\tpath \($spool)"), source: "planned"} end)
        + {vzdump_conf: "script: \($hook)"}' <<<"$1"
}

# --- status ---------------------------------------------------------------------
integrate_status() {
    case "${1:-}" in
        "") ;;
        --json) [[ $# -eq 1 ]] || die "$EX_USAGE" "integrate status [--json]"
                [[ "${JSON_OUTPUT:-0}" == 1 ]] || { JSON_OUTPUT=1; json_open; } ;;
        *) die "$EX_USAGE" "integrate status [--json]" ;;
    esac
    AUDIT_RO_OVERRIDE=1
    _guest_meta_load
    local mode id vj pj sj hj spj cj jj oj rj acl
    mode="$(_integration_mode)"; id="$(_pve_storage_id)"
    vj="$(_integ_versions_json)"
    local present=false loaded=false pp; pp="$(_integ_plugin_path)"
    [[ -f "$pp" ]] && present=true
    _integ_plugin_loads && loaded=true
    pj="$(jq -cn --arg p "$pp" --argjson pr "$present" --argjson l "$loaded" '{path:$p, present:$pr, loaded:$l}')"
    sj="$(_integ_storage_json "$id")"
    hj="$(_integ_hook_json)"
    spj="$(_integ_spool_json)"
    cj="$(_integ_catalog_json)"
    _pve_jobs_load      # here first: the subshell below inherits it (no second pvesh call)
    jj="$(_integ_jobs_json_any)"; [[ -n "$jj" ]] || jj=null
    # ownership as pbo applies it in this mode (standalone: pbo.timer or nobody)
    local g ol=''
    while read -r g; do
        [[ "$g" =~ ^[0-9]+$ ]] || continue
        ol+="$(jq -cn --arg g "$g" --arg o "$(_guest_owner "$g")" '{($g): $o}')"$'\n'
    done < <( { _backup_set_all; _integration_standalone || _pve_owned_guests; } | awk 'NF && !seen[$0]++')
    oj="$(printf '%s' "$ol" | jq -cs 'add // {}')"
    rj="$(_integ_recipe_json "$sj")"
    acl="$(_integ_acl_lines "$id" | jq -R . | jq -cs .)"
    # this node's readiness stamp, and those left from another storage id
    local rdj stale
    rdj="$(_integ_stamp_json "$id")"
    stale="$(_integ_stale_stamps "$id" | jq -R . | jq -cs 'map(select(length > 0))')"
    local out
    out="$(jq -cn --arg mode "$mode" --argjson v "$vj" --argjson p "$pj" --argjson s "$sj" --argjson h "$hj" \
        --argjson sp "$spj" --argjson c "$cj" --argjson j "$jj" --argjson o "$oj" --argjson r "$rj" --argjson acl "$acl" \
        --argjson known "$( _pve_owner_known && echo true || echo false )" --arg err "${_PVE_OWNER_ERR:-}" --arg node "$(_local_node)" \
        --argjson timer "$(systemctl is-enabled "$PBO_CATALOG_TIMER" >/dev/null 2>&1 && echo true || echo false)" \
        --argjson ready "$rdj" --argjson stale "$stale" '
        {status:"ok", ok:true, mode:$mode, node:$node,
         versions:$v, versions_ok:([$v[] | select(.minimum != null) | .ok] | all),
         plugin:$p, storage:($s | del(.stanza)), hook:$h, spool:$sp, catalog:$c, catalog_timer_enabled:$timer,
         jobs:$j, jobs_known:($j != null), ownership:$o, ownership_known:$known,
         ownership_error:(if $err == "" then null else $err end), acl:$acl, recipe:$r,
         ready:$ready, stale_stamps:$stale}')" \
        || die "$EX_SOFTWARE" "integrate status: could not build the view"
    if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then json_emit "$out"; return "$EX_OK"; fi
    # the prepare that writes this node's stamp: the mode in use (else the
    # stamp's, else both), catalogue only as the storage is (doctor's hint too)
    jq -r '
        def yn: if . then "yes" else "no" end;
        def prepm: if .mode != "standalone" then .mode else (.ready.mode // "both") end;
        def prepco: if .storage.present and .storage.type == "pbo" then .storage.path == null else (.ready.catalog_only // false) end;
        def prep: "pbo integrate prepare \(prepm)" + (if prepm == "both" and prepco then " --catalog-only" else "" end);
        "mode:      \(.mode)  (node \(.node))",
        "versions:  " + ([.versions[] | "\(.package) \(.installed // "-")\(if .minimum then (if .ok then " (>= \(.minimum) ok)" else " (NEEDS >= \(.minimum))" end) else "" end)\(if .newer_than_tested then " (newer than tested \(.tested))" else "" end)"] | join(", ")),
        "plugin:    \(.plugin.path): present \(.plugin.present | yn), loaded \(.plugin.loaded | yn)",
        "storage:   \(.storage.id): " + (if .storage.present then "type \(.storage.type), nodes \(.storage.nodes // "all"), path \(.storage.path // "none (catalogue only)"), content \(.storage.content // "-")\(if .storage.disabled then ", DISABLED" else "" end)" else "not configured" end),
        "hook:      " + (if .hook.configured then "script: \(.hook.path) (\(if .hook.ours then "pbo" else "FOREIGN" end), executable \(.hook.executable | yn))" else "no script: line in \(.hook.conf)" end),
        "spool:     \(.spool.dump_dir): \(.spool.files) archive(s)\(if .spool.oldest_age then ", oldest \(.spool.oldest_age)s" else "" end), free \(.spool.free_bytes // "?") bytes, same filesystem as the cache \(.spool.same_fs_as_cache | yn)",
        "catalogue: " + (if .catalog.present then "\(.catalog.entries) archive(s), \(.catalog.age_s)s old" else "none at \(.catalog.path)" end) + ", pbo-catalog.timer enabled \(.catalog_timer_enabled | yn)",
        "ready:     " + (if .ready.ready then "prepared for \(.ready.mode)\(if .ready.catalog_only then " (catalogue only)" else "" end) (\(.ready.path), pbo \(.ready.version // "?"))"
                         elif .ready.present then "NOT READY: " + (.ready.problems | join("; ")) + " (\(prep))"
                         else "not prepared (no \(.ready.path): \(prep))" end),
        (.stale_stamps[] | "ready:     a stamp for another storage id is left: \(.) (rm it)"),
        "jobs:      " + (if .jobs == null then "unknown (\(.ownership_error // "pvesh failed"))" elif (.jobs | length) == 0 then "no PVE job targets a pbo storage" else "" end),
        (.jobs // [] | .[] | "  \(.id) \(if .enabled then "enabled" else "disabled" end), \(.schedule // "-"), mode \(.mode), compress \(.compress), owns \(.owns | join(" ") | if . == "" then "-" else . end)"
            + ([.problems[] | "\n    PROBLEM: \(.)"] | join("")) + ([.warnings[] | "\n    warning: \(.)"] | join(""))),
        "owners:    " + ([.ownership | to_entries[] | "\(.key)=\(.value)"] | join(" ")),
        (.acl[] | "acl:       \(.) (GUI restores are not isolated: keep the storage admin-only)"),
        "",
        "recipe (\(.recipe.source)), /etc/pve/storage.cfg:",
        (.recipe.storage_cfg | split("\n")[] | "  \(.)"),
        "recipe, \(.hook.conf):",
        "  \(.recipe.vzdump_conf)"' <<<"$out"
}

# --- enable / disable ------------------------------------------------------------
# _integ_require_change_rights <what>: host role and root.
_integ_require_change_rights() {
    _is_janitor && die "$EX_CONFIG" "integrate $1: a janitor has no Proxmox (PBO_ROLE=janitor)"
    [[ "$(id -u)" == 0 || "${PBO_INTEGRATE_ALLOW_NONROOT:-0}" == 1 ]] \
        || die "$EX_USAGE" "integrate $1 changes PVE configuration: run it as root"
}

# _integ_lock: one enable/disable at a time.
_integ_lock() {
    [[ -n "$INTEG_LOCK_FD" ]] && return 0
    mkdir -p "$LOCK_DIR" 2>/dev/null || true
    exec {INTEG_LOCK_FD}>>"${LOCK_DIR}/pbo.integrate" || die "$EX_CANTCREAT" "integrate: cannot open ${LOCK_DIR}/pbo.integrate"
    flock -n "$INTEG_LOCK_FD" || die "$EX_TEMPFAIL" "integrate: another 'pbo integrate' is running"
}

# _integ_confirm <question>: --yes, --dry-run, or a yes on a terminal.
_integ_confirm() {
    [[ "${INTEG_YES:-0}" == 1 || "${DRY_RUN:-0}" == 1 ]] && return 0
    [[ -t 0 ]] || die "$EX_USAGE" "integrate: not a terminal, add --yes to confirm ($1)"
    local a; read -r -p "$1 [y/N] " a
    [[ "$a" == [yYjJ]* ]] || die "$EX_USAGE" "integrate: cancelled, nothing was changed"
}

# _integ_run <command...>: run one change, or with --dry-run only say it.
_integ_run() {
    local text; text="$(printf '%q ' "$@")"; text="${text% }"
    INTEG_STEPS+=("run: $text")
    if [[ "${DRY_RUN:-0}" == 1 ]]; then log_info "[dry-run] would run: $text"; return 0; fi
    log_info "integrate: $text"
    "$@"
}

# _integ_write_file <file> <new-content-file>: replace <file> atomically
# (_atomic_write: a temp file in the same directory, flushed to disk before and
# after the rename, mode and owner kept; a new file is 0644), or with
# --dry-run print the diff. No-op when the content is the same. A symlink at
# <file> is replaced by the file, as before (the rename never writes through
# it).
_integ_write_file() {
    local f="$1" new="$2" old d
    if [[ -f "$f" ]] && cmp -s "$f" "$new"; then return 0; fi
    old="$f"; [[ -f "$f" ]] || old=/dev/null
    d="$(diff -u --label "$f" --label "$f (pbo)" "$old" "$new" 2>/dev/null || true)"
    INTEG_STEPS+=("edit: $f"); INTEG_DIFFS+=("$d")
    if [[ "${DRY_RUN:-0}" == 1 ]]; then
        log_info "[dry-run] would change $f:"
        [[ "${JSON_OUTPUT:-0}" == 1 ]] || printf '%s\n' "$d"
        return 0
    fi
    _atomic_write --keep "$f" 0644 < "$new" || die "$EX_CANTCREAT" "integrate: $_AW_ERR"
    log_info "integrate: $f changed"
}

# _integ_set_mode <mode> [<storage id>]: PBO_INTEGRATION in the local config
# file (and in memory), through the config writer's front end (_cfg_change,
# lib/config.sh: the checks of `pbo config set`, the audit record): the key is
# managed by this command, so it is written here (--managed integrate) and
# `pbo config set` refuses it. The local file (PBO_CONFIG_LOCAL): the mode is per node, and
# the cluster-shared file is never written. With a storage id,
# PVE_STORAGE_ID=<id> goes into the same transaction (_integ_pin_id).
_integ_set_mode() {
    local m="$1" pin="${2:-}" cfg="${PBO_CONFIG_LOCAL:-${PBO_CONFIG:-/etc/pbo/config}}" cur rc=0 ops=()
    _cfg_write_ensure
    # the value the local file sets, as the strict reader reads it
    cur="$(_cfg_file_value "$cfg" PBO_INTEGRATION)"
    # already so (a config without the key is standalone)
    if [[ "$cur" != "$m" ]] && ! [[ -z "$cur" && "$m" == standalone && "$(_integration_mode)" == standalone ]]; then
        ops+=(set PBO_INTEGRATION "$m")
    fi
    [[ -z "$pin" ]] || ops+=(set PVE_STORAGE_ID "$pin")
    if (( ${#ops[@]} == 0 )); then PBO_INTEGRATION="$m"; return 0; fi
    local what='' i
    for (( i = 0; i < ${#ops[@]}; i += 3 )); do what+="${what:+, }${ops[i+1]}=${ops[i+2]}"; done
    INTEG_STEPS+=("config: $what in $cfg")
    if [[ "${DRY_RUN:-0}" == 1 ]]; then log_info "[dry-run] would set $what in $cfg"; return 0; fi
    _cfg_change --managed integrate --via integrate "${ops[@]}" || rc=$?
    (( rc == 0 )) || die "$rc" "integrate: cannot write $what to $cfg: $CFGC_ERR"
    PBO_INTEGRATION="$m"; [[ -z "$pin" ]] || PVE_STORAGE_ID="$pin"
    log_info "integrate: $what written to $cfg"
}

# _integ_pin_id <id> → <id> when enable should write it to the local config:
# a per-node id (`pbo-<node>`) that set_defaults derived (lib/config_schema.sh
# _cfgdef_PVE_STORAGE_ID) and no config file or the environment sets. Pinned,
# the node keeps it whatever pmxcfs shows later (a node that leaves the
# cluster, a start while /etc/pve is not mounted), and `pbo config list` shows
# it as configured. `pbo` is never pinned: a single node's config stays as it
# was.
_integ_pin_id() {
    [[ "$1" != pbo ]] || return 0
    [[ "$(_cfg_key_source PVE_STORAGE_ID)" == default ]] || return 0
    printf '%s' "$1"
}

# _integ_nodes_shared <nodes> <node>: a pbo entry whose `nodes` value (blanks
# stripped) is <nodes> serves more nodes than <node> in this cluster: it has no
# `nodes` (every node), or its list names another node. On a single node no
# entry is shared. storage.cfg is one file for the cluster, so a change to such
# an entry (its path, removing it) changes it for those other nodes too.
_integ_nodes_shared() {
    local nodes="$1" node="$2" n
    (( $(_cluster_node_count) > 1 )) || return 1
    [[ -n "$nodes" ]] || return 0
    local IFS=,
    for n in $nodes; do [[ -z "$n" || "$n" == "$node" ]] || return 0; done
    return 1
}

# _integ_sid_hint <id> <node> → how this node gets a storage of its own instead
# of <id>. Unsetting PVE_STORAGE_ID helps only when the derived default is this
# node's own pbo-<node> and not <id>: while a shared entry serves the node, the
# default keeps that entry's id (lib/config_schema.sh _cfgdef_PVE_STORAGE_ID),
# and the unset would change nothing.
_integ_sid_hint() {
    local id="$1" node="$2"
    _cs_default_r PVE_STORAGE_ID
    if [[ "$_CS_R" == "pbo-$node" && "$id" != "pbo-$node" ]]; then
        printf "unset PVE_STORAGE_ID (pbo config unset PVE_STORAGE_ID) for the per-node default pbo-%s, or set a free id" "$node"
    elif [[ "$id" != "pbo-$node" ]]; then
        printf "set PVE_STORAGE_ID=pbo-%s (pbo config set PVE_STORAGE_ID pbo-%s), or another free id" "$node" "$node"
    else
        printf "set PVE_STORAGE_ID to a free id (pbo config set PVE_STORAGE_ID <id>)"
    fi
}

# _integ_storage_other_node <storage-json> <node> <spool> <catalog-only 0|1>
# → why enable must not take over an existing pbo entry, empty when it may. The
# entry's `nodes` leave this node out: it is another node's storage (PVE runs no
# job of this node on it), and converging its path would repoint it. An entry
# that serves other nodes too (no `nodes`, or a list with more than this node,
# in a cluster) may be used as it is, but step 4 must not change its path: the
# path is the same on every node it serves, so setting it to this node's spool
# repoints the others, and --catalog-only deleting it takes their backup target
# away.
_integ_storage_other_node() {
    local sj="$1" node="$2" spool="$3" co="$4" nodes path id
    [[ "$(jq -r '.present and .type == "pbo"' <<<"$sj")" == true ]] || return 0
    id="$(jq -r .id <<<"$sj")"
    nodes="$(jq -r '.nodes // ""' <<<"$sj")"; nodes="${nodes//[[:space:]]/}"
    path="$(jq -r '.path // ""' <<<"$sj")"; path="${path%/}"
    if [[ -n "$nodes" && ",$nodes," != *",$node,"* ]]; then
        printf "storage '%s' belongs to node(s) %s (storage.cfg: nodes %s), not to %s: enabling it here would point it at this node's spool; %s" \
            "$id" "$nodes" "$nodes" "$node" "$(_integ_sid_hint "$id" "$node")"
        return 0
    fi
    _integ_nodes_shared "$nodes" "$node" || return 0
    local who="every node of the cluster"; [[ -z "$nodes" ]] || who="node(s) $nodes"
    if [[ "$co" == 1 && -n "$path" ]]; then
        printf "storage '%s' serves %s with path %s: --catalog-only would delete that path for all of them, and their PVE jobs would lose their backup target; %s" \
            "$id" "$who" "$path" "$(_integ_sid_hint "$id" "$node")"
    elif [[ "$co" == 0 && "$path" != "$spool" ]]; then
        printf "storage '%s' serves %s with path %s, this node's spool is %s: one path cannot be every node's, and changing it would repoint the others; %s" \
            "$id" "$who" "${path:-(none, catalogue only)}" "$spool" "$(_integ_sid_hint "$id" "$node")"
    fi
    return 0
}

# _integ_catalog_timer enable|disable: pbo-catalog.timer through the switch of
# `pbo timers enable|disable` (lib/timers.sh _timers_switch), not a systemctl
# call of its own: enable syncs its schedule drop-in first (its own only, the
# other timers are left as they are) and clears the last-trigger stamp of a
# timer that is not running, every change gets an audit line, and a timer
# already in the wanted state gets no call that changes anything. What changed
# is a step of this command. A failed enable stops it (69); a failed disable
# is a warning.
_integ_catalog_timer() {
    local verb="$1" r u st f m ch ok ne na nx err rst note how
    TM_SYNC=set TM_RETRY="${INTEG_RETRY:-pbo integrate $verb}" _timers_switch "$verb" "$PBO_CATALOG_TIMER" || true
    for r in "${SCHED_RES[@]+"${SCHED_RES[@]}"}"; do
        IFS=$'\x1f' read -r u st f m <<<"$r"
        case "$st" in written|removed|would-write|would-remove) INTEG_STEPS+=("edit: $f") ;; esac
    done
    for r in "${TM_RES[@]+"${TM_RES[@]}"}"; do
        IFS=$'\x1f' read -r u ch ok ne na nx err rst note <<<"$r"
        [[ "$ch" != none ]] || continue
        case "$ch" in enable|disable) how="systemctl $ch --now $u" ;; *) how="systemctl $ch $u" ;; esac
        INTEG_STEPS+=("run: $how")
        # (a change made has its audit line from the switch already)
        [[ "${DRY_RUN:-0}" != 1 ]] || log_info "[dry-run] would run: $how"
        [[ -z "$note" ]] || { INTEG_WARNINGS+=("$note"); log_warn "integrate: $note"; }
        [[ "$ok" != 1 ]] || continue
        [[ "$verb" == enable ]] || { log_warn "integrate: could not disable $u ($err)"; continue; }
        die "$EX_UNAVAILABLE" "integrate: could not enable $u ($err; is it installed? $(_integ_install_hint "${INTEG_MODE:-both}"))"
    done
    return 0
}

# --- the readiness stamp -----------------------------------------------------------
# STATE_DIR/pve-ready.<storage id>: this node is prepared for that pbo storage
# (`pbo integrate prepare`). KEY=VALUE lines, the value the rest of the line:
# version, node, storage, mode, catalog_only, spool, hook, catalog, staging
# (spool and hook empty for a catalogue-only storage). No time: a second
# prepare finds the same content and writes nothing. Root's only (0600), as
# the storage plugin that reads it runs as root; written atomically, never
# through a symlink.

# _integ_stamp_file [ID] → the stamp of storage ID (default: this node's id)
_integ_stamp_file() { printf '%s/pve-ready.%s' "${STATE_DIR%/}" "${1:-$(_pve_storage_id)}"; }

# _integ_stamp_text ID MODE CO(0|1) → the stamp prepare writes now
_integ_stamp_text() {
    local id="$1" mode="$2" co="$3" spool='' hook='' cof=true
    if (( ! co )); then cof=false spool="${PVE_SPOOL_DIR%/}" hook="$(_integ_hook_path)"; fi
    printf '%s\n' "# pbo: this node is prepared for the pbo storage '$id' ('pbo integrate prepare')." \
        "# 'pbo integrate register' and the storage plugin read it; 'pbo integrate disable' removes it." \
        "version=${VERSION:-}" "node=$(_local_node)" "storage=$id" "mode=$mode" "catalog_only=$cof" \
        "spool=$spool" "hook=$hook" "catalog=$PBO_CATALOG" "staging=${PVE_STAGING_DIR%/}"
}

# _integ_stamp_read FILE → _IST (KEY → value); 1 when FILE is no regular file
# (a symlink counts as none) or names no storage.
_integ_stamp_read() {
    local f="$1" l
    declare -gA _IST=()
    [[ -f "$f" && ! -L "$f" && -r "$f" ]] || return 1
    while IFS= read -r l || [[ -n "$l" ]]; do
        [[ "$l" =~ ^([a-z_]+)=(.*)$ ]] && _IST[${BASH_REMATCH[1]}]="${BASH_REMATCH[2]}"
    done < "$f"
    [[ -n "${_IST[storage]:-}" ]]
}

# _integ_stamp_check ID → INTEG_SP: why the stamp of storage ID does not show
# this node ready for it as the config is now (empty: it does); _IST holds
# the stamp. What it checks is what the storage plugin can check without
# running anything: the stamp names this node and this id, its paths are the
# config's, the spool and staging exist, and (unless catalogue only)
# vzdump.conf runs this pbo's hook.
_integ_stamp_check() {
    local id="$1" f spool
    INTEG_SP=()
    f="$(_integ_stamp_file "$id")"
    if ! _integ_stamp_read "$f"; then
        if [[ -L "$f" ]]; then INTEG_SP+=("the readiness stamp $f is a symlink")
        else INTEG_SP+=("there is no readiness stamp $f"); fi
        return 1
    fi
    [[ "${_IST[node]:-}" == "$(_local_node)" ]] || INTEG_SP+=("the stamp was written on node '${_IST[node]:-?}', this is $(_local_node)")
    [[ "${_IST[storage]}" == "$id" ]] || INTEG_SP+=("the stamp is for storage '${_IST[storage]}', not '$id'")
    case "${_IST[mode]:-}" in both|integrated) ;; *) INTEG_SP+=("the stamp names no mode (both or integrated)") ;; esac
    case "${_IST[catalog_only]:-}" in true|false) ;; *) INTEG_SP+=("the stamp does not say whether the storage is catalogue only") ;; esac
    [[ "${_IST[catalog]:-}" == "$PBO_CATALOG" ]] || INTEG_SP+=("the stamp names the catalogue ${_IST[catalog]:-?}, PBO_CATALOG is $PBO_CATALOG")
    [[ "${_IST[staging]:-}" == "${PVE_STAGING_DIR%/}" ]] || INTEG_SP+=("the stamp names the staging directory ${_IST[staging]:-?}, PVE_STAGING_DIR is ${PVE_STAGING_DIR%/}")
    [[ -d "${PVE_STAGING_DIR%/}" ]] || INTEG_SP+=("the staging directory ${PVE_STAGING_DIR%/} is missing")
    if [[ "${_IST[catalog_only]:-}" == false ]]; then
        spool="${PVE_SPOOL_DIR%/}"
        [[ "${_IST[spool]:-}" == "$spool" ]] || INTEG_SP+=("the stamp names the spool ${_IST[spool]:-?}, PVE_SPOOL_DIR is $spool")
        [[ -d "$spool/dump" ]] || INTEG_SP+=("the spool $spool/dump is missing")
        [[ "${_IST[hook]:-}" == "$(_integ_hook_path)" ]] || INTEG_SP+=("the stamp names the hook ${_IST[hook]:-?}, this pbo's is $(_integ_hook_path)")
        [[ "$(jq -r '.configured and .ours and .current' <<<"$(_integ_hook_json)" 2>/dev/null)" == true ]] \
            || INTEG_SP+=("${VZDUMP_CONF:-/etc/vzdump.conf} does not run the hook $(_integ_hook_path)")
    fi
    (( ${#INTEG_SP[@]} == 0 ))
}

# _integ_stamp_write FILE CONTENT: the stamp replaced atomically
# (_atomic_write, 0600), or with --dry-run only said. Nothing is
# written when FILE holds CONTENT already. A symlink at FILE is refused: root
# writes here. STATE_DIR is followed, as the catalogue below it already is (a
# state directory moved to another disk and linked back works as in 0.6).
_integ_stamp_write() {
    local f="$1" want="$2"$'\n' cur=''
    if [[ -f "$f" && ! -L "$f" ]]; then { IFS= read -r -d '' cur < "$f"; } 2>/dev/null || true; fi
    # the same content, root's only: nothing to do (another mode is rewritten)
    [[ "$cur" != "$want" || "$(stat -c %a -- "$f" 2>/dev/null)" != 600 ]] || return 0
    INTEG_STEPS+=("stamp: $f")
    if [[ "${DRY_RUN:-0}" == 1 ]]; then log_info "[dry-run] would write the readiness stamp $f"; return 0; fi
    [[ ! -L "$f" ]] || die "$EX_CANTCREAT" "integrate: $f is a symlink: the readiness stamp is not written through one"
    [[ ! -e "$f" || -f "$f" ]] || die "$EX_CANTCREAT" "integrate: $f exists and is not a regular file"
    if _atomic_write "$f" 0600 < <(printf '%s' "$want"); then
        log_info "integrate: readiness stamp $f written"
        return 0
    fi
    die "$EX_CANTCREAT" "integrate: cannot write the readiness stamp $f ($_AW_ERR)"
}

# _integ_stamp_remove FILE: the stamp goes (disable), or with --dry-run only said.
_integ_stamp_remove() {
    local f="$1"
    [[ -e "$f" || -L "$f" ]] || return 0
    INTEG_STEPS+=("remove: $f")
    if [[ "${DRY_RUN:-0}" == 1 ]]; then log_info "[dry-run] would remove the readiness stamp $f"; return 0; fi
    rm -f -- "$f" || die "$EX_CANTCREAT" "integrate: cannot remove the readiness stamp $f"
    log_info "integrate: readiness stamp $f removed"
}

# _integ_stale_stamps ID → the stamps in STATE_DIR for another storage id
# than ID (left from an earlier PVE_STORAGE_ID), one path per line
_integ_stale_stamps() {
    local f
    for f in "${STATE_DIR%/}"/pve-ready.*; do
        [[ -e "$f" || -L "$f" ]] || continue
        [[ "${f##*/pve-ready.}" == "$1" ]] || printf '%s\n' "$f"
    done
    return 0
}

# _integ_stamp_json ID → {path, present, ready, node, storage, mode, catalog_only,
# spool, hook, catalog, staging, version, problems[]} (integrate status)
_integ_stamp_json() {
    local id="$1" present=false ready=false p
    _integ_stamp_check "$id" && ready=true
    [[ -n "${_IST[storage]:-}" ]] && present=true
    p="$(printf '%s\n' "${INTEG_SP[@]+"${INTEG_SP[@]}"}" | jq -R . | jq -cs 'map(select(length > 0))')"
    jq -cn --arg path "$(_integ_stamp_file "$id")" --argjson present "$present" --argjson ready "$ready" --argjson p "$p" \
        --arg node "${_IST[node]:-}" --arg sid "${_IST[storage]:-}" --arg mode "${_IST[mode]:-}" --arg co "${_IST[catalog_only]:-}" \
        --arg spool "${_IST[spool]:-}" --arg hook "${_IST[hook]:-}" --arg cat "${_IST[catalog]:-}" \
        --arg stg "${_IST[staging]:-}" --arg ver "${_IST[version]:-}" '
        def nz: if . == "" then null else . end;
        {path:$path, present:$present, ready:$ready, node:($node|nz), storage:($sid|nz), mode:($mode|nz),
         catalog_only:(if $co == "" then null else ($co == "true") end), spool:($spool|nz), hook:($hook|nz),
         catalog:($cat|nz), staging:($stg|nz), version:($ver|nz), problems:(if $present then $p else [] end)}'
}

# --- prepare, register, enable ---------------------------------------------------------
# INTEG_ACTION (prepare, register, enable), INTEG_MODE (INTEG_MODE_GIVEN 1: on
# the command line), INTEG_CO (1: catalogue only), INTEG_ID, INTEG_NODE: what
# the running subcommand does. INTEG_PHASE:
# its sub-step now; INTEG_TODO, INTEG_DONE: its pieces, and those in place
# (_integ_die_note); INTEG_RETRY: the command that goes on after a failure.
INTEG_ACTION='' INTEG_MODE='' INTEG_MODE_GIVEN=0 INTEG_CO=0 INTEG_ID='' INTEG_NODE='' INTEG_PHASE='' INTEG_RETRY=''
INTEG_TODO=() INTEG_DONE=()
INTEG_STAMP='' INTEG_GUI=false INTEG_GUI_JSON=null INTEG_GUI_TEXT='' INTEG_JOB_JSON=null INTEG_JOB_TEXT=''

# _integ_item KEY → the piece KEY of the integration, as the messages name it
_integ_item() {
    local conf="${VZDUMP_CONF:-/etc/vzdump.conf}" spool="${PVE_SPOOL_DIR%/}"
    case "$1" in
        catalog) printf 'the catalogue %s' "$PBO_CATALOG" ;;
        dirs)    if (( INTEG_CO )); then printf 'the staging directory %s' "${PVE_STAGING_DIR%/}"
                 else printf 'the spool %s/dump and the staging directory %s' "$spool" "${PVE_STAGING_DIR%/}"; fi ;;
        hook)    if (( INTEG_CO )); then printf "%s without pbo's hook line" "$conf"; else printf 'the hook line in %s' "$conf"; fi ;;
        timer)   printf '%s' "$PBO_CATALOG_TIMER" ;;
        stamp)   printf 'the readiness stamp %s' "$(_integ_stamp_file "$INTEG_ID")" ;;
        storage) printf "storage '%s' in storage.cfg" "$INTEG_ID" ;;
        mode)    printf 'PBO_INTEGRATION=%s' "$INTEG_MODE" ;;
    esac
}
# _integ_plan KEY...: the pieces of this run (INTEG_TODO), none in place yet
_integ_plan() {
    local k
    INTEG_TODO=() INTEG_DONE=()
    for k; do INTEG_TODO+=("$(_integ_item "$k")"); done
}
_integ_done() { INTEG_DONE+=("$(_integ_item "$1")"); }

# _integ_join SEP ITEM... → the items joined by SEP, "nothing" for none
_integ_join() {
    local sep="$1" out='' i; shift
    (( $# )) || { printf 'nothing'; return 0; }
    for i; do out+="${out:+$sep}$i"; done
    printf '%s' "$out"
}

# _integ_die_note: what die() adds to its message while a subcommand changes
# things (PBO_DIE_NOTE): the sub-step that stopped, the pieces in place and
# those not done, and how to go on or back. Every piece it names is one
# doctor reports when it is left like that.
_integ_die_note() {
    local t d hit where
    local -a left=()
    for t in "${INTEG_TODO[@]+"${INTEG_TODO[@]}"}"; do
        hit=0
        for d in "${INTEG_DONE[@]+"${INTEG_DONE[@]}"}"; do [[ "$d" != "$t" ]] || hit=1; done
        (( hit )) || left+=("$t")
    done
    where="pbo integrate $INTEG_ACTION stopped"
    [[ "$INTEG_PHASE" == "$INTEG_ACTION" ]] || where+=" in its $INTEG_PHASE step"
    printf ". %s. In place: %s. Not done: %s. Fix that and run '%s' again (what is in place is kept), or 'pbo integrate disable' to take it back" \
        "$where" "$(_integ_join '; ' "${INTEG_DONE[@]+"${INTEG_DONE[@]}"}")" "$(_integ_join '; ' "${left[@]+"${left[@]}"}")" "$INTEG_RETRY"
}
# _integ_changing / _integ_changed: around the steps that change things: a
# failure there says what is in place (not in a dry run: nothing is)
_integ_changing() { [[ "${DRY_RUN:-0}" == 1 ]] || PBO_DIE_NOTE=_integ_die_note; }
_integ_changed() { PBO_DIE_NOTE=''; }

# _integ_args WHAT ARGS...: the arguments of prepare and enable → INTEG_MODE
# (empty when none is given), INTEG_CO, INTEG_YES, INTEG_CHAIN (--chain-hook:
# move a foreign `script:` of vzdump.conf into VZDUMP_CHAIN_HOOK, _integ_chain_r)
_integ_args() {
    local what="$1" syn
    shift
    syn="integrate $what <both|integrated> [--catalog-only] [--chain-hook] [--yes]"
    [[ "$what" == prepare ]] && syn="integrate prepare [both|integrated] [--catalog-only] [--chain-hook] [--yes]"
    INTEG_MODE='' INTEG_CO=0 INTEG_YES=0 INTEG_MODE_GIVEN=0 INTEG_CHAIN=0 INTEG_CHAIN_PATH=''
    while [[ $# -gt 0 ]]; do
        case "$1" in
            both|integrated) [[ -z "$INTEG_MODE" ]] || die "$EX_USAGE" "integrate $what takes one mode"; INTEG_MODE="$1" INTEG_MODE_GIVEN=1; shift ;;
            --catalog-only) INTEG_CO=1; shift ;;
            --chain-hook) INTEG_CHAIN=1; shift ;;
            --yes|-y) INTEG_YES=1; shift ;;
            standalone) die "$EX_USAGE" "integrate $what standalone: use 'pbo integrate disable'" ;;
            *) die "$EX_USAGE" "$syn (got '$1')" ;;
        esac
    done
    if [[ "$what" == enable && -z "$INTEG_MODE" ]]; then die "$EX_USAGE" "$syn"; fi
    # prepare without a mode: the one in use, else both (and catalogue only
    # when the storage in use is: integrate_prepare looks at it)
    if [[ -z "$INTEG_MODE" ]]; then INTEG_MODE="$(_integration_mode)"; [[ "$INTEG_MODE" != standalone ]] || INTEG_MODE=both; fi
    # integrated = only PVE jobs back up, and a catalogue-only storage cannot be a job's target
    if [[ "$INTEG_MODE" == integrated ]] && (( INTEG_CO )); then
        die "$EX_USAGE" "integrate $what integrated --catalog-only: in integrated mode only PVE jobs back up, and a catalogue-only storage is no backup target; use 'both --catalog-only'"
    fi
    INTEG_CATALOG_ONLY=false; (( ! INTEG_CO )) || INTEG_CATALOG_ONLY=true
    return 0
}

# _integ_begin WHAT: what every changing subcommand starts with: the host role
# and root, a storage id PVE takes (refused before the lock file, a directory
# or the catalogue is made), an absolute spool path, the lock, jq. Sets
# INTEG_ID, INTEG_NODE, INTEG_ACTION.
_integ_begin() {
    local spool="${PVE_SPOOL_DIR%/}"
    INTEG_ACTION="$1"
    _integ_require_change_rights "$1"
    INTEG_ID="$(_pve_storage_id)"
    _integ_id_valid "$INTEG_ID" || die "$EX_CONFIG" "PVE_STORAGE_ID '$INTEG_ID' is not a valid PVE storage id ($INTEG_ID_RULE)"
    [[ "$spool" == /* ]] || die "$EX_CONFIG" "PVE_SPOOL_DIR must be an absolute path (got '$spool')"
    _integ_lock
    command -v jq >/dev/null 2>&1 || die "$EX_UNAVAILABLE" "jq required for integrate"
    INTEG_NODE="$(_local_node)"
    INTEG_STAMP="$(_integ_stamp_file "$INTEG_ID")"
}

# _integ_preflight WHAT: the read-only checks before WHAT (prepare, register,
# enable) changes anything, every failure at once, then 69 and nothing
# changed. register leaves out what prepare made sure of (the DR key and
# repos, the filesystems, the hook script): the stamp stands for it, and
# register checks the stamp first.
_integ_preflight() {
    local what="$1" mode="$INTEG_MODE" co="$INTEG_CO" id="$INTEG_ID" node="$INTEG_NODE"
    local spool="${PVE_SPOOL_DIR%/}" conf="${VZDUMP_CONF:-/etc/vzdump.conf}"
    local fails=() vj why sj hj pp foreign why_other f
    vj="$(_integ_versions_json)"
    why="$(_integ_versions_refusal "$vj")"; [[ -z "$why" ]] || fails+=("$why")
    pp="$(_integ_plugin_path)"
    if [[ ! -f "$pp" ]]; then
        fails+=("the storage plugin $pp is not installed ($(_integ_install_hint "$mode"))")
    elif ! _integ_plugin_loads; then
        fails+=("the storage plugin $pp does not load into PVE::Storage (perl -MPVE::Storage -e 'PVE::Storage::Plugin->lookup(\"pbo\")')")
    fi
    if [[ "$what" != register ]]; then
        [[ -r "$RESTIC_PASSWORD_FILE" ]] || fails+=("the DR key $RESTIC_PASSWORD_FILE is missing (run 'pbo init' first)")
        if [[ -r "$RESTIC_PASSWORD_FILE" ]]; then
            if _catalog_cache_on && ! _restic "$RESTIC_CACHE_REPO" --no-lock cat config >/dev/null 2>&1; then
                fails+=("the cache repo $(_mask_url "$RESTIC_CACHE_REPO") is not readable (pbo init)")
            fi
            if _catalog_offsite_on && ! _restic "$RESTIC_OFFSITE_REPO" --no-lock cat config >/dev/null 2>&1; then
                fails+=("the offsite repo $(_mask_url "$RESTIC_OFFSITE_REPO") is not readable")
            fi
        fi
        if (( ! co )) && ! _same_mount "$spool" "$CACHE_DIR"; then
            fails+=("PVE_SPOOL_DIR $spool is not on the filesystem of CACHE_DIR $CACHE_DIR: $_SM_WHY (ingest renames archives into the cache)")
        fi
        _same_mount "$PVE_STAGING_DIR" "$CACHE_DIR" || fails+=("PVE_STAGING_DIR $PVE_STAGING_DIR is not on the filesystem of CACHE_DIR $CACHE_DIR: $_SM_WHY")
    fi
    sj="$(_integ_storage_json "$id")"
    if [[ "$(jq -r '.present and .type != "pbo"' <<<"$sj")" == true ]]; then
        fails+=("PVE already has a storage '$id' of type $(jq -r .type <<<"$sj"): set PVE_STORAGE_ID to a free id")
    fi
    # storage.cfg is cluster-wide: converging an entry another node uses would
    # point it at this node's spool
    why_other="$(_integ_storage_other_node "$sj" "$node" "$spool" "$co")"
    [[ -z "$why_other" ]] || fails+=("$why_other")
    if [[ "$what" != register ]] && (( ! co )); then
        # a script: line naming a missing hook fails every vzdump on the node
        [[ -x "$(_integ_hook_path)" ]] || fails+=("the vzdump hook $(_integ_hook_path) is missing or not executable ($(_integ_install_hint "$mode"))")
        hj="$(_integ_hook_json)"
        foreign="$(jq -r '.foreign_script // empty' <<<"$hj")"
        if [[ -n "$foreign" ]]; then
            _integ_chain_r "$foreign" || fails+=("$INTEG_CHAIN_WHY")
        fi
    fi
    if (( ${#fails[@]} )); then
        for f in "${fails[@]}"; do log_warn "integrate $what: $f"; done
        die "$EX_UNAVAILABLE" "integrate $what $mode refused, nothing was changed: $(_integ_join '; ' "${fails[@]}")"
    fi
}

# _integ_chain_r <foreign script> → 0 when prepare may put pbo's hook line in
# its place because it goes into the chain (INTEG_CHAIN_PATH set), else 1
# with INTEG_CHAIN_WHY. vzdump runs one hook script, so pbo's would replace
# the operator's: it stays refused, as before, unless the operator agrees to
# chain it (VZDUMP_CHAIN_HOOK, lib/backup.sh): --chain-hook, or a yes on a
# terminal (never without one, and never in a dry run, which only says what
# --chain-hook would do). The script must pass the checks pbo's hook makes
# before it runs it (a path, root's, not writable by others), and only one
# can be chained: another VZDUMP_CHAIN_HOOK already set, or several foreign
# `script:` lines, stay refused.
_integ_chain_r() {
    local f="$1" conf="${VZDUMP_CONF:-/etc/vzdump.conf}" s n=0 a
    INTEG_CHAIN_WHY='' INTEG_CHAIN_PATH=''
    while IFS= read -r s; do
        [[ -n "$s" ]] && ! _integ_is_our_hook "$s" && [[ "$s" != "$f" ]] && n=$((n+1))
    done < <(_integ_conf_scripts)
    local hint="move it into the chain with --chain-hook (pbo's hook then runs it in every phase: VZDUMP_CHAIN_HOOK), or use --catalog-only (no backup target)"
    if (( n )); then
        INTEG_CHAIN_WHY="$conf has more than one foreign script: line; vzdump runs only one, and pbo chains one: leave one ($f), then run this again"; return 1
    fi
    if [[ -n "${VZDUMP_CHAIN_HOOK:-}" && "$VZDUMP_CHAIN_HOOK" != "$f" ]]; then
        INTEG_CHAIN_WHY="$conf runs the hook script $f, and VZDUMP_CHAIN_HOOK already names another one ($VZDUMP_CHAIN_HOOK): pbo chains one hook; merge the two, then set VZDUMP_CHAIN_HOOK to it"; return 1
    fi
    if (( ! INTEG_CHAIN )); then
        if [[ -t 0 && "${DRY_RUN:-0}" != 1 && "$INTEG_YES" != 1 ]]; then
            printf '%s runs its own hook script (script: %s). vzdump runs only one: pbo can run it as the next link of its own hook,\n' "$conf" "$f" >&2
            printf 'in every phase of every backup on this node, with the arguments and environment vzdump gives it (VZDUMP_CHAIN_HOOK=%s).\n' "$f" >&2
            read -r -p "Move it into the chain? [y/N] " a
            [[ "$a" == [yYjJ]* ]] && INTEG_CHAIN=1
        fi
        if (( ! INTEG_CHAIN )); then
            INTEG_CHAIN_WHY="$conf already runs a hook script (script: $f). vzdump runs only one, so pbo's hook would replace it; $hint"; return 1
        fi
    fi
    if ! _chain_hook_check "$f"; then
        INTEG_CHAIN_WHY="$conf runs the hook script $f, which pbo will not chain: $CHK_WHY"; return 1
    fi
    INTEG_CHAIN_PATH="$f"
    return 0
}

# _integ_chain_marker: the state file that records the foreign script: line
# prepare moved into VZDUMP_CHAIN_HOOK (its path). disable restores that line
# only when this file names the hook: a key the operator set by hand never
# becomes a script: of vzdump.conf, which every PVE job on the node would run.
_integ_chain_marker() { printf '%s/integrate.chained-hook' "${STATE_DIR%/}"; }

# _integ_chain_set: VZDUMP_CHAIN_HOOK=<the foreign script> in the local config
# (the key is local-only), through the config writer's front end (_cfg_change),
# before pbo's hook line
# replaces the script in vzdump.conf: a failure leaves vzdump.conf as it was
_integ_chain_set() {
    local f="$INTEG_CHAIN_PATH" cfg="${PBO_CONFIG_LOCAL:-${PBO_CONFIG:-/etc/pbo/config}}" rc=0
    [[ -n "$f" && "${VZDUMP_CHAIN_HOOK:-}" != "$f" ]] || return 0
    _cfg_write_ensure
    INTEG_STEPS+=("config: VZDUMP_CHAIN_HOOK=$f in $cfg")
    if [[ "${DRY_RUN:-0}" == 1 ]]; then log_info "[dry-run] would set VZDUMP_CHAIN_HOOK=$f in $cfg (the script: of ${VZDUMP_CONF:-/etc/vzdump.conf} goes into the chain)"; return 0; fi
    _cfg_change --via integrate set VZDUMP_CHAIN_HOOK "$f" || rc=$?
    (( rc == 0 )) || die "$rc" "integrate: cannot write VZDUMP_CHAIN_HOOK=$f to $cfg: $CFGC_ERR"
    VZDUMP_CHAIN_HOOK="$f"
    audit_log "integrate: VZDUMP_CHAIN_HOOK=$f (the hook script of ${VZDUMP_CONF:-/etc/vzdump.conf}, chained through pbo's hook)"
    log_info "integrate: VZDUMP_CHAIN_HOOK=$f written to $cfg: pbo's hook runs it in every phase"
}

# _integ_prepare_steps: prepare's changes, in their order (the top of this
# file); each piece in place goes to INTEG_DONE
_integ_prepare_steps() {
    local co="$INTEG_CO" spool="${PVE_SPOOL_DIR%/}" conf="${VZDUMP_CONF:-/etc/vzdump.conf}" rc=0 new
    INTEG_PHASE=prepare
    # 1. the catalogue first: without it the storage lists nothing
    if [[ "${DRY_RUN:-0}" == 1 ]]; then
        log_info "[dry-run] would run: pbo catalog refresh → $PBO_CATALOG"
    else
        ( _close_lock_fds; "${SELF_DIR}/pbo" catalog refresh ) >&2 || rc=$?
        (( rc == 0 )) || die "$EX_UNAVAILABLE" "integrate $INTEG_ACTION: the catalogue refresh failed (exit $rc), nothing in PVE was changed"
    fi
    _integ_done catalog
    # 2. directories (before the storage: activate_storage needs its path); the
    # spool and staging lie in the cache: a missing CACHE_DIR first, with its
    # permissions, not as a parent install -d makes on the way
    if [[ "${DRY_RUN:-0}" == 1 && ! -d "$CACHE_DIR" ]]; then
        log_info "[dry-run] would create CACHE_DIR $CACHE_DIR (the permission table's mode)"
    fi
    _cache_dir_ensure "integrate $INTEG_ACTION"
    if (( ! co )) && [[ ! -d "$spool/dump" ]]; then
        _integ_run install -d -m 0755 "$spool" "$spool/dump" || die "$EX_CANTCREAT" "integrate: cannot create $spool/dump"
        [[ "${DRY_RUN:-0}" == 1 ]] || _cache_dir_protect
    fi
    if [[ ! -d "$PVE_STAGING_DIR" ]]; then
        _integ_run install -d -m 0700 "$PVE_STAGING_DIR" || die "$EX_CANTCREAT" "integrate: cannot create $PVE_STAGING_DIR"
    fi
    _integ_done dirs
    # 3. the hook line (--catalog-only: ours goes, a foreign one stays); a
    # foreign one the operator agreed to chain goes into VZDUMP_CHAIN_HOOK
    # first and its line is replaced by ours
    new="$(mktemp)"
    if (( co )); then _integ_conf_strip "$conf" > "$new"
    else
        _integ_chain_set
        if [[ -n "$INTEG_CHAIN_PATH" ]]; then
            _integ_conf_drop_script "$conf" "$INTEG_CHAIN_PATH" > "$new.base"
            _integ_conf_with_hook "$new.base" "$(_integ_hook_path)" > "$new"; rm -f "$new.base"
        else _integ_conf_with_hook "$conf" "$(_integ_hook_path)" > "$new"; fi
    fi
    if [[ -f "$conf" || -s "$new" ]]; then _integ_write_file "$conf" "$new"; fi
    rm -f "$new"
    # what disable may put back: only a script: line prepare moved itself
    if [[ -n "$INTEG_CHAIN_PATH" && "${DRY_RUN:-0}" != 1 ]]; then
        printf '%s\n' "$INTEG_CHAIN_PATH" > "$(_integ_chain_marker)" \
            || log_warn "integrate: cannot record the moved hook script in $(_integ_chain_marker): 'integrate disable' will not put its script: line back"
    fi
    _integ_done hook
    # 4. the catalogue timer
    _integ_catalog_timer enable
    _integ_done timer
    # 5. the stamp, last: from here the plugin lets this node add the storage
    _integ_stamp_write "$INTEG_STAMP" "$(_integ_stamp_text "$INTEG_ID" "$INTEG_MODE" "$co")"
    _integ_done stamp
}

# _integ_gui_r SJ WANT_PATH → INTEG_GUI_JSON, INTEG_GUI_TEXT: what to do in the
# Proxmox GUI so that storage.cfg holds the storage register would add: Add
# when it is not there, Edit with the fields that differ, or nothing. The
# fields are the ones PVE's dialog for a custom storage type shows (ID, Nodes,
# Enable, Content, Path).
_integ_gui_r() {
    local sj="$1" want="$2" id="$INTEG_ID" node="$INTEG_NODE" have hc act=add t f
    local -a fix=()
    if [[ "$(jq -r .present <<<"$sj")" == true ]]; then
        act=edit
        have="$(jq -r '.path // ""' <<<"$sj")"; have="${have%/}"; hc="$(jq -r '.content // ""' <<<"$sj")"
        if [[ "$have" != "$want" ]]; then
            if [[ -n "$want" ]]; then fix+=("Path: $want"); else fix+=("Path: empty (catalogue only)"); fi
        fi
        [[ ",$hc," == *,backup,* ]] || fix+=("Content: backup")
        [[ "$(jq -r .disabled <<<"$sj")" != true ]] || fix+=("Enable: yes")
        (( ${#fix[@]} )) || act=none
    fi
    INTEG_GUI_JSON="$(jq -cn --arg a "$act" --arg id "$id" --arg p "$want" --arg n "$node" --arg f "$(_integ_join $'\n' "${fix[@]+"${fix[@]}"}")" '
        {action:$a, where:(if $a == "add" then "Datacenter -> Storage -> Add -> pbo" elif $a == "edit" then "Datacenter -> Storage -> \($id) -> Edit" else null end),
         id:$id, path:(if $p == "" then null else $p end), nodes:$n, content:"backup", enable:true,
         changes:(if $a == "edit" then ($f | split("\n")) else [] end)}')"
    case "$act" in
        add)
            t="Add the storage in the Proxmox GUI (--gui: storage.cfg was not changed here):"$'\n'
            t+="  Datacenter -> Storage -> Add -> pbo"$'\n'
            t+="    ID:      $id"$'\n'
            if [[ -n "$want" ]]; then t+="    Path:    $want"$'\n'; else t+="    Path:    (empty: catalogue only, no backup target)"$'\n'; fi
            t+="    Nodes:   $node"$'\n'"    Content: backup"$'\n'"    Enable:  yes"$'\n'
            t+="'pbo doctor' warns until storage '$id' is in storage.cfg." ;;
        edit)
            t="Change the storage in the Proxmox GUI (--gui: storage.cfg was not changed here):"$'\n'
            t+="  Datacenter -> Storage -> $id -> Edit"$'\n'
            for f in "${fix[@]}"; do t+="    $f"$'\n'; done
            t+="'pbo doctor' reports the storage until it matches." ;;
        *) t="Storage '$id' is in storage.cfg as pbo needs it: nothing to do in the GUI." ;;
    esac
    INTEG_GUI_TEXT="$t"
}

# _integ_backup_job_r → INTEG_JOB_JSON, INTEG_JOB_TEXT: the Proxmox backup job
# the operator creates (pbo never writes jobs.cfg): this node, the storage,
# compression none, the mode the hook enforces (VZDUMP_MODE), and which guests
# (the backup set, BACKUP_ORDER without pbo-skip). A guest that needs stop
# mode (fuse, VZDUMP_STOP_VMIDS, pbo-stop) in a job of another mode is refused
# by the hook, so it is no guest of that job: it gets a job of its own with
# mode stop (stop_job). In integrated mode "All" would take every guest of the
# node, so the job excludes the stop-mode guests and those pbo leaves alone
# (pbo-skip, not in BACKUP_ORDER); without any, it is All. None for a
# catalogue-only storage.
_integ_backup_job_r() {
    local id="$INTEG_ID" node="$INTEG_NODE" jm="${VZDUMP_MODE:-snapshot}" g guests='' stopg='' snapg='' skipg='' outg='' excl='' sel t
    local -A inset=()
    if (( INTEG_CO )); then
        INTEG_JOB_JSON=null
        INTEG_JOB_TEXT="No backup job: storage '$id' is catalogue only (browse and restore in the GUI, no backup target)."
        return 0
    fi
    _guest_meta_load
    while IFS= read -r g; do
        [[ "$g" =~ ^[0-9]+$ ]] || continue
        inset[$g]=1
        if _guest_skipped "$g"; then skipg+="${skipg:+ }$g"; continue; fi
        guests+="${guests:+ }$g"
        # (a stop-mode job takes them all: no guest needs a job of its own)
        if [[ "$jm" != stop && "$(_effective_mode "$g")" == stop ]]; then stopg+="${stopg:+ }$g"
        else snapg+="${snapg:+ }$g"; fi
    done < <(_backup_set_all)
    if [[ "$INTEG_MODE" == integrated ]]; then
        # the node's guests a BACKUP_ORDER list leaves out: All takes them too
        if [[ -n "${BACKUP_ORDER:-}" && "$BACKUP_ORDER" != auto ]]; then
            while IFS= read -r g; do
                [[ "$g" =~ ^[0-9]+$ && -z "${inset[$g]:-}" ]] || continue
                inset[$g]=1
                if _guest_skipped "$g"; then skipg+="${skipg:+ }$g"; else outg+="${outg:+ }$g"; fi
            done < <(BACKUP_ORDER=auto _backup_set_all)
        fi
        # shellcheck disable=SC2086  # the lists are vmids, one word each
        excl="$(printf '%s\n' $stopg $skipg $outg | sort -n | paste -sd' ' -)"
        if [[ -z "$excl" ]]; then
            sel="All: ${guests:-(no guest found on this node)}, every guest pbo backs up on this node (BACKUP_ORDER, without pbo-skip); a guest no job selects is not backed up"
        else
            sel="All, exclude $excl (PVE's \"Exclude selected VMs\"): ${snapg:-no guest}"
            [[ -z "$stopg" ]] || sel+="; $stopg in a job of their own (below)"
            [[ -z "$skipg" ]] || sel+="; $skipg tagged pbo-skip"
            [[ -z "$outg" ]] || sel+="; $outg not in BACKUP_ORDER"
            sel+="; a guest no job selects is not backed up"
        fi
    else
        sel="the guests the job backs up, of ${snapg:-$( [[ -n "$guests" ]] && echo "(none: every guest needs stop mode)" || echo "(no guest found on this node)")} (BACKUP_ORDER, without pbo-skip$( [[ -z "$stopg" ]] || printf '; %s in a stop-mode job, below' "$stopg")); pbo.timer backs up every guest no job selects"
    fi
    INTEG_JOB_JSON="$(jq -cn --arg n "$node" --arg id "$id" --arg m "$INTEG_MODE" --arg jm "$jm" --arg g "$guests" --arg s "$stopg" --arg x "$excl" '
        def words: split(" ") | map(select(length > 0));
        {where:"Datacenter -> Backup -> Add", node:$n, storage:$id, compression:"none", mode:$jm,
         stop_mode_guests:($s | words), guests:($g | words),
         selection:(if $m != "integrated" then "choose" elif $x == "" then "all" else "exclude" end), exclude:($x | words),
         stop_job:(if $s == "" then null else {mode:"stop", guests:($s | words)} end),
         retention:"none in the job (pbo prunes)"}')"
    t="The backup job to create (pbo never writes jobs.cfg):"$'\n'
    t+="  Datacenter -> Backup -> Add"$'\n'
    t+="    Node:        $node"$'\n'
    t+="    Storage:     $id"$'\n'
    t+="    Compression: none (restic compresses and deduplicates; the hook refuses anything else)"$'\n'
    t+="    Mode:        $jm"
    [[ -z "$stopg" ]] || t+="; guest(s) $stopg must be backed up in stop mode (fuse, VZDUMP_STOP_VMIDS or the pbo-stop tag): the hook refuses them in another mode"
    t+=$'\n'"    Selection:   $sel"$'\n'
    t+="    Retention:   none in the job (pbo prunes)"
    if [[ -n "$stopg" ]]; then
        t+=$'\n'"And a job of their own for the guests that need stop mode (the same, but):"$'\n'
        t+="    Mode:        stop"$'\n'
        t+="    Selection:   $stopg"
    fi
    INTEG_JOB_TEXT="$t"
}

# _integ_register_steps GUI: register's changes, in their order (the top of
# this file); each piece in place goes to INTEG_DONE
_integ_register_steps() {
    local gui="$1" id="$INTEG_ID" node="$INTEG_NODE" sj want_path='' l
    INTEG_PHASE=register
    (( INTEG_CO )) || want_path="${PVE_SPOOL_DIR%/}"
    sj="$(_integ_storage_json "$id")"
    # 1. the storage (--gui: what to do in the GUI, storage.cfg untouched)
    if (( gui )); then
        _integ_gui_r "$sj" "$want_path"
    elif [[ "$(jq -r .present <<<"$sj")" != true ]]; then
        local args=(--content backup --nodes "$node"); [[ -n "$want_path" ]] && args+=(--path "$want_path")
        _integ_run pvesm add pbo "$id" "${args[@]}" || die "$EX_UNAVAILABLE" "integrate: pvesm add pbo $id failed"
    else
        local have_path have_content
        have_path="$(jq -r '.path // ""' <<<"$sj")"; have_path="${have_path%/}"
        have_content="$(jq -r '.content // ""' <<<"$sj")"
        if [[ -n "$want_path" && "$have_path" != "$want_path" ]]; then
            _integ_run pvesm set "$id" --path "$want_path" || die "$EX_UNAVAILABLE" "integrate: pvesm set $id --path failed"
        elif [[ -z "$want_path" && -n "$have_path" ]]; then
            _integ_run pvesm set "$id" --delete path || die "$EX_UNAVAILABLE" "integrate: pvesm set $id --delete path failed"
        fi
        if [[ ",$have_content," != *,backup,* ]]; then
            _integ_run pvesm set "$id" --content backup || die "$EX_UNAVAILABLE" "integrate: pvesm set $id --content failed"
        fi
        if [[ "$(jq -r .disabled <<<"$sj")" == true ]]; then
            _integ_run pvesm set "$id" --delete disable || die "$EX_UNAVAILABLE" "integrate: pvesm set $id --delete disable failed"
        fi
    fi
    (( gui )) || _integ_done storage
    # 2. who else can restore from the GUI (not isolated)
    while IFS= read -r l; do
        [[ -n "$l" ]] || continue
        INTEG_WARNINGS+=("$l on storage '$id': GUI restores are not isolated, keep the storage admin-only")
        log_warn "integrate: ${INTEG_WARNINGS[-1]}"
    done < <(_integ_acl_lines "$id")
    # 3. the mode, last (with a derived per-node storage id pinned beside it)
    _integ_set_mode "$INTEG_MODE" "$(_integ_pin_id "$id")"
    _integ_done mode
    # 4. the job the operator creates
    _integ_backup_job_r
}

# _integ_result <action> <mode>: the outcome (JSON with --json). Besides what
# changed: this node's readiness stamp, whether --gui was given and what to do
# in the GUI then, and the backup job to create (prepare: none yet).
_integ_result() {
    local action="$1" mode="$2" steps diffs warns
    steps="$(printf '%s\n' "${INTEG_STEPS[@]+"${INTEG_STEPS[@]}"}" | jq -R . | jq -cs 'map(select(length > 0))')"
    diffs="$(for d in "${INTEG_DIFFS[@]+"${INTEG_DIFFS[@]}"}"; do jq -cn --arg d "$d" '$d'; done | jq -cs .)"
    warns="$(printf '%s\n' "${INTEG_WARNINGS[@]+"${INTEG_WARNINGS[@]}"}" | jq -R . | jq -cs 'map(select(length > 0))')"
    if [[ "${JSON_OUTPUT:-0}" == 1 ]]; then
        json_emit "$(jq -cn --arg a "$action" --arg m "$mode" --argjson s "$steps" --argjson d "$diffs" --argjson w "$warns" \
            --argjson co "${INTEG_CATALOG_ONLY:-false}" --arg sid "$(_pve_storage_id)" --arg stamp "${INTEG_STAMP:-}" \
            --argjson gui "${INTEG_GUI:-false}" --argjson gs "${INTEG_GUI_JSON:-null}" --argjson job "${INTEG_JOB_JSON:-null}" \
            '{status:(if ($s | length) == 0 then "unchanged" else "ok" end), ok:true, action:$a, mode:$m,
              storage_id:$sid, catalog_only:$co, changed:(($s | length) > 0), steps:$s, diffs:$d, warnings:$w,
              stamp:(if $stamp == "" then null else $stamp end), gui:$gui, gui_steps:$gs, backup_job:$job}')"
        return 0
    fi
    if (( ${#INTEG_STEPS[@]} == 0 )); then
        log_info "integrate $action: nothing to change (mode $mode)"
    elif [[ "${DRY_RUN:-0}" == 1 ]]; then
        log_info "integrate $action: dry run, ${#INTEG_STEPS[@]} change(s) planned, nothing changed"
    else
        log_info "integrate $action: done, mode $mode (${#INTEG_STEPS[@]} change(s))"
    fi
    [[ -z "$INTEG_GUI_TEXT" ]] || printf '%s\n' "$INTEG_GUI_TEXT"
    [[ -z "$INTEG_JOB_TEXT" ]] || printf '%s\n' "$INTEG_JOB_TEXT"
    if [[ "$action" == prepare ]]; then
        local sid; sid="$(_pve_storage_id)"
        # a pbo storage of that id in storage.cfg already (a node set up
        # before 0.7, or registered before): nothing to add
        if jq -e '.present and .type == "pbo"' >/dev/null 2>&1 <<<"$(_integ_storage_json "$sid")"; then
            printf "Storage '%s' is in storage.cfg already: nothing more to add ('pbo integrate status' shows it; 'pbo integrate register' only brings it in line if it differs).\n" "$sid"
        else
            printf "Next: 'pbo integrate register' adds storage '%s' to PVE ('pbo integrate register --gui' prints how to add it in the GUI instead).\n" "$sid"
        fi
    fi
}

# _integ_confirm_text WHAT: the question before WHAT changes anything
_integ_confirm_text() {
    local id="$INTEG_ID" spool="${PVE_SPOOL_DIR%/}" conf="${VZDUMP_CONF:-/etc/vzdump.conf}" cnote=''
    if (( INTEG_CO )); then
        # the hook line goes only when there is one of ours (a downgrade from a full enable)
        cnote="$conf is not touched"
        if [[ -f "$conf" ]] && ! cmp -s -- "$conf" <(_integ_conf_strip "$conf"); then
            cnote="pbo's hook line is removed from $conf (a foreign one stays)"
        fi
    fi
    case "$1" in
        enable)
            if (( INTEG_CO )); then printf "Turn on the Proxmox integration (%s, catalogue only): storage '%s' (browse and restore, no backup target), %s? %s" "$INTEG_MODE" "$id" "$PBO_CATALOG_TIMER" "$cnote"
            else printf "Turn on the Proxmox integration (%s): storage '%s' (backup target, spool %s), the hook line in %s, %s?" "$INTEG_MODE" "$id" "$spool" "$conf" "$PBO_CATALOG_TIMER"; fi ;;
        prepare)
            if (( INTEG_CO )); then printf "Prepare this node for the pbo storage '%s' (%s, catalogue only): the catalogue, the staging directory, %s and the readiness stamp (the storage is not added: 'pbo integrate register' does that)? %s" "$id" "$INTEG_MODE" "$PBO_CATALOG_TIMER" "$cnote"
            else printf "Prepare this node for the pbo storage '%s' (%s): the catalogue, the spool %s, the hook line in %s, %s and the readiness stamp (the storage is not added: 'pbo integrate register' does that)?" "$id" "$INTEG_MODE" "$spool" "$conf" "$PBO_CATALOG_TIMER"; fi ;;
        register)
            if [[ "$INTEG_GUI" == true ]]; then printf "Set PBO_INTEGRATION=%s and print how to add storage '%s' in the GUI (storage.cfg is not changed)?" "$INTEG_MODE" "$id"
            else printf "Add storage '%s' to PVE (%s) and set PBO_INTEGRATION=%s?" "$id" "$( (( INTEG_CO )) && echo "catalogue only" || echo "backup target, spool $spool")" "$INTEG_MODE"; fi ;;
    esac
}

# integrate prepare [both|integrated] [--catalog-only] [--chain-hook] [--yes]
integrate_prepare() {
    _integ_args prepare "$@"
    _integ_begin prepare
    # no mode given: what is in use stays, the mode and a catalogue-only
    # storage too (a pbo storage of this id without a path, as `enable both
    # --catalog-only` made it): a full prepare would make register give it the
    # spool path and turn it into a backup target. A mode given prepares what
    # it says, as before.
    if (( ! INTEG_MODE_GIVEN && ! INTEG_CO )) && [[ "$INTEG_MODE" == both ]] && ! _integration_standalone \
       && [[ "$(jq -r '.present and .type == "pbo" and ((.path // "") == "")' <<<"$(_integ_storage_json "$INTEG_ID")")" == true ]]; then
        INTEG_CO=1 INTEG_CATALOG_ONLY=true
        log_info "integrate prepare: storage '$INTEG_ID' is catalogue only, so is this prepare ('pbo integrate prepare both' makes it a backup target)"
    fi
    INTEG_RETRY="pbo integrate prepare $INTEG_MODE$( (( ! INTEG_CO )) || printf ' --catalog-only')"
    _integ_preflight prepare
    _integ_confirm "$(_integ_confirm_text prepare)"
    [[ "${DRY_RUN:-0}" == 1 ]] || audit_log "integrate prepare mode=$INTEG_MODE storage=$INTEG_ID catalog_only=$INTEG_CATALOG_ONLY"
    _integ_plan catalog dirs hook timer stamp
    _integ_changing
    _integ_prepare_steps
    _integ_changed
    _integ_result prepare "$INTEG_MODE"
}

# integrate register [--gui] [--yes]: the mode and catalogue-only come from the
# stamp prepare wrote, which must show this node ready for this storage id
# (else 78, nothing changed)
integrate_register() {
    local gui=0
    INTEG_YES=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --gui) gui=1; shift ;;
            --yes|-y) INTEG_YES=1; shift ;;
            *) die "$EX_USAGE" "integrate register [--gui] [--yes] (got '$1')" ;;
        esac
    done
    INTEG_GUI=false; (( ! gui )) || INTEG_GUI=true
    _integ_begin register
    if ! _integ_stamp_check "$INTEG_ID"; then
        local pm=''; [[ "${_IST[mode]:-}" == both || "${_IST[mode]:-}" == integrated ]] && pm=" ${_IST[mode]}"
        [[ "${_IST[catalog_only]:-}" != true ]] || pm+=" --catalog-only"
        die "$EX_CONFIG" "integrate register: this node is not prepared for storage '$INTEG_ID' ($(_integ_join '; ' "${INTEG_SP[@]}")): run 'pbo integrate prepare$pm' first; nothing was changed"
    fi
    INTEG_MODE="${_IST[mode]}" INTEG_CO=0
    [[ "${_IST[catalog_only]}" != true ]] || INTEG_CO=1
    INTEG_CATALOG_ONLY=false; (( ! INTEG_CO )) || INTEG_CATALOG_ONLY=true
    INTEG_RETRY="pbo integrate register$( (( ! gui )) || printf ' --gui')"
    _integ_preflight register
    _integ_confirm "$(_integ_confirm_text register)"
    [[ "${DRY_RUN:-0}" == 1 ]] || audit_log "integrate register mode=$INTEG_MODE storage=$INTEG_ID catalog_only=$INTEG_CATALOG_ONLY gui=$INTEG_GUI"
    if (( gui )); then _integ_plan mode; else _integ_plan storage mode; fi
    _integ_changing
    _integ_register_steps "$gui"
    _integ_changed
    _integ_result register "$INTEG_MODE"
}

# integrate enable <both|integrated> [--catalog-only] [--chain-hook] [--yes]: prepare, then
# register, after one preflight and one question
integrate_enable() {
    _integ_args enable "$@"
    _integ_begin enable
    INTEG_RETRY="pbo integrate enable $INTEG_MODE$( (( ! INTEG_CO )) || printf ' --catalog-only')"
    _integ_preflight enable
    _integ_confirm "$(_integ_confirm_text enable)"
    [[ "${DRY_RUN:-0}" == 1 ]] || audit_log "integrate enable mode=$INTEG_MODE storage=$INTEG_ID catalog_only=$INTEG_CATALOG_ONLY"
    _integ_plan catalog dirs hook timer stamp storage mode
    _integ_changing
    _integ_prepare_steps
    _integ_register_steps 0
    _integ_changed
    _integ_result enable "$INTEG_MODE"
}

# integrate disable [--yes]
integrate_disable() {
    INTEG_YES=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --yes|-y) INTEG_YES=1; shift ;;
            *) die "$EX_USAGE" "integrate disable [--yes] (got '$1')" ;;
        esac
    done
    _integ_require_change_rights disable
    _integ_lock
    command -v jq >/dev/null 2>&1 || die "$EX_UNAVAILABLE" "jq required for integrate"
    local id spool="${PVE_SPOOL_DIR%/}" conf="${VZDUMP_CONF:-/etc/vzdump.conf}" sj node snodes
    id="$(_pve_storage_id)"; node="$(_local_node)"
    INTEG_ACTION=disable INTEG_RETRY="pbo integrate disable" INTEG_STAMP="$(_integ_stamp_file "$id")"
    sj="$(_integ_storage_json "$id")"
    snodes="$(jq -r '.nodes // ""' <<<"$sj")"; snodes="${snodes//[[:space:]]/}"
    # another node's storage (a config copied from that node names its pinned
    # id): its jobs are not counted below (they do not serve this node), and
    # `pvesm remove` would delete it for the whole cluster. Refused before any
    # change, so disable stays all-or-nothing, as enable is.
    if [[ "$(jq -r '.present and .type == "pbo"' <<<"$sj")" == true && -n "$snodes" && ",$snodes," != *",$node,"* ]]; then
        die "$EX_CONFIG" "integrate disable: storage '$id' belongs to node(s) $snodes, not $node: removing it here would delete it for the whole cluster. Unset PVE_STORAGE_ID on this node (pbo config unset PVE_STORAGE_ID) and run 'pbo integrate disable' again; nothing was changed"
    fi

    # 1. no enabled PVE job may still write to pbo
    _guest_meta_load
    _pve_jobs_reset; PBO_INTEGRATION=both _pve_jobs_load
    if ! _pve_owner_known; then
        die "$EX_UNAVAILABLE" "integrate disable: cannot tell whether a PVE backup job still uses the pbo storage (${_PVE_OWNER_ERR}); nothing was changed"
    fi
    local busy
    busy="$(jq -r '[.[] | select(.enabled) | "\(if .id == "" then "(no id)" else .id end) (storage \(.storage), guests \(.guests | join(" ") | if . == "" then "none here" else . end))"] | join(", ")' <<<"$_PVE_PBO_JOBS")"
    if [[ -n "$busy" ]]; then
        die "$EX_UNAVAILABLE" "integrate disable: enabled PVE backup job(s) still write to a pbo storage: $busy. Disable them or point them at another storage in Datacenter -> Backup, then run 'pbo integrate disable' again. Nothing was changed."
    fi
    local off; off="$(jq -r '[.[] | select(.enabled | not) | .id] | join(", ")' <<<"$_PVE_PBO_JOBS")"
    _pve_jobs_reset
    _integ_confirm "Turn off the Proxmox integration: storage '$id', $conf, $PBO_CATALOG_TIMER?"
    [[ "${DRY_RUN:-0}" == 1 ]] || audit_log "integrate disable storage=$id"

    # 2. standalone first: from here pbo.timer backs up every guest again
    _integ_set_mode standalone
    # 3. the node is no longer ready for a pbo storage: from here the plugin
    # refuses to add one on it again (a GUI Add while disable runs)
    _integ_stamp_remove "$INTEG_STAMP"

    # 4. the spool must be empty
    local left=()
    if [[ "${DRY_RUN:-0}" == 1 ]]; then
        log_info "[dry-run] would run: pbo ingest --pending"
    elif [[ -d "$spool/dump" ]]; then
        local rc=0
        ( _close_lock_fds; "${SELF_DIR}/pbo" ingest --pending ) >&2 || rc=$?
        (( rc == 0 )) || log_warn "integrate disable: ingest --pending ended with exit $rc"
    fi
    if [[ -d "$spool/dump" ]]; then
        mapfile -t left < <(find "$spool/dump" -maxdepth 1 -type f -name 'vzdump-*' ! -name '*.log' ! -name '*.notes' -printf '%f\n' 2>/dev/null | sort)
    fi
    if (( ${#left[@]} )); then
        if [[ "${DRY_RUN:-0}" == 1 ]]; then
            INTEG_WARNINGS+=("the spool holds ${#left[@]} archive(s) (${left[*]}): disable stops here unless 'pbo ingest --pending' takes them")
            log_warn "integrate: ${INTEG_WARNINGS[-1]}"
        else
            die "$EX_TEMPFAIL" "integrate disable: ${#left[@]} archive(s) are still in the spool $spool/dump (${left[*]}): 'pbo ingest --pending' takes archives older than ${INGEST_PENDING_MIN:-10} minutes; run 'pbo integrate disable' again after that. PBO_INTEGRATION is already standalone; the storage and the hook stay until then."
        fi
    fi

    # 5. our hook line(s) only. The script: line prepare moved into the chain
    # (VZDUMP_CHAIN_HOOK, recorded in the marker) comes back when vzdump.conf
    # is left without one, so PVE jobs keep running it (pbo's own runs reach
    # it through --script, lib/backup.sh). Never a hook prepare did not move,
    # and never one pbo's own checks refuse: it would run as root in every job.
    local new marker mk='' restore=0 why=''
    marker="$(_integ_chain_marker)"
    [[ -f "$marker" ]] && mk="$(head -n 1 -- "$marker" 2>/dev/null)"
    new="$(mktemp)"
    _integ_conf_strip "$conf" > "$new"
    if [[ -n "$mk" ]]; then
        if [[ "${VZDUMP_CHAIN_HOOK:-}" != "$mk" ]]; then
            why="prepare moved the hook script $mk into the chain, but VZDUMP_CHAIN_HOOK is now '${VZDUMP_CHAIN_HOOK:-}'"
        elif grep -qE '^script:' "$new"; then
            why="$conf already runs another hook script"
        elif ! _chain_hook_check "$mk"; then
            why="pbo refuses the hook $mk: $CHK_WHY"
        else
            restore=1
        fi
    elif [[ -n "${VZDUMP_CHAIN_HOOK:-}" ]]; then
        why="VZDUMP_CHAIN_HOOK=$VZDUMP_CHAIN_HOOK was not moved there by 'pbo integrate prepare --chain-hook'"
    fi
    if (( restore )); then
        if [[ ! -s "$new" || -z "$(tail -c1 "$new")" ]]; then printf 'script: %s\n' "$mk" >> "$new"
        else printf '\nscript: %s\n' "$mk" >> "$new"; fi
        log_info "integrate disable: $conf runs the chained hook $mk again (script:), as before 'pbo integrate prepare --chain-hook'"
    elif [[ -n "$why" ]]; then
        INTEG_WARNINGS+=("$conf gets no script: line for the chained hook ($why): PVE jobs no longer run it; pbo's own backups still do")
        log_warn "integrate disable: ${INTEG_WARNINGS[-1]}"
    fi
    # no vzdump.conf is created unless a line is put back
    if [[ -f "$conf" ]] || (( restore )); then _integ_write_file "$conf" "$new"; fi
    rm -f "$new"
    [[ "${DRY_RUN:-0}" == 1 ]] || rm -f -- "$marker"

    # 6. the restore side: mount off, staging empty
    if _catalog_mount_active; then
        _integ_run systemctl stop "$PBO_MOUNT_UNIT" || log_warn "integrate: could not stop $PBO_MOUNT_UNIT"
    fi
    if [[ -d "$PVE_STAGING_DIR" && ! -L "$PVE_STAGING_DIR" ]]; then
        local staged=()
        mapfile -t staged < <(find "$PVE_STAGING_DIR" -maxdepth 1 -mindepth 1 \( -type f -o -type l \) -name 'vzdump-*' 2>/dev/null | sort)
        (( ${#staged[@]} )) && { _integ_run rm -f -- "${staged[@]}" || log_warn "integrate: could not empty $PVE_STAGING_DIR"; }
    fi

    # 7. the storage. One that serves other nodes too (no `nodes`, or a list
    # with others, in a cluster) is cluster-wide: removing it would take it from
    # them while they still run in integration mode. This node is taken off its
    # `nodes` instead, so only the last node removes it.
    local others=''
    if [[ "$(jq -r '.present and .type == "pbo"' <<<"$sj")" == true ]] && _integ_nodes_shared "$snodes" "$node"; then
        local n
        if [[ -n "$snodes" ]]; then
            for n in ${snodes//,/ }; do [[ "$n" == "$node" ]] || others+="${others:+,}$n"; done
        else
            while IFS= read -r n; do [[ -z "$n" || "$n" == "$node" ]] || others+="${others:+,}$n"; done < <(_cluster_node_names)
        fi
    fi
    if [[ -n "$others" ]]; then
        _integ_run pvesm set "$id" --nodes "$others" || die "$EX_UNAVAILABLE" "integrate disable: pvesm set $id --nodes $others failed (PBO_INTEGRATION is standalone, the hook line is gone; run 'pbo integrate disable' again)"
        INTEG_WARNINGS+=("storage '$id' serves other nodes too: it stays for node(s) $others (storage.cfg: nodes $others), this node is no longer one of them")
        log_warn "integrate: ${INTEG_WARNINGS[-1]}"
    elif [[ "$(jq -r '.present and .type == "pbo"' <<<"$sj")" == true ]] && _integ_nodes_shared "$snodes" "$node"; then
        # shared, but the member list names no other node: not removed blind
        INTEG_WARNINGS+=("storage '$id' serves every node of the cluster and the member list names no other node: left in storage.cfg; remove it with 'pvesm remove $id' once no node uses it")
        log_warn "integrate: ${INTEG_WARNINGS[-1]}"
    elif [[ "$(jq -r '.present and .type == "pbo"' <<<"$sj")" == true ]]; then
        _integ_run pvesm remove "$id" || die "$EX_UNAVAILABLE" "integrate disable: pvesm remove $id failed (PBO_INTEGRATION is standalone, the hook line is gone; run 'pbo integrate disable' again)"
    elif [[ "$(jq -r .present <<<"$sj")" == true ]]; then
        log_warn "integrate disable: storage '$id' is of type $(jq -r .type <<<"$sj"), not pbo: left alone"
    fi
    [[ -n "$off" ]] && { INTEG_WARNINGS+=("disabled PVE job(s) $off still name a pbo storage: delete them or point them elsewhere in Datacenter -> Backup"); log_warn "integrate: ${INTEG_WARNINGS[-1]}"; }

    # 8. the catalogue timer
    _integ_catalog_timer disable

    _integ_result disable standalone
    if [[ "${JSON_OUTPUT:-0}" != 1 && "${DRY_RUN:-0}" != 1 ]]; then
        printf '%s\n' "The storage plugin is still installed (harmless while no storage uses it). To remove it: $(_integ_remove_hint)"
    fi
}

# --- doctor ----------------------------------------------------------------------
# _doctor_integ_unfinished ID: standalone, no pbo storage for this node in
# storage.cfg, but pbo's hook line in vzdump.conf or this node's readiness
# stamp: an unfinished
# `pbo integrate prepare` or `enable` (or a register that failed). A WARN with
# the exact fix: harmless as it is (the hook does nothing for another
# storage), but the node looks half set up.
_doctor_integ_unfinished() {
    local id="$1" hj f fix
    local -a what=()
    hj="$(_integ_hook_json)"; f="$(_integ_stamp_file "$id")"
    [[ "$(jq -r '.configured and .ours' <<<"$hj")" != true ]] \
        || what+=("pbo's hook line in ${VZDUMP_CONF:-/etc/vzdump.conf} (script: $(jq -r .path <<<"$hj"))")
    ! _integ_stamp_read "$f" || what+=("the readiness stamp $f")
    (( ${#what[@]} )) || return 0
    if _integ_stamp_check "$id"; then
        fix="finish it with 'pbo integrate register' (or 'pbo integrate register --gui' to add the storage in the GUI)"
    else
        fix="finish it with 'pbo integrate enable both' (or integrated)"
    fi
    _di_warn "$(_integ_join ' and ' "${what[@]}"), but no pbo storage for this node in ${PVE_STORAGE_CFG:-/etc/pve/storage.cfg} and PBO_INTEGRATION=standalone: an unfinished 'pbo integrate prepare' or 'enable'; $fix, or take it back with 'pbo integrate disable'"
}

# _doctor_integ_unregistered ID MODE → the WARN for a mode that is set while
# storage ID is not in storage.cfg: how to add it (register, or in the GUI
# with the exact fields), or to prepare this node first when it is not ready
_doctor_integ_unregistered() {
    local id="$1" mode="$2" path="${PVE_SPOOL_DIR%/}" how
    if _integ_stamp_check "$id"; then
        [[ "${_IST[catalog_only]:-}" != true ]] || path="(empty: catalogue only)"
        how="add it with 'pbo integrate register', or in the GUI: Datacenter -> Storage -> Add -> pbo (ID $id, Path $path, Nodes $(_local_node), Content backup)"
    else
        how="this node is not prepared ($(_integ_join '; ' "${INTEG_SP[@]}")): 'pbo integrate enable $mode' prepares it and adds the storage (or 'pbo integrate prepare $mode', then add it in the GUI: Datacenter -> Storage -> Add -> pbo, ID $id, Path $path, Nodes $(_local_node), Content backup)"
    fi
    printf "storage '%s' is not in %s yet, PBO_INTEGRATION=%s: no PVE backup job can write to it until it is; %s" \
        "$id" "${PVE_STORAGE_CFG:-/etc/pve/storage.cfg}" "$mode" "$how"
}

# _doctor_chain_hook: doctor's lines for VZDUMP_CHAIN_HOOK (lib/backup.sh), in
# any mode (it runs for pbo's own backups in standalone too); uses the
# _di_bad/_di_warn of _doctor_integration_setup and its ok/bad/warn
#   FAIL  the hook is refused (not a path, missing, not root's, writable by
#         others, pbo's own): every backup it is chained into fails
#   WARN  the integration is on but vzdump.conf does not run pbo's hook, so
#         PVE jobs do not reach the chained hook through it
#   OK    the hook, and which backups run it
_doctor_chain_hook() {
    local h="${VZDUMP_CHAIN_HOOK:-}" hj
    [[ -n "$h" ]] || return 0
    if ! _chain_hook_check "$h"; then
        _di_bad "VZDUMP_CHAIN_HOOK refused: $CHK_WHY; every backup it is chained into fails until it is fixed (pbo's own backups$( [[ "$mode" == standalone ]] || printf ', and every PVE backup job on this node'))"
        return 0
    fi
    if [[ "$mode" == standalone ]]; then
        # pbo's own vzdump gets --script <pbo's hook>, which replaces the
        # script: of vzdump.conf for those runs: a different hook there no
        # longer runs for pbo's backups (it did before the key was set)
        local f
        f="$(jq -r '.foreign_script // empty' <<<"$(_integ_hook_json)")"
        if [[ -n "$f" && "$f" != "$h" && "$(readlink -f -- "$f" 2>/dev/null)" != "$(readlink -f -- "$h" 2>/dev/null)" ]]; then
            _di_warn "${VZDUMP_CONF:-/etc/vzdump.conf} runs the hook script $f, but pbo's own backups run VZDUMP_CHAIN_HOOK=$h instead (vzdump --script replaces it): set VZDUMP_CHAIN_HOOK to a hook that runs both"
            return 0
        fi
        DI_LINES+=("$ok  chained vzdump hook $h: pbo's own backups run it (vzdump --script pbo's hook); PVE jobs run ${VZDUMP_CONF:-/etc/vzdump.conf}'s script: as before")
        return 0
    fi
    hj="$(_integ_hook_json)"
    if [[ "$(jq -r '.configured and .ours' <<<"$hj")" == true ]]; then
        DI_LINES+=("$ok  chained vzdump hook $h: pbo's hook runs it in every phase of every backup on this node")
    else
        _di_warn "VZDUMP_CHAIN_HOOK=$h, but ${VZDUMP_CONF:-/etc/vzdump.conf} does not run pbo's hook: PVE jobs do not run it through pbo ('pbo integrate prepare $mode')"
    fi
}

# _doctor_integration_setup <ok> <bad> <warn>: the setup half of doctor's
# integration section (lib/ownership.sh _doctor_integration calls it). Appends to
# DI_LINES / DI_PROBLEMS / DI_WARNS.
#   standalone: WARN when storage.cfg still has a pbo storage for this node (no
#           pvesh call); without one, WARN when pbo's hook line or this node's
#           readiness stamp is there (an unfinished prepare or enable), with the fix
#   any mode: WARN for a readiness stamp of another storage id than this
#           node's (left from an earlier PVE_STORAGE_ID)
#   otherwise:
#     FAIL  PVE older than the minimum; plugin missing or not loadable; storage
#           of another type; with a spool path: the hook missing,
#           foreign or not executable, the path not PVE_SPOOL_DIR, the spool on
#           another filesystem than the cache, spool archives or failed offsite
#           copies of ingested snapshots older than 24 h;
#           an enabled pbo job with its own script, compression, prune-backups or
#           protected, or a stop-mode guest in a job of another mode
#     WARN  the storage not in storage.cfg (PBO_INTEGRATION is written last,
#           also by `register --gui`: the GUI path and the register command);
#           a readiness stamp that no longer matches the config, or whose
#           catalogue-only differs from the storage (register would change it);
#           PVE newer than the tested set; no catalogue or an old one; a disabled
#           pbo job; notification-mode none; a job within an hour of a pbo timer;
#           ACLs for others than root; less spool space than the largest archive,
#           or than a stop-mode job's guests together
_doctor_integration_setup() {
    local ok="$1" bad="$2" warn="$3" mode id
    mode="$(_integration_mode)"; id="$(_pve_storage_id)"
    _di_bad()  { DI_LINES+=("$bad  $1"); DI_PROBLEMS=$((DI_PROBLEMS+1)); }
    _di_warn() { DI_LINES+=("$warn  $1"); DI_WARNS=$((DI_WARNS+1)); }
    # stamps of another storage id: nothing reads them, the plugin would
    # take one for a node ready for that id
    local sf
    while IFS= read -r sf; do
        [[ -n "$sf" ]] || continue
        _di_warn "the readiness stamp $sf is for storage '${sf##*/pve-ready.}', this node's storage id is '$id' (PVE_STORAGE_ID): left from an earlier id, remove it: rm $sf"
    done < <(_integ_stale_stamps "$id")
    _doctor_chain_hook
    if [[ "$mode" == standalone ]]; then
        # the pbo storages that serve this node (no `nodes`, or a list with
        # it): storage.cfg is the cluster's, another node's entry says nothing
        # about this one (and must not hide its unfinished prepare)
        local ids='' s sn node; node="$(_local_node)"
        while IFS= read -r s; do
            [[ -n "$s" ]] || continue
            sn="$(jq -r '.nodes // ""' <<<"$(_integ_storage_json "$s")")"; sn="${sn//[[:space:]]/}"
            [[ -z "$sn" || ",$sn," == *",$node,"* ]] && ids+="${ids:+ }$s"
        done < <(_integ_cfg_pbo_ids)
        [[ -z "$ids" ]] || _di_warn "storage.cfg has a pbo storage ($ids) but PBO_INTEGRATION=standalone: pbo.timer backs up every guest anyway ('pbo integrate enable both', or 'pbo integrate disable')"
        [[ -n "$ids" ]] || _doctor_integ_unfinished "$id"
        return 0
    fi

    # versions and the plugin
    local vj; vj="$(_integ_versions_json)"
    local why; why="$(_integ_versions_refusal "$vj")"
    [[ -z "$why" ]] || _di_bad "$why"
    local nv; nv="$(jq -r '[.[] | select(.newer_than_tested) | "\(.package) \(.installed) (tested \(.tested))"] | join(", ")' <<<"$vj")"
    [[ -z "$nv" ]] || _di_warn "PVE is newer than the set the plugin was tested with: $nv; run tests/integration/pve-storage.sh --load-only"
    local pp; pp="$(_integ_plugin_path)"
    if [[ ! -f "$pp" ]]; then _di_bad "storage plugin $pp missing ($(_integ_install_hint "$mode"))"
    elif ! _integ_plugin_loads; then _di_bad "storage plugin $pp does not load into PVE::Storage (journalctl -u pvedaemon)"
    else DI_LINES+=("$ok  storage plugin loaded ($pp)"); fi

    # the storage
    local sj path=""
    sj="$(_integ_storage_json "$id")"
    if [[ "$(jq -r .present <<<"$sj")" != true ]]; then
        # PBO_INTEGRATION is written last, also when the storage is to be
        # added in the GUI (register --gui): a step left, not a broken one
        _di_warn "$(_doctor_integ_unregistered "$id" "$mode")"
    elif [[ "$(jq -r .type <<<"$sj")" != pbo ]]; then
        _di_bad "storage '$id' is of type $(jq -r .type <<<"$sj"), not pbo"
    else
        path="$(jq -r '.path // ""' <<<"$sj")"; path="${path%/}"
        local snodes node; snodes="$(jq -r '.nodes // ""' <<<"$sj")"; snodes="${snodes//[[:space:]]/}"; node="$(_local_node)"
        if [[ -n "$snodes" && ",$snodes," != *",$node,"* ]]; then
            _di_bad "storage '$id' is limited to node(s) $snodes, not $node: PVE runs no backup of this node on it ($(_integ_sid_hint "$id" "$node"), then 'pbo integrate enable $mode')"
            path=""
        else
            DI_LINES+=("$ok  storage '$id' (pbo, $( [[ -n "$path" ]] && echo "backup target, spool $path" || echo "catalogue only"))")
        fi
        [[ "$(jq -r .disabled <<<"$sj")" == true ]] && _di_warn "storage '$id' is disabled in PVE"
        # a cluster that still has the one shared id of before 0.6. Only an
        # entry that serves more than this node: one made before 0.6 with
        # `nodes <this node>` is already this node's own storage, and the id
        # rule keeps it.
        local nn; nn="$(_cluster_node_count)"
        if [[ "$id" == pbo ]] && (( nn > 1 )) && _integ_nodes_shared "$snodes" "$node"; then
            _di_warn "storage 'pbo' in a cluster of $nn nodes serves $( [[ -z "$snodes" ]] && echo "every node" || echo "node(s) $snodes"): storage.cfg holds one path for every node it serves, so each node should have its own storage (pbo-$node). To move, on each node in turn: disable or retarget this node's PVE jobs that use 'pbo' (Datacenter -> Backup), 'pbo integrate disable' (it takes this node off the entry's nodes; the last node removes it), 'pbo config set PVE_STORAGE_ID pbo-$node', 'pbo integrate enable $mode', then recreate the jobs for this node with storage pbo-$node by hand (pbo never edits jobs.cfg)"
        fi
    fi

    # the readiness stamp of a registered storage (a node set up before 0.7
    # has none: nothing is said until prepare writes one)
    if [[ "$(jq -r '.present and .type == "pbo"' <<<"$sj")" == true ]] && _integ_stamp_read "$(_integ_stamp_file "$id")"; then
        local rpath; rpath="$(jq -r '.path // ""' <<<"$sj")"
        if _integ_stamp_check "$id"; then
            # the stamp is what the next register converges the storage to
            if [[ "${_IST[catalog_only]}" == false && -z "$rpath" ]]; then
                _di_warn "the readiness stamp $(_integ_stamp_file "$id") says a backup target, storage '$id' is catalogue only (no path): the next 'pbo integrate register' would give it the spool path ${PVE_SPOOL_DIR%/}$( if [[ "$mode" == both ]]; then printf "; 'pbo integrate prepare both --catalog-only' writes the stamp as the storage is (or run register if a backup target is what you want)"; else printf '; integrated mode needs one: run it'; fi)"
            elif [[ "${_IST[catalog_only]}" == true && -n "$rpath" ]]; then
                _di_warn "the readiness stamp $(_integ_stamp_file "$id") says catalogue only, storage '$id' has the path $rpath: the next 'pbo integrate register' would delete it; 'pbo integrate prepare $mode' writes the stamp as the storage is (or run register if catalogue only is what you want)"
            else
                DI_LINES+=("$ok  this node is prepared for storage '$id' (readiness stamp $(_integ_stamp_file "$id"))")
            fi
        else
            _di_warn "the readiness stamp $(_integ_stamp_file "$id") no longer matches this node: $(_integ_join '; ' "${INTEG_SP[@]}"); 'pbo integrate prepare $mode$( [[ -n "$path" ]] || printf ' --catalog-only')' writes it again"
        fi
    fi

    # the backup target: hook and spool
    local hj spj
    hj="$(_integ_hook_json)"; spj="$(_integ_spool_json)"
    if [[ -n "$path" ]]; then
        if [[ "$(jq -r .configured <<<"$hj")" != true ]]; then
            _di_bad "no hook in ${VZDUMP_CONF:-/etc/vzdump.conf}: PVE jobs to '$id' are never ingested ('pbo integrate enable $mode')"
        elif [[ "$(jq -r .ours <<<"$hj")" != true ]]; then
            _di_bad "${VZDUMP_CONF:-/etc/vzdump.conf} runs a foreign hook (script: $(jq -r .path <<<"$hj")): PVE jobs to '$id' are never ingested; 'pbo integrate prepare $mode --chain-hook' moves it into VZDUMP_CHAIN_HOOK and puts pbo's hook line in its place"
        elif [[ "$(jq -r .executable <<<"$hj")" != true ]]; then
            _di_bad "the hook $(jq -r .path <<<"$hj") is missing or not executable: every vzdump on this node fails"
        else
            DI_LINES+=("$ok  vzdump hook $(jq -r .path <<<"$hj")")
        fi
        [[ "$path" == "${PVE_SPOOL_DIR%/}" ]] || _di_bad "storage '$id' has path $path, PVE_SPOOL_DIR is ${PVE_SPOOL_DIR%/}: ingest refuses its archives ('pbo integrate enable $mode' converges it)"
    fi
    if [[ -n "$path" || "$(jq -r .files <<<"$spj")" != 0 ]]; then
        [[ "$(jq -r .same_fs_as_cache <<<"$spj")" == true ]] || _di_bad "the spool ${PVE_SPOOL_DIR%/} is not on CACHE_DIR's filesystem (or reaches it through another mount): ingest cannot rename archives into the cache (another disk: it refuses them; another mount: it copies each one)"
        local age n maxage; n="$(jq -r .files <<<"$spj")"; age="$(jq -r '.oldest_age // 0' <<<"$spj")"
        _cfg_int_r PVE_SPOOL_MAX_AGE; maxage="$_CI_R"
        if (( n > 0 && age > maxage )); then
            _di_bad "$n archive(s) in the spool, the oldest $(( age / 3600 ))h old: ingest failed ('pbo ingest --pending', see the PVE task log)"
        elif (( n > 0 )); then
            _di_warn "$n archive(s) waiting in the spool (ingest --pending takes them)"
        fi
    fi
    # snapshots whose offsite copy failed: in every mode (rdo_doctor, _doctor_copies)

    # the catalogue
    local cj; cj="$(_integ_catalog_json)"
    if [[ "$(jq -r .present <<<"$cj")" != true ]]; then
        _di_warn "no catalogue at $PBO_CATALOG: the PVE storage view fails ('pbo catalog refresh')"
    else
        local cage; cage="$(jq -r .age_s <<<"$cj")"
        if (( cage > ${CATALOG_MAX_AGE:-7200} )); then _di_warn "catalogue is $(( cage / 60 )) min old (> $(( ${CATALOG_MAX_AGE:-7200} / 60 )) min): is pbo-catalog.timer running?"
        else DI_LINES+=("$ok  catalogue $(jq -r .entries <<<"$cj") archive(s), $(( cage / 60 )) min old"); fi
        local big free
        big="$(jq -r '.largest_bytes // 0' <<<"$cj")"; free="$(jq -r '.free_bytes // empty' <<<"$spj")"
        if [[ -n "$path" && -n "$free" ]] && (( free < big )); then
            _di_warn "spool filesystem has $free bytes free, the largest archive is $big bytes: a PVE job may run out of space"
        fi
    fi

    # the jobs (ownership is already loaded by doctor)
    local sfree; sfree="$(jq -r '.free_bytes // empty' <<<"$spj")"
    if _pve_owner_known; then
        local jj j jid
        jj="$(_integ_jobs_json)"
        while IFS= read -r j; do
            [[ -n "$j" ]] || continue
            jid="$(jq -r '.id' <<<"$j")"
            if [[ "$(jq -r .enabled <<<"$j")" == true ]]; then
                while IFS= read -r l; do [[ -n "$l" ]] && _di_bad "PVE job $jid: $l"; done < <(jq -r '.problems[]' <<<"$j")
                # stop mode: every guest's archive waits in the spool until job-end
                if [[ "$(jq -r .mode <<<"$j")" == stop && -n "$path" && -n "$sfree" ]]; then
                    local need gl; gl="$(jq -r '.guests | join(" ")' <<<"$j")"
                    # shellcheck disable=SC2086  # gl is a list of vmids
                    need="$(_integ_stop_spool_need $gl)"
                    (( need > sfree )) && _di_warn "PVE job $jid runs in stop mode: its archives wait in the spool until job-end, about $need bytes for guest(s) $gl (their newest archives), the spool has $sfree bytes free"
                fi
            fi
            while IFS= read -r l; do [[ -n "$l" ]] && _di_warn "PVE job $jid: $l"; done < <(jq -r '.warnings[]' <<<"$j")
        done < <(jq -c '.[]' <<<"$jj" 2>/dev/null)
    fi

    # who can restore from the GUI
    local l
    while IFS= read -r l; do [[ -n "$l" ]] && _di_warn "$l on storage '$id': GUI restores are not isolated, keep the storage admin-only"; done < <(_integ_acl_lines "$id")
    return 0
}

# rdo_integrate <status|enable|disable> ...: the `pbo integrate` dispatcher.
rdo_integrate() {
    local sub="${1:-}"; shift || true
    case "$sub" in
        status)  _is_janitor && die "$EX_CONFIG" "integrate: a janitor has no Proxmox (PBO_ROLE=janitor)"; integrate_status "$@" ;;
        prepare) integrate_prepare "$@" ;;
        register) integrate_register "$@" ;;
        enable)  integrate_enable "$@" ;;
        disable) integrate_disable "$@" ;;
        *) die "$EX_USAGE" "integrate status | prepare [both|integrated] [--catalog-only] [--chain-hook] [--yes] | register [--gui] [--yes] | enable <both|integrated> [--catalog-only] [--chain-hook] [--yes] | disable [--yes]" ;;
    esac
}
