#!/usr/bin/env bash
# tests/container/deb-lifecycle.sh: the .deb packages on a fresh Debian image,
# installed without a terminal. CI runs it in debian:trixie (the deb job):
#
#   deb-lifecycle.sh fresh     DIST        both packages on a clean image; a
#                                          janitor's doctor --fix (its logrotate),
#                                          then its upgrade to this tree built
#                                          as 0.8.0 with a changed logrotate
#                                          template (no conffile prompt)
#   deb-lifecycle.sh upgrade   DIST OLD    the 0.6.0 packages, a config written
#                                          by 0.6.0, then the upgrade to DIST;
#                                          the preinst guard (this tree built
#                                          as 0.8.0 against RETENTION_GROUP_BY=paths)
#   deb-lifecycle.sh upgrade07 DIST OLD07  the latest 0.7 packages on a node in
#                                          use: timers enabled, schedule drop-ins
#                                          (pbo's and the admin's own), the
#                                          Proxmox integration on; then the
#                                          upgrade to DIST changes none of it
#   deb-lifecycle.sh remove    DIST        lintian; the file trigger (a PVE
#                                          upgrade that breaks PVE::Storage);
#                                          the removal guard; remove; purge
#
# DIST holds the packages under test (packaging/build-deb.sh), OLD the 0.6.0
# and OLD07 the 0.7.5 release packages (their sha256 is pinned below). Run as
# root, inside a throwaway container: it installs packages and writes /etc/pbo.
#
# Proxmox VE is not in the image. libpve-storage-perl and pve-manager are
# empty stand-in packages carrying the version numbers pbo-pve-storage depends
# on, so this covers pbo's own packaging (dependencies, maintainer scripts,
# layout, the status block), not Proxmox. systemd is installed but not running
# (the container's first process is this script): systemctl exists, as on any
# host, and the timer state is read from the unit symlinks.
set -uo pipefail
mode="${1:-}"; dist="${2:-}"; old="${3:-}"
case "$mode" in fresh|upgrade|upgrade07|remove) ;; *) echo "usage: $0 fresh DIST | upgrade DIST OLD | upgrade07 DIST OLD07 | remove DIST" >&2; exit 64 ;; esac
[[ -d "$dist" ]] || { echo "no package directory: $dist" >&2; exit 64; }
[[ "$mode" != upgrade* || -d "$old" ]] || { echo "no old package directory: $old" >&2; exit 64; }
(( EUID == 0 )) || { echo "run as root, in a throwaway container" >&2; exit 64; }

pass=0 fail=0
ok()  { printf '  PASS %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL %s\n' "$1"; fail=$((fail+1)); }
check() { local what="$1"; shift; if "$@"; then ok "$what"; else bad "$what"; fi; }
show() { sed 's/^/    | /' "$1"; }

OLD_SHA_PBO=9b226a25a69443ea284fe20f052eadcbb9c0e75b8efa89129209835d1edc3404
OLD_SHA_PVE=5153c82883f1e0bebfd4fd1135d401851abb7753b1af4d342df16bcd9fa00b39
# the latest 0.7 release (upgrade07): raise it with each 0.7.x release
OLD07_VER=0.7.5
OLD07_SHA_PBO=765b3cb4d669f1909cdcc56844fdc992e9578062794fb08e0a66720372802058
OLD07_SHA_PVE=7828bce7164224ff8bc0649e14f6f7830fccfef46e9f6b5e3812a253496038ba

W="$(mktemp -d)"
export DEBIAN_FRONTEND=noninteractive
echo "== $mode: preparing the image"
apt-get update -qq >"$W/apt-update.log" 2>&1 || { show "$W/apt-update.log"; echo "apt-get update failed"; exit 1; }
apt-get install -y -qq --no-install-recommends systemd >"$W/apt-systemd.log" 2>&1 \
    || { show "$W/apt-systemd.log"; echo "installing systemd failed"; exit 1; }

