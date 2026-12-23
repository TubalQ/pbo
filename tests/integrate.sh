#!/usr/bin/env bash
export PBO_TESTING=1   # the test hooks count (lib/config_schema.sh CS_TEST_HOOKS)
export PBO_NO_NOTIFY=1   # tests must never reach a real ntfy server
# tests/integrate.sh: `pbo integrate status|prepare|register|enable|disable`
# and doctor's integration checks (lib/integrate.sh, ADR 0006/0007). The order
# of enable is pinned the way the storage plugin's on_add_hook (0.7.1) will
# see it: the pvesm stub runs a hook at `pvesm add` that records the node as
# it is then (the hook line, the readiness stamp, PBO_INTEGRATION) and refuses
# the add without the stamp. A REAL local restic repo;
# PVE (pvesm, pvesh, pveum, dpkg-query) and systemctl are mocked. storage.cfg and
# vzdump.conf are files under run/, the plugin is a stand-in file whose load
# test is PBO_PVE_PLUGIN_CHECK, pmxcfs' member list a file under run/ (one
# node, then a cluster of three for the per-node storage ids). Nothing on the
# host is read or touched: pbo runs as a copy of the entry point that sources
# tests/fixtures/run_dir_guard.sh and stops (99) when a path it resolved lies
# outside run/integrate.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
# the schema defaults of RESTIC_ENV_FILE, NTFY_CREDS_FILE, PBO_SYSTEMD_DIR (the
# timer drop-ins), PBO_PVE_CFS_DIR and PVE_STORAGE_CFG (pmxcfs: the derived
# PVE_STORAGE_ID reads its member list and storage.cfg on every start),
# PBO_PVE_LXC_DIR and PBO_PVE_QEMU_DIR (a guest's current name, read for a
# snapshot that records none) are the machine's own files: point them into
# the checkout, at paths nothing creates
# (a config line still wins)
export RESTIC_ENV_FILE="$PWD/run-none/restic.env" NTFY_CREDS_FILE="$PWD/run-none/ntfy.env" PBO_SYSTEMD_DIR="$PWD/run-none/systemd" \
    PBO_PVE_CFS_DIR="$PWD/run-none/pve" PVE_STORAGE_CFG="$PWD/run-none/pve/storage.cfg" \
    PBO_PVE_LXC_DIR="$PWD/run-none/pve/lxc" PBO_PVE_QEMU_DIR="$PWD/run-none/pve/qemu-server"
ROOT="$PWD"; BIN=./pbo
pass=0; fail=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }
skip() { printf '  SKIP %s\n' "$1"; }
command -v restic >/dev/null 2>&1 || { echo "restic not installed, skipping integrate tests"; exit 77; }

printf 'pbo: integrate tests\n'
RUN="$ROOT/run/integrate"; rm -rf "$RUN"
mkdir -p "$RUN"/{cache,state,log,lock,conf,bin,sysd,plugin,pve,units,none,tree,qemu,mnt}
export RESTIC_ENV_FILE="$RUN/none/restic.env" NTFY_CREDS_FILE="$RUN/none/ntfy.env" PBO_PVE_TEMPLATE_DIR="$RUN/none/templates"
NODE=pve1   # this node, as pmxcfs' member list names it
members() { # members <node count>|none: pmxcfs' member list of a cluster of
    # <count> nodes pve1..pveN (this node first; 1: a single node, which PVE
    # lists as a cluster of one), or none: the shape without a cluster block
    if [[ "$1" == none ]]; then printf '{\n"nodename": "%s",\n"version": 1\n}\n' "$NODE" > "$RUN/pve/.members"; return 0; fi
    local i nl=''
    for (( i = 1; i <= $1; i++ )); do nl+="${nl:+,}"$'\n'"\"pve$i\": { \"id\": $i, \"online\": 1, \"ip\": \"192.0.2.1$i\"}"; done
    printf '{\n"nodename": "%s",\n"version": 4,\n"cluster": { "name": "lab", "version": 3, "nodes": %s, "quorate": 1 },\n"nodelist": {%s\n}\n}\n' "$NODE" "$1" "$nl" > "$RUN/pve/.members"
}
members 1
# the entry point with the guard sourced right before main (lib/ linked)
{ sed '$d' pbo; printf '%s\n' 'source "$SELF_DIR/../../../tests/fixtures/run_dir_guard.sh"'; tail -n 1 pbo; } > "$RUN/tree/pbo"
chmod 755 "$RUN/tree/pbo"; ln -s "$ROOT/lib" "$RUN/tree/lib"
export TEST_RUN="$RUN"; BIN="$RUN/tree/pbo"
install -m 0755 tests/mocks/pct tests/mocks/qm tests/mocks/vzdump tests/mocks/pvesh tests/mocks/pvesm \
    tests/mocks/systemctl tests/mocks/dpkg-query tests/mocks/pveum "$RUN/bin/"
export PATH="$RUN/bin:$PATH" MOCK_CONF_DIR="$RUN/conf" MOCK_LOG="$RUN/calls"
export MOCK_SYSTEMCTL_DIR="$RUN/sysd" MOCK_SYSTEMCTL_ENABLED="" MOCK_STORAGE_CFG="$RUN/storage.cfg"
export PBO_INTEGRATE_ALLOW_NONROOT=1   # enable/disable without root (the suite may run unprivileged)
# the plugin stand-in and its load test: env, not config (a config value beats the env)
export PBO_PVE_PLUGIN_PATH="$RUN/plugin/PboPlugin.pm" PBO_PVE_PLUGIN_CHECK=true
: > "$MOCK_LOG"
printf 'testpass\n' > "$RUN/pass"; chmod 600 "$RUN/pass"
printf '# stand-in for PboPlugin.pm\n' > "$RUN/plugin/PboPlugin.pm"
HOOK="$RUN/tree/lib/vzdump-hook"   # what pbo names from a checkout (no vzdump-hook next to its entry point)
STAMP="$RUN/state/pve-ready.pbo"   # this node's readiness stamp for storage pbo
MARK="# pbo: added by 'pbo integrate enable' (remove with 'pbo integrate disable')"

