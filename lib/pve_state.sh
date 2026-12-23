# shellcheck shell=bash
# lib/pve_state.sh: what pbo reads of the Proxmox VE side, the one copy of it.
# lib/integrate.sh (`pbo integrate status`, doctor, enable/disable) and
# install.sh (its version check, the plugin load test before and after a copy,
# the closing message that says what is in place) both source this file, so a
# change to how pbo recognises its storage or its hook is made once and the
# two can never disagree about it.
#
# Read only, and self-contained on purpose: install.sh sources it from the
# source tree before anything is installed, so it uses nothing but coreutils,
# sed and awk, reads no config and no global variable. Every path comes in as
# an argument; the callers pass their own (the config's value in pbo, the
# test-mode override in install.sh).

# _pve_ver_ge <a> <b>: a >= b in Debian version order (dpkg when it is there,
# else sort -V, which agrees on the plain x.y.z PVE uses).
_pve_ver_ge() {
    if command -v dpkg >/dev/null 2>&1; then dpkg --compare-versions "$1" ge "$2"
    else [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -1)" == "$2" ]]; fi
}

# _pve_pkg_version <package> [dpkg-query] → the installed version, empty when
# the package is not installed (or dpkg-query is missing).
_pve_pkg_version() {
    local v
    v="$("${2:-dpkg-query}" -W -f='${Version}' "$1" 2>/dev/null)" || v=""
    printf '%s' "$v"
}

# _pve_plugin_loads [check]: PVE::Storage loads the pbo plugin (it knows the
# storage type pbo). With a non-empty <check> (a test hook: a shell command
# that succeeds when the plugin loads) that runs instead. perl gets two
# minutes: PVE::Storage reads /etc/pve, and a node without quorum can make it
# hang; a load test that never returns must not hold an installation or a
# doctor run.
_pve_plugin_loads() {
    if [[ -n "${1:-}" ]]; then
        bash -c "$1" >/dev/null 2>&1; return
    fi
    command -v perl >/dev/null 2>&1 || return 1
    local t=(); command -v timeout >/dev/null 2>&1 && t=(timeout 120)
    "${t[@]}" perl -MPVE::Storage -e 'PVE::Storage::Plugin->lookup("pbo") or die' >/dev/null 2>&1
}

# _pve_cfg_pbo_ids <storage.cfg> → the ids of the storages of type pbo, one
# per line (no pvesh: read in standalone mode too, and when the plugin does not
# load). Every `pbo:` section counts, whatever its id: the list guards the
# removal of the plugin, and a section left behind is one PVE drops at its
# next write of storage.cfg once the plugin is gone.
_pve_cfg_pbo_ids() {
    [[ -r "$1" ]] || return 0
    sed -nE 's/^pbo:[[:space:]]+([^[:space:]]+)[[:space:]]*$/\1/p' "$1"
}

# _pve_cfg_stanza <storage.cfg> <id> → the section of the storage <id> (of any
# type): its header line and its indented property lines, as PVE's section
# config reads them; nothing when there is none.
_pve_cfg_stanza() {
    [[ -r "$1" ]] || return 0
    awk -v id="$2" '
        /^[A-Za-z][A-Za-z0-9_-]*:[ \t]+[^ \t]+[ \t]*$/ { on = ($2 == id); if (on) print; next }
        on && /^[ \t]+[^ \t]/ { print; next }
        { on = 0 }' "$1" 2>/dev/null
    return 0
}

# _pve_conf_scripts <vzdump.conf> → every `script:` value, in file order (PVE
# runs the last one).
_pve_conf_scripts() {
    [[ -r "$1" ]] || return 0
    sed -nE 's/^script:[[:space:]]*(.*[^[:space:]])[[:space:]]*$/\1/p' "$1"
}

# _pve_is_our_hook <path> <expected>...: <path> is pbo's vzdump hook: one of
# the <expected> paths (the hook this pbo installs, as its caller works it out)
# or the hook of either install layout (the package's /usr/lib/pbo, install.sh's
# /usr/local/lib/pbo), so a host that moved from one layout to the other still
# counts its own line.
_pve_is_our_hook() {
    local path="$1" p; shift
    for p in "$@" /usr/lib/pbo/vzdump-hook /usr/local/lib/pbo/vzdump-hook; do
        [[ -n "$p" && "$path" == "$p" ]] && return 0
    done
    return 1
}
