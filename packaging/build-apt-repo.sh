#!/usr/bin/env bash
# packaging/build-apt-repo.sh: pbo's signed apt repository, from .deb files.
#
#   packaging/build-apt-repo.sh DEBS OUT KEYRING [SIGNER]
#
# DEBS     a directory with the packages of the releases (pbo, pbo-pve-storage,
#          pbo-archive-keyring; any number of versions; a -dev build is left out)
# OUT      the repository tree it writes (CI serves it at
#          https://tubalq.github.io/pbo/apt); emptied first
# KEYRING  the public key (binary OpenPGP certificate) every signature must
#          verify against: packaging/keyring/pbo-archive-keyring.pgp, or a test key
# PBO_APT_INCLUDE_DEV=1 takes a -dev build too (the CI test of the repository
#          on every push, with a throwaway key; never for publishing)
# SIGNER   the fingerprint of the (sub)key that signs, from GnuPG (GNUPGHOME;
#          its passphrase, if any, in PBO_APT_SIGNING_PASSPHRASE, read through a
#          pipe, never an argument); without SIGNER the tree stays unsigned (to
#          look at, never to publish)
#
# Two suites, each with its own pool: stable (the x.y.z releases) and testing
# (every release, x.y.z-rcN included). Per suite: pool/<suite>/main/<initial>/
# <package>/, dists/<suite>/main/binary-{amd64,arm64}/Packages{,.gz,.xz} (the
# packages are Architecture: all) with Acquire-By-Hash copies, and Release
# (Origin and Label pbo, no Valid-Until), InRelease and Release.gpg signed
# with SHA-512. Every signature is verified with sqv, what apt on Debian 13
# verifies with, against KEYRING before the script ends: a key the secret does
# not hold, or a wrong secret, fails the build, not the users' apt.
set -euo pipefail
debs="${1:-}" out="${2:-}" keyring="${3:-}" signer="${4:-}"
[[ -d "$debs" && -n "$out" && -f "$keyring" ]] || { echo "usage: $0 DEBS OUT KEYRING [SIGNER]" >&2; exit 64; }
for t in dpkg-deb apt-ftparchive gzip xz sha256sum; do command -v "$t" >/dev/null || { echo "$0: $t is needed" >&2; exit 69; }; done
[[ -z "$signer" ]] || for t in gpg sqv; do command -v "$t" >/dev/null || { echo "$0: $t is needed to sign" >&2; exit 69; }; done
rm -rf "$out"; mkdir -p "$out"
arches=(amd64 arm64)

# _sign IN OUT MODE: gpg with the passphrase through a pipe (mode: clearsign|detach)
_sign() {
    local o=(--batch --yes --pinentry-mode loopback --local-user "${signer}!" --digest-algo SHA512 --output "$2")
    if [[ "$3" == clearsign ]]; then o+=(--clearsign); else o+=(--armor --detach-sign); fi
    printf '%s' "${PBO_APT_SIGNING_PASSPHRASE:-}" | gpg "${o[@]}" --passphrase-fd 0 "$1"
}

for suite in stable testing; do
    n=0
    for f in "$debs"/*.deb; do
        [[ -e "$f" ]] || continue
        pkg="$(dpkg-deb -f "$f" Package)" ver="$(dpkg-deb -f "$f" Version)" arch="$(dpkg-deb -f "$f" Architecture)"
        case "$pkg" in pbo|pbo-pve-storage|pbo-archive-keyring) ;; *) echo "$0: $f is no package of pbo ($pkg), left out" >&2; continue ;; esac
        [[ "$arch" == all ]] || { echo "$0: $f is Architecture $arch, left out" >&2; continue; }
        # a build of main is never published (PBO_APT_INCLUDE_DEV=1: the tests' own repository)
        [[ "$ver" != *~dev* || "${PBO_APT_INCLUDE_DEV:-0}" == 1 ]] || continue
        [[ "$suite" == testing || "$ver" != *~* ]] || continue   # stable: no release candidate
        d="$out/pool/$suite/main/${pkg:0:1}/$pkg"; mkdir -p "$d"
        cp "$f" "$d/${pkg}_${ver}_${arch}.deb"; n=$((n + 1))
    done
    (( n )) || { echo "$0: no package for $suite: the suite is left out"; continue; }
    for a in "${arches[@]}"; do
        b="$out/dists/$suite/main/binary-$a"; mkdir -p "$b"
        ( cd "$out" && apt-ftparchive packages "pool/$suite" ) > "$b/Packages"
        gzip -9nk "$b/Packages"; xz -9k "$b/Packages"
        printf 'Archive: %s\nComponent: main\nOrigin: pbo\nLabel: pbo\nArchitecture: %s\n' "$suite" "$a" > "$b/Release"
        # Acquire-By-Hash: each index also under its SHA-256, so a client never
        # mixes an old index with a new Release while the site updates
        mkdir -p "$b/by-hash/SHA256"
        for idx in "$b"/Packages "$b"/Packages.gz "$b"/Packages.xz; do
            cp "$idx" "$b/by-hash/SHA256/$(sha256sum "$idx" | cut -d' ' -f1)"
        done
    done
    ( cd "$out/dists/$suite" && apt-ftparchive \
        -o APT::FTPArchive::Release::Origin=pbo -o APT::FTPArchive::Release::Label=pbo \
        -o APT::FTPArchive::Release::Suite="$suite" -o APT::FTPArchive::Release::Codename="$suite" \
        -o APT::FTPArchive::Release::Architectures="${arches[*]}" -o APT::FTPArchive::Release::Components=main \
        -o "APT::FTPArchive::Release::Description=pbo: offsite backup of Proxmox VE guests with restic" \
        release . ) > "$out/Release.$suite"
    sed -i '/^Components:/a Acquire-By-Hash: yes' "$out/Release.$suite"
    mv "$out/Release.$suite" "$out/dists/$suite/Release"
    if [[ -n "$signer" ]]; then
        _sign "$out/dists/$suite/Release" "$out/dists/$suite/InRelease" clearsign
        _sign "$out/dists/$suite/Release" "$out/dists/$suite/Release.gpg" detach
        sqv --keyring="$keyring" --signature-file="$out/dists/$suite/Release.gpg" "$out/dists/$suite/Release" >/dev/null \
            || { echo "$0: $suite: Release.gpg does not verify against $keyring" >&2; exit 1; }
        # sqv writes the verified text to a new file (it refuses one that exists)
        vt="$(mktemp -d)"
        sqv --keyring="$keyring" --message --output "$vt/msg" "$out/dists/$suite/InRelease" >/dev/null \
            || { rm -rf "$vt"; echo "$0: $suite: InRelease does not verify against $keyring" >&2; exit 1; }
        rm -rf "$vt"
        echo "$0: $suite: $n package file(s), signed by $signer, verified with sqv"
    else
        echo "$0: $suite: $n package file(s), NOT signed"
    fi
done
# the public key next to the repository, for the first install (its
# fingerprint is in SECURITY.md and README.md: check it before you trust it)
cp "$keyring" "$out/pbo-archive-keyring.pgp"
[[ ! -f "${keyring%.pgp}.asc" ]] || cp "${keyring%.pgp}.asc" "$out/pbo-archive-keyring.asc"