# the PVE side as it is before pbo: one dir storage, a vzdump.conf with defaults
printf 'dir: local\n\tpath /var/lib/vz\n\tcontent iso,vztmpl,backup\n' > "$RUN/storage.cfg.orig"
printf '# vzdump default settings\n\n#tmpdir: DIR\nmode: snapshot\n' > "$RUN/vzdump.conf.orig"
reset_pve() { cp "$RUN/storage.cfg.orig" "$RUN/storage.cfg"; cp "$RUN/vzdump.conf.orig" "$RUN/vzdump.conf"; rm -f "$RUN"/sysd/* "$RUN"/state/pve-ready.* "$RUN/state/integrate.chained-hook"; }
reset_pve

mkcfg() { { cat <<EOF
CACHE_DIR=$RUN/cache
LOG_DIR=$RUN/log
STATE_DIR=$RUN/state
LOCK_DIR=$RUN/lock
BACKUP_ORDER=auto
LOCAL_REPO=true
OFFSITE_ENABLED=false
RESTIC_CACHE_REPO=$RUN/cache/repo
RESTIC_PASSWORD_FILE=$RUN/pass
RESTIC_CACHE_DIR=$RUN/rcache
NTFY_URL=
NTFY_CREDS_FILE=$RUN/none/ntfy.env
NOTIFY_PVE=false
PBO_CATALOG=$RUN/catalog/index.json
PVE_STORAGE_CFG=$RUN/storage.cfg
PBO_PVE_STORAGE_CFG=$RUN/storage.cfg
VZDUMP_CONF=$RUN/vzdump.conf
VZDUMP_LOCK=$RUN/vzdump.lock
PBO_PVE_CFS_DIR=$RUN/pve
PBO_PVE_LXC_DIR=$RUN/conf
PBO_PVE_QEMU_DIR=$RUN/qemu
PBO_SYSTEMD_DIR=$RUN/units
PBO_PERMS_CONFIG_DIR=$RUN
PBO_PERMS_PARENTS_TOP=$RUN
PVE_CATALOG_MOUNT_DIR=$RUN/mnt/restic
EOF
    for l in "$@"; do echo "$l"; done; } > "$RUN/config"; chmod 600 "$RUN/config"; }
mkcfg
export PBO_CONFIG="$RUN/config"
RESTIC_PASSWORD_FILE="$RUN/pass" RESTIC_CACHE_DIR="$RUN/rcache" restic init --repo "$RUN/cache/repo" >/dev/null 2>&1 || { echo "restic init failed"; exit 1; }

# P <args...>: run pbo, stdout → $out, stderr → $RUN/err, exit → $rc
P()  { out="$($BIN "$@" 2>"$RUN/err")"; rc=$?; }
PJ() { out="$($BIN --json "$@" 2>"$RUN/err")"; rc=$?; }
has() { if jq -e "$2" >/dev/null 2>&1 <<<"$out"; then ok "$1"; else bad "$1: rc=$rc $(head -c 500 <<<"$out") $(tail -3 "$RUN/err")"; fi; }
same() { cmp -s "$2" "$3" && ok "$1" || bad "$1: $(diff "$2" "$3" | head -5)"; }
mode_in_cfg() { sed -nE 's/^PBO_INTEGRATION=(.*)$/\1/p' "$RUN/config" | tail -1; }
n_calls() { grep -c -- "$1" "$MOCK_LOG"; }
snap() { cp "$RUN/storage.cfg" "$RUN/s.before"; cp "$RUN/vzdump.conf" "$RUN/v.before"; cp "$RUN/config" "$RUN/c.before"; }
unchanged() {   # <name>: storage.cfg, vzdump.conf and the config are as in the last snap
    if cmp -s "$RUN/storage.cfg" "$RUN/s.before" && cmp -s "$RUN/vzdump.conf" "$RUN/v.before" && cmp -s "$RUN/config" "$RUN/c.before"; then ok "$1"
    else bad "$1: $(diff "$RUN/s.before" "$RUN/storage.cfg"; diff "$RUN/v.before" "$RUN/vzdump.conf"; diff "$RUN/c.before" "$RUN/config")"; fi
}
doctor_has() {  # <name> <level> <regex>
    if jq -e --arg l "$2" --arg r "$3" 'any(.findings[]; .level == $l and (.message | test($r)))' >/dev/null 2>&1 <<<"$out"; then ok "$1"
    else bad "$1: $(jq -c '[.findings[] | select(.level != "ok") | .message]' <<<"$out" 2>/dev/null | head -c 700)"; fi
}
doctor_lacks() { # <name> <regex>
    if jq -e --arg r "$2" 'any(.findings[]; .level != "ok" and (.message | test($r))) | not' >/dev/null 2>&1 <<<"$out"; then ok "$1"
    else bad "$1: $(jq -c '[.findings[] | select(.level != "ok") | .message]' <<<"$out" 2>/dev/null | head -c 700)"; fi
}

# --- the tested PVE set is the plugin's ---------------------------------------------
want="$(sed -nE "s/^[[:space:]]*'([a-z0-9-]+)' => '([^']+)',.*/\1=\2/p" pve-plugin/PboPlugin.pm | paste -sd' ' -)"
got="$(bash -c 'source lib/integrate.sh; echo "$INTEG_TESTED"' 2>/dev/null)"
[[ -n "$want" && "$want" == "$got" ]] && ok "INTEG_TESTED matches %TESTED in PboPlugin.pm" || bad "tested set: plugin '$want', integrate '$got'"

# --- status (standalone) ------------------------------------------------------------
PJ integrate status
has "status: standalone, versions ok, plugin present+loaded, no storage, no hook" \
    '.ok and .mode == "standalone" and .versions_ok and .plugin.present and .plugin.loaded and (.storage.present | not)
     and (.hook.configured | not) and .spool.files == 0 and (.catalog.present | not) and .jobs == [] and .recipe.source == "planned"'
jq -e --arg h "$HOOK" --arg s "$RUN/cache/spool" '.recipe.vzdump_conf == "script: \($h)" and (.recipe.storage_cfg | test("^pbo: pbo\n\tcontent backup\n\tnodes .+\n\tpath \($s)$"))' >/dev/null 2>&1 <<<"$out" \
    && ok "status: recipe stanza and hook line" || bad "status recipe: $(jq -c .recipe <<<"$out")"
out="$($BIN integrate status --json 2>/dev/null)"
jq -e '.schema == 1 and .command == "integrate" and .mode == "standalone"' >/dev/null 2>&1 <<<"$out" && ok "status --json after the subcommand works too" || bad "status --json: $(head -c 300 <<<"$out")"
P integrate status
grep -q '^mode: *standalone' <<<"$out" && grep -q 'recipe (planned)' <<<"$out" && ok "status: human view" || bad "status human: $out"

# --- dry-run changes nothing -----------------------------------------------------------
snap; : > "$MOCK_LOG"
PJ --dry-run integrate enable both
has "dry-run enable: plans storage, hook, timer and mode" \
    '.ok and .dry_run and .changed and any(.steps[]; test("^run: pvesm add pbo pbo --content backup --nodes .+ --path .+/cache/spool$"))
     and any(.steps[]; test("^edit: .+/vzdump.conf$")) and any(.steps[]; test("systemctl enable --now pbo-catalog.timer"))
     and any(.steps[]; test("PBO_INTEGRATION=both")) and (.diffs[0] | test("\\+script: "))'
unchanged "dry-run enable: storage.cfg, vzdump.conf and config untouched"
[[ "$(n_calls '^pvesm add')" == 0 && "$(n_calls '^systemctl enable')" == 0 && ! -e "$RUN/catalog/index.json" && ! -d "$RUN/cache/spool" && ! -e "$STAMP" ]] \
    && ok "dry-run enable: no pvesm/systemctl change, no catalogue, no spool, no readiness stamp" || bad "dry-run calls: $(cat "$MOCK_LOG")"
jq -e 'any(.steps[]; test("^stamp: .+/pve-ready.pbo$"))' >/dev/null 2>&1 <<<"$out" \
    && ok "dry-run enable: the plan names the readiness stamp" || bad "dry-run stamp step: $(jq -c .steps <<<"$out")"
P --dry-run integrate enable both
grep -q '^+script: ' <<<"$out" && grep -q "^+$MARK" <<<"$out" && ok "dry-run enable: prints the vzdump.conf diff" || bad "dry-run diff: $out"

# --- refusals (nothing changed) ------------------------------------------------------------
snap
P integrate enable both
[[ $rc == 64 ]] && grep -q 'not a terminal, add --yes' "$RUN/err" && ok "enable without --yes off a terminal: refused" || bad "no --yes: rc=$rc $(tail -2 "$RUN/err")"
MOCK_DPKG_VERSIONS="pve-manager=9.2.20 libpve-storage-perl=9.1.17 qemu-server=9.2.20 pve-container=6.1.24" P integrate enable both --yes
[[ $rc == 69 ]] && grep -q 'Proxmox integration needs pve-manager >= 9.2.29 and libpve-storage-perl >= 9.1.18 (installed: 9.2.20, 9.1.17)' "$RUN/err" \
    && grep -q 'nothing was changed' "$RUN/err" && ok "version refusal (EX_UNAVAILABLE, both versions named)" || bad "version refusal: rc=$rc $(tail -2 "$RUN/err")"
MOCK_DPKG_VERSIONS="pve-container=6.1.24" P integrate enable both --yes
[[ $rc == 69 ]] && grep -q '(installed: not installed, not installed)' "$RUN/err" && ok "version refusal: packages missing" || bad "missing pkgs: rc=$rc $(tail -1 "$RUN/err")"
PBO_PVE_PLUGIN_PATH="$RUN/plugin/nope.pm" P integrate enable both --yes
[[ $rc == 69 ]] && grep -qF "nope.pm is not installed ($RUN/tree/install.sh --integration both)" "$RUN/err" && ! grep -q 'apt install' "$RUN/err" \
    && ok "plugin missing: refused, with the install step of this layout (a checkout: its install.sh)" || bad "plugin missing: rc=$rc $(tail -1 "$RUN/err")"
PBO_PVE_PLUGIN_CHECK=false P integrate enable both --yes
[[ $rc == 69 ]] && grep -q 'does not load into PVE::Storage' "$RUN/err" && ok "plugin not loadable: refused" || bad "plugin load: rc=$rc $(tail -1 "$RUN/err")"
# _plugin-check (pbo-pve-storage's postinst, and its file trigger after a PVE
# upgrade): a plugin that loads says so; one that does not gives a loud
# warning and an error log line, never a failing exit; no plugin: nothing
P _plugin-check </dev/null
[[ $rc == 0 && "$out" == *"the storage plugin loads into PVE::Storage"* ]] && ok "_plugin-check: a plugin that loads (exit 0)" || bad "plugin-check ok: rc=$rc $out $(cat "$RUN/err")"
: > "$RUN/log/pbo.log"
PBO_PVE_PLUGIN_CHECK=false P _plugin-check --quiet </dev/null
[[ $rc == 0 && -z "$out" ]] && grep -q 'pbo: WARNING: PVE::Storage does not load the pbo storage plugin' "$RUN/err" && grep -q 'plugin check: PVE::Storage does not load' "$RUN/log/pbo.log" \
    && ok "_plugin-check: a plugin that does not load: a warning on stderr and in the log, still exit 0 (a postinst never fails apt)" || bad "plugin-check fail: rc=$rc $out $(cat "$RUN/err")"
PBO_PVE_PLUGIN_PATH="$RUN/plugin/nope.pm" P _plugin-check --quiet </dev/null
[[ $rc == 0 && -z "$out" && ! -s "$RUN/err" ]] && ok "_plugin-check without the plugin: nothing to check, silent" || bad "plugin-check none: rc=$rc $out $(cat "$RUN/err")"
PBO_VZDUMP_HOOK="$RUN/nohook" P integrate enable both --yes
[[ $rc == 69 ]] && grep -q "the vzdump hook $RUN/nohook is missing or not executable" "$RUN/err" && ok "hook missing: refused (a script: line to nothing fails every vzdump)" || bad "hook missing: rc=$rc $(tail -1 "$RUN/err")"
TEST_ALLOW=/proc/pbo-spool PVE_SPOOL_DIR=/proc/pbo-spool P integrate enable both --yes
[[ $rc == 69 ]] && grep -q 'PVE_SPOOL_DIR /proc/pbo-spool is not on the filesystem of CACHE_DIR' "$RUN/err" && ok "spool on another filesystem: refused" || bad "spool fs: rc=$rc $(tail -1 "$RUN/err")"
# the spool on the cache's filesystem, but through another mount (a bind
# mount: st_dev and stat's %m are the same, yet rename(2) gives EXDEV and
# ingest's mv would copy the archive): refused too (the mount is a test hook;
# the spool exists for it, since a path that does not is judged by its parent)
spool_made=0; [[ -d "$RUN/cache/spool" ]] || { mkdir "$RUN/cache/spool"; spool_made=1; }
PBO_TEST_MOUNT_OF="$RUN/cache/spool=$RUN/bind" P integrate enable both --yes
[[ $rc == 69 ]] && grep -q "PVE_SPOOL_DIR $RUN/cache/spool is not on the filesystem of CACHE_DIR $RUN/cache: the same filesystem through another mount" "$RUN/err" \
    && ok "spool on another mount of the cache's filesystem (a bind mount: rename fails there): refused" || bad "spool bind mount: rc=$rc $(tail -1 "$RUN/err")"
PBO_TEST_MOUNT_OF="$RUN/cache/spool=$RUN/bind" PJ integrate status
[[ "$(jq -r '.spool.same_fs_as_cache' <<<"$out")" == false ]] && ok "integrate status: a spool on another mount is not same_fs_as_cache" || bad "status bind mount: $(jq -c .spool <<<"$out")"
(( ! spool_made )) || rmdir "$RUN/cache/spool"
cp "$RUN/config" "$RUN/config.good"; sed -i "s#^RESTIC_CACHE_REPO=.*#RESTIC_CACHE_REPO=$RUN/norepo#" "$RUN/config"
P integrate enable both --yes
cp "$RUN/config.good" "$RUN/config"
[[ $rc == 69 ]] && grep -q 'cache repo .*norepo is not readable' "$RUN/err" && ok "unreadable repo: refused" || bad "repo: rc=$rc $(tail -1 "$RUN/err")"
printf '\nnfs: pbo\n\tpath /mnt/pve/pbo\n\tcontent backup\n' >> "$RUN/storage.cfg"; snap
P integrate enable both --yes
[[ $rc == 69 ]] && grep -q "PVE already has a storage 'pbo' of type nfs" "$RUN/err" && ok "storage id taken by another type: refused" || bad "id taken: rc=$rc $(tail -1 "$RUN/err")"
unchanged "id taken: nothing changed"
cp "$RUN/storage.cfg.orig" "$RUN/storage.cfg"
printf 'script: /usr/local/bin/my-hook\n' >> "$RUN/vzdump.conf"; cp "$RUN/vzdump.conf" "$RUN/vz.foreign"; snap
P integrate enable integrated --yes
[[ $rc == 69 ]] && grep -q 'already runs a hook script (script: /usr/local/bin/my-hook)' "$RUN/err" && ok "foreign script: refused" || bad "foreign: rc=$rc $(tail -1 "$RUN/err")"
unchanged "foreign script: nothing changed"
P integrate enable integrated --catalog-only --yes
[[ $rc == 64 ]] && ok "integrated --catalog-only: refused (no backup target)" || bad "integrated catalog-only: rc=$rc"
: > "$MOCK_LOG"
PJ integrate enable both --catalog-only --yes
has "catalog-only with a foreign script: accepted" '.ok and .catalog_only and .changed'
same "catalog-only: vzdump.conf untouched (foreign script kept)" "$RUN/vz.foreign" "$RUN/vzdump.conf"
grep -qE "^pvesm add pbo pbo --content backup --nodes [^ ]+$" "$MOCK_LOG" && ok "catalog-only: storage added without --path" || bad "catalog-only add: $(grep pvesm "$MOCK_LOG")"
[[ "$(mode_in_cfg)" == both && -s "$RUN/catalog/index.json" ]] && ok "catalog-only: mode both written, catalogue refreshed" || bad "catalog-only mode: $(mode_in_cfg)"
[[ ! -d "$RUN/cache/spool" && -d "$RUN/cache/staging" && "$(stat -c %a "$RUN/cache/staging")" == 700 ]] && ok "catalog-only: staging 0700, no spool" || bad "catalog-only dirs: $(ls -la "$RUN/cache")"
grep -qx 'catalog_only=true' "$STAMP" && grep -qx 'spool=' "$STAMP" && grep -qx 'hook=' "$STAMP" \
    && ok "catalog-only: the stamp says catalogue only, with no spool and no hook" || bad "catalog-only stamp: $(cat "$STAMP" 2>&1)"
cp "$RUN/vzdump.conf.orig" "$RUN/vzdump.conf"

# --- enable both (from catalog-only: the path converges), idempotent --------------------------------
: > "$MOCK_LOG"
P integrate enable both --yes
[[ $rc == 0 ]] && ok "enable both: exit 0" || bad "enable both: rc=$rc $(tail -3 "$RUN/err")"
grep -qE "^pvesm set pbo --path $RUN/cache/spool$" "$MOCK_LOG" && ! grep -q '^pvesm add' "$MOCK_LOG" && ok "enable both on a catalogue-only storage: pvesm set --path" || bad "converge: $(grep pvesm "$MOCK_LOG")"
grep -qx $'\tpath '"$RUN/cache/spool" "$RUN/storage.cfg" && ok "storage.cfg: the pbo storage has the spool path" || bad "storage.cfg: $(cat "$RUN/storage.cfg")"
{ cat "$RUN/vzdump.conf.orig"; printf '%s\nscript: %s\n' "$MARK" "$HOOK"; } > "$RUN/vz.want"
same "vzdump.conf: marker + script line appended, the rest byte for byte" "$RUN/vz.want" "$RUN/vzdump.conf"
[[ "$(stat -c %a "$RUN/cache/spool/dump")" == 755 && -e "$RUN/sysd/pbo-catalog.timer.enabled" && -e "$RUN/sysd/pbo-catalog.timer.active" ]] \
    && ok "spool/dump 0755, pbo-catalog.timer enabled and started" || bad "dirs/timer: $(ls "$RUN/sysd") $(stat -c %a "$RUN/cache/spool/dump" 2>&1)"
grep -q 'integrate enable mode=both' "$RUN/log/audit.log" && ok "enable: audit event" || bad "audit: $(tail -2 "$RUN/log/audit.log")"
: > "$MOCK_LOG"; cp "$RUN/storage.cfg" "$RUN/s.1"; cp "$RUN/vzdump.conf" "$RUN/v.1"
PJ integrate enable both --yes
has "second enable: unchanged" '.ok and .status == "unchanged" and (.changed | not) and .steps == []'
[[ "$(n_calls '^pvesm \(add\|set\)')" == 0 && "$(n_calls '^systemctl enable')" == 0 ]] && ok "second enable: no pvesm add/set, no systemctl enable" || bad "second enable calls: $(cat "$MOCK_LOG")"
same "second enable: storage.cfg unchanged" "$RUN/s.1" "$RUN/storage.cfg"
same "second enable: vzdump.conf unchanged (no duplicate line)" "$RUN/v.1" "$RUN/vzdump.conf"
[[ "$(grep -c '^pbo: pbo$' "$RUN/storage.cfg")" == 1 && "$(grep -c '^script:' "$RUN/vzdump.conf")" == 1 ]] && ok "one storage stanza, one script line" || bad "dupes"

# --- status after enable ---------------------------------------------------------------------
PJ integrate status
has "status: both, storage pbo with path, our hook, catalogue present, recipe from storage.cfg" \
    '.mode == "both" and .storage.present and .storage.type == "pbo" and (.storage.path | endswith("/cache/spool"))
     and .hook.configured and .hook.ours and .hook.current and .hook.executable and .hook.foreign_script == null
     and .spool.same_fs_as_cache and .catalog.present and .catalog.entries == 0 and .catalog_timer_enabled
     and .recipe.source == "storage.cfg" and (.recipe.storage_cfg | startswith("pbo: pbo\n"))'

# --- catalog-only downgrade removes our line (byte for byte), and back ----------------------------
: > "$MOCK_LOG"
P integrate enable both --catalog-only </dev/null
grep -q "pbo's hook line is removed from $RUN/vzdump.conf" "$RUN/err" && ! grep -q 'is not touched' "$RUN/err" \
    && ok "catalog-only downgrade: the question says the hook line goes" || bad "downgrade prompt: $(cat "$RUN/err")"
P integrate enable both --catalog-only --yes
same "catalog-only downgrade: our hook line removed, vzdump.conf as before" "$RUN/vzdump.conf.orig" "$RUN/vzdump.conf"
P integrate enable both --catalog-only </dev/null
grep -q "$RUN/vzdump.conf is not touched" "$RUN/err" && ok "catalog-only again: the question says vzdump.conf is not touched" || bad "co prompt: $(cat "$RUN/err")"
grep -q '^pvesm set pbo --delete path$' "$MOCK_LOG" && ! grep -q $'^\tpath' <(sed -n '/^pbo: pbo/,/^$/p' "$RUN/storage.cfg") && ok "catalog-only downgrade: path deleted" || bad "downgrade: $(grep pvesm "$MOCK_LOG")"
P integrate enable both --yes
same "back to a backup target: the line is back" "$RUN/vz.want" "$RUN/vzdump.conf"

# --- doctor ------------------------------------------------------------------------------------
for id in 101 102 103; do printf 'arch: amd64\nhostname: g%s\nrootfs: teststore:vm-%s-disk-0,size=1G\nunprivileged: 1\n' "$id" "$id" > "$MOCK_CONF_DIR/$id.conf"; done
node="$NODE"
printf '[{"vmid":101,"node":"%s","type":"lxc","name":"g101"},{"vmid":102,"node":"%s","type":"lxc","name":"g102"},
 {"vmid":103,"node":"%s","type":"lxc","name":"g103"}]\n' "$node" "$node" "$node" > "$RUN/res.json"