# the stand-ins for the two Proxmox packages pbo-pve-storage depends on
standin() {   # NAME VERSION [PATH CONTENT]: PATH (with CONTENT) is the one file it ships
    local d="$W/standin-$1-$2"
    mkdir -p "$d/DEBIAN"
    printf 'Package: %s\nVersion: %s\nArchitecture: all\nMaintainer: pbo CI <ci@invalid>\nDescription: stand-in for CI\n pbo test image only.\n' "$1" "$2" > "$d/DEBIAN/control"
    if [[ -n "${3:-}" ]]; then mkdir -p "$d/$(dirname "$3")"; printf '%s\n' "$4" > "$d/$3"; fi
    dpkg-deb --root-owner-group --build "$d" "$W/$1_$2_all.deb" >/dev/null
}
standin libpve-storage-perl 9.1.26
standin pve-manager 9.3.1

new_pbo="$(ls "$dist"/pbo_*_all.deb)" || { echo "no pbo package in $dist"; exit 1; }
new_pve="$(ls "$dist"/pbo-pve-storage_*_all.deb)" || { echo "no pbo-pve-storage package in $dist"; exit 1; }
new_ver="$(dpkg-deb -f "$new_pbo" Version)"

# what an install must leave alone, and what it must not create
wants() { find /etc/systemd/system -path '*.wants/*' -name 'pbo*' 2>/dev/null | sort; }
state() { find /etc/pbo /var/lib/pbo /var/log/pbo /var/cache/pbo /run/lock/pbo /var/lock/pbo \
               /etc/systemd/system -printf '%p %y %m %s %T@\n' 2>/dev/null | sort; }

# install DESCRIPTION LOG PACKAGE...: apt without a terminal (stdin closed).
# apt runs dpkg in a pty of its own (Dpkg::Use-Pty), so the maintainer
# scripts' lines end in CR LF in the log: the CR is dropped.
install_pkgs() {
    local what="$1" log="$2" rc=0; shift 2
    apt-get install -y --no-install-recommends "$@" </dev/null >"$log" 2>&1 || rc=$?
    sed -i 's/\r$//' "$log"
    if (( rc == 0 )); then ok "$what"; else bad "$what (apt exit $rc)"; show "$log"; fi
}

