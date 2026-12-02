#!/usr/bin/env bash
# packaging/publish-apt-repo.sh DEBS SITE: the site GitHub Pages serves, with
# pbo's signed apt repository below SITE/apt. The apt workflow runs it in a
# debian:trixie container, as root, with the CI signing subkey in the
# environment: PBO_APT_SIGNING_KEY (the armored secret subkey, its primary
# key a stub) and PBO_APT_SIGNING_PASSPHRASE. The primary key stays offline.
# The key lives in a GnuPG home on tmpfs for the run only. The signatures are
# verified with sqv against the committed public key
# (packaging/keyring/pbo-archive-keyring.pgp) before anything is written to
# SITE: a secret that is not that key's subkey fails here, before publishing.
set -euo pipefail
debs="${1:-}" site="${2:-}"
[[ -d "$debs" && -n "$site" ]] || { echo "usage: $0 DEBS SITE" >&2; exit 64; }
[[ -n "${PBO_APT_SIGNING_KEY:-}" ]] || { echo "$0: PBO_APT_SIGNING_KEY is empty (the secret is missing)" >&2; exit 78; }
src="$(cd "$(dirname "$0")/.." && pwd)"
keyring="$src/packaging/keyring/pbo-archive-keyring.pgp"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >/dev/null && apt-get install -y -qq --no-install-recommends apt-utils gnupg sqv xz-utils >/dev/null
w="$(mktemp -d /dev/shm/pbo-apt.XXXXXX)"; trap 'gpgconf --homedir "$w/gnupg" --kill gpg-agent 2>/dev/null || true; rm -rf "$w"' EXIT
export GNUPGHOME="$w/gnupg"; mkdir -m 0700 "$GNUPGHOME"
printf '%s\n' "$PBO_APT_SIGNING_KEY" | gpg --batch --import 2>&1 | grep -vi 'secret key' || true
# the signing subkey the secret holds (the primary key is only a stub there)
signer="$(gpg --list-secret-keys --with-colons | awk -F: '$1 == "ssb" && $12 ~ /s/ { s = 1; next } s && $1 == "fpr" { print $10; exit }')"
[[ -n "$signer" ]] || { echo "$0: the secret holds no signing subkey" >&2; exit 78; }
primary="$(gpg --show-keys --with-colons "$keyring" | awk -F: '/^fpr/ { print $10; exit }')"
echo "signing subkey $signer of the key $primary (packaging/keyring)"
out="$w/site"; mkdir -p "$out"
bash "$src/packaging/build-apt-repo.sh" "$debs" "$out/apt" "$keyring" "$signer"
fmt() { sed -E 's/(.{4})/\1 /g; s/ $//' <<<"$1"; }
cat > "$out/index.html" <<EOF
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><title>pbo apt repository</title></head>
<body style="font-family: sans-serif; max-width: 52em; margin: 2em auto; line-height: 1.5">
<h1>pbo apt repository</h1>
<p><a href="https://github.com/TubalQ/pbo">pbo</a>: offsite backup of Proxmox VE guests with restic.
Signed with the key <code>$(fmt "$primary")</code> (its signing subkey <code>$(fmt "$signer")</code>);
compare it with <a href="https://github.com/TubalQ/pbo/blob/main/SECURITY.md">SECURITY.md</a> before you trust it.</p>
<pre>
curl -fsSLo /usr/share/keyrings/pbo-archive-keyring.pgp https://tubalq.github.io/pbo/apt/pbo-archive-keyring.pgp
gpg --show-keys /usr/share/keyrings/pbo-archive-keyring.pgp     # the fingerprint above
cat > /etc/apt/sources.list.d/pbo.sources &lt;&lt;'SRC'
Types: deb
URIs: https://tubalq.github.io/pbo/apt
Suites: stable
Components: main
Signed-By: /usr/share/keyrings/pbo-archive-keyring.pgp
SRC
apt update
apt install pbo pbo-archive-keyring          # and pbo-pve-storage for the Proxmox integration
pbo init
</pre>
<p>Suites: <code>stable</code> (the releases) and <code>testing</code> (the release candidates too).
pbo-archive-keyring keeps the key and the source up to date from then on.</p>
</body></html>
EOF
rm -rf "$site"; mkdir -p "$site"; cp -a "$out/." "$site/"
echo "site written: $site (apt/, index.html)"