export MOCK_PVESH_JSON="$RUN/res.json"
printf 'features: fuse=1\n' >> "$MOCK_CONF_DIR/102.conf"
PJ doctor
doctor_has "doctor: storage OK line" ok "storage 'pbo' \\(pbo, backup target"
doctor_has "doctor: hook OK line" ok "vzdump hook .*vzdump-hook"
doctor_has "doctor: pbo-catalog.timer enabled" ok "pbo-catalog.timer enabled"
doctor_lacks "doctor: no integration problem after enable" "plugin|storage 'pbo'|hook|spool|PVE job"
printf '[{"id":"job-a","vmid":"101,102","storage":"pbo","compress":"zstd","script":"/x/hook","protected":1,"prune-backups":{"keep-last":3},"schedule":"04:30","notification-mode":"none"},
 {"id":"job-off","vmid":"103","storage":"pbo","enabled":0},
 {"id":"job-ka","vmid":"103","storage":"pbo","compress":"0","mode":"stop","prune-backups":{"keep-all":1}}]\n' > "$RUN/jobs.json"
export MOCK_PVESH_BACKUP_JSON="$RUN/jobs.json"
printf '[{"path":"/storage/pbo","roleid":"PVEDatastoreUser","type":"user","ugid":"alice@pve","propagate":1},
 {"path":"/","roleid":"NoAccess","type":"user","ugid":"bob@pve","propagate":1},
 {"path":"/","roleid":"Administrator","type":"user","ugid":"root@pam","propagate":1}]\n' > "$RUN/acl.json"
printf '[{"roleid":"PVEDatastoreUser","privs":"Datastore.AllocateSpace,Datastore.Audit"},{"roleid":"NoAccess","privs":""}]\n' > "$RUN/roles.json"
export MOCK_PVEUM_ACL_JSON="$RUN/acl.json" MOCK_PVEUM_ROLE_JSON="$RUN/roles.json"
touch -d '2 days ago' "$RUN/cache/spool/dump/vzdump-lxc-101-2026_01_01-01_00_00.tar"
mkdir -p "$RUN/state/ingest-copy"; : > "$RUN/state/ingest-copy/101_2026_01_01-01_00_00"; touch -d '2 days ago' "$RUN/state/ingest-copy/101_2026_01_01-01_00_00"
jq -c '.generated = 1000 | .entries += [{volname:"backup/vzdump-lxc-103-2026_01_01-01_00_00.tar",vmid:103,type:"lxc",ts:"2026_01_01-01_00_00",size:4000000000000000000,snapshots:{cache:"aaaaaaaa",offsite:null},offsite_only:false}]' "$RUN/catalog/index.json" > "$RUN/i.tmp" && mv "$RUN/i.tmp" "$RUN/catalog/index.json"
MOCK_DPKG_VERSIONS="pve-manager=9.4.0 libpve-storage-perl=9.1.18 qemu-server=9.2.20 pve-container=6.1.24" PJ doctor
doctor_has "doctor FAIL: job script replaces the hook" fail "PVE job job-a: its own hook script \\(script: /x/hook\\)"
doctor_has "doctor FAIL: job compression" fail "PVE job job-a: compression zstd"
doctor_has "doctor FAIL: job prune-backups (the API's object form)" fail "PVE job job-a: prune-backups keep-last=3"
doctor_lacks "doctor: prune-backups keep-all=1 (object form) is no problem" "PVE job job-ka: prune-backups"
doctor_has "doctor FAIL: job protected" fail "PVE job job-a: protected"
doctor_has "doctor FAIL: fuse guest in a snapshot-mode job" fail "PVE job job-a: guest\\(s\\) 102 must be backed up in stop mode"
doctor_has "doctor FAIL: spool archive older than 24 h" fail "1 archive\\(s\\) in the spool, the oldest 4[0-9]h old"
# this suite runs with offsite off: a copy record left from before is inert (a
# WARN, never the FAIL it is with an offsite tier: tests/backup_paths.sh)
doctor_has "doctor WARN: a copy record while offsite copying is off" warn "1 copy record\\(s\\) in .* but offsite copying is off: they are ignored"
doctor_lacks "doctor: no FAIL for a copy record while offsite copying is off" "are in the cache repo but not offsite"
doctor_has "doctor WARN: disabled pbo job" warn "PVE job job-off: disabled"
doctor_has "doctor WARN: a stop-mode job needs more spool than is free" warn "PVE job job-ka runs in stop mode: its archives wait in the spool until job-end, about 4000000000000000000 bytes for guest\\(s\\) 103"
doctor_has "doctor WARN: notification-mode none" warn "PVE job job-a: notification-mode none"
doctor_has "doctor WARN: job within PVE_JOB_WINDOW_MIN of pbo.timer" warn "PVE job job-a: runs within 60 min of pbo.timer \\(05:00\\)"
doctor_has "doctor WARN: ACL for a non-root user" warn "user alice@pve has role PVEDatastoreUser on /storage/pbo"
doctor_lacks "doctor: no ACL warning for NoAccess or root@pam" "bob@pve|root@pam has role"
doctor_has "doctor WARN: old catalogue" warn "catalogue is [0-9]+ min old"
doctor_has "doctor WARN: PVE newer than tested" warn "newer than the set the plugin was tested with: pve-manager 9.4.0"
rm -f "$RUN/cache/spool/dump/"vzdump-*; unset MOCK_PVESH_BACKUP_JSON MOCK_PVEUM_ACL_JSON
P catalog refresh
printf 'script: /usr/local/bin/other\n' > "$RUN/vzdump.conf"
MOCK_SYSTEMCTL_ENABLED="" PJ doctor
doctor_has "doctor FAIL: foreign hook" fail "runs a foreign hook \\(script: /usr/local/bin/other\\)"
: > "$RUN/vzdump.conf"
PJ doctor
doctor_has "doctor FAIL: no hook" fail "no hook in .*vzdump.conf"
printf 'script: %s\n' "$RUN/plugin/hook" > "$RUN/vzdump.conf"; : > "$RUN/plugin/hook"; chmod 0644 "$RUN/plugin/hook"
PBO_VZDUMP_HOOK="$RUN/plugin/hook" PJ doctor
doctor_has "doctor FAIL: the hook not executable" fail "the hook .*/plugin/hook is missing or not executable"
cp "$RUN/vz.want" "$RUN/vzdump.conf"
PBO_PVE_PLUGIN_PATH="$RUN/plugin/none.pm" PJ doctor
doctor_has "doctor FAIL: plugin missing" fail "storage plugin .*none.pm missing"
PBO_PVE_PLUGIN_CHECK=false PJ doctor
doctor_has "doctor FAIL: plugin not loadable" fail "does not load into PVE::Storage"
TEST_ALLOW=/proc/pbo-spool PVE_SPOOL_DIR=/proc/pbo-spool PJ doctor
doctor_has "doctor FAIL: storage path is not PVE_SPOOL_DIR" fail "has path .*/cache/spool, PVE_SPOOL_DIR is /proc/pbo-spool"
doctor_has "doctor FAIL: spool on another filesystem" fail "spool /proc/pbo-spool is not on CACHE_DIR's filesystem"
rm -f "$RUN/sysd/pbo-catalog.timer.enabled"
PJ doctor
doctor_has "doctor WARN: pbo-catalog.timer not enabled" warn "pbo-catalog.timer not enabled"
: > "$RUN/sysd/pbo-catalog.timer.enabled"
cp "$RUN/storage.cfg" "$RUN/s.keep"; cp "$RUN/storage.cfg.orig" "$RUN/storage.cfg"
PJ doctor
doctor_has "doctor WARN: storage missing while PBO_INTEGRATION is set (a step left, written last): the register command and the GUI path" \
    warn "storage 'pbo' is not in .*storage.cfg yet, PBO_INTEGRATION=both: .*add it with 'pbo integrate register', or in the GUI: Datacenter -> Storage -> Add -> pbo \\(ID pbo, Path .*/cache/spool, Nodes $NODE"
jq -e 'any(.findings[]; .level == "fail" and (.message | test("storage .pbo. is not in"))) | not' >/dev/null 2>&1 <<<"$out" \
    && ok "doctor: a missing storage is no FAIL" || bad "missing storage fail: $(jq -c '[.findings[] | select(.level == "fail") | .message]' <<<"$out")"
printf '\nnfs: pbo\n\tpath /x\n' >> "$RUN/storage.cfg"
PJ doctor
doctor_has "doctor FAIL: storage of another type" fail "storage 'pbo' is of type nfs, not pbo"
cp "$RUN/s.keep" "$RUN/storage.cfg"
mkcfg; : > "$MOCK_LOG"
PJ doctor
doctor_has "doctor WARN: standalone with a pbo storage in storage.cfg" warn "storage.cfg has a pbo storage \\(pbo\\) but PBO_INTEGRATION=standalone"
! grep -qE '^pvesh get (/cluster/backup|/storage)|^dpkg-query|^pveum' "$MOCK_LOG" && ok "doctor standalone: no pvesh jobs/storage, dpkg-query or pveum call" || bad "standalone doctor calls: $(grep -E 'pvesh|dpkg|pveum' "$MOCK_LOG" | head -3)"
mkcfg "PBO_INTEGRATION=both"