if [[ "$mode" == fresh ]]; then
    echo "== fresh: pbo $new_ver and pbo-pve-storage on a clean image"
    install_pkgs "both packages install without a terminal" "$W/install.log" \
        "$W"/libpve-storage-perl_9.1.26_all.deb "$W"/pve-manager_*.deb "$new_pbo" "$new_pve"
    show "$W/install.log" | grep -E '^    \| (pbo|pbo-pve-storage|Not configured|Configured|Timers|Next):?' || true
    check "the status block names the version and the layout" \
        grep -qF "pbo $(/usr/sbin/pbo --version 2>/dev/null | awk '{print $NF}') installed (layout: deb)." "$W/install.log"
    check "the status block says not configured" grep -q '^Not configured\.' "$W/install.log"
    check "the status block's next step is pbo init" grep -qx 'Next: pbo init' "$W/install.log"
    check "no live config is written" test ! -e /etc/pbo/config
    check "/etc/pbo exists with mode 0700" test "$(stat -c %a /etc/pbo 2>/dev/null)" = 700
    check "no timer is enabled" test -z "$(wants)"
    check "the cache directory is not made by the installation" test ! -e /var/cache/pbo
    check "the plugin is installed" test -f /usr/share/perl5/PVE/Storage/Custom/PboPlugin.pm
    check "the vzdump hook is executable" test -x /usr/lib/pbo/vzdump-hook
    check "the catalogue timer unit is installed" test -f /usr/lib/systemd/system/pbo-catalog.timer
    check "the manual pages are installed (pbo(8), pbo.conf(5))" test -f /usr/share/man/man8/pbo.8.gz -a -f /usr/share/man/man5/pbo.conf.5.gz
    check "the bash completion is installed" grep -qx "complete -o default -C '/usr/sbin/pbo _complete' pbo" /usr/share/bash-completion/completions/pbo
    out="$(COMP_LINE='pbo con' COMP_POINT=7 /usr/sbin/pbo _complete pbo con pbo 2>&1)"
    check "completion: 'pbo con' gives config" test "$out" = config
    out="$(runuser -u nobody -- env COMP_LINE='pbo config set BACKUP_MODE ' COMP_POINT=27 /usr/sbin/pbo _complete pbo '' BACKUP_MODE 2>&1 | sort | tr '\n' ' ')"
    check "completion as nobody, without a config: a key's values" test "$out" = "batch stream "

    before="$(state)"
    rc=0; /usr/sbin/pbo init --plan </dev/null >"$W/plan.log" 2>&1 || rc=$?
    if (( rc == 0 )); then ok "pbo init --plan exits 0 without a terminal"
    else bad "pbo init --plan exits 0 without a terminal (exit $rc)"; show "$W/plan.log"; fi
    check "the plan writes nothing" test "$before" = "$(state)"

    rc=0; /usr/sbin/pbo setup </dev/null >"$W/setup.log" 2>&1 || rc=$?
    if (( rc == 64 )) && grep -q 'pbo init --answers' "$W/setup.log"; then
        ok "pbo setup with stdin not a terminal is refused (64) and names pbo init --answers"
    else bad "pbo setup with stdin not a terminal is refused (64) and names pbo init --answers (exit $rc)"; show "$W/setup.log"; fi
    check "the refused setup writes no config" test ! -e /etc/pbo/config

    # a janitor set up from the package, as its postinst says: the config from
    # the janitor example, then `pbo doctor --fix` as root. The postinst wrote
    # the logrotate file from the package's template, in the host form (rotate
    # as root, new logs root:root); doctor --fix rewrites it for JANITOR_USER.
    # It is no conffile, so dpkg never asks about it on an upgrade.
    check "the postinst wrote the logrotate file from the package's template (host form: rotate as root)" \
        sh -c "cmp -s /usr/share/pbo/logrotate /etc/logrotate.d/pbo && grep -q 'create 0600 root root' /etc/logrotate.d/pbo"
    check "pbo has no conffile (the logrotate file is pbo's own)" test -z "$(dpkg-query -W -f='${Conffiles}' pbo 2>/dev/null)"
    useradd --system --user-group --no-create-home --shell /usr/sbin/nologin restic
    # (read from the package: an image may leave /usr/share/doc out)
    dpkg-deb --fsys-tarfile "$new_pbo" | tar -xO ./usr/share/doc/pbo/examples/config.janitor.example \
        | sed 's/^JANITOR_USER=.*/JANITOR_USER=restic/' > /etc/pbo/config
    chown root:restic /etc/pbo/config; chmod 0640 /etc/pbo/config
    rc=0; /usr/sbin/pbo doctor --fix --perms-only </dev/null >"$W/janitor-fix.log" 2>&1 || rc=$?
    if [[ "$(grep -c '^    su restic restic$' /etc/logrotate.d/pbo)" == 2 && "$(grep -c 'create 0600 restic restic$' /etc/logrotate.d/pbo)" == 2 ]] \
       && ! grep -q 'root root' /etc/logrotate.d/pbo; then
        ok "a janitor's doctor --fix: logrotate rotates as JANITOR_USER and creates its logs for it"
    else bad "a janitor's doctor --fix: the logrotate file (doctor exit $rc)"; show /etc/logrotate.d/pbo; show "$W/janitor-fix.log"; fi
    apt-get install -y -qq --no-install-recommends logrotate >"$W/apt-logrotate.log" 2>&1 || { show "$W/apt-logrotate.log"; echo "installing logrotate failed"; exit 1; }
    rc=0; logrotate --debug /etc/logrotate.d/pbo >"$W/logrotate-debug.log" 2>&1 || rc=$?
    if (( rc == 0 )) && ! grep -qi 'error' "$W/logrotate-debug.log"; then ok "logrotate accepts the janitor's file"
    else bad "logrotate accepts the janitor's file (exit $rc)"; show "$W/logrotate-debug.log"; fi
    # the upgrade to a release whose logrotate template changed, on that
    # janitor, without a terminal and without --force-conf*: no conffile
    # prompt (dpkg would stop the configure at end of file), the janitor's
    # form stays
    src="$(cd "$(dirname "$0")/../.." && pwd)"
    mkdir -p "$W/t80" "$W/v80"
    tar -C "$src" --exclude=./.git --exclude='./run*' --exclude=./dist --exclude=./old --exclude=./old07 -cf - . | tar -C "$W/t80" -xf -
    sed -i 's/^readonly VERSION=".*"$/readonly VERSION="0.8.0"/' "$W/t80/pbo"
    printf '# a changed template\n' >> "$W/t80/etc/logrotate.d/pbo"
    rc=0; bash "$W/t80/packaging/build-deb.sh" "$W/v80" >"$W/build80.log" 2>&1 || rc=$?
    if (( rc == 0 )); then ok "this tree builds as 0.8.0 with a changed logrotate template"; else bad "this tree builds as 0.8.0 (exit $rc)"; show "$W/build80.log"; fi
    cp /etc/logrotate.d/pbo "$W/lr-janitor"
    install_pkgs "the janitor's upgrade to a changed logrotate template installs without a terminal (no conffile prompt)" "$W/upgrade-lr.log" \
        "$W"/v80/pbo_0.8.0_all.deb "$W"/v80/pbo-pve-storage_0.8.0_all.deb
    check "no package is left half configured" test -z "$(dpkg --audit 2>&1)"
    check "the janitor's logrotate file is kept as it was" cmp -s "$W/lr-janitor" /etc/logrotate.d/pbo
    check "no .dpkg-dist or .dpkg-new copy of it" sh -c "! ls /etc/logrotate.d/pbo.dpkg-* >/dev/null 2>&1"
    rm -f /etc/pbo/config
