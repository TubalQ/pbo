#!/usr/bin/env bash
# packaging/build-deb.sh: build the .deb packages with plain dpkg-deb.
#   packaging/build-deb.sh [outdir]     (default: ./dist)
#   pbo_<version>_all.deb              standalone pbo
#   pbo-pve-storage_<version>_all.deb  the Proxmox integration (ADR 0006/0007)
# Layout: /usr/lib/pbo (program + lib), /usr/sbin/pbo, systemd units in
# /usr/lib/systemd/system. The config is never shipped as a conffile: postinst
# creates /etc/pbo and leaves the config to `pbo init`, the way install.sh
# does (the examples are in /usr/share/doc/pbo/examples).
set -Eeuo pipefail
SRC="$(cd "$(dirname "$0")/.." && pwd)"
OUT="${1:-$SRC/dist}"
VER="$(sed -n 's/^readonly VERSION="\(.*\)"$/\1/p' "$SRC/pbo")"
[[ -n "$VER" ]] || { echo "cannot read VERSION from pbo" >&2; exit 1; }
DEBVER="${VER//-/\~}"   # 0.2.0-dev → 0.2.0~dev sorts before 0.2.0
# the integration's PVE minimums (pbo-pve-storage's Depends): lib/pve_versions.sh
# shellcheck source=lib/pve_versions.sh
source "$SRC/lib/pve_versions.sh"
ROOT="$(mktemp -d)"; PROOT="$(mktemp -d)"; chmod 0755 "$ROOT" "$PROOT"
trap 'rm -rf "$ROOT" "$PROOT"' EXIT
# unit files point at the install.sh paths; packages use /usr/lib/pbo and /usr/sbin
unit_rewrite() { sed 's#/usr/local/lib/pbo/#/usr/lib/pbo/#g; s#/usr/local/sbin/pbo#/usr/sbin/pbo#g' "$1"; }

# The date of this version: the release date in CHANGELOG.md, else
# SOURCE_DATE_EPOCH, else the last commit, else now (a -dev build).
deb_date() {
    local d e
    d="$(sed -n "s/^## ${VER} (\([0-9]\{4\}-[0-9]\{2\}-[0-9]\{2\}\))$/\1/p" "$SRC/CHANGELOG.md" | head -1)"
    if [[ -n "$d" ]]; then e="$(date -u -d "$d 12:00" +%s)"
    elif [[ -n "${SOURCE_DATE_EPOCH:-}" ]]; then e="$SOURCE_DATE_EPOCH"
    else e="$(git -C "$SRC" log -1 --format=%ct 2>/dev/null || date -u +%s)"; fi
    LC_ALL=C date -u -R -d "@$e"
}
# deb_doc ROOT PKG: the package's changelog.gz (a native package: Debian's
# format, one entry pointing at CHANGELOG.md) and its copyright in the
# machine-readable format (DEP-5) with the licence text
deb_doc() {
    local root="$1" pkg="$2" doc="$1/usr/share/doc/$2"
    install -d "$doc"
    printf '%s (%s) unstable; urgency=medium\n\n  * pbo %s: the changes are in /usr/share/doc/pbo/CHANGELOG.md.gz.\n\n -- %s  %s\n' \
        "$pkg" "$DEBVER" "$VER" "$MAINT" "$(deb_date)" | gzip -9n > "$doc/changelog.gz"
    {
        printf 'Format: https://www.debian.org/doc/packaging-manuals/copyright-format/1.0/\nUpstream-Name: pbo\n'
        printf 'Upstream-Contact: https://github.com/TubalQ/pbo/issues\nSource: https://github.com/TubalQ/pbo\n\n'
        printf 'Files: *\nCopyright: 2025-2026 TubalQ\nLicense: AGPL-3.0-or-later\n\nLicense: AGPL-3.0-or-later\n'
        sed -e 's/^[[:space:]]*$/./' -e 's/^/ /' "$SRC/LICENSE"
    } > "$doc/copyright"
    chmod 0644 "$doc/changelog.gz" "$doc/copyright"
}
# deb_finish ROOT: DEBIAN/md5sums (every file but the conffiles, as
# dh_md5sums makes it) and Installed-Size (KiB) in DEBIAN/control
deb_finish() {
    local root="$1" size
    ( cd "$root" && find . -path ./DEBIAN -prune -o -type f -print | sed 's#^\./##' | LC_ALL=C sort \
        | grep -vxF -f <(sed 's#^/##' DEBIAN/conffiles 2>/dev/null || true) \
        | xargs -r -d '\n' md5sum > DEBIAN/md5sums )
    chmod 0644 "$root/DEBIAN/md5sums"
    size="$(du -s -k --apparent-size --exclude=DEBIAN "$root" | cut -f1)"
    sed -i "/^Architecture:/a Installed-Size: $size" "$root/DEBIAN/control"
}
MAINT='TubalQ <71977914+TubalQ@users.noreply.github.com>'