# --- disable ------------------------------------------------------------------------------------
printf '[{"id":"job-on","vmid":"101","storage":"pbo"}]\n' > "$RUN/jobs.json"; export MOCK_PVESH_BACKUP_JSON="$RUN/jobs.json"
snap
P integrate disable --yes
[[ $rc == 69 ]] && grep -q 'enabled PVE backup job(s) still write to a pbo storage: job-on (storage pbo, guests 101)' "$RUN/err" \
    && grep -q 'Datacenter -> Backup' "$RUN/err" && ok "disable refused while an enabled job targets pbo" || bad "disable with job: rc=$rc $(tail -1 "$RUN/err")"
unchanged "disable refused: nothing changed (mode still both)"
MOCK_PVESH_FAIL_PATH=/cluster/backup P integrate disable --yes
[[ $rc == 69 ]] && grep -q 'cannot tell whether a PVE backup job still uses' "$RUN/err" && ok "disable refused when the jobs cannot be read" || bad "disable pvesh fail: rc=$rc $(tail -1 "$RUN/err")"
printf '[{"id":"job-on","vmid":"101","storage":"pbo","enabled":0}]\n' > "$RUN/jobs.json"
touch "$RUN/cache/spool/dump/vzdump-lxc-101-2026_01_02-01_00_00.tar"   # young: ingest --pending leaves it
P integrate disable --yes
[[ $rc == 75 ]] && grep -q '1 archive(s) are still in the spool' "$RUN/err" && ok "disable refused with spool leftovers (EX_TEMPFAIL)" || bad "spool leftovers: rc=$rc $(tail -1 "$RUN/err")"
[[ "$(mode_in_cfg)" == standalone ]] && grep -q '^pbo: pbo' "$RUN/storage.cfg" && grep -q '^script:' "$RUN/vzdump.conf" \
    && ok "disable: mode standalone written FIRST, storage and hook still there" || bad "disable order: mode=$(mode_in_cfg)"
rm -f "$RUN/cache/spool/dump/"vzdump-*
mkcfg "PBO_INTEGRATION=both"
: > "$RUN/cache/staging/vzdump-lxc-101-2026_01_01-01_00_00.tar"
: > "$MOCK_LOG"
MOCK_PVESM_FAIL=remove P integrate disable --yes
[[ $rc == 69 && "$(mode_in_cfg)" == standalone ]] && same "pvesm remove fails: mode already standalone, hook line already gone" "$RUN/vzdump.conf.orig" "$RUN/vzdump.conf" \
    || bad "disable failing late: rc=$rc mode=$(mode_in_cfg)"
grep -q '^pbo ingest\|ingest --pending' "$RUN/err" "$RUN/log/pbo.log" 2>/dev/null && ok "disable: ran ingest --pending" || bad "no ingest --pending: $(tail -3 "$RUN/err")"
: > "$MOCK_LOG"
P integrate disable --yes
[[ $rc == 0 ]] && ok "disable: exit 0" || bad "disable: rc=$rc $(tail -3 "$RUN/err")"
same "disable: vzdump.conf restored byte for byte" "$RUN/vzdump.conf.orig" "$RUN/vzdump.conf"
same "disable: storage.cfg back to the original" "$RUN/storage.cfg.orig" "$RUN/storage.cfg"
[[ ! -e "$RUN/sysd/pbo-catalog.timer.enabled" && ! -e "$RUN/sysd/pbo-catalog.timer.active" ]] && ok "disable: pbo-catalog.timer disabled and stopped" || bad "timer: $(ls "$RUN/sysd")"
[[ -z "$(ls -A "$RUN/cache/staging")" ]] && ok "disable: staging emptied" || bad "staging: $(ls "$RUN/cache/staging")"
grep -q 'job-on.*still name a pbo storage' "$RUN/err" && ok "disable: warns about the disabled job that names pbo" || bad "disabled job warning: $(tail -3 "$RUN/err")"
grep -qF "To remove it: $RUN/tree/install.sh --integration standalone" <<<"$out" && [[ "$out" != *"apt remove"* ]] \
    && ok "disable: the plugin-removal hint of this layout" || bad "hint: $out"
# the hints of the two installed layouts (pbo below /usr/lib/pbo or /usr/local/lib/pbo)
hint() { SELF_DIR="$1" bash -c 'source lib/integrate.sh; printf "%s|%s|%s" "$(_integ_layout)" "$(_integ_install_hint both)" "$(_integ_remove_hint)"'; }
[[ "$(hint /usr/lib/pbo)" == "deb|apt install pbo-pve-storage|apt remove pbo-pve-storage" \
   && "$(hint /usr/local/lib/pbo)" == "install.sh|run install.sh --integration both from the pbo source tree|run install.sh --integration standalone from the pbo source tree" \
   && "$(hint "$ROOT")" == "source|$ROOT/install.sh --integration both|$ROOT/install.sh --integration standalone" ]] \
    && ok "layout: the .deb layout names apt, the install.sh layout install.sh, a checkout its own install.sh" \
    || bad "layout hints: $(hint /usr/lib/pbo) / $(hint /usr/local/lib/pbo) / $(hint "$ROOT")"
: > "$MOCK_LOG"
PJ integrate disable --yes
has "second disable: unchanged" '.ok and .status == "unchanged" and .steps == []'
unset MOCK_PVESH_BACKUP_JSON

# --- byte-for-byte with a vzdump.conf that does not end in a newline --------------------------------
printf 'mode: stop\nbwlimit: 1000' > "$RUN/vzdump.conf"; cp "$RUN/vzdump.conf" "$RUN/vz.nonl"
P integrate enable both --yes
[[ $rc == 0 && "$(head -1 "$RUN/vzdump.conf")" == "$MARK" ]] && ok "no trailing newline: our lines go first" || bad "nonl enable: rc=$rc $(head -3 "$RUN/vzdump.conf")"
P integrate disable --yes
same "no trailing newline: disable restores the bytes" "$RUN/vz.nonl" "$RUN/vzdump.conf"
cp "$RUN/vzdump.conf.orig" "$RUN/vzdump.conf"

# --- enable writes the mode LAST -------------------------------------------------------------------
# prepare (hook line, timer, stamp) comes before register (pvesm add): a timer
# that cannot be enabled stops enable before the storage and the stamp, and
# the message says what is in place
mkcfg; rm -f "$STAMP"
MOCK_SYSTEMCTL_FAIL=enable P integrate enable both --yes
[[ $rc == 69 && -z "$(mode_in_cfg)" && ! -e "$STAMP" ]] && ! grep -q '^pbo: pbo' "$RUN/storage.cfg" \
    && ok "enable: a failing timer step stops it before the stamp, the storage and the mode (written last)" || bad "enable order: rc=$rc mode=$(mode_in_cfg) $(grep -c '^pbo:' "$RUN/storage.cfg")"
grep -q "pbo integrate enable stopped in its prepare step. In place: the catalogue .*; the spool .*; the hook line in $RUN/vzdump.conf. Not done: pbo-catalog.timer; the readiness stamp $STAMP; storage 'pbo' in storage.cfg; PBO_INTEGRATION=both. Fix that and run 'pbo integrate enable both' again" "$RUN/err" \
    && ok "enable: the failure names the sub-step, what is in place and what is not" || bad "enable failure text: $(tail -2 "$RUN/err")"
PJ doctor
doctor_has "doctor: the hook line left without a storage is a WARN with the fix" \
    warn "pbo's hook line in .*vzdump.conf \\(script: .*\\), but no pbo storage for this node in .*storage.cfg and PBO_INTEGRATION=standalone: an unfinished 'pbo integrate prepare' or 'enable'; finish it with 'pbo integrate enable both' \\(or integrated\\), or take it back with 'pbo integrate disable'"
P integrate enable both --yes
log="$(cat "$RUN/log/pbo.log")"
t1="$(grep -n 'systemctl enable --now pbo-catalog.timer' <<<"$log" | tail -1 | cut -d: -f1)"; t2="$(grep -n 'PBO_INTEGRATION=both written' <<<"$log" | tail -1 | cut -d: -f1)"
[[ -n "$t1" && -n "$t2" ]] && (( t2 > t1 )) && ok "enable: the mode is written after the timer step" || bad "enable log order: '$t1' '$t2'"
P integrate disable --yes

# --- prepare, then register: the order on the node -------------------------------------------------
# the stub of the plugin's on_add_hook (0.7.1): at `pvesm add` it records the
# hook line, the stamp and PBO_INTEGRATION, and refuses without the stamp
{ printf '%s\n' '#!/usr/bin/env bash' '[[ "$1" == add ]] || exit 0'
  printf 'h=no; grep -qxF %q %q && h=yes\n' "script: $HOOK" "$RUN/vzdump.conf"
  printf 's=no; [[ -f %q ]] && s=yes\n' "$STAMP"
  printf 'm="$(sed -nE %q %q | tail -1)"\n' 's/^PBO_INTEGRATION=(.*)$/\1/p' "$RUN/config"
  printf 'echo "at pvesm add: hook-line=$h stamp=$s mode=$m" >> %q\n' "$MOCK_LOG"
  printf '%s\n' '[[ $s == yes ]] || { echo "pbo: this node is not prepared (no readiness stamp)"; exit 1; }'; } > "$RUN/addhook"
stepi() { jq -r --arg r "$1" '[.steps | to_entries[] | select(.value | test($r)) | .key][0] // -1' <<<"$out"; }   # stepi <regex>: the first step's index
reset_pve; mkcfg; : > "$MOCK_LOG"
MOCK_PVESM_HOOK="$RUN/addhook" PJ integrate enable both --yes
has "enable passes an add hook that refuses a node without the stamp" '.ok and .status == "ok" and .action == "enable" and (.stamp | endswith("/state/pve-ready.pbo"))'
grep -qx 'at pvesm add: hook-line=yes stamp=yes mode=' "$MOCK_LOG" && [[ "$(mode_in_cfg)" == both ]] \
    && ok "enable: at pvesm add the hook line and the stamp exist, PBO_INTEGRATION does not yet; it is written after" || bad "order at add: $(grep 'at pvesm add' "$MOCK_LOG") mode=$(mode_in_cfg)"
iv="$(stepi '^edit: .+/vzdump.conf$')"; is="$(stepi '^stamp: ')"; ia="$(stepi '^run: pvesm add ')"; im="$(stepi '^config: PBO_INTEGRATION=both')"
(( iv >= 0 && iv < is && is < ia && ia < im )) && ok "enable's steps in order: vzdump.conf, the stamp, pvesm add, PBO_INTEGRATION ($iv < $is < $ia < $im)" \
    || bad "enable step order: $iv $is $ia $im $(jq -c .steps <<<"$out")"
[[ "$(stat -c %a "$STAMP")" == 600 ]] && grep -qx "node=$NODE" "$STAMP" && grep -qx 'storage=pbo' "$STAMP" && grep -qx 'mode=both' "$STAMP" \
    && grep -qx 'catalog_only=false' "$STAMP" && grep -qx "spool=$RUN/cache/spool" "$STAMP" && grep -qx "hook=$HOOK" "$STAMP" \
    && grep -qx "catalog=$RUN/catalog/index.json" "$STAMP" && grep -qx "staging=$RUN/cache/staging" "$STAMP" \
    && grep -qx "version=$("$BIN" --version | awk '{print $2}')" "$STAMP" \
    && ok "the stamp: 0600; node, storage id, mode, the spool, hook, catalogue and staging paths, the version" || bad "stamp: $(stat -c %a "$STAMP") $(cat "$STAMP")"
has "enable: the backup job to create (this node, the storage, compression none, VZDUMP_MODE, the guests; the stop-mode ones in a stop job of their own)" \
    '.backup_job.where == "Datacenter -> Backup -> Add" and .backup_job.storage == "pbo" and .backup_job.compression == "none"
     and .backup_job.node == "pve1" and .backup_job.guests == ["101","102","103"] and .backup_job.stop_mode_guests == ["102"]
     and .backup_job.mode == "snapshot" and .backup_job.selection == "choose" and .backup_job.stop_job == {mode:"stop", guests:["102"]}'
PJ integrate status
has "status: this node is ready (the stamp matches), no stale stamp" '.ready.ready and .ready.present and .ready.mode == "both" and .ready.problems == [] and .stale_stamps == []'
PJ doctor
doctor_has "doctor: an OK line for the readiness stamp" ok "this node is prepared for storage 'pbo' \\(readiness stamp .*pve-ready.pbo\\)"
P integrate disable --yes
[[ $rc == 0 && ! -e "$STAMP" ]] && ok "disable removes the readiness stamp" || bad "disable stamp: rc=$rc $(ls "$RUN/state")"

