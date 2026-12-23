#!/usr/bin/env bash
export PBO_NO_NOTIFY=1   # tests must never reach a real ntfy server
# tests/integration/sftp.sh: pbo against a REAL SFTP server (OpenSSH).
#
# Not part of tests/all.sh: it needs a server. CI starts one as root, then
# runs this as a plain user:
#
#   sudo tests/integration/sftp-server.sh setup DIR    # 127.0.0.1:2222, a chrooted account
#   tests/integration/sftp.sh DIR
#
# DIR/env names the server (PBO_IT_SFTP_HOST, _PORT, _USER, _KEY,
# _KNOWN_HOSTS). The account is chrooted with sftp only, as on a Storage Box,
# so the repo paths are relative. Proxmox is mocked (tests/mocks); restic,
# ssh, sftp and ssh-keyscan are real. With its own config, cache and repos
# below run/sftp, it checks:
#  1. pbo init (repos only): the offsite repo made on the server
#  2. backup: the cache repo, then `restic copy` to the server
#  3. the offsite tier: list, fetch (the archive byte for byte), verify (reads
#     every pack), prune (retention on the server)
#  4. doctor: the offsite repo reachable
#  5. pbo key export: the SSH key and the server's pinned host key in it
#  6. pbo init with answers, the target step against the server: the host key
#     pinned with ssh-keyscan, the login tested, the ssh command written and
#     read back, a new repo made there
#  7. a pinned host key that is not the server's: refused, nothing made there
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1
ROOT="$PWD"; BIN="$ROOT/pbo"
pass=0; fail=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }
dir="${1:-}"
[[ -n "$dir" && -r "$dir/env" ]] || { echo "usage: $0 DIR (tests/integration/sftp-server.sh setup DIR first)" >&2; exit 64; }
for t in restic jq ssh sftp ssh-keyscan ssh-keygen; do command -v "$t" >/dev/null 2>&1 || { echo "$t not installed" >&2; exit 1; }; done
# the settings, read as data (KEY=value lines), never run
while IFS='=' read -r k v; do
    case "$k" in PBO_IT_SFTP_HOST|PBO_IT_SFTP_PORT|PBO_IT_SFTP_USER|PBO_IT_SFTP_KEY|PBO_IT_SFTP_KNOWN_HOSTS) printf -v "$k" '%s' "$v" ;; esac
done < "$dir/env"
H="$PBO_IT_SFTP_HOST" P="$PBO_IT_SFTP_PORT" U="$PBO_IT_SFTP_USER"
printf 'pbo: SFTP against a real server (%s, port %s, %s)\n' "$(restic version | head -1)" "$P" "$(ssh -V 2>&1)"