elif [[ "$mode" == remove ]]; then
    echo "== remove: lintian, the file trigger, the removal guard, remove, purge ($new_ver)"
    install_pkgs "both packages install" "$W/install.log" "$W"/libpve-storage-perl_9.1.26_all.deb "$W"/pve-manager_*.deb "$new_pbo" "$new_pve"
    # lintian: Debian's own checks of the packages; an error fails the test
    apt-get install -y -qq --no-install-recommends lintian >"$W/apt-lintian.log" 2>&1 || { show "$W/apt-lintian.log"; echo "installing lintian failed"; exit 1; }
    rc=0; lintian --fail-on error --tag-display-limit 0 --display-info "$new_pbo" "$new_pve" >"$W/lintian.log" 2>&1 || rc=$?
    if (( rc == 0 )); then ok "lintian: no error ($(grep -c '^[WI]:' "$W/lintian.log") warning/info tag(s))"; else bad "lintian: errors (exit $rc)"; fi
    show "$W/lintian.log"
    # the file trigger: a PVE upgrade that replaces PVE::Storage with one the
    # plugin cannot load into: a loud warning, and apt still ends with 0
    standin libpve-storage-perl 9.1.27 usr/share/perl5/PVE/Storage.pm 'package PVE::Storage; die "stand-in: broken on purpose\n"; 1;'
    install_pkgs "a PVE upgrade that breaks PVE::Storage installs (apt exit 0)" "$W/trigger.log" "$W"/libpve-storage-perl_9.1.27_all.deb
    check "the file trigger ran the plugin check: a loud warning" grep -q 'pbo: WARNING: PVE::Storage does not load the pbo storage plugin' "$W/trigger.log"
    check "no package is left half configured" test -z "$(dpkg --audit 2>&1)"
    # the removal guard of pbo-pve-storage: refused while a pbo storage is configured
    mkdir -p /etc/pve; printf 'pbo: pbo\n\tpath /var/cache/pbo/spool\n' > /etc/pve/storage.cfg
    rc=0; apt-get remove -y pbo-pve-storage </dev/null >"$W/remove-guard.log" 2>&1 || rc=$?
    sed -i 's/\r$//' "$W/remove-guard.log"
    if (( rc != 0 )) && grep -q 'a storage of type pbo is still configured' "$W/remove-guard.log" && [[ "$(dpkg-query -W -f='${Status}' pbo-pve-storage 2>/dev/null)" == "install ok installed" ]]; then
        ok "removing pbo-pve-storage is refused while storage.cfg has a pbo storage (the package stays)"
    else bad "removal guard (apt exit $rc)"; show "$W/remove-guard.log"; fi
    rm -f /etc/pve/storage.cfg
    dpkg --configure -a >/dev/null 2>&1 || true
    systemctl enable pbo-catalog.timer >/dev/null 2>&1 || true
    check "pbo-catalog.timer enabled before pbo-pve-storage goes" grep -q pbo-catalog.timer <<<"$(wants)"
    install_pkgs "with the storage gone, pbo-pve-storage is removed" "$W/remove-pve.log" pbo-pve-storage-
    check "the removal of pbo-pve-storage disabled pbo-catalog.timer (no wants link left)" sh -c "! find /etc/systemd/system -path '*.wants/pbo-catalog.timer' | grep -q ."
    # remove pbo with timers enabled: they are disabled first; /etc/pbo stays
    systemctl enable pbo.timer pbo-prune.timer >/dev/null 2>&1 || true
    check "two timers enabled before the removal" test "$(wants | wc -l)" -ge 2
    install_pkgs "pbo is removed" "$W/remove-pbo.log" pbo-
    check "the removal disabled the timers" test -z "$(wants)"
    check "remove keeps /etc/pbo" test -d /etc/pbo
    check "pbo is removed, its config files kept" test "$(dpkg-query -W -f='${Status}' pbo 2>/dev/null)" = "deinstall ok config-files"
    # purge: what pbo wrote goes (its schedule drop-ins, the templates as
    # shipped on a single node); the admin's own drop-in, a changed template
    # and /etc/pbo stay
    mkdir -p /etc/systemd/system/pbo.timer.d /etc/systemd/system/pbo.service.d /etc/pve/notification-templates/default "$W/x"
    printf '[Timer]\nOnCalendar=\nOnCalendar=*-*-* 03:00:00\n' > /etc/systemd/system/pbo.timer.d/schedule.conf
    printf '[Service]\nEnvironment=LOCAL=1\n' > /etc/systemd/system/pbo.service.d/10-local.conf
    dpkg-deb --fsys-tarfile "$new_pbo" | tar -x -C "$W/x" ./usr/share/pbo/templates
    cp "$W"/x/usr/share/pbo/templates/pbo-*.hbs /etc/pve/notification-templates/default/
    printf 'changed by the admin\n' >> /etc/pve/notification-templates/default/pbo-body.html.hbs
    printf 'pbo: /etc/pbo is kept\n' > /etc/pbo/marker
    # purge with dpkg: pbo is in config-files state and in no apt source, so apt
    # has no package of that name to purge
    rc=0; dpkg --purge pbo </dev/null >"$W/purge.log" 2>&1 || rc=$?
    if (( rc == 0 )); then ok "pbo is purged (dpkg --purge)"; else bad "pbo is purged (dpkg exit $rc)"; show "$W/purge.log"; fi
    check "purge says what it leaves" grep -q '/etc/pbo left in place' "$W/purge.log"
    check "purge removed pbo's schedule drop-in (and its empty directory)" test ! -e /etc/systemd/system/pbo.timer.d
    check "purge kept the admin's own drop-in" test -f /etc/systemd/system/pbo.service.d/10-local.conf
    check "purge removed the templates still as shipped" test ! -e /etc/pve/notification-templates/default/pbo-subject.txt.hbs -a ! -e /etc/pve/notification-templates/default/pbo-body.txt.hbs
    check "purge kept a template the admin changed" test -f /etc/pve/notification-templates/default/pbo-body.html.hbs
    check "purge kept /etc/pbo (the DR key lives there)" test -f /etc/pbo/marker
    check "purge removed the logrotate file the postinst wrote" test ! -e /etc/logrotate.d/pbo
    check "pbo is gone" test -z "$(dpkg-query -W -f='${Status}' pbo 2>/dev/null | grep -v 'not-installed')"