# prepare alone: hook line, timer and stamp; no storage, no mode
reset_pve; mkcfg; : > "$MOCK_LOG"
PJ integrate prepare both --yes
has "prepare: JSON of enable's shape; the hook line, the timer, the stamp; no pvesm, no config step" \
    '.ok and .schema == 1 and .command == "integrate" and .action == "prepare" and .mode == "both" and .storage_id == "pbo" and (.catalog_only | not)
     and .changed and any(.steps[]; test("^stamp: ")) and any(.steps[]; test("systemctl enable --now pbo-catalog.timer"))
     and (any(.steps[]; test("pvesm|^config: ")) | not) and .backup_job == null and (.warnings | type) == "array"'
[[ -e "$STAMP" && -z "$(mode_in_cfg)" ]] && ! grep -q '^pbo:' "$RUN/storage.cfg" && ! grep -q '^pvesm \(add\|set\)' "$MOCK_LOG" \
    && cmp -s "$RUN/vz.want" "$RUN/vzdump.conf" && [[ -e "$RUN/sysd/pbo-catalog.timer.enabled" ]] \
    && ok "prepare: vzdump.conf has the hook line, pbo-catalog.timer on, the stamp written; storage.cfg and PBO_INTEGRATION untouched" \
    || bad "prepare: mode=$(mode_in_cfg) $(grep pvesm "$MOCK_LOG") $(diff "$RUN/vz.want" "$RUN/vzdump.conf")"
grep -q 'timers: pbo-catalog.timer enabled and started (systemctl clean --what=state pbo-catalog.timer, systemctl enable --now pbo-catalog.timer)' "$RUN/log/audit.log" \
    && ok "prepare: pbo-catalog.timer through the switch of 'pbo timers enable' (its stamp cleared first, an audit line)" || bad "timer audit: $(grep catalog "$RUN/log/audit.log" | tail -2)"
grep -q 'integrate prepare mode=both storage=pbo catalog_only=false' "$RUN/log/audit.log" && ok "prepare: audit event" || bad "prepare audit: $(tail -2 "$RUN/log/audit.log")"
# a second prepare changes nothing: no PVE or config file, stamp or timer
# drop-in written, no systemctl state change (the catalogue is refreshed on
# every run). The baseline is the first prepare's result: both runs after it,
# the text one and the JSON one, are held to it.
snap; cp "$STAMP" "$RUN/stamp.1"; st1="$(stat -c %y "$STAMP")"; sd1="$(ls "$RUN/sysd")"
un1="$(find "$RUN/units" -type f -printf '%p %T@\n' 2>/dev/null | sort)"; : > "$MOCK_LOG"
P integrate prepare both --yes </dev/null
grep -q "Next: 'pbo integrate register' adds storage 'pbo'" <<<"$out" && ok "prepare: names the next step" || bad "prepare next: $out"
grep -q 'integrate prepare: nothing to change (mode both)' <<<"$out" && ok "prepare again (text): nothing to change" || bad "prepare again text: rc=$rc $out"
PJ integrate prepare both --yes
has "prepare again (JSON): unchanged, no step" '.ok and .status == "unchanged" and (.changed | not) and .steps == []'
unchanged "prepare twice more: storage.cfg, vzdump.conf and the config untouched"
[[ "$(stat -c %y "$STAMP")" == "$st1" ]] && cmp -s "$STAMP" "$RUN/stamp.1" && [[ "$(find "$RUN/units" -type f -printf '%p %T@\n' 2>/dev/null | sort)" == "$un1" ]] \
    && ok "prepare twice more: the stamp and the timer drop-ins not rewritten" || bad "prepare again rewrote: $(stat -c %y "$STAMP") vs $st1"
! grep -qE '^systemctl (enable|disable|start|stop|restart|clean|daemon-reload)' "$MOCK_LOG" && [[ "$(ls "$RUN/sysd")" == "$sd1" ]] && ! grep -q '^pvesm' "$MOCK_LOG" \
    && ok "prepare twice more: no systemctl state change (queries only), no pvesm call" || bad "prepare again calls: $(grep -E '^(systemctl|pvesm)' "$MOCK_LOG")"
# prepare syncs pbo-catalog.timer's drop-in alone (TM_SYNC=set): another
# timer whose drop-in is behind the config (pbo.timer, enabled and running)
# is neither rewritten nor stopped or started
mkcfg 'SCHEDULE_BACKUP="*-*-* 03:30:00"' 'SCHEDULE_CATALOG="*-*-* 04:10:00"'
: > "$RUN/sysd/pbo.timer.enabled"; : > "$RUN/sysd/pbo.timer.active"
rm -rf "$RUN/units/pbo.timer.d" "$RUN/units/pbo-catalog.timer.d"; : > "$MOCK_LOG"
PJ integrate prepare both --yes
[[ $rc == 0 ]] && grep -qx 'OnCalendar=\*-\*-\* 04:10:00' "$RUN/units/pbo-catalog.timer.d/schedule.conf" 2>/dev/null \
    && jq -e 'any(.steps[]; test("^edit: .+/pbo-catalog\\.timer\\.d/schedule\\.conf$"))' >/dev/null 2>&1 <<<"$out" \
    && ok "prepare: pbo-catalog.timer's drop-in written from the config (a step)" || bad "catalog drop-in: rc=$rc $(cat "$RUN/units/pbo-catalog.timer.d/schedule.conf" 2>&1) $(jq -c .steps <<<"$out")"
[[ $rc == 0 && ! -e "$RUN/units/pbo.timer.d/schedule.conf" && -e "$RUN/sysd/pbo.timer.active" ]] && ! jq -e 'any(.steps[]; test("pbo\\.timer\\.d"))' >/dev/null 2>&1 <<<"$out" \
    && ! grep -qE '^systemctl (stop|start|clean|restart).* pbo\.timer( |$)' "$MOCK_LOG" \
    && ok "prepare: another timer's drop-in behind the config is left alone (not written, pbo.timer not stopped or started)" \
    || bad "other timer synced: $(ls "$RUN/units") $(grep -E '^systemctl' "$MOCK_LOG")"
mkcfg; rm -f "$RUN/sysd/pbo.timer.enabled" "$RUN/sysd/pbo.timer.active"; rm -rf "$RUN/units/pbo-catalog.timer.d"
P integrate prepare both --yes
[[ $rc == 0 ]] || bad "prepare back to the default schedule: rc=$rc $(tail -2 "$RUN/err")"
# the dry run of register plans pvesm add and the mode, and changes nothing
snap; : > "$MOCK_LOG"
PJ --dry-run integrate register
has "dry-run register: pvesm add and the mode planned" '.ok and .dry_run and .action == "register" and any(.steps[]; test("^run: pvesm add pbo pbo ")) and any(.steps[]; test("^config: PBO_INTEGRATION=both"))'
unchanged "dry-run register: nothing changed"; [[ "$(n_calls '^pvesm add')" == 0 ]] && ok "dry-run register: no pvesm add" || bad "dry-run register calls: $(cat "$MOCK_LOG")"
# register: the stamp of this node first, else 78 and no pvesm call
mv "$STAMP" "$RUN/stamp.keep"; snap; : > "$MOCK_LOG"
P integrate register --yes
[[ $rc == 78 ]] && grep -q "integrate register: this node is not prepared for storage 'pbo' (there is no readiness stamp $STAMP): run 'pbo integrate prepare' first; nothing was changed" "$RUN/err" \
    && ! grep -q '^pvesm' "$MOCK_LOG" && ok "register without the stamp: 78, names 'pbo integrate prepare', no pvesm call" || bad "register no stamp: rc=$rc $(tail -1 "$RUN/err") $(grep pvesm "$MOCK_LOG")"
unchanged "register without the stamp: nothing changed"
P --dry-run integrate register
[[ $rc == 78 ]] && ok "dry-run register without the stamp: 78 as well" || bad "dry-run register no stamp: rc=$rc"
sed "s/^node=.*/node=pve9/" "$RUN/stamp.keep" > "$STAMP"; chmod 600 "$STAMP"; : > "$MOCK_LOG"
P integrate register --yes
[[ $rc == 78 ]] && grep -q "the stamp was written on node 'pve9', this is $NODE" "$RUN/err" && grep -q "run 'pbo integrate prepare both' first" "$RUN/err" \
    && ! grep -q '^pvesm' "$MOCK_LOG" && ok "register with another node's stamp: 78, no pvesm call" || bad "register other node: rc=$rc $(tail -1 "$RUN/err")"
cp "$RUN/vzdump.conf.orig" "$RUN/vzdump.conf"; cp "$RUN/stamp.keep" "$STAMP"; chmod 600 "$STAMP"
P integrate register --yes
[[ $rc == 78 ]] && grep -q "does not run the hook $HOOK" "$RUN/err" && ok "register when the hook line is gone since prepare: 78" || bad "register no hook line: rc=$rc $(tail -1 "$RUN/err")"
cp "$RUN/vz.want" "$RUN/vzdump.conf"; : > "$MOCK_LOG"
MOCK_PVESM_HOOK="$RUN/addhook" PJ integrate register --yes
has "register: storage added, mode set (JSON of enable's shape)" '.ok and .action == "register" and .mode == "both" and .gui == false and any(.steps[]; test("^run: pvesm add pbo pbo --content backup --nodes pve1 --path .+/cache/spool$")) and .backup_job.storage == "pbo"'
grep -qx 'at pvesm add: hook-line=yes stamp=yes mode=' "$MOCK_LOG" && [[ "$(mode_in_cfg)" == both ]] && grep -q '^pbo: pbo$' "$RUN/storage.cfg" \
    && ok "register: pvesm add with the stamp in place, PBO_INTEGRATION after it" || bad "register: $(grep 'at pvesm' "$MOCK_LOG") $(mode_in_cfg)"
# prepare on a node whose storage is there already (set up before 0.7, or
# registered): no "Next: register adds it"
P integrate prepare both --yes </dev/null
[[ $rc == 0 && "$out" == *"Storage 'pbo' is in storage.cfg already: nothing more to add"* && "$out" != *"Next: 'pbo integrate register' adds"* ]] \
    && ok "prepare with the storage in storage.cfg already: says nothing more is to add, no register hint" || bad "prepare present: rc=$rc $out"
P integrate disable --yes

# register --gui: storage.cfg untouched, the GUI path and the job printed, the
# mode written last all the same; doctor warns until the storage is there
reset_pve; mkcfg; P integrate prepare both --yes; : > "$MOCK_LOG"
P integrate register --gui --yes
[[ $rc == 0 && "$(mode_in_cfg)" == both ]] && cmp -s "$RUN/storage.cfg.orig" "$RUN/storage.cfg" && ! grep -q '^pvesm' "$MOCK_LOG" \
    && ok "register --gui: no storage.cfg write, no pvesm call, PBO_INTEGRATION written" || bad "register --gui: rc=$rc mode=$(mode_in_cfg) $(grep pvesm "$MOCK_LOG") $(tail -2 "$RUN/err")"
grep -qx '  Datacenter -> Storage -> Add -> pbo' <<<"$out" && grep -qE '^ +ID: +pbo$' <<<"$out" && grep -qE "^ +Path: +$RUN/cache/spool$" <<<"$out" \
    && grep -qE "^ +Nodes: +$NODE$" <<<"$out" && grep -qE '^ +Content: +backup$' <<<"$out" \
    && grep -qx '  Datacenter -> Backup -> Add' <<<"$out" && grep -qE '^ +Storage: +pbo$' <<<"$out" && grep -qE '^ +Compression: +none ' <<<"$out" \
    && grep -qE '^ +Selection: +the guests the job backs up, of 101 103 \(BACKUP_ORDER, without pbo-skip; 102 in a stop-mode job, below\)' <<<"$out" \
    && grep -qx '    Mode:        stop' <<<"$out" && grep -qx '    Selection:   102' <<<"$out" \
    && ok "register --gui: the GUI path (Add -> pbo with ID, Path, Nodes, Content) and the backup job (storage, compression none, guests; 102, which needs stop mode, in a stop job of its own)" || bad "register --gui text: $out"
PJ doctor
doctor_has "doctor after register --gui: a WARN with the register command and the GUI path" \
    warn "storage 'pbo' is not in .*storage.cfg yet, PBO_INTEGRATION=both: .*'pbo integrate register', or in the GUI: Datacenter -> Storage -> Add -> pbo"