# deb_preinst ROOT PKG: PKG's preinst, the guard for config forms this version
# no longer reads (packaging/config-refused.tsv, the entries whose FROM this
# version has reached, a -dev or -rc build of FROM included). Both packages
# carry it, so neither is unpacked while the other is refused. A version with
# no such entry gets the guard with nothing to check.
deb_preinst() {
    local root="$1" pkg="$2" from ere what fix checks='' q
    while IFS=$'\t' read -r from ere what fix; do
        [[ -n "$from" && "$from" != \#* ]] || continue
        [[ -n "$ere" && -n "$what" && -n "$fix" ]] || { echo "config-refused.tsv: a line without four fields: $from" >&2; exit 1; }
        dpkg --compare-versions "$DEBVER" ge "${from}~" || continue
        q="${ere//\'/\'\\\'\'}"
        # WHAT and FIX in double quotes: \ " $ ` escaped, then @SHARED@ -> $2
        what="$(sed 's/[\\"$`]/\\&/g' <<<"$what")"
        fix="$(sed 's/[\\"$`]/\\&/g; s/@SHARED@/$2/g' <<<"$fix")"
        checks+="    if grep -Eq '$q' \"\$1\"; then
        echo \"pbo: \$1: $what.\" >&2
        echo \"pbo:   fix it with the pbo installed now: $fix\" >&2
        refused=1
    fi
"
    done < "$SRC/packaging/config-refused.tsv"
    {
        cat <<PRE
#!/bin/sh
# $pkg $DEBVER preinst: before anything of this version is unpacked (an
# upgrade, or an install over the config files a removed pbo left), stop when
# the config holds a form this pbo no longer reads. The new pbo is not
# unpacked yet, so the forms are embedded at build time
# (packaging/config-refused.tsv). Nothing is changed: the installed pbo keeps
# running, and the message names the command that fixes the config.
set -e
case "\$1" in install|upgrade) ;; *) exit 0 ;; esac
refused=0
check() {   # check FILE SHARED: SHARED is " --shared" for the cluster-shared file
    [ -r "\$1" ] || return 0
PRE
        printf '%s' "$checks"
        cat <<PRE
    return 0
}
check /etc/pbo/config ''
check /etc/pve/pbo/config ' --shared'
if [ "\$refused" = 1 ]; then
    echo "pbo: $pkg $DEBVER was not installed and nothing was changed: the installed pbo keeps running." >&2
    echo "pbo: fix the config as above, then upgrade again." >&2
    exit 1
fi
exit 0
PRE
    } > "$root/DEBIAN/preinst"
    chmod 0755 "$root/DEBIAN/preinst"
    sh -n "$root/DEBIAN/preinst" || { echo "the generated preinst of $pkg is not valid sh" >&2; exit 1; }
}