elif [[ "$mode" == upgrade07 ]]; then
    echo "== upgrade07: pbo $OLD07_VER on a node in use (timers, drop-ins, the integration), then pbo $new_ver"
    old_pbo="$old/pbo_${OLD07_VER}_all.deb" old_pve="$old/pbo-pve-storage_${OLD07_VER}_all.deb"
    check "the $OLD07_VER pbo package matches its pinned sha256" \
        sh -c "printf '%s  %s\n' $OLD07_SHA_PBO '$old_pbo' | sha256sum -c --quiet"
    check "the $OLD07_VER pbo-pve-storage package matches its pinned sha256" \
        sh -c "printf '%s  %s\n' $OLD07_SHA_PVE '$old_pve' | sha256sum -c --quiet"
    (( fail == 0 )) || { echo "== $mode: $pass passed, $fail failed"; exit 1; }
    install_pkgs "the $OLD07_VER packages install" "$W/install-old.log" \
        "$W"/libpve-storage-perl_9.1.26_all.deb "$W"/pve-manager_*.deb "$old_pbo" "$old_pve"
    # the node in use: a config, a schedule of its own (pbo's drop-in), the
    # Proxmox integration on (its storage, the hook line, the mode), the
    # timers enabled (offline: systemd does not run here), an admin's drop-in
    /usr/sbin/pbo config set KEEP_OFFSITE_DAILY 9 --yes </dev/null >"$W/set.log" 2>&1 || true
    /usr/sbin/pbo config set SCHEDULE_BACKUP '*-*-* 03:15:00' --yes </dev/null >>"$W/set.log" 2>&1 || true
    check "$OLD07_VER writes the config" test -f /etc/pbo/config
    check "$OLD07_VER writes the schedule drop-in" grep -q '03:15:00' /etc/systemd/system/pbo.timer.d/schedule.conf
    printf 'PBO_INTEGRATION=both\n' >> /etc/pbo/config
    mkdir -p /etc/pve
    printf 'pbo: pbo\n\tcontent backup\n\tpath /var/cache/pbo/pve-spool\n' > /etc/pve/storage.cfg
    printf "# pbo: added by 'pbo integrate enable' (remove with 'pbo integrate disable')\nscript: /usr/lib/pbo/vzdump-hook\n" >> /etc/vzdump.conf
    systemctl enable pbo.timer pbo-prune.timer pbo-verify.timer pbo-catalog.timer >/dev/null 2>&1 || true
    mkdir -p /etc/systemd/system/pbo.service.d
    printf '[Service]\nTimeoutStartSec=23h\n' > /etc/systemd/system/pbo.service.d/10-local.conf
    # what the upgrade must leave as it is
    snap() {
        wants
        find /etc/systemd/system -path '*pbo*' -type f -exec sha256sum {} + | sort
        # /etc/pbo and what is in it; of the state and log directories only
        # themselves (pbo writes its log and state there as it runs)
        { find /etc/pbo -maxdepth 1 -printf '%p %y %m %u:%g\n'; find /var/lib/pbo /var/log/pbo -maxdepth 0 -printf '%p %y %m %u:%g\n'; } 2>/dev/null | sort
        sha256sum /etc/pbo/config /etc/pve/storage.cfg /etc/vzdump.conf /etc/logrotate.d/pbo
    }
    before="$(snap)"
    check "four timers enabled before the upgrade" test "$(wants | wc -l)" -ge 4
    install_pkgs "the upgrade installs without a terminal" "$W/upgrade.log" "$new_pbo" "$new_pve"
    show "$W/upgrade.log" | grep -E '^    \| (pbo|pbo-pve-storage|Not configured|Configured|Timers|Next):?' || true
    check "both packages are the new version" \
        test "$(dpkg-query -W -f='${Version}|' pbo pbo-pve-storage 2>/dev/null)" = "$new_ver|$new_ver|"
    after="$(snap)"
    if [[ "$before" == "$after" ]]; then
        ok "the upgrade keeps the enabled timers, every drop-in (pbo's schedule, the admin's own), /etc/pbo and its modes, the config, storage.cfg and vzdump.conf byte for byte"
    else bad "the upgrade changed the node's state"; diff <(printf '%s\n' "$before") <(printf '%s\n' "$after") | sed 's/^/    | /'; fi
    check "the status block names the integration" grep -q '^Configured (/etc/pbo/config, Proxmox integration both)\.' "$W/upgrade.log"
    rc=0; /usr/sbin/pbo config check </dev/null >"$W/check.log" 2>&1 || rc=$?
    if (( rc == 0 )); then ok "the new pbo reads the config $OLD07_VER wrote"
    else bad "the new pbo reads the config $OLD07_VER wrote (exit $rc)"; show "$W/check.log"; fi
    check "no package is left half configured" test -z "$(dpkg --audit 2>&1)"
    # the logrotate file was 0.7's conffile: the new package ships none, so
    # dpkg leaves it where it is (obsolete), byte for byte (in the snapshot)
    check "the logrotate file $OLD07_VER installed is still there" test -f /etc/logrotate.d/pbo