pvesm add pbo pbo --content backup --nodes "$NODE" --path "$RUN/cache/spool"   # what the GUI's Add writes (the stub)
PJ doctor
doctor_lacks "doctor once the storage is added in the GUI: no such WARN" "is not in .*storage.cfg"
PJ integrate register --gui --yes
has "register --gui with the storage there: nothing to do in the GUI, unchanged" '.ok and .status == "unchanged" and .gui and .gui_steps.action == "none"'
P integrate disable --yes

# a register that fails leaves the prepared node, which doctor names with the fix
reset_pve; mkcfg; : > "$MOCK_LOG"
MOCK_PVESM_FAIL=add P integrate enable both --yes
[[ $rc == 69 && -e "$STAMP" && -z "$(mode_in_cfg)" ]] \
    && grep -q "pbo integrate enable stopped in its register step. In place: .*; the readiness stamp $STAMP. Not done: storage 'pbo' in storage.cfg; PBO_INTEGRATION=both" "$RUN/err" \
    && ok "enable whose pvesm add fails: 69, prepared (stamp kept), no mode; the message says so" || bad "register fails: rc=$rc mode=$(mode_in_cfg) $(tail -1 "$RUN/err")"
PJ doctor
doctor_has "doctor after a failed register: the hook line and the stamp without a storage, 'pbo integrate register'" \
    warn "pbo's hook line in .* and the readiness stamp .*pve-ready.pbo, but no pbo storage .*: an unfinished 'pbo integrate prepare' or 'enable'; finish it with 'pbo integrate register'"
# a stamp for a storage id that is no longer this node's
mkcfg "PVE_STORAGE_ID=pbo-other"
PJ doctor
doctor_has "doctor: a stamp left from another storage id" warn "the readiness stamp .*pve-ready.pbo is for storage 'pbo', this node's storage id is 'pbo-other' \\(PVE_STORAGE_ID\\): left from an earlier id, remove it: rm .*pve-ready.pbo"
PJ integrate status
has "status: the stale stamp is listed" '(.stale_stamps | length) == 1 and (.stale_stamps[0] | endswith("/pve-ready.pbo")) and (.ready.present | not)'
mkcfg; P integrate disable --yes
[[ $rc == 0 && ! -e "$STAMP" ]] && cmp -s "$RUN/vzdump.conf.orig" "$RUN/vzdump.conf" && ok "disable after a failed register: stamp and hook line gone" || bad "disable leftover: rc=$rc"
# prepare integrated, then register: the mode comes from the stamp. The job:
# "All" would take every guest of the node, the stop-mode one too (102,
# fuse), which the hook refuses in a snapshot job: All but 102, and 102 in a
# stop job of its own
reset_pve; mkcfg
P integrate prepare integrated --yes; PJ integrate register --yes
[[ $rc == 0 && "$(mode_in_cfg)" == integrated ]] && grep -qx 'mode=integrated' "$STAMP" && ok "register takes the mode from the stamp (prepare integrated)" || bad "register mode: rc=$rc $(mode_in_cfg)"
has "integrated: the job is All but the stop-mode guest (exclude [102]), which gets a stop job of its own" \
    '.backup_job.selection == "exclude" and .backup_job.exclude == ["102"] and .backup_job.mode == "snapshot"
     and .backup_job.stop_job == {mode:"stop", guests:["102"]} and .backup_job.guests == ["101","102","103"]'
P integrate register --yes
grep -qE '^ +Selection: +All, exclude 102 \(PVE.s "Exclude selected VMs"\): 101 103; 102 in a job of their own' <<<"$out" \
    && ! grep -qE '^ +Selection: +All:' <<<"$out" && grep -qx '    Selection:   102' <<<"$out" \
    && ok "integrated: the Selection line offers 102 to the stop job only, not the snapshot job" || bad "integrated selection text: $out"
# a pbo-skip guest is left out of All as well (pbo backs it up nowhere)
jq -c 'map(if .vmid == 103 then . + {tags:"pbo-skip"} else . end)' "$RUN/res.json" > "$RUN/res-skip.json"
MOCK_PVESH_JSON="$RUN/res-skip.json" PJ integrate register --yes
has "integrated: a pbo-skip guest is excluded too" '.backup_job.selection == "exclude" and .backup_job.exclude == ["102","103"] and .backup_job.guests == ["101","102"]'
# without a guest to leave out: All
mv "$MOCK_CONF_DIR/102.conf" "$RUN/102.conf.keep"; grep -v '^features: fuse=1$' "$RUN/102.conf.keep" > "$MOCK_CONF_DIR/102.conf"
PJ integrate register --yes
has "integrated: nothing to leave out: All, no exclude, no stop job" '.backup_job.selection == "all" and .backup_job.exclude == [] and .backup_job.stop_job == null'
mv "$RUN/102.conf.keep" "$MOCK_CONF_DIR/102.conf"
P integrate disable --yes
# the job's mode is VZDUMP_MODE (the hook enforces it): with stop every guest
# is in the one job; with suspend the job says suspend
reset_pve; mkcfg "VZDUMP_MODE=stop"; P integrate prepare both --yes
PJ --dry-run integrate register
has "VZDUMP_MODE=stop: the job runs in stop mode, no guest needs a job of its own" \
    '.backup_job.mode == "stop" and .backup_job.stop_mode_guests == [] and .backup_job.stop_job == null and .backup_job.guests == ["101","102","103"]'
mkcfg "VZDUMP_MODE=suspend"
PJ --dry-run integrate register
has "VZDUMP_MODE=suspend: the job runs in suspend mode (102 still in a stop job)" '.backup_job.mode == "suspend" and .backup_job.stop_mode_guests == ["102"]'
P --dry-run integrate register
grep -qx '    Mode:        suspend; guest(s) 102 must be backed up in stop mode (fuse, VZDUMP_STOP_VMIDS or the pbo-stop tag): the hook refuses them in another mode' <<<"$out" \
    && ok "VZDUMP_MODE=suspend: the Mode line" || bad "suspend text: $out"
mkcfg; P integrate disable --yes
# prepare without a mode on a node whose storage is catalogue only (enabled
# with --catalog-only before 0.7: no stamp, no hook line): it stays catalogue
# only, the next register gives it no path
reset_pve; mkcfg "PBO_INTEGRATION=both"
printf '\npbo: pbo\n\tcontent backup\n\tnodes %s\n' "$NODE" >> "$RUN/storage.cfg"
P integrate status
grep -q "^ready: *not prepared (no $STAMP: pbo integrate prepare both --catalog-only)" <<<"$out" \
    && ok "status: the prepare it names keeps the mode and catalogue only" || bad "status hint: $(grep '^ready' <<<"$out")"
rm -rf "$RUN/cache/spool"; : > "$MOCK_LOG"
P integrate prepare --yes
[[ $rc == 0 ]] && grep -qx 'catalog_only=true' "$STAMP" && grep -qx 'mode=both' "$STAMP" && cmp -s "$RUN/vzdump.conf.orig" "$RUN/vzdump.conf" \
    && [[ ! -d "$RUN/cache/spool/dump" ]] && grep -q 'integrate prepare mode=both storage=pbo catalog_only=true' "$RUN/log/audit.log" \
    && ok "prepare without a mode on a catalogue-only storage: the stamp says catalogue only, vzdump.conf untouched, no spool" \
    || bad "co prepare: rc=$rc $(cat "$STAMP" 2>&1) $(diff "$RUN/vzdump.conf.orig" "$RUN/vzdump.conf")"
: > "$MOCK_LOG"
P integrate register --yes
[[ $rc == 0 ]] && ! grep -q '^pvesm set pbo --path' "$MOCK_LOG" && ! grep -q $'^\tpath' <(sed -n '/^pbo: pbo/,/^$/p' "$RUN/storage.cfg") \
    && ok "... and the register after it gives the storage no path" || bad "co register: rc=$rc $(grep pvesm "$MOCK_LOG")"
# a mode given prepares a backup target, as before; doctor names a stamp the
# next register would repoint the storage to
P integrate prepare both --yes
[[ $rc == 0 ]] && grep -qx 'catalog_only=false' "$STAMP" && ok "prepare both on that node: a backup target (the stamp says so)" || bad "prepare both: rc=$rc $(cat "$STAMP")"
PJ doctor
doctor_has "doctor: a stamp that would make register give the catalogue-only storage a path is a WARN" \
    warn "the readiness stamp .*pve-ready.pbo says a backup target, storage 'pbo' is catalogue only \\(no path\\): the next 'pbo integrate register' would give it the spool path .*; 'pbo integrate prepare both --catalog-only' writes the stamp as the storage is"
doctor_lacks "doctor: ... and no OK line says the node is prepared" "this node is prepared for storage"
mkcfg "PBO_INTEGRATION=both"; P integrate disable --yes
# STATE_DIR a symlink (the state on another disk, linked back): prepare follows
# it and writes the stamp there, as 0.6's enable worked
reset_pve; rm -rf "$RUN/state2" "$RUN/statelink"; mkdir -p "$RUN/state2"; ln -s "$RUN/state2" "$RUN/statelink"
mkcfg "STATE_DIR=$RUN/statelink"
P integrate prepare both --yes
[[ $rc == 0 && -f "$RUN/state2/pve-ready.pbo" && ! -L "$RUN/state2/pve-ready.pbo" && "$(stat -c %a "$RUN/state2/pve-ready.pbo")" == 600 ]] \
    && cmp -s "$RUN/vz.want" "$RUN/vzdump.conf" \
    && ok "a symlinked STATE_DIR: prepare writes the stamp through it (0600), no failure after the hook line" || bad "STATE_DIR symlink: rc=$rc $(tail -2 "$RUN/err") $(ls -l "$RUN/state2")"
P integrate disable --yes
mkcfg; rm -rf "$RUN/state2" "$RUN/statelink"
P integrate prepare integrated --catalog-only --yes
[[ $rc == 64 ]] && ok "prepare integrated --catalog-only: refused (64), as enable" || bad "prepare integrated co: rc=$rc"
P integrate prepare --bogus
[[ $rc == 64 ]] && ok "prepare: an unknown word is 64" || bad "prepare bogus: rc=$rc"
P integrate register both
[[ $rc == 64 ]] && ok "register takes no mode (64): it comes from the stamp" || bad "register mode arg: rc=$rc"

# --- per-node storage ids in a cluster --------------------------------------------------------------
# storage.cfg is one file for the cluster and a storage's path is the same on
# every node it serves: each node gets pbo-<node> (--nodes <node>, its own
# spool); a single node keeps pbo; an entry pbo made for this node keeps its
# id; an explicit PVE_STORAGE_ID wins.
reset_pve; mkcfg; rm -f "$RUN/cache/spool/dump/"vzdump-* 2>/dev/null
sid() { "$BIN" config get PVE_STORAGE_ID 2>&1; }
members none
[[ "$(sid)" == pbo ]] && ok "storage id: pbo on a node whose member list has no cluster block" || bad "no-cluster id: $(sid)"
members 1
[[ "$(sid)" == pbo ]] && ok "storage id: pbo on a single node (pmxcfs lists it as a cluster of one, nodes: 1)" || bad "single node id: $(sid)"
members 3
[[ "$(sid)" == "pbo-$NODE" ]] && ok "storage id: pbo-<node> in a cluster of three" || bad "cluster id: $(sid)"
printf '\npbo: pbo\n\tcontent backup\n\tnodes %s\n\tpath %s\n' "$NODE" "$RUN/cache/spool" >> "$RUN/storage.cfg"
[[ "$(sid)" == pbo ]] && ok "storage id: an entry pbo made for this node before (nodes $NODE) keeps its id" || bad "kept id: $(sid)"
cp "$RUN/storage.cfg.orig" "$RUN/storage.cfg"
printf '\npbo: pbo\n\tcontent backup\n\tnodes pve2\n\tpath /srv/pve2/spool\n' >> "$RUN/storage.cfg"
[[ "$(sid)" == "pbo-$NODE" ]] && ok "storage id: another node's pbo entry is not this node's (pbo-<node>)" || bad "other node's entry: $(sid)"
mkcfg "PVE_STORAGE_ID=pbo-custom"
[[ "$(sid)" == pbo-custom ]] && ok "storage id: an explicit PVE_STORAGE_ID wins" || bad "explicit id: $(sid)"
# PVE's parse_id (PVE::JSONSchema): 2+ characters, a letter first, a letter or
# digit last, '.' allowed; checked before the lock file, any directory or the
# catalogue
idv() { bash -c 'source lib/integrate.sh; for i in "$@"; do _integ_id_valid "$i" && printf "%s=ok " "$i" || printf "%s=no " "$i"; done' _ "$@"; }
[[ "$(idv ab pbo.node1 PBO-1 pbo_x a pbo. pbo- 1pbo 'pb o' '')" == "ab=ok pbo.node1=ok PBO-1=ok pbo_x=ok a=no pbo.=no pbo-=no 1pbo=no pb o=no =no " ]] \
    && ok "storage id: PVE's parse_id: ab and pbo.node1 taken; a, pbo., pbo-, 1pbo refused" || bad "id rule: $(idv ab pbo.node1 PBO-1 pbo_x a pbo. pbo- 1pbo 'pb o' '')"
