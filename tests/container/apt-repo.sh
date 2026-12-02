#!/usr/bin/env bash
# tests/container/apt-repo.sh DIST: pbo's apt repository as apt on Debian 13
# sees it. CI runs it in debian:trixie (the deb job), as root in a throwaway
# container. With a throwaway signing key (never the real one), from the
# packages in DIST (packaging/build-deb.sh, a -dev build included):
#   - packaging/build-apt-repo.sh builds and signs it, and checks the
#     signatures with sqv;
#   - apt reads it through a file:// source with Signed-By, installs pbo and
#     pbo-archive-keyring from it (over the key and source file README's
#     install steps put in place, without a terminal), and the keyring
#     package's own source names the published URL and key;
#   - apt refuses an index that was changed after signing (hash sum mismatch)
#     and a repository signed by another key.
set -uo pipefail
dist="${1:-}"
[[ -d "$dist" ]] || { echo "usage: $0 DIST" >&2; exit 64; }
(( EUID == 0 )) || { echo "run as root, in a throwaway container" >&2; exit 64; }
src="$(cd "$(dirname "$0")/../.." && pwd)"
pass=0 fail=0
ok()  { printf '  PASS %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  FAIL %s\n' "$1"; fail=$((fail+1)); }
show() { sed 's/^/    | /' "$1"; }
W="$(mktemp -d)"
# apt reads a file:// source as its sandbox user (_apt): the repository's
# directories must be readable to it (mktemp makes 0700); the keys stay in
# their own 0700 GnuPG homes below
chmod 0755 "$W"
export DEBIAN_FRONTEND=noninteractive
echo "== apt repository: preparing the image"
apt-get update -qq >"$W/u.log" 2>&1 && apt-get install -y -qq --no-install-recommends apt-utils gnupg sqv xz-utils >"$W/i.log" 2>&1 \
    || { show "$W/u.log"; show "$W/i.log"; echo "installing the tools failed"; exit 1; }

# two throwaway keys: the one that signs, and another one
mkkey() {   # DIR NAME -> DIR/keyring.pgp, prints the signing subkey's fingerprint
    local fpr
    export GNUPGHOME="$1/gnupg"; mkdir -p "$1"; mkdir -m 0700 "$GNUPGHOME"
    gpg --batch --passphrase '' --quick-generate-key "$2 <test@invalid>" ed25519 cert 1d >/dev/null 2>&1
    fpr="$(gpg --list-keys --with-colons | awk -F: '/^fpr/ { print $10; exit }')"
    gpg --batch --passphrase '' --quick-add-key "$fpr" ed25519 sign 1d >/dev/null 2>&1
    gpg --export "$fpr" > "$1/keyring.pgp"
    gpg --list-keys --with-colons "$fpr" | awk -F: '/^sub/ { s = 1; next } s && /^fpr/ { print $10; exit }'
}
mkdir -p "$W/k1" "$W/k2"
sub1="$(mkkey "$W/k1" 'pbo test')"; sub2="$(mkkey "$W/k2" 'someone else')"

echo "== apt repository: build, sign, install"
export GNUPGHOME="$W/k1/gnupg"
if PBO_APT_INCLUDE_DEV=1 bash "$src/packaging/build-apt-repo.sh" "$dist" "$W/repo" "$W/k1/keyring.pgp" "$sub1" >"$W/build.log" 2>&1; then
    ok "the repository is built and signed, and its signatures verify with sqv"
else bad "build"; show "$W/build.log"; fi
for f in dists/testing/InRelease dists/testing/Release.gpg dists/testing/main/binary-amd64/Packages.xz pbo-archive-keyring.pgp; do
    [[ -f "$W/repo/$f" ]] || bad "missing: $f"