RUN="$ROOT/run/sftp"; rm -rf "$RUN"
mkdir -p "$RUN"/{cache,state,log,lock,conf,bin,orig,home,keys,exp,i}
chmod 0700 "$RUN/keys" "$RUN/exp" "$RUN/home" "$RUN/i"
install -m 0600 "$PBO_IT_SFTP_KEY" "$RUN/keys/id_ed25519"
install -m 0644 "$PBO_IT_SFTP_KNOWN_HOSTS" "$RUN/known_hosts"
KEY="$RUN/keys/id_ed25519"
# Proxmox mocked; the vzdump wrapper keeps a copy of each archive to compare
# a fetch with
export MOCK_CONF_DIR="$RUN/conf" MOCK_LOG="$RUN/calls" MOCK_SYSTEMCTL_DIR="$RUN/sysd" MOCK_SYSTEMCTL_ENABLED="" HOME="$RUN/home" TMPDIR="$RUN/tmp"
mkdir -p "$RUN/sysd" "$RUN/tmp"; : > "$MOCK_LOG"
install -m 0755 tests/mocks/pct tests/mocks/qm tests/mocks/pvesh tests/mocks/pvesm tests/mocks/systemctl "$RUN/bin/"
install -m 0755 tests/mocks/vzdump "$RUN/bin/vzdump.mock"
cat > "$RUN/bin/vzdump" <<EOF
#!/usr/bin/env bash
"$RUN/bin/vzdump.mock" "\$@" || exit
d=""; while [[ \$# -gt 0 ]]; do [[ "\$1" == --dumpdir ]] && d="\$2"; shift; done
cp -p "\$d"/vzdump-*.tar "$RUN/orig/"
EOF
chmod 0755 "$RUN/bin/vzdump"
export PATH="$RUN/bin:$PATH"
printf 'arch: amd64\nhostname: t8001\nrootfs: teststore:8001/vm-8001-disk-0.raw,size=1G\nunprivileged: 1\n' > "$MOCK_CONF_DIR/8001.conf"
printf 'testpass-%s\n' "$RANDOM$RANDOM" > "$RUN/pass"; chmod 600 "$RUN/pass"

CMD="ssh $U@$H -p $P -i $KEY -o UserKnownHostsFile=$RUN/known_hosts -o StrictHostKeyChecking=yes -s sftp"
# mkcfg FILE PREFIX REPO_PATH [extra lines]: every path below PREFIX
mkcfg() {
    local f="$1" w="$2" rp="$3"; shift 3
    mkdir -p "$w"
    printf '%s\n' "CACHE_DIR=$w/cache" "LOG_DIR=$w/log" "STATE_DIR=$w/state" "LOCK_DIR=$w/lock" \
        "BACKUP_ORDER=8001" "LOCAL_REPO=true" "RESTIC_CACHE_REPO=$w/repo-cache" "RESTIC_PASSWORD_FILE=$w/pass" \
        "RESTIC_CACHE_DIR=$w/rcache" "RESTIC_ENV_FILE=$w/restic.env" "NTFY_URL=" "NTFY_CREDS_FILE=/nonexistent" "NOTIFY_PVE=false" \
        "PBO_KNOWN_HOSTS=$w/known_hosts" "PBO_CATALOG=$w/catalog/index.json" "VZDUMP_CONF=$w/vzdump.conf" "VZDUMP_LOCK=$w/vzdump.lock" \
        "PVE_STORAGE_CFG=$w/storage.cfg" "PBO_PVE_STORAGE_CFG=$w/storage.cfg" "PBO_PVE_CFS_DIR=$w/pve" \
        "PBO_PVE_LXC_DIR=$w/none-lxc" "PBO_PVE_QEMU_DIR=$w/none-qemu" "PBO_PVE_PLUGIN_PATH=$w/none.pm" \
        "PBO_SYSTEMD_DIR=$w/units" "PBO_PERMS_CONFIG_DIR=$(dirname "$f")" "PBO_PERMS_PARENTS_TOP=$RUN" \
        "METRICS_FILE=$w/state/pbo.prom" "AUDIT_JSON=$w/log/audit.jsonl" "TR_HISTORY=$w/state/restore-tests.jsonl" \
        ${rp:+"RESTIC_OFFSITE_REPO=sftp:$U@$H:$rp"} "$@" > "$f"
    chmod 600 "$f"
}
# srv_ls PATH: the names below PATH on the server, listed with the plain sftp
# client and the real host key (independent of pbo)
srv_ls() {
    sftp -q -b - -P "$P" -i "$KEY" -o UserKnownHostsFile="$PBO_IT_SFTP_KNOWN_HOSTS" -o StrictHostKeyChecking=yes "$U@$H" \
        <<<"ls -1 $1" 2>&1 | grep -v '^sftp>' | sed 's#.*/##'
}
R() { local repo="$1"; shift; RESTIC_PASSWORD_FILE="$RUN/pass" RESTIC_CACHE_DIR="$RUN/rcache" restic -r "$repo" -o "sftp.command=$CMD" "$@"; }
W="$RUN/w"
mkcfg "$RUN/config" "$W" pbo/repo "RESTIC_SFTP_COMMAND=\"$CMD\"" "KEEP_LOCAL=1" "KEEP_OFFSITE_DAILY=1" "KEEP_OFFSITE_WEEKLY=0" "KEEP_OFFSITE_MONTHLY=0"
cp "$RUN/pass" "$W/pass"; chmod 600 "$W/pass"
export PBO_CONFIG="$RUN/config"

# --- 1. init (repos only): the offsite repo on the server ------------------------------------
out="$("$BIN" --json init </dev/null 2>"$RUN/init.err")"; rc=$?
[[ $rc == 0 ]] && jq -e '.ok == true' >/dev/null 2>&1 <<<"$out" && srv_ls pbo/repo | grep -qx config \
    && ok "init: the offsite repo is made on the server, below the account's relative path (pbo/repo)" \
    || bad "init: rc=$rc $out $(tail -5 "$RUN/init.err") server: $(srv_ls pbo/repo | tr '\n' ' ')"

# --- 2. backup: cache repo, then restic copy over SFTP ----------------------------------------
"$BIN" backup 8001 > "$RUN/b1.out" 2>&1; rc=$?
n="$(R "sftp:$U@$H:pbo/repo" snapshots --json --tag vmid=8001 2>/dev/null | jq 'length')"
[[ $rc == 0 && "$n" == 1 ]] && grep -q 'restic copy cache → offsite' "$RUN/b1.out" \
    && ok "backup: the snapshot is copied to the server (restic copy)" || bad "backup: rc=$rc offsite=$n $(tail -8 "$RUN/b1.out")"

# --- 3. the offsite tier: list, fetch, verify, prune ------------------------------------------
lj="$(PBO_REPO=offsite "$BIN" --json list 2>/dev/null)"
ts="$(jq -r '[.archives[] | select(.vmid == "8001")][0].archive // empty' <<<"$lj" | sed -E 's/^vzdump-lxc-8001-(.*)\.tar$/\1/')"
[[ -n "$ts" ]] && ok "list (offsite): the archive is there ($ts)" || bad "list offsite: $lj"
rm -rf "$W/cache/fetch-8001"
PBO_REPO=offsite "$BIN" fetch 8001 "$ts" > "$RUN/f.out" 2>&1; rc=$?
got="$(find "$W/cache/fetch-8001" -name 'vzdump-*.tar' -type f 2>/dev/null | head -1)"
[[ $rc == 0 && -n "$got" ]] && cmp -s "$got" "$RUN/orig/$(basename "$got")" \
    && ok "fetch (offsite): the archive read back from the server is byte for byte the one vzdump wrote" \
    || bad "fetch: rc=$rc got=$got $(tail -5 "$RUN/f.out")"
PBO_REPO=offsite VERIFY_READ_DATA=1 "$BIN" verify > "$RUN/v.out" 2>&1; rc=$?
[[ $rc == 0 ]] && ok "verify (offsite, read data): every pack read back over SFTP" || bad "verify: rc=$rc $(tail -8 "$RUN/v.out")"
sleep 1.1
"$BIN" backup 8001 > "$RUN/b2.out" 2>&1 || bad "backup (2): $(tail -5 "$RUN/b2.out")"
n2="$(R "sftp:$U@$H:pbo/repo" snapshots --json --tag vmid=8001 2>/dev/null | jq 'length')"
"$BIN" prune > "$RUN/p.out" 2>&1; rc=$?
n3="$(R "sftp:$U@$H:pbo/repo" snapshots --json --tag vmid=8001 2>/dev/null | jq 'length')"
[[ $rc == 0 && "$n2" == 2 && "$n3" == 1 ]] \
    && ok "prune: retention on the server (two snapshots of one day, KEEP_OFFSITE_DAILY=1: one left)" \
    || bad "prune: rc=$rc before=$n2 after=$n3 $(tail -8 "$RUN/p.out")"

# --- 4. doctor: the offsite repo reachable --------------------------------------------------------
"$BIN" doctor > "$RUN/d.out" 2>&1
grep -F "@$H:pbo/repo reachable" "$RUN/d.out" | grep -q 'OK' \
    && ok "doctor: the offsite repo on the server is reachable" || bad "doctor: $(grep -iE 'repo|sftp' "$RUN/d.out" | head -6)"

# --- 5. the DR export: the SSH key and the pinned host key ---------------------------------------
"$BIN" key export --to "$RUN/exp/dr.txt" > "$RUN/x.out" 2>&1; rc=$?
keyblk="$(sed -n "/^# BEGIN pbo-ssh-key /,/^# END pbo-ssh-key /p" "$RUN/exp/dr.txt" 2>/dev/null | sed '1d;$d')"
[[ $rc == 0 && "$(stat -c %a "$RUN/exp/dr.txt" 2>/dev/null)" == 600 && "$keyblk" == "$(cat "$KEY")" ]] \
   && grep -q '^# BEGIN pbo-known-hosts ' "$RUN/exp/dr.txt" && grep -qF "$(cut -d' ' -f2,3 "$PBO_IT_SFTP_KNOWN_HOSTS")" "$RUN/exp/dr.txt" \
   && grep -qx "RESTIC_PASSWORD=$(cat "$W/pass")" "$RUN/exp/dr.txt" \
    && ok "key export: the DR key, the SSH private key restic logs in with and the server's host key (from ssh -G against the real command)" \
    || bad "key export: rc=$rc $(cat "$RUN/x.out") $(grep '^# BEGIN' "$RUN/exp/dr.txt" 2>&1)"

# --- 6. init with answers: the target step against the server ----------------------------------
# a host without a setup: no offsite repo, no DR key, no pinned host key
I="$RUN/i"; mkcfg "$I/config" "$I/w" ''
PBO_CONFIG="$I/config" "$BIN" init --set INIT_TARGET_TYPE=sftp --set "INIT_SFTP_HOST=$H" --set "INIT_SFTP_PORT=$P" \
    --set "INIT_SFTP_USER=$U" --ssh-key "$KEY" --set INIT_SFTP_PATH=pbo/init --set INIT_SFTP_PIN=y \
    --set "CACHE_DIR=$I/w/cache" --set BACKUP_ORDER=8001 --set INIT_TIMERS=n --set INIT_EXPORT=done --set INIT_FIRST_BACKUP=n \
    --yes </dev/null > "$RUN/i.out" 2>&1; rc=$?
rd() { env -i bash -c 'source "$1" >/dev/null 2>&1; printf %s "${!2-}"' _ "$I/config" "$1"; }
want="ssh $U@$H -p $P -i $KEY -o UserKnownHostsFile=$I/w/known_hosts -o StrictHostKeyChecking=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=4 -o BatchMode=yes -s sftp"
# the pin (hashed, as ssh-keyscan -H writes it): the server's key, and only keys
pinned="$(ssh-keygen -F "[$H]:$P" -f "$I/w/known_hosts" 2>/dev/null | grep -v '^#' | cut -d' ' -f2,3)"
[[ "$(rd RESTIC_OFFSITE_REPO)" == "sftp:$U@$H:pbo/init" && "$(rd RESTIC_SFTP_COMMAND)" == "$want" ]] \
   && [[ "$pinned" == "$(cut -d' ' -f2,3 "$PBO_IT_SFTP_KNOWN_HOSTS")" ]] && ! grep -q '^#' "$I/w/known_hosts" \
   && srv_ls pbo/init | grep -qx config \
    && ok "init (answers): the server's host key pinned (ssh-keyscan), the login tested, the ssh command written as expected, the repo made on the server (exit $rc)" \
    || bad "init answers: rc=$rc repo=$(rd RESTIC_OFFSITE_REPO) cmd=$(rd RESTIC_SFTP_COMMAND) kh=$(cat "$I/w/known_hosts" 2>&1) server=$(srv_ls pbo/init | tr '\n' ' ') $(tail -25 "$RUN/i.out")"
grep -qE 'Setup complete|init would|failed' "$RUN/i.out" && printf '    (init said: %s)\n' "$(grep -E 'Setup complete|failed|exit' "$RUN/i.out" | tail -3 | tr '\n' ' ')"
# a second run with Enter (the answers path, nothing given): the command is
# read back and kept, the config and known_hosts unchanged
s0="$(sha256sum "$I/config" "$I/w/known_hosts")"
PBO_CONFIG="$I/config" "$BIN" init --set INIT_TIMERS=n --set INIT_EXPORT=done --set INIT_FIRST_BACKUP=n --yes </dev/null > "$RUN/i2.out" 2>&1; rc=$?
[[ "$(sha256sum "$I/config" "$I/w/known_hosts")" == "$s0" ]] && ! grep -q 'Host key verification failed' "$RUN/i2.out" \
    && ok "init rerun: the SFTP target read back from its command and kept, config and known_hosts byte for byte the same (exit $rc)" \
    || bad "init rerun: rc=$rc $(diff <(printf '%s\n' "$s0") <(sha256sum "$I/config" "$I/w/known_hosts")) $(tail -15 "$RUN/i2.out")"

# --- 7. a pinned host key that is not the server's -----------------------------------------------
M="$RUN/m"; mkdir -p "$M"
ssh-keygen -q -t ed25519 -N '' -f "$M/other" >/dev/null
printf '[%s]:%s %s\n' "$H" "$P" "$(cut -d' ' -f1,2 "$M/other.pub")" > "$M/known_hosts"
mcmd="ssh $U@$H -p $P -i $KEY -o UserKnownHostsFile=$M/known_hosts -o StrictHostKeyChecking=yes -s sftp"
mkcfg "$M/config" "$M/w" pbo/mitm "RESTIC_SFTP_COMMAND=\"$mcmd\""
cp "$RUN/pass" "$M/w/pass"; chmod 600 "$M/w/pass"
out="$(PBO_CONFIG="$M/config" "$BIN" --json init </dev/null 2>"$M/err")"; rc=$?
[[ $rc != 0 ]] && ! srv_ls pbo | grep -qx mitm && grep -qi 'host key' "$M/err" "$M/w/log"/*.log 2>/dev/null \
    && ok "a pinned host key that is not the server's: init refused (exit $rc, host key verification), nothing made on the server" \
    || bad "mitm: rc=$rc $out $(tail -5 "$M/err") server: $(srv_ls pbo | tr '\n' ' ')"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" == 0 ]]