idok=1
for bid in a pbo. pbo-; do
    mkcfg "PVE_STORAGE_ID=$bid" "PVE_SPOOL_DIR=$RUN/idcheck/spool" "PVE_STAGING_DIR=$RUN/idcheck/staging" "PBO_CATALOG=$RUN/idcheck/catalog.json"
    snap; rm -rf "$RUN/idcheck" "$RUN/lock/pbo.integrate"; : > "$MOCK_LOG"
    P integrate enable both --yes
    [[ $rc == 78 ]] && grep -qF "PVE_STORAGE_ID '$bid' is not a valid PVE storage id" "$RUN/err" && [[ ! -e "$RUN/idcheck" && ! -e "$RUN/lock/pbo.integrate" ]] \
        && ! grep -qE '^(pvesm|systemctl enable)' "$MOCK_LOG" && cmp -s "$RUN/config" "$RUN/c.before" \
        || { idok=0; bad "storage id '$bid': rc=$rc $(tail -1 "$RUN/err") $(ls -R "$RUN/idcheck" 2>&1 | head -3) $(cat "$MOCK_LOG")"; }
done
(( idok )) && ok "storage id: an id PVE refuses (a, pbo., pbo-) stops enable (78) before the lock, the spool, the catalogue or any PVE call"
mkcfg "PVE_STORAGE_ID=pbo"; snap
P integrate enable both --yes
[[ $rc == 69 ]] && grep -q "storage 'pbo' belongs to node(s) pve2 (storage.cfg: nodes pve2), not to $NODE" "$RUN/err" && grep -q "pbo config unset PVE_STORAGE_ID" "$RUN/err" \
    && ok "enable refuses to take over another node's storage (it would point it at this node's spool)" || bad "other node's storage: rc=$rc $(tail -1 "$RUN/err")"
unchanged "... and changes nothing"
# enable from scratch in the cluster
mkcfg; : > "$MOCK_LOG"
P integrate enable both --yes
[[ $rc == 0 ]] && grep -qx "pvesm add pbo pbo-$NODE --content backup --nodes $NODE --path $RUN/cache/spool" "$MOCK_LOG" \
    && grep -q "^pbo: pbo-$NODE$" "$RUN/storage.cfg" && grep -q '^pbo: pbo$' "$RUN/storage.cfg" \
    && ok "enable in a cluster: pvesm add pbo pbo-<node> --nodes <node> --path <its spool>; the other node's entry untouched" || bad "cluster enable: rc=$rc $(grep pvesm "$MOCK_LOG") $(tail -2 "$RUN/err")"
grep -qx "PVE_STORAGE_ID=pbo-$NODE" "$RUN/config" && grep -qx 'PBO_INTEGRATION=both' "$RUN/config" \
    && ok "enable: the derived per-node id pinned in the local config, next to the mode" || bad "pin: $(grep -E 'PVE_STORAGE_ID|PBO_INTEGRATION' "$RUN/config")"
PJ integrate status
has "status: the per-node storage, its recipe" \
    ".storage.id == \"pbo-$NODE\" and .storage.present and .storage.nodes == \"$NODE\" and .recipe.source == \"storage.cfg\" and (.recipe.storage_cfg | startswith(\"pbo: pbo-$NODE\n\"))"
PJ doctor
doctor_has "doctor: the per-node storage OK" ok "storage 'pbo-$NODE' \\(pbo, backup target"
doctor_lacks "doctor: no shared-id suggestion for a per-node storage" "in a cluster of"
grep -q "\"storage_id\":\"pbo-$NODE\"" "$RUN/catalog/index.json" && ok "the catalogue names the configured storage id" || bad "catalog sid: $(jq -c '{storage_id}' "$RUN/catalog/index.json" 2>&1)"
# a cluster-wide job on another node's storage backs up nothing here: it owns no guest of this node
printf '\npbo: pbo-pve2\n\tcontent backup\n\tnodes pve2\n\tpath /srv/pve2/spool\n' >> "$RUN/storage.cfg"
printf '[{"id":"job-pve2","all":1,"storage":"pbo-pve2","compress":"0"},{"id":"job-here","vmid":"101","storage":"pbo-%s","compress":"0"}]\n' "$NODE" > "$RUN/jobs.json"
export MOCK_PVESH_BACKUP_JSON="$RUN/jobs.json"
PJ integrate status
has "ownership: a job on another node's pbo storage owns no guest here, the job on this node's does" \
    '(.jobs | map(.id)) == ["job-here"] and .ownership["101"] == "pve:job-here" and .ownership["102"] == "pbo" and .ownership["103"] == "pbo"'
printf '[{"id":"job-here","vmid":"101","storage":"pbo-%s","enabled":0}]\n' "$NODE" > "$RUN/jobs.json"
: > "$MOCK_LOG"
P integrate disable --yes
[[ $rc == 0 ]] && grep -qx "pvesm remove pbo-$NODE" "$MOCK_LOG" && ! grep -q "^pbo: pbo-$NODE$" "$RUN/storage.cfg" \
    && grep -q '^pbo: pbo-pve2$' "$RUN/storage.cfg" && grep -q '^pbo: pbo$' "$RUN/storage.cfg" \
    && ok "disable in a cluster: removes this node's storage only" || bad "cluster disable: rc=$rc $(grep pvesm "$MOCK_LOG") $(tail -2 "$RUN/err")"
unset MOCK_PVESH_BACKUP_JSON
# the one shared id of before 0.6, serving every node: doctor suggests the move
reset_pve; mkcfg "PBO_INTEGRATION=both"
printf '\npbo: pbo\n\tcontent backup\n\tpath %s\n' "$RUN/cache/spool" >> "$RUN/storage.cfg"
[[ "$(sid)" == pbo ]] && ok "storage id: a pbo entry for every node (no nodes) keeps its id" || bad "shared kept: $(sid)"
PJ doctor
doctor_has "doctor WARN: a cluster still on the shared id, with the way to move" warn "storage 'pbo' in a cluster of 3 nodes serves every node: .*\\(pbo-$NODE\\).*'pbo integrate disable' \\(it takes this node off the entry's nodes; the last node removes it\\).*'pbo config set PVE_STORAGE_ID pbo-$NODE'.*recreate the jobs for this node with storage pbo-$NODE by hand \\(pbo never edits jobs.cfg\\)"
for m in none 1; do
    members "$m"
    PJ doctor
    doctor_lacks "doctor: no such suggestion on a single node (member list: $m)" "in a cluster of"
done
members 3
# an entry pbo made for this node before 0.6 (nodes <this node>) is its own storage already
reset_pve; mkcfg "PBO_INTEGRATION=both"
printf '\npbo: pbo\n\tcontent backup\n\tnodes %s\n\tpath %s\n' "$NODE" "$RUN/cache/spool" >> "$RUN/storage.cfg"
PJ doctor
doctor_lacks "doctor: no move suggestion for a kept per-node pbo entry (nodes $NODE)" "in a cluster of"
reset_pve; mkcfg "PBO_INTEGRATION=both"
printf '\npbo: pbo\n\tcontent backup\n\tnodes %s,pve2\n\tpath %s\n' "$NODE" "$RUN/cache/spool" >> "$RUN/storage.cfg"
PJ doctor
doctor_has "doctor WARN: a pbo entry for this node and another one is still shared" warn "storage 'pbo' in a cluster of 3 nodes serves node\\(s\\) $NODE,pve2: "

# a shared entry (pve2 backs up to it) and a first enable on this node: its
# path must not change, for the others' sake
reset_pve; mkcfg
printf '\npbo: pbo\n\tcontent backup\n\tpath %s\n' "$RUN/cache/spool" >> "$RUN/storage.cfg"; snap; : > "$MOCK_LOG"
P integrate enable both --catalog-only --yes
[[ $rc == 69 ]] && grep -q "storage 'pbo' serves every node of the cluster with path $RUN/cache/spool: --catalog-only would delete that path for all of them" "$RUN/err" \
    && [[ "$(n_calls '^pvesm set')" == 0 ]] \
    && ok "enable --catalog-only refuses to delete the path of a pbo entry every node uses (no pvesm set)" || bad "shared catalog-only: rc=$rc $(grep pvesm "$MOCK_LOG") $(tail -1 "$RUN/err")"
unchanged "... and changes nothing"
reset_pve; mkcfg
printf '\npbo: pbo\n\tcontent backup\n\tnodes %s,pve2\n\tpath /srv/pve2/spool\n' "$NODE" >> "$RUN/storage.cfg"; snap; : > "$MOCK_LOG"
P integrate enable both --yes
[[ $rc == 69 ]] && grep -q "storage 'pbo' serves node(s) $NODE,pve2 with path /srv/pve2/spool, this node's spool is $RUN/cache/spool" "$RUN/err" \
    && [[ "$(n_calls '^pvesm set')" == 0 ]] \
    && ok "enable refuses to repoint a pbo entry this node shares with another (nodes $NODE,pve2, another path; no pvesm set)" || bad "shared repoint: rc=$rc $(grep pvesm "$MOCK_LOG") $(tail -1 "$RUN/err")"
unchanged "... and changes nothing"
# the id is already the derived default (the shared entry serves this node):
# unsetting PVE_STORAGE_ID would change nothing, the hint says to set it
reset_pve; mkcfg
printf '\npbo: pbo\n\tcontent backup\n\tpath /srv/spool\n' >> "$RUN/storage.cfg"
P integrate enable both --yes
[[ $rc == 69 ]] && grep -qF "pbo config set PVE_STORAGE_ID pbo-$NODE" "$RUN/err" && ! grep -q 'config unset PVE_STORAGE_ID' "$RUN/err" \
    && ok "refusal for a shared entry with another path: the hint sets pbo-<node> (an unset would keep 'pbo')" || bad "hint: rc=$rc $(tail -1 "$RUN/err")"

# disable on a node of a shared entry takes this node off it; the others keep it
reset_pve; mkcfg "PBO_INTEGRATION=both"
printf '\npbo: pbo\n\tcontent backup\n\tpath %s\n' "$RUN/cache/spool" >> "$RUN/storage.cfg"; : > "$MOCK_LOG"
P integrate disable --yes
[[ $rc == 0 ]] && grep -qx 'pvesm set pbo --nodes pve2,pve3' "$MOCK_LOG" && [[ "$(n_calls '^pvesm remove')" == 0 ]] \
    && grep -q '^pbo: pbo$' "$RUN/storage.cfg" && grep -qx $'\tnodes pve2,pve3' "$RUN/storage.cfg" \
    && grep -q "storage 'pbo' serves other nodes too: it stays for node(s) pve2,pve3" "$RUN/err" \
    && ok "disable with a pbo entry for every node: narrowed to the other nodes (pvesm set --nodes), not removed, with a warning" \
    || bad "shared disable: rc=$rc $(grep pvesm "$MOCK_LOG") $(tail -2 "$RUN/err")"
[[ "$(sid)" == "pbo-$NODE" && "$(mode_in_cfg)" == standalone ]] && ok "... after it, this node's default id is its own pbo-<node>" || bad "after shared disable: $(sid) $(mode_in_cfg)"
reset_pve; mkcfg "PBO_INTEGRATION=both"
printf '\npbo: pbo\n\tcontent backup\n\tnodes pve2,%s\n\tpath %s\n' "$NODE" "$RUN/cache/spool" >> "$RUN/storage.cfg"; : > "$MOCK_LOG"
P integrate disable --yes
[[ $rc == 0 ]] && grep -qx 'pvesm set pbo --nodes pve2' "$MOCK_LOG" && [[ "$(n_calls '^pvesm remove')" == 0 ]] && grep -qx $'\tnodes pve2' "$RUN/storage.cfg" \
    && ok "disable with nodes pve2,<this node>: the entry stays for pve2 only" || bad "shared list disable: rc=$rc $(grep pvesm "$MOCK_LOG") $(tail -2 "$RUN/err")"