done
grep -q '^Acquire-By-Hash: yes' "$W/repo/dists/testing/Release" && ok "Release: Acquire-By-Hash, and the by-hash copies are there" || bad "Acquire-By-Hash"
install -m 0644 "$W/k1/keyring.pgp" /usr/share/keyrings/pbo-test.pgp
printf 'Types: deb\nURIs: file://%s/repo\nSuites: testing\nComponents: main\nSigned-By: /usr/share/keyrings/pbo-test.pgp\n' "$W" > /etc/apt/sources.list.d/pbo-test.sources
if apt-get update >"$W/upd.log" 2>&1 && ! grep -qiE '^(W|E):' "$W/upd.log"; then ok "apt update reads it: signature good, no warning"
else bad "apt update"; show "$W/upd.log"; fi
# README's install steps put the key and the source file in place first: the
# keyring package takes both over, and dpkg asks nothing (no terminal here)
install -m 0644 "$src/packaging/keyring/pbo-archive-keyring.pgp" /usr/share/keyrings/pbo-archive-keyring.pgp
awk '/^cat > \/etc\/apt\/sources.list.d\/pbo.sources <<.EOF.$/ { s = 1; next } s && /^EOF$/ { exit } s' "$src/README.md" > /etc/apt/sources.list.d/pbo.sources
if apt-get install -y --no-install-recommends pbo pbo-archive-keyring </dev/null >"$W/inst.log" 2>&1; then ok "apt installs pbo and pbo-archive-keyring from it, over README's key and source file, without a terminal"
else bad "apt install"; show "$W/inst.log"; fi
[[ "$(dpkg-query -S /etc/apt/sources.list.d/pbo.sources 2>/dev/null)" == "pbo-archive-keyring: /etc/apt/sources.list.d/pbo.sources" ]] \
   && ! ls /etc/apt/sources.list.d/pbo.sources.dpkg-* >/dev/null 2>&1 \
    && ok "dpkg took README's source file over as the keyring package's conffile (no .dpkg-new, no .dpkg-dist)" || bad "conffile takeover: $(ls /etc/apt/sources.list.d/)"
[[ "$(dpkg-query -W -f='${Version}' pbo 2>/dev/null)" == "$(dpkg-deb -f "$(ls "$dist"/pbo_*_all.deb | head -1)" Version)" ]] && /usr/sbin/pbo --version >/dev/null 2>&1 \
    && ok "the installed pbo is the version of DIST and runs" || bad "installed version"
grep -qx 'URIs: https://tubalq.github.io/pbo/apt' /etc/apt/sources.list.d/pbo.sources 2>/dev/null \
   && grep -qx 'Signed-By: /usr/share/keyrings/pbo-archive-keyring.pgp' /etc/apt/sources.list.d/pbo.sources \
   && cmp -s /usr/share/keyrings/pbo-archive-keyring.pgp "$src/packaging/keyring/pbo-archive-keyring.pgp" \
    && ok "pbo-archive-keyring: the source of the published repository, Signed-By its own key (the committed one)" || bad "keyring package source"
rm -f /etc/apt/sources.list.d/pbo.sources   # the published URL is not reachable from the test

echo "== apt repository: what apt must refuse"
# an index changed after signing: its hash no longer matches Release
cp -a "$W/repo" "$W/tampered"
printf 'Package: evil\nVersion: 1\nArchitecture: all\nFilename: pool/x.deb\nSize: 1\nSHA256: 00\n\n' >> "$W/tampered/dists/testing/main/binary-amd64/Packages"
for x in gz xz; do rm -f "$W/tampered/dists/testing/main/binary-amd64/Packages.$x"; done
rm -rf "$W/tampered/dists/testing/main/binary-amd64/by-hash"
sed -i "s#file://$W/repo#file://$W/tampered#" /etc/apt/sources.list.d/pbo-test.sources
rm -rf /var/lib/apt/lists/*pbo* /var/lib/apt/lists/*_tampered_* 2>/dev/null
apt-get update >"$W/tamper.log" 2>&1
if grep -qiE 'hash sum mismatch|Hashes of expected file|File has unexpected size' "$W/tamper.log" && ! apt-cache show evil >/dev/null 2>&1; then
    ok "an index changed after signing is refused (hash mismatch), its package unknown to apt"
else bad "tampered index"; show "$W/tamper.log"; fi
# a repository signed by another key
export GNUPGHOME="$W/k2/gnupg"
PBO_APT_INCLUDE_DEV=1 bash "$src/packaging/build-apt-repo.sh" "$dist" "$W/other" "$W/k2/keyring.pgp" "$sub2" >"$W/other.log" 2>&1 || { bad "build other"; show "$W/other.log"; }
sed -i "s#file://$W/tampered#file://$W/other#" /etc/apt/sources.list.d/pbo-test.sources
apt-get update >"$W/other-upd.log" 2>&1
if grep -qiE "NO_PUBKEY|not signed|signature|Missing key|is not signed" "$W/other-upd.log" && grep -qiE '^(W|E):' "$W/other-upd.log"; then
    ok "a repository signed by another key is refused (the source's Signed-By key only)"
else bad "other key"; show "$W/other-upd.log"; fi

echo "== apt repository: $pass passed, $fail failed"
(( fail == 0 ))