else
    echo "== upgrade: pbo 0.6.0 with a config, then pbo $new_ver"
    old_pbo="$old/pbo_0.6.0_all.deb" old_pve="$old/pbo-pve-storage_0.6.0_all.deb"
    check "the 0.6.0 pbo package matches its pinned sha256" \
        sh -c "printf '%s  %s\n' $OLD_SHA_PBO '$old_pbo' | sha256sum -c --quiet"
    check "the 0.6.0 pbo-pve-storage package matches its pinned sha256" \
        sh -c "printf '%s  %s\n' $OLD_SHA_PVE '$old_pve' | sha256sum -c --quiet"
    (( fail == 0 )) || { echo "== $mode: $pass passed, $fail failed"; exit 1; }
    install_pkgs "the 0.6.0 packages install" "$W/install-old.log" \
        "$W"/libpve-storage-perl_9.1.26_all.deb "$W"/pve-manager_*.deb "$old_pbo" "$old_pve"
    rc=0; /usr/sbin/pbo config set KEEP_OFFSITE_DAILY 9 --yes </dev/null >"$W/set.log" 2>&1 || rc=$?
    if (( rc == 0 )) && [[ -f /etc/pbo/config ]]; then ok "0.6.0 writes a config (pbo config set)"
    else bad "0.6.0 writes a config (pbo config set, exit $rc)"; show "$W/set.log"; fi
    cfg_sum="$(sha256sum /etc/pbo/config 2>/dev/null)"
    cfg_meta="$(stat -c '%a %U:%G' /etc/pbo/config 2>/dev/null)"
    wants_before="$(wants)"

    install_pkgs "the upgrade installs without a terminal" "$W/upgrade.log" "$new_pbo" "$new_pve"
    show "$W/upgrade.log" | grep -E '^    \| (pbo|pbo-pve-storage|Not configured|Configured|Timers|Next):?' || true
    check "pbo is the new version" test "$(dpkg-query -W -f='${Version}' pbo 2>/dev/null)" = "$new_ver"
    check "the config is byte for byte the same" test "$cfg_sum" = "$(sha256sum /etc/pbo/config 2>/dev/null)"
    check "the config keeps its mode and owner" test "$cfg_meta" = "$(stat -c '%a %U:%G' /etc/pbo/config 2>/dev/null)"
    check "no timer is enabled (before: none)" test -z "$wants_before" -a -z "$(wants)"
    check "the status block says configured" grep -q '^Configured (/etc/pbo/config)\.' "$W/upgrade.log"
    check "the status block's next step is pbo doctor" grep -qx 'Next: pbo doctor' "$W/upgrade.log"
    rc=0; /usr/sbin/pbo config check </dev/null >"$W/check.log" 2>&1 || rc=$?
    if (( rc == 0 )); then ok "the new pbo reads the config 0.6.0 wrote"
    else bad "the new pbo reads the config 0.6.0 wrote (exit $rc)"; show "$W/check.log"; fi
    rc=0; out="$(/usr/sbin/pbo --json init </dev/null 2>"$W/init.err")" || rc=$?
    if (( rc == 78 )) && jq -e 'type == "object" and .ok == false' <<<"$out" >/dev/null 2>&1; then
        ok "pbo --json init without a DR key: the 0.6 answer (78, one JSON object)"
    else bad "pbo --json init without a DR key: the 0.6 answer (78, one JSON object; exit $rc)"; printf '%s\n' "$out" | sed 's/^/    | /'; show "$W/init.err"; fi
    check "the config is still the same after init" test "$cfg_sum" = "$(sha256sum /etc/pbo/config 2>/dev/null)"

    # the preinst guard (packaging/config-refused.tsv): packages of this tree
    # built as 0.8.0, the version that refuses RETENTION_GROUP_BY=paths. With
    # paths in the config apt stops before either package is unpacked and the
    # installed pair stays as it was; after the fix the upgrade goes through.
    echo "== upgrade: the preinst guard (this tree built as 0.8.0)"
    src="$(cd "$(dirname "$0")/../.." && pwd)"
    mkdir -p "$W/t80" "$W/v80"
    tar -C "$src" --exclude=./.git --exclude='./run*' --exclude=./dist --exclude=./old --exclude=./old07 -cf - . | tar -C "$W/t80" -xf -
    sed -i 's/^readonly VERSION=".*"$/readonly VERSION="0.8.0"/' "$W/t80/pbo"
    rc=0; bash "$W/t80/packaging/build-deb.sh" "$W/v80" >"$W/build80.log" 2>&1 || rc=$?
    if (( rc == 0 )); then ok "this tree builds as 0.8.0"; else bad "this tree builds as 0.8.0 (exit $rc)"; show "$W/build80.log"; fi
    rc=0; /usr/sbin/pbo config set RETENTION_GROUP_BY paths --yes </dev/null >"$W/paths.log" 2>&1 || rc=$?
    if (( rc == 0 )); then ok "the installed pbo sets RETENTION_GROUP_BY=paths (it still reads it)"; else bad "config set paths (exit $rc)"; show "$W/paths.log"; fi
    rc=0; apt-get install -y --no-install-recommends "$W"/v80/pbo_0.8.0_all.deb "$W"/v80/pbo-pve-storage_0.8.0_all.deb </dev/null >"$W/guard.log" 2>&1 || rc=$?
    sed -i 's/\r$//' "$W/guard.log"
    if (( rc != 0 )) && grep -q "pbo: /etc/pbo/config: RETENTION_GROUP_BY=paths" "$W/guard.log" \
       && grep -q "fix it with the pbo installed now: 'pbo config set RETENTION_GROUP_BY guest'" "$W/guard.log"; then
        ok "apt stops at the preinst: the config line and the command that fixes it"
    else bad "the preinst guard (apt exit $rc)"; show "$W/guard.log"; fi
    check "both packages are still the installed version" \
        test "$(dpkg-query -W -f='${Version} ${Status}|' pbo pbo-pve-storage 2>/dev/null)" = "$new_ver install ok installed|$new_ver install ok installed|"
    check "no package is left half installed" test -z "$(dpkg --audit 2>&1)"
    rc=0; /usr/sbin/pbo config set RETENTION_GROUP_BY guest --yes </dev/null >"$W/guest.log" 2>&1 || rc=$?
    install_pkgs "after 'pbo config set RETENTION_GROUP_BY guest' the upgrade goes through" "$W/guard2.log" \
        "$W"/v80/pbo_0.8.0_all.deb "$W"/v80/pbo-pve-storage_0.8.0_all.deb
    check "both packages are 0.8.0" \
        test "$(dpkg-query -W -f='${Version}|' pbo pbo-pve-storage 2>/dev/null)" = "0.8.0|0.8.0|"
fi

echo "== $mode: $pass passed, $fail failed"
(( fail == 0 ))