# a config copied from another node names that node's pinned id: disable
# must not remove it (it would be gone for the whole cluster)
NODE=pve2; members 2
reset_pve; mkcfg "PBO_INTEGRATION=both" "PVE_STORAGE_ID=pbo-pve1"
printf '\npbo: pbo-pve1\n\tcontent backup\n\tnodes pve1\n\tpath /srv/pve1/spool\n' >> "$RUN/storage.cfg"; snap; : > "$MOCK_LOG"
P integrate disable --yes
[[ $rc == 78 ]] && grep -q "storage 'pbo-pve1' belongs to node(s) pve1, not pve2: removing it here would delete it for the whole cluster" "$RUN/err" \
    && [[ "$(n_calls '^pvesm')" == 0 && "$(mode_in_cfg)" == both ]] \
    && ok "disable refuses another node's storage (pinned id in a copied config): no pvesm call, the mode unchanged" || bad "other node disable: rc=$rc $(grep pvesm "$MOCK_LOG") $(tail -1 "$RUN/err")"
unchanged "... and changes nothing"
# the same two nodes: pve1 has its storage pbo-pve1 (nodes pve1); on pve2
# only a prepare ran. Doctor on pve2 names pve2's own unfinished prepare: the
# other node's storage is not this node's
reset_pve; mkcfg
printf '\npbo: pbo-pve1\n\tcontent backup\n\tnodes pve1\n\tpath /srv/pve1/spool\n' >> "$RUN/storage.cfg"
P integrate prepare both --yes
[[ $rc == 0 && -f "$RUN/state/pve-ready.pbo-pve2" ]] || bad "pve2 prepare: rc=$rc $(tail -2 "$RUN/err")"
PJ doctor
doctor_has "cluster: doctor names this node's unfinished prepare though another node has a pbo storage" \
    warn "pbo's hook line in .* and the readiness stamp .*pve-ready.pbo-pve2, but no pbo storage for this node in .*: an unfinished 'pbo integrate prepare' or 'enable'; finish it with 'pbo integrate register'"
doctor_lacks "cluster: ... and says nothing of the other node's storage" "storage.cfg has a pbo storage \\(pbo-pve1\\)"
P integrate disable --yes
NODE=pve1; members 3
reset_pve; mkcfg

# --- a vzdump.conf with its own hook: moved into the chain (VZDUMP_CHAIN_HOOK) ---------------------------
members 1; reset_pve; mkcfg
mkdir -p "$RUN/hooks"; chmod 0755 "$RUN" "$RUN/hooks"; SH="$RUN/hooks/site-hook"
printf '%s\n' '#!/bin/sh' "echo \"\$1 \${3:-} STOREID=\${STOREID:-}\" >> $RUN/chain.log" 'exit 0' > "$SH"; chmod 0755 "$SH"
printf 'script: %s\n' "$SH" >> "$RUN/vzdump.conf"; snap
P integrate prepare both --yes </dev/null
[[ $rc == 69 ]] && grep -q "already runs a hook script (script: $SH)" "$RUN/err" && grep -q -- '--chain-hook' "$RUN/err" \
    && ok "chain: a foreign script without --chain-hook off a terminal: refused, the refusal names --chain-hook" || bad "chain no flag: rc=$rc $(tail -1 "$RUN/err")"
unchanged "chain: ... nothing changed"
chmod 0775 "$SH"
P integrate prepare both --chain-hook --yes </dev/null
[[ $rc == 69 ]] && grep -q "which pbo will not chain: .*writable by group or others" "$RUN/err" && ok "chain: --chain-hook refuses a script others can write" || bad "chain unsafe: rc=$rc $(tail -1 "$RUN/err")"
unchanged "chain: ... nothing changed"
chmod 0755 "$SH"
PJ --dry-run integrate enable both --chain-hook --yes
has "chain: the dry run plans VZDUMP_CHAIN_HOOK" '.ok and any(.steps[]; test("^config: VZDUMP_CHAIN_HOOK=.*site-hook"))'
unchanged "chain: ... the dry run changes nothing"
P integrate enable both --chain-hook --yes </dev/null
[[ $rc == 0 ]] && grep -qx "VZDUMP_CHAIN_HOOK=$SH" "$RUN/config" && grep -qx "script: $HOOK" "$RUN/vzdump.conf" && ! grep -q "site-hook" "$RUN/vzdump.conf" \
    && ok "chain: enable --chain-hook: VZDUMP_CHAIN_HOOK in the config, pbo's hook line in place of the script" || bad "chain enable: rc=$rc $(tail -2 "$RUN/err") $(cat "$RUN/vzdump.conf")"
PJ doctor
doctor_has "chain: doctor OK names the chained hook" ok "chained vzdump hook .*site-hook: pbo's hook runs it in every phase"
# a PVE job to the pbo storage: the chained hook runs in every phase, pbo still ingests
: > "$RUN/chain.log"
n0="$(RESTIC_PASSWORD_FILE="$RUN/pass" RESTIC_CACHE_DIR="$RUN/rcache" restic --repo "$RUN/cache/repo" snapshots --json --tag vmid=8101 2>/dev/null | jq length)"
printf 'arch: amd64\nhostname: c8101\nrootfs: local:vm-8101-disk-0,size=1G\n' > "$RUN/conf/8101.conf"
PBO_HOOK_BIN="$BIN" MOCK_VZDUMP_HOOK_ENV="PBO_CONFIG PBO_HOOK_BIN PBO_PVE_STORAGE_CFG PBO_NO_NOTIFY MOCK_CONF_DIR MOCK_LOG TEST_RUN RESTIC_ENV_FILE NTFY_CREDS_FILE PBO_PVE_TEMPLATE_DIR PBO_PVE_PLUGIN_PATH PBO_PVE_PLUGIN_CHECK" \
    PBO_PVE_STORAGE_CFG="$RUN/storage.cfg" MOCK_SPOOL="$RUN/cache/spool" MOCK_VZDUMP_HOOK=1 MOCK_VZDUMP_SCRIPT="$HOOK" \
    vzdump 8101 --storage pbo --compress 0 --mode snapshot >"$RUN/v.out" 2>&1; rc=$?
n1="$(RESTIC_PASSWORD_FILE="$RUN/pass" RESTIC_CACHE_DIR="$RUN/rcache" restic --repo "$RUN/cache/repo" snapshots --json --tag vmid=8101 2>/dev/null | jq length)"
[[ $rc == 0 && "$(cut -d' ' -f1 "$RUN/chain.log" | paste -sd' ' -)" == "job-init job-start backup-start pre-stop pre-restart post-restart backup-end log-end job-end" ]] \
    && grep -q '^backup-end 8101 STOREID=pbo$' "$RUN/chain.log" && [[ "$n1" == $((n0+1)) ]] \
    && ok "chain: a job to the pbo storage runs the chained hook in every phase and is ingested" || bad "chain pbo storage: rc=$rc n0=$n0 n1=$n1 $(cat "$RUN/chain.log") $(tail -4 "$RUN/v.out")"
rm -f "$RUN/conf/8101.conf"
P integrate disable --yes </dev/null
[[ $rc == 0 ]] && grep -qx "script: $SH" "$RUN/vzdump.conf" && ! grep -qxF "script: $HOOK" "$RUN/vzdump.conf" \
    && ok "chain: disable gives vzdump.conf its own script back (PVE jobs keep running it)" || bad "chain disable: rc=$rc $(cat "$RUN/vzdump.conf") $(tail -2 "$RUN/err")"
[[ ! -e "$RUN/state/integrate.chained-hook" ]] && ok "chain: ... and removes the record of the moved line" || bad "chain marker left: $(cat "$RUN/state/integrate.chained-hook")"
# a hook prepare moved that has become unsafe since: not made root's hookscript again
reset_pve; mkcfg
printf 'script: %s\n' "$SH" >> "$RUN/vzdump.conf"
P integrate enable both --chain-hook --yes </dev/null
[[ $rc == 0 && "$(cat "$RUN/state/integrate.chained-hook" 2>/dev/null)" == "$SH" ]] \
    && ok "chain: prepare records the script: line it moved" || bad "chain marker: rc=$rc $(ls "$RUN/state") $(tail -2 "$RUN/err")"
chmod 0775 "$SH"
P integrate disable --yes </dev/null
[[ $rc == 0 ]] && ! grep -q '^script:' "$RUN/vzdump.conf" && grep -q "gets no script: line for the chained hook (pbo refuses the hook .*writable by group or others" "$RUN/err" \
    && [[ ! -e "$RUN/state/integrate.chained-hook" ]] \
    && ok "chain: disable does not write back a moved hook pbo now refuses, and says why" || bad "chain disable refused hook: rc=$rc $(cat "$RUN/vzdump.conf") $(tail -2 "$RUN/err")"
chmod 0755 "$SH"
# VZDUMP_CHAIN_HOOK set by hand (prepare moved nothing): disable never adds it to vzdump.conf
reset_pve; mkcfg "VZDUMP_CHAIN_HOOK=$SH"
P integrate enable both --yes </dev/null
[[ $rc == 0 && ! -e "$RUN/state/integrate.chained-hook" ]] || bad "chain by hand, enable: rc=$rc $(tail -2 "$RUN/err")"
P integrate disable --yes </dev/null
[[ $rc == 0 ]] && cmp -s "$RUN/vzdump.conf" "$RUN/vzdump.conf.orig" && grep -q "was not moved there by 'pbo integrate prepare --chain-hook'" "$RUN/err" \
    && ok "chain: a key set by hand: disable leaves vzdump.conf as before enable (no script: line) and warns" || bad "chain by hand, disable: rc=$rc $(diff "$RUN/vzdump.conf.orig" "$RUN/vzdump.conf") $(tail -2 "$RUN/err")"
reset_pve; mkcfg "VZDUMP_CHAIN_HOOK=$SH"; rm -f "$RUN/vzdump.conf"
P integrate enable both --catalog-only --yes </dev/null
[[ $rc == 0 && ! -e "$RUN/vzdump.conf" ]] || bad "chain by hand, catalog-only enable: rc=$rc $(tail -2 "$RUN/err")"
P integrate disable --yes </dev/null
[[ $rc == 0 && ! -e "$RUN/vzdump.conf" ]] && ok "chain: a key set by hand and no vzdump.conf: disable creates none" || bad "chain no conf: rc=$rc $(cat "$RUN/vzdump.conf" 2>&1) $(tail -2 "$RUN/err")"
# standalone: vzdump.conf's own hook differs from the key, so pbo's own runs drop it
reset_pve; mkcfg "VZDUMP_CHAIN_HOOK=$SH"
printf 'script: /usr/local/bin/other-hook\n' >> "$RUN/vzdump.conf"
PJ doctor
doctor_has "chain: standalone, vzdump.conf runs another hook than VZDUMP_CHAIN_HOOK: doctor warns" warn \
    "runs the hook script /usr/local/bin/other-hook, but pbo's own backups run VZDUMP_CHAIN_HOOK=.*site-hook instead"
reset_pve; mkcfg "VZDUMP_CHAIN_HOOK=$SH"
printf 'script: %s\n' "$SH" >> "$RUN/vzdump.conf"
PJ doctor
doctor_has "chain: standalone, vzdump.conf runs the same hook: doctor OK" ok "chained vzdump hook .*site-hook: pbo's own backups run it"
NODE=pve1; members 3
reset_pve; mkcfg

# --- roles and rights ---------------------------------------------------------------------------------
mkcfg "PBO_ROLE=janitor"
PBO_JANITOR_ALLOW_ROOT=1 P integrate status
[[ $rc == 64 ]] && grep -q "'integrate' is not available on a janitor" "$RUN/err" && ok "janitor: integrate refused" || bad "janitor: rc=$rc $(tail -1 "$RUN/err")"
mkcfg
if [[ "$(id -u)" != 0 ]]; then
    PBO_INTEGRATE_ALLOW_NONROOT=0 P integrate enable both --yes
    [[ $rc == 64 ]] && grep -q 'run it as root' "$RUN/err" && ok "non-root: enable refused" || bad "non-root: rc=$rc"
    PBO_INTEGRATE_ALLOW_NONROOT=0 PJ integrate status
    has "non-root: status still works" '.ok'
else
    skip "non-root refusal (running as root)"
fi
P integrate bogus
[[ $rc == 64 ]] && ok "unknown subcommand: usage" || bad "bogus: rc=$rc"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" == 0 ]]