install -d "$ROOT/DEBIAN" "$ROOT/usr/lib/pbo/lib" "$ROOT/usr/sbin" \
           "$ROOT/usr/lib/systemd/system" "$ROOT/usr/share/doc/pbo/examples"
install -m 0755 "$SRC/pbo" "$ROOT/usr/lib/pbo/pbo"
install -m 0644 "$SRC"/lib/*.sh "$ROOT/usr/lib/pbo/lib/"
ln -s ../lib/pbo/pbo "$ROOT/usr/sbin/pbo"
for u in "$SRC"/systemd/*.service "$SRC"/systemd/*.timer; do
    case "$(basename "$u")" in pbo-catalog.*|pbo-mount.*) continue ;; esac   # Proxmox integration: the pbo-pve-storage package
    unit_rewrite "$u" > "$ROOT/usr/lib/systemd/system/$(basename "$u")"
    chmod 0644 "$ROOT/usr/lib/systemd/system/$(basename "$u")"
done
install -m 0644 "$SRC"/etc/config.example "$SRC"/etc/config.janitor.example "$ROOT/usr/share/doc/pbo/examples/"
# the manual pages (man/, generated by packaging/gen-man.sh) and the bash
# completion (pbo _complete, as Proxmox's own commands complete)
install -d "$ROOT/usr/share/man/man8" "$ROOT/usr/share/man/man5" "$ROOT/usr/share/bash-completion/completions"
gzip -9n -c "$SRC/man/pbo.8" > "$ROOT/usr/share/man/man8/pbo.8.gz"
gzip -9n -c "$SRC/man/pbo.conf.5" > "$ROOT/usr/share/man/man5/pbo.conf.5.gz"
printf "complete -o default -C '/usr/sbin/pbo _complete' pbo\n" > "$ROOT/usr/share/bash-completion/completions/pbo"
chmod 0644 "$ROOT/usr/share/man/man8/pbo.8.gz" "$ROOT/usr/share/man/man5/pbo.conf.5.gz" "$ROOT/usr/share/bash-completion/completions/pbo"
# the logrotate file as a template, not a conffile in /etc/logrotate.d: on a
# janitor pbo rewrites it (lib/logrotate.sh), which a maintainer script must
# not do to a conffile, and dpkg would then stop each upgrade that ships a
# new version at its conffile prompt. `pbo _post-install` (postinst) writes
# /etc/logrotate.d/pbo from it when there is none; an existing one (an older
# package's conffile, which dpkg leaves in place as obsolete) is kept.
install -d "$ROOT/usr/share/pbo"; install -m 0644 "$SRC/etc/logrotate.d/pbo" "$ROOT/usr/share/pbo/logrotate"
install -d "$ROOT/usr/share/pbo/templates"; install -m 0644 "$SRC"/templates/pbo-*.hbs "$ROOT/usr/share/pbo/templates/"
install -m 0644 "$SRC"/README.md "$SRC"/RUNBOOK.md "$SRC"/SECURITY.md "$ROOT/usr/share/doc/pbo/"
gzip -9n -c "$SRC/CHANGELOG.md" > "$ROOT/usr/share/doc/pbo/CHANGELOG.md.gz"; chmod 0644 "$ROOT/usr/share/doc/pbo/CHANGELOG.md.gz"
deb_doc "$ROOT" pbo

# restic >= 0.14.0: the default of RESTIC_MIN (lib/config_schema.sh; doctor and
# install.sh check the config's own minimum). acl: setfacl/getfacl for the
# CACHE_DIR entry of unprivileged CTs; util-linux: flock, setpriv, findmnt.
cat > "$ROOT/DEBIAN/control" <<CTL
Package: pbo
Version: $DEBVER
Architecture: all
Maintainer: TubalQ <71977914+TubalQ@users.noreply.github.com>
Depends: bash (>= 5), restic (>= 0.14.0), jq, util-linux (>= 2.38), acl, curl, openssl, openssh-client
Suggests: proxmox-ve
Breaks: pbo-web (<< 0.6~)
Section: admin
Priority: optional
Homepage: https://github.com/TubalQ/pbo
Description: offsite backup of Proxmox guests with restic
 pbo runs vzdump, stores the archive in a restic repository and copies it
 offsite over SFTP or to an append-only rest-server. Restore always goes to a
 new vmid. Also runs as a janitor next to an append-only repo.
CTL
cat > "$ROOT/DEBIAN/postinst" <<'PI'
#!/bin/sh
set -e
if [ "$1" = configure ]; then
    install -d -m 0700 /etc/pbo
    install -d -m 0755 /var/log/pbo /var/lib/pbo /var/lib/pbo/jobs
    command -v systemctl >/dev/null 2>&1 && systemctl daemon-reload || true
    # Proxmox notification templates, cluster-wide via pmxcfs (plain cp, no chmod)
    if [ -d /etc/pve ]; then
        mkdir -p /etc/pve/notification-templates/default 2>/dev/null \
            && cp /usr/share/pbo/templates/pbo-*.hbs /etc/pve/notification-templates/default/ 2>/dev/null \
            || echo "pbo: could not install notification templates into /etc/pve (no quorum?)"
    fi
    # what every installation ends with, as install.sh does (lib/init.sh): the
    # config check (pbo 0.6 reads the config instead of sourcing it; a refused
    # line is reported, dpkg cannot stop an upgrade that is already unpacked),
    # the permission table when a config exists, the timer schedules of the
    # config as drop-ins when a config exists (they survive an upgrade in /etc;
    # this re-applies a config edited by hand), the template check and the
    # status block. It asks nothing, never enables or disables a timer, never
    # touches the Proxmox integration, and never fails configure.
    pbo _post-install --layout deb --quiet </dev/null || true
    if [ ! -f /etc/pbo/config ]; then
        # the status block names 'pbo init', the whole setup of a PVE host; a
        # janitor is set up by hand
        echo "pbo: a janitor (next to an append-only repo): /etc/pbo/config from /usr/share/doc/pbo/examples/config.janitor.example,"
        echo "     then 'pbo doctor --fix' (its directories and the logrotate file become JANITOR_USER's) and 'pbo timers enable default' (it runs as JANITOR_USER)."
    fi
fi
PI
cat > "$ROOT/DEBIAN/prerm" <<'PR'
#!/bin/sh
set -e
# remove (not an upgrade): the timers off before the program goes, so none of
# them starts a unit whose program is gone. `pbo timers disable all` is the one
# switch; without a running systemd (a chroot, a container) the units are
# disabled offline. Never fails: a prerm that fails blocks the removal.
case "$1" in
    remove|deconfigure)
        pbo timers disable all </dev/null >/dev/null 2>&1 \
            || systemctl disable @PBO_TIMER_UNITS@ >/dev/null 2>&1 \
            || true
        ;;
esac
exit 0
PR
# the fallback names every timer of the catalogue (lib/timers.sh)
# shellcheck source=lib/timers.sh
source "$SRC/lib/timers.sh"
sed -i "s|@PBO_TIMER_UNITS@|$(_timer_units | paste -sd' ')|" "$ROOT/DEBIAN/prerm"
cat > "$ROOT/DEBIAN/postrm" <<'PR'
#!/bin/sh
set -e
command -v systemctl >/dev/null 2>&1 && systemctl daemon-reload || true
if [ "$1" = purge ]; then
    # what pbo wrote itself: the timers' schedule drop-ins (pbo timers apply)
    # and the janitor's User= drop-in; a drop-in of the admin's own stays
    for f in /etc/systemd/system/pbo*.timer.d/schedule.conf /etc/systemd/system/pbo-janitor.service.d/user.conf; do
        [ -f "$f" ] || continue
        rm -f "$f"; rmdir "${f%/*}" 2>/dev/null || true
    done
    # the notification templates pbo copied into /etc/pve, only those still
    # byte for byte the ones it shipped, and only on a single node: pmxcfs
    # shares them with every node of a cluster, where others may still use pbo
    T=/etc/pve/notification-templates/default
    if [ -d "$T" ] && [ ! -e /etc/pve/corosync.conf ]; then
        echo "@TEMPLATE_SUMS@" | while read -r sum name; do
            [ -n "$name" ] && [ -f "$T/$name" ] || continue
            [ "$(sha256sum "$T/$name" | cut -d' ' -f1)" = "$sum" ] && rm -f "$T/$name"
        done
    elif [ -d "$T" ]; then
        echo "pbo: a cluster: the notification templates in $T stay (other nodes may use them)."
    fi
    # the logrotate file pbo wrote (pbo _post-install, doctor --fix on a
    # janitor); an older package's conffile there goes with dpkg's purge anyway
    rm -f /etc/logrotate.d/pbo
    command -v systemctl >/dev/null 2>&1 && systemctl daemon-reload || true
    # purge keeps /etc/pbo: it holds the DR key, and losing it loses the backups;
    # the cache (the local repo), the state and the logs stay as well
    echo "pbo: /etc/pbo left in place (DR key), and /var/cache/pbo, /var/lib/pbo, /var/log/pbo. Remove them yourself when you're sure."
fi
PR
# the sha256 of each shipped template, one "sum name" per line, into postrm
tsums="$(cd "$SRC/templates" && sha256sum pbo-*.hbs | sed 's/  / /')"
TSUMS="$tsums" perl -0pi -e 's/\@TEMPLATE_SUMS\@/$ENV{TSUMS}/' "$ROOT/DEBIAN/postrm"
chmod 0755 "$ROOT/DEBIAN/postinst" "$ROOT/DEBIAN/prerm" "$ROOT/DEBIAN/postrm"
deb_preinst "$ROOT" pbo
deb_finish "$ROOT"

mkdir -p "$OUT"
deb="$OUT/pbo_${DEBVER}_all.deb"
dpkg-deb --root-owner-group -Zxz --build "$ROOT" "$deb" >/dev/null
( cd "$OUT" && sha256sum "$(basename "$deb")" > "$(basename "$deb").sha256" )
echo "$deb"

# --- pbo-pve-storage (all): the Proxmox VE integration ------------------------
# The storage plugin, the catalogue and mount units, and the vzdump hook.
# Installing it changes nothing in PVE's configuration: postinst never edits
# storage.cfg or vzdump.conf (`pbo integrate enable` does), and prerm
# refuses removal while a pbo storage or the pbo hook is configured, since PVE
# would drop the storage.cfg section or fail every vzdump run. A removal that
# goes ahead stops pbo-mount.service and disables pbo-catalog.timer first.
install -d "$PROOT/DEBIAN" "$PROOT/usr/share/perl5/PVE/Storage/Custom" "$PROOT/usr/lib/systemd/system" \
           "$PROOT/usr/share/doc/pbo-pve-storage"
install -m 0644 "$SRC/pve-plugin/PboPlugin.pm" "$PROOT/usr/share/perl5/PVE/Storage/Custom/PboPlugin.pm"
for u in pbo-catalog.service pbo-catalog.timer pbo-mount.service; do
    unit_rewrite "$SRC/systemd/$u" > "$PROOT/usr/lib/systemd/system/$u"
    chmod 0644 "$PROOT/usr/lib/systemd/system/$u"
done
# the vzdump hook (ADR 0006 amendment 8): `pbo integrate enable` names it in vzdump.conf
install -d "$PROOT/usr/lib/pbo"; install -m 0755 "$SRC/lib/vzdump-hook" "$PROOT/usr/lib/pbo/vzdump-hook"
deb_doc "$PROOT" pbo-pve-storage
# pbo-mount.service is started on demand (by pbo catalog mount), never enabled
install -d "$PROOT/usr/share/lintian/overrides"
printf 'pbo-pve-storage: systemd-service-file-missing-install-key [usr/lib/systemd/system/pbo-mount.service]\n' > "$PROOT/usr/share/lintian/overrides/pbo-pve-storage"
chmod 0644 "$PROOT/usr/share/lintian/overrides/pbo-pve-storage"
cat > "$PROOT/DEBIAN/control" <<CTL
Package: pbo-pve-storage
Version: $DEBVER
Architecture: all
Maintainer: TubalQ <71977914+TubalQ@users.noreply.github.com>
Depends: pbo (= $DEBVER), libpve-storage-perl (>= $PVE_MIN_STORAGE), pve-manager (>= $PVE_MIN_MANAGER)
Section: admin
Priority: optional
Homepage: https://github.com/TubalQ/pbo
Description: Proxmox VE storage plugin for pbo
 Adds the storage type 'pbo' to Proxmox VE: pbo's restic snapshots show up as
 ordinary vzdump archives that the GUI lists, shows and restores, and PVE
 backup jobs can write to it (pbo ingests each archive). Nothing in PVE can
 delete a pbo backup; retention stays with pbo. Installing the package does not
 add a storage: run 'pbo integrate enable both' (or integrated).
CTL
# pve-manager restarts pvedaemon, pveproxy, pvestatd and pvescheduler on this
# trigger, so they load (or unload) the plugin.
# The file trigger: a PVE upgrade that replaces PVE::Storage runs this
# package's postinst (triggered), which checks that the plugin still loads.
printf 'activate-noawait pve-api-updates\ninterest-noawait /usr/share/perl5/PVE/Storage.pm\n' > "$PROOT/DEBIAN/triggers"
cat > "$PROOT/DEBIAN/postinst" <<'PI'
#!/bin/sh
set -e
if [ "$1" = configure ]; then
    command -v systemctl >/dev/null 2>&1 && systemctl daemon-reload || true
    echo "pbo-pve-storage: plugin installed; storage.cfg was not changed."
    echo "pbo-pve-storage: run 'pbo integrate enable both' (or integrated) to add the pbo storage."
    # the same end as pbo's own postinst (lib/init.sh): the catalogue and mount
    # units are new here, and the status block names the timers that run. It
    # never enables a timer, never adds the storage, never fails configure.
    pbo _post-install --layout deb --quiet </dev/null || true
    # does PVE::Storage load the plugin? A loud warning and an alert if not
    pbo _plugin-check --quiet </dev/null || true
fi
# a PVE upgrade replaced PVE::Storage (the file trigger): check again. A
# failing check never fails this script: a postinst that fails would leave
# apt half done in the middle of a PVE upgrade.
if [ "$1" = triggered ]; then
    pbo _plugin-check </dev/null || true
fi
exit 0
PI
cat > "$PROOT/DEBIAN/prerm" <<'PR'
#!/bin/sh
set -e
# Refuse removal while PVE still uses the integration: without the plugin, PVE
# skips the 'pbo:' section of storage.cfg and drops it on the next write, and a
# vzdump.conf script: pointing at a missing hook fails every backup on the node.
HOOK=/usr/lib/pbo/vzdump-hook   # this package's hook (install.sh hosts use /usr/local/lib/pbo)
case "$1" in
    remove|deconfigure)
        if grep -q '^pbo: ' /etc/pve/storage.cfg 2>/dev/null; then
            echo "pbo-pve-storage: a storage of type pbo is still configured in /etc/pve/storage.cfg;" >&2
            echo "pbo-pve-storage: run 'pbo integrate disable' first. Nothing was removed." >&2
            exit 1
        fi
        if grep -Eq "^[[:space:]]*script:[[:space:]]*${HOOK}([[:space:]]|\$)" /etc/vzdump.conf 2>/dev/null; then
            echo "pbo-pve-storage: /etc/vzdump.conf still runs the pbo hook (script: $HOOK);" >&2
            echo "pbo-pve-storage: run 'pbo integrate disable' first. Nothing was removed." >&2
            exit 1
        fi
        # the units this package takes away: a running pbo-mount.service (the
        # read-only restic mount of the cache repo) would keep its restic lock,
        # so prune and verify fail with "repo locked" until someone finds it;
        # pbo-catalog.timer, still enabled, would leave its wants link behind.
        # Never fails: a prerm that fails blocks the removal.
        systemctl stop pbo-mount.service >/dev/null 2>&1 || true
        systemctl disable --now pbo-catalog.timer >/dev/null 2>&1 \
            || systemctl disable pbo-catalog.timer >/dev/null 2>&1 || true
        ;;
esac
exit 0
PR
cat > "$PROOT/DEBIAN/postrm" <<'PR'
#!/bin/sh
set -e
command -v systemctl >/dev/null 2>&1 && systemctl daemon-reload || true
PR
chmod 0755 "$PROOT/DEBIAN/postinst" "$PROOT/DEBIAN/prerm" "$PROOT/DEBIAN/postrm"
deb_preinst "$PROOT" pbo-pve-storage
deb_finish "$PROOT"
pdeb="$OUT/pbo-pve-storage_${DEBVER}_all.deb"
dpkg-deb --root-owner-group -Zxz --build "$PROOT" "$pdeb" >/dev/null
( cd "$OUT" && sha256sum "$(basename "$pdeb")" > "$(basename "$pdeb").sha256" )
echo "$pdeb"

# --- pbo-archive-keyring (all): the key of pbo's apt repository ------------
# The public key (packaging/keyring/, its fingerprint in SECURITY.md) and the
# deb822 source that names it with Signed-By, as Proxmox VE's own sources do:
# the key signs this repository only, never anything else apt trusts.
KROOT="$(mktemp -d)"; chmod 0755 "$KROOT"
trap 'rm -rf "$ROOT" "$PROOT" "$KROOT"' EXIT
install -d "$KROOT/DEBIAN" "$KROOT/usr/share/keyrings" "$KROOT/etc/apt/sources.list.d"
install -m 0644 "$SRC/packaging/keyring/pbo-archive-keyring.pgp" "$KROOT/usr/share/keyrings/pbo-archive-keyring.pgp"
cat > "$KROOT/etc/apt/sources.list.d/pbo.sources" <<'SRC'
# pbo's apt repository: stable (the releases); testing adds the release candidates
Types: deb
URIs: https://tubalq.github.io/pbo/apt
Suites: stable
Components: main
Signed-By: /usr/share/keyrings/pbo-archive-keyring.pgp
SRC
chmod 0644 "$KROOT/etc/apt/sources.list.d/pbo.sources"
echo /etc/apt/sources.list.d/pbo.sources > "$KROOT/DEBIAN/conffiles"
cat > "$KROOT/DEBIAN/control" <<CTL
Package: pbo-archive-keyring
Version: $DEBVER
Architecture: all
Maintainer: $MAINT
Section: misc
Priority: optional
Homepage: https://github.com/TubalQ/pbo
Description: OpenPGP key and apt source of pbo's repository
 The public key that signs https://tubalq.github.io/pbo/apt and the apt
 source that uses it (Signed-By, so the key is trusted for that repository
 only). Install it once from a release; apt keeps pbo up to date from then on.
CTL
deb_doc "$KROOT" pbo-archive-keyring
deb_finish "$KROOT"
kdeb="$OUT/pbo-archive-keyring_${DEBVER}_all.deb"
dpkg-deb --root-owner-group -Zxz --build "$KROOT" "$kdeb" >/dev/null
( cd "$OUT" && sha256sum "$(basename "$kdeb")" > "$(basename "$kdeb").sha256" )
echo "$kdeb"
