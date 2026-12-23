#!/usr/bin/env bash
export PBO_NO_NOTIFY=1
# tests/units.sh: the systemd units in systemd/. systemd-analyze verify reads
# copies of them (ExecStart= pointed at this checkout's pbo, which exists) in
# run-units/: the syntax, every directive known to this systemd, each timer's
# service. Then the rules the units follow: every host service that reads the
# config is ordered after pve-cluster.service (the config can live on pmxcfs,
# which pbo skips while it is not mounted); the janitor (an unprivileged user,
# no Proxmox) is sandboxed; the host's units, which run vzdump, pct, qm and the
# FUSE mount PVE reads, get nothing that makes a mount namespace. Nothing is
# installed, enabled or started.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
ROOT="$PWD"
pass=0; fail=0
ok()   { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }
skip() { printf '  SKIP %s\n' "$1"; }
printf 'pbo: systemd units\n'
RUN="$ROOT/run-units"; rm -rf "$RUN"; mkdir -p "$RUN/u"

# directive VALUES of a unit (the effective lines, comments left out)
dv() { sed -nE "s/^$2=(.*)$/\\1/p" "systemd/$1"; }

for u in systemd/*.service systemd/*.timer; do
    sed "s#/usr/local/lib/pbo/pbo#$ROOT/pbo#g" "$u" > "$RUN/u/${u##*/}"
done
n="$(find "$RUN/u" -name 'pbo*' | wc -l)"
if command -v systemd-analyze >/dev/null 2>&1; then
    # lines about the system's own units (a dependency it loads, such as a
    # CI image's xfs_scrub_all.service with a directive this systemd dropped)
    # are not pbo's to fix
    out="$(cd "$RUN/u" && systemd-analyze verify --man=no ./*.service ./*.timer 2>&1)"; rc=$?
    out="$(grep -vE '^/(usr/lib|lib|etc|run)/systemd/' <<<"$out")"
    [[ $rc == 0 && -z "$out" ]] && ok "systemd-analyze verify: all $n units (syntax, known directives, each timer's service)" \
        || bad "systemd-analyze verify (exit $rc): $out"
    # the check works: a unit with a typo is refused
    printf '[Unit]\nDescription=x\n[Service]\nType=oneshot\nExecStart=%s -V\nProtectSystm=full\n' "$ROOT/pbo" > "$RUN/u/typo.service"
    out="$(cd "$RUN/u" && systemd-analyze verify --man=no ./typo.service 2>&1)"
    grep -q 'ProtectSystm' <<<"$out" && ok "systemd-analyze verify names an unknown directive (the check is not a no-op)" || bad "typo not reported: $out"
    rm -f "$RUN/u/typo.service"
else
    skip "systemd-analyze verify (no systemd-analyze here)"
fi

# every host service that reads the config runs after pmxcfs is mounted
miss=''
for u in systemd/pbo*.service; do
    s="${u##*/}"
    case "$s" in pbo-janitor.service|pbo-mount.service) continue ;; esac
    [[ " $(dv "$s" After) " == *" pve-cluster.service "* ]] || miss+="$s "
done
[[ -z "$miss" ]] && ok "every host service that reads the config is ordered After=pve-cluster.service" || bad "no After=pve-cluster.service: $miss"
[[ " $(dv pbo-janitor.service After) " != *pve-cluster* ]] && ok "the janitor (no Proxmox) is not ordered after pve-cluster" || bad "janitor after pve-cluster"

# the janitor's sandbox
want='NoNewPrivileges=yes PrivateTmp=yes PrivateDevices=yes ProtectSystem=full ProtectKernelTunables=yes ProtectKernelModules=yes ProtectControlGroups=yes RestrictSUIDSGID=yes LockPersonality=yes'
miss=''
for kv in $want; do grep -qx "$kv" systemd/pbo-janitor.service || miss+="$kv "; done
[[ -z "$miss" && -z "$(dv pbo-janitor.service ReadWritePaths)" && -z "$(dv pbo-janitor.service ProtectHome)" ]] \
    && [[ "$(dv pbo-janitor.service ProtectSystem)" == full ]] \
    && ok "pbo-janitor.service: sandboxed (NoNewPrivileges, PrivateTmp, ProtectSystem=full, ...), no path list the config could outgrow" || bad "janitor sandbox: missing $miss"
# install.sh --janitor writes its copy with sed (User=, Group=): the sandbox stays
out="$(PBO_INSTALL_TEST=1 PBO_INSTALL_CFGDIR="$RUN/etc" PBO_INSTALL_UNITDIR="$RUN/inst" PBO_INSTALL_SYSTEMCTL=true \
       bash -c 'mkdir -p "$PBO_INSTALL_UNITDIR"; source ./install.sh; ROLE=janitor JUSER=backupuser; inst_janitor_units' 2>&1)"
grep -qx 'User=backupuser' "$RUN/inst/pbo-janitor.service" 2>/dev/null && grep -qx 'ProtectSystem=full' "$RUN/inst/pbo-janitor.service" \
    && ok "install.sh --janitor: its unit keeps the sandbox (User= rewritten)" || bad "installed janitor unit: $out $(cat "$RUN/inst/pbo-janitor.service" 2>&1)"

# the host's units: nothing that gives them a mount namespace of their own
ns='PrivateTmp|PrivateDevices|PrivateMounts|ProtectSystem|ProtectHome|ReadOnlyPaths|ReadWritePaths|InaccessiblePaths|TemporaryFileSystem|BindPaths|BindReadOnlyPaths|MountFlags|ProtectKernelTunables|ProtectControlGroups'
host=(); for u in systemd/pbo*.service; do [[ "$u" == */pbo-janitor.service ]] || host+=("$u"); done
hits="$(grep -nE "^($ns)=" "${host[@]}" || true)"
[[ -z "$hits" ]] && ok "the host's units (vzdump, pct, qm, the FUSE mount PVE reads) have no mount-namespace sandboxing" || bad "host unit sandboxing: $hits"

rm -rf "$RUN"
printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
