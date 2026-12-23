#!/usr/bin/env bash
export PBO_TESTING=1   # the test hooks count (lib/config_schema.sh CS_TEST_HOOKS)
export PBO_NO_NOTIFY=1   # tests must never reach a real ntfy server
# tests/key_export.sh: `pbo key export` (lib/key.sh) and the menu's export.
#  - the file: mode 0600, written atomically (a write that fails part way
#    leaves no file and no temp file, and an export it was to replace stays
#    whole), a symlink and an existing file refused (73, nothing written),
#    --force replaces, a directory group or others can write refused, so is a
#    symlinked directory and one below a directory others can write (not
#    sticky) or that another user owns; --to - prints it to stdout, nothing
#    else on stdout; a dry run shows and writes nothing;
#  - what goes in, per backend: SFTP (RESTIC_SFTP_COMMAND, the SSH key it
#    names and the server's known_hosts entries as blocks; --no-ssh-key leaves
#    the key out, the host keys stay; --ssh-key takes one key), a rest-server
#    (the login), a local directory, a backend with RESTIC_ENV_FILE (its lines
#    as a block, a credentials file it names as another), the cache repo when
#    it is on; notes for what only a default location holds (rclone, s3);
#  - which SSH key: what ssh -G resolves (an alias of ssh's config with its
#    host, port and key; an -F file, exported too), ssh's default keys in the
#    passwd home (not HOME), never the Proxmox node's cluster key (id_rsa in
#    pmxcfs' authorized_keys) unless the command names it, and no guess among
#    several (78); a command with quoted words is not read, and its words go
#    into no program's arguments and no message;
#  - the setup wizard's DR key step (the reader pbo 0.6 has too,
#    _setup_key_from_file) takes the key from each export;
#  - no secret outside the export: every program pbo starts runs through a
#    recorder (a shim in PATH for every command) that logs its arguments, and
#    neither those nor the log, the audit lines, stderr or the JSON object hold
#    one; --json is one object with the path and the contents;
#  - the menu's Export DR key runs this command; a janitor is refused (64).
# pbo runs as a copy of the entry point that sources
# tests/fixtures/run_dir_guard.sh: it stops (99) when a path it resolved lies
# outside run-key-export/, and before any of its writers writes outside it;
# also before key export reads a file, an ssh home or a known_hosts file
# outside it (the suite checks that guard too). getent and ssh are mocks
# (tests/mocks): the passwd home is run-key-export/home, and ssh -G reads the
# suite's config, never the machine's ~/.ssh/config.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
ROOT="$PWD"
pass=0; fail=0
ok()   { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }
skip() { printf '  SKIP %s\n' "$1"; }
command -v jq >/dev/null 2>&1 || { echo "jq not installed, skipping key export tests"; exit 77; }

printf 'pbo: key export tests\n'
RUN="$ROOT/run-key-export"; rm -rf "$RUN"
mkdir -p "$RUN"/{bin,cache,state,log,lock,tree,pve,lxc,qemu,tmp,none,home/.ssh,keys,out,units,rec/bin,failbin}
chmod 0755 "$RUN" "$RUN/out"
# the export goes only into a directory on a path no other user can change
# (lib/key.sh _key_target): a checkout below a directory others can write
# cannot run this suite
anc_ok=1; p="$RUN"
while [[ "$p" != / ]]; do
    p="${p%/*}"; [[ -n "$p" ]] || p=/
    st="$(stat -c '%u %a' -- "$p")"; o="${st% *}"; m="${st#* }"
    if [[ "$o" != 0 && "$o" != "$EUID" ]] || (( (8#$m & 8#022) && ! (8#$m & 8#1000) )); then anc_ok=0; fi
done
(( anc_ok )) || { echo "  SKIP key export tests: a directory above $RUN belongs to another user or others can write it (the export refuses such a path)"; rm -rf "$RUN"; exit 77; }
# ssh and getent: ssh -G answers with the test's config only (never the
# machine's ~/.ssh/config), and the passwd home, where ssh and pbo look for
# ~/.ssh, is the run directory's home (tests/mocks/ssh, tests/mocks/getent)
real_ssh="$(command -v ssh 2>/dev/null)"; real_getent="$(command -v getent 2>/dev/null)"
have_ssh=0; [[ -n "$real_ssh" ]] && have_ssh=1
for m in systemctl pvesh pvesm pct qm vzdump dpkg-query pveum ssh getent; do install -m 0755 "tests/mocks/$m" "$RUN/bin/"; done
printf '# the ssh config of the test (tests/mocks/ssh reads it in place of the machine'"'"'s)\n' > "$RUN/ssh_config"
export MOCK_REAL_SSH="$real_ssh" MOCK_REAL_GETENT="$real_getent" MOCK_SSH_CONFIG="$RUN/ssh_config" MOCK_PASSWD_HOME="$RUN/home"
export PATH="$RUN/bin:$PATH" MOCK_LOG="$RUN/calls" MOCK_CONF_DIR="$RUN/lxc" TMPDIR="$RUN/tmp" HOME="$RUN/home"
export PBO_PVE_TEMPLATE_DIR="$RUN/none/templates" NTFY_CREDS_FILE="$RUN/none/ntfy.env" RESTIC_ENV_FILE="$RUN/none/restic.env" \
    PBO_SYSTEMD_DIR="$RUN/units" PBO_PVE_CFS_DIR="$RUN/pve" PVE_STORAGE_CFG="$RUN/pve/storage.cfg" \
    PBO_PVE_LXC_DIR="$RUN/lxc" PBO_PVE_QEMU_DIR="$RUN/qemu"
: > "$MOCK_LOG"
printf '{"nodename":"pve1","version":3,"cluster":{"name":"lab","version":1,"nodes":1,"quorate":1},"nodelist":{"pve1":{"id":1,"online":1,"ip":"192.0.2.11"}}}\n' > "$RUN/pve/.members"

if [[ "$(tail -n 1 pbo)" != 'main "$@"' ]]; then
    bad "the entry point no longer ends in main \"\$@\": the harness needs a new hook"
    printf '\n%d passed, %d failed\n' "$pass" "$fail"; exit 1
fi
{ sed '$d' pbo; printf '%s\n' 'source "$SELF_DIR/../../tests/fixtures/run_dir_guard.sh"'; tail -n 1 pbo; } > "$RUN/tree/pbo"
chmod 755 "$RUN/tree/pbo"; ln -s "$ROOT/lib" "$RUN/tree/lib"
export TEST_RUN="$RUN" TEST_GUARD_KEYS="PBO_KNOWN_HOSTS RESTIC_REST_PASSWORD_FILE"
BIN="$RUN/tree/pbo"

# the secrets: each one distinctive, so that a search finds any copy of it
DRKEY='DRKEY-s3cr3t-0123456789abcdefABCDEF'
RESTPW='RESTPW-9f8e7d6c5b4a'
KEYLINE='FAKEsecretKEYmaterialLINE2xyz0123456789'
ENVSECRET='ENVSECRETvalue-42zz'
printf '%s\n' "$DRKEY" > "$RUN/pass"; chmod 600 "$RUN/pass"
printf '%s\n' "$RESTPW" > "$RUN/rest-pass"; chmod 600 "$RUN/rest-pass"
printf '%s\n' '-----BEGIN OPENSSH PRIVATE KEY-----' 'b3BlbnNzaC1rZXktdjEAAAAAFAKEsecretKEYmaterialLINE1xyz' "$KEYLINE" \
    '-----END OPENSSH PRIVATE KEY-----' > "$RUN/keys/id_test"
chmod 600 "$RUN/keys/id_test"
KHKEY='ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOkMPvH2qbRSg0iTs8SnP+zxek/d782eT11yYblwtzqQ'
printf '%s\n' "[backup.example]:2222 $KHKEY" "other.example $KHKEY" > "$RUN/known_hosts"
printf '%s\n' '# restic environment (test)' 'AWS_ACCESS_KEY_ID=AKIDtestexample' "AWS_SECRET_ACCESS_KEY=$ENVSECRET" '' > "$RUN/restic.env"
chmod 600 "$RUN/restic.env"
SFTPCMD="ssh pbo@backup.example -p 2222 -i $RUN/keys/id_test -o UserKnownHostsFile=$RUN/known_hosts -o StrictHostKeyChecking=yes -s sftp"

CFG="$RUN/config"
cfg() {   # cfg <extra lines...>: the suite's config, every path in $RUN
    { cat <<EOF
CACHE_DIR=$RUN/cache
LOG_DIR=$RUN/log
STATE_DIR=$RUN/state
LOCK_DIR=$RUN/lock
RESTIC_PASSWORD_FILE=$RUN/pass
RESTIC_CACHE_DIR=$RUN/rcache
RESTIC_CACHE_REPO=$RUN/cache/repo
PBO_KNOWN_HOSTS=$RUN/known_hosts
BACKUP_ORDER=8001
NOTIFY_PVE=false
STORAGE_BOX_SNAPSHOTS_CONFIRMED=true
PBO_PVE_LXC_DIR=$RUN/lxc
PBO_PVE_QEMU_DIR=$RUN/qemu
PBO_PVE_CFS_DIR=$RUN/pve
PVE_STORAGE_CFG=$RUN/pve/storage.cfg
PBO_PVE_STORAGE_CFG=$RUN/pve/storage.cfg
VZDUMP_CONF=$RUN/none/vzdump.conf
VZDUMP_LOCK=$RUN/none/vzdump.lock
PBO_CATALOG=$RUN/state/catalog/index.json
PVE_CATALOG_MOUNT_DIR=$RUN/none/mnt
PBO_PERMS_CONFIG_DIR=$RUN
PBO_PERMS_PARENTS_TOP=$RUN
EOF
      for l in "$@"; do printf '%s\n' "$l"; done; } > "$CFG"; chmod 600 "$CFG"
}
export PBO_CONFIG="$CFG"
cfg_sftp() { cfg "RESTIC_OFFSITE_REPO=sftp:pbo@backup.example:pbo" "RESTIC_SFTP_COMMAND=\"$SFTPCMD\"" "$@"; }
cfg_rest() { cfg "RESTIC_OFFSITE_REPO=rest:https://backup.example:8000/pve1/pbo" "RESTIC_REST_USERNAME=pve1" \
    "RESTIC_REST_PASSWORD_FILE=$RUN/rest-pass" "RESTIC_CACERT=$RUN/ca.pem" "LOCAL_REPO=false"; }
cfg_local() { cfg "RESTIC_OFFSITE_REPO=$RUN/offsite-dir"; }
cfg_env() { cfg "RESTIC_OFFSITE_REPO=s3:https://s3.example/bucket/pbo" "RESTIC_ENV_FILE=$RUN/restic.env" "LOCAL_REPO=false"; }

# K <args...>: the guarded pbo; stdout in $out, stderr in $RUN/err, status in $rc
K() { out="$("$BIN" "$@" 2>"$RUN/err")"; rc=$?; }
# block FILE KIND: the lines of a block of the export, as RUNBOOK extracts them
block() { sed -n "/^# BEGIN pbo-$2 /,/^# END pbo-$2 /{/^# /d;p}" "$1"; }
# kf FILE: the DR key the setup wizard's DR key step takes from FILE
kf() { bash -c 'source lib/menu.sh; source lib/init_steps.sh; _setup_key_from_file "$1"' _ "$1" 2>&1; }
# nosecret NAME FILE...: none of the secrets in any of the files
nosecret() {
    local n="$1" hit; shift
    hit="$(grep -lF -e "$DRKEY" -e "$RESTPW" -e "$KEYLINE" -e "$ENVSECRET" "$@" 2>/dev/null)"
    [[ -z "$hit" ]] && ok "$n" || bad "$n: a secret in $hit"
}
have_kg=0; command -v ssh-keygen >/dev/null 2>&1 && have_kg=1

# --- SFTP: the command, the key it names, the server's host keys --------------------------------
cfg_sftp
F="$RUN/out/sftp.txt"
K key export --to "$F"
[[ $rc == 0 && -f "$F" && "$(stat -c %a "$F")" == 600 && -z "$out" ]] && ok "sftp: written, mode 0600, nothing on stdout" || bad "sftp export: rc=$rc $(stat -c %a "$F" 2>&1) $(cat "$RUN/err")"
grep -qx 'RESTIC_OFFSITE_REPO=sftp:pbo@backup.example:pbo' "$F" && grep -qx "RESTIC_CACHE_REPO=$RUN/cache/repo" "$F" \
    && grep -qxF "RESTIC_SFTP_COMMAND=$SFTPCMD" "$F" && grep -qx "RESTIC_PASSWORD=$DRKEY" "$F" \
    && ok "sftp: the repos, RESTIC_SFTP_COMMAND and RESTIC_PASSWORD as KEY=value lines, the values as they are" || bad "sftp lines: $(grep -v '^#' "$F" | head -8)"
[[ "$(block "$F" ssh-key)" == "$(cat "$RUN/keys/id_test")" ]] && grep -q "^# BEGIN pbo-ssh-key $RUN/keys/id_test (save it there, mode 0600" "$F" \
    && ok "sftp: the SSH private key the command names, whole, in a block that says where it goes" || bad "sftp key block: $(block "$F" ssh-key)"
if (( have_kg )); then
    [[ "$(block "$F" known-hosts)" == "[backup.example]:2222 $KHKEY" ]] && grep -q "^# BEGIN pbo-known-hosts $RUN/known_hosts (" "$F" \
        && ok "sftp: the server's known_hosts entry ([host]:port) from the file the command pins, no other host's" || bad "sftp known_hosts block: $(block "$F" known-hosts)"
else
    skip "the known_hosts block (ssh-keygen is not installed)"
fi
pl="$(grep -n '^RESTIC_PASSWORD=' "$F" | head -1 | cut -d: -f1)"; bl="$(grep -n '^# BEGIN ' "$F" | head -1 | cut -d: -f1)"
[[ -n "$pl" && -n "$bl" ]] && (( pl < bl )) && [[ "$(grep -c '^RESTIC_PASSWORD=' "$F")" == 1 ]] \
    && ok "sftp: one RESTIC_PASSWORD= line, before every block" || bad "password line $pl, first block $bl"
[[ "$(kf "$F")" == "$DRKEY" ]] && ok "the setup wizard's DR key step takes the key from the export (sftp, with blocks)" || bad "wizard reader: $(kf "$F")"
grep -q "pbo key export: wrote $F (mode 0600). It holds:" "$RUN/err" && grep -q "the SSH private key $RUN/keys/id_test" "$RUN/err" \
    && grep -q "RESTIC_PASSWORD, the DR key (from $RUN/pass)" "$RUN/err" && grep -q "the offsite repo sftp:\*\*\*@backup.example:pbo" "$RUN/err" \
    && grep -q "Store it off this host (a password manager, offline media) and delete it here: shred -u $F" "$RUN/err" \
    && ok "stderr: what the export holds (the offsite repo masked) and the reminder to store it off this host and delete it here" || bad "stderr: $(cat "$RUN/err")"
want="offsite-repo,cache-repo,sftp-command,dr-key,ssh-key"; (( have_kg )) && want+=",known-hosts"
grep -q "key export to=$F contents=$want\$" "$RUN/log/audit.log" && ok "audit: one line with the target and the list of contents" || bad "audit: $(grep 'key export' "$RUN/log/audit.log")"
nosecret "sftp: no secret in stderr, the log or the audit lines" "$RUN/err" "$RUN/log/pbo.log" "$RUN/log/audit.log" "$RUN/log/audit.jsonl"

# --no-ssh-key: the key stays out, the server's host keys do not
F2="$RUN/out/nokey.txt"
K key export --to "$F2" --no-ssh-key
[[ $rc == 0 ]] && ! grep -q 'BEGIN pbo-ssh-key' "$F2" && ! grep -qF "$KEYLINE" "$F2" && grep -qx "RESTIC_PASSWORD=$DRKEY" "$F2" \
    && grep -q "no SSH private key in it (--no-ssh-key): keep $RUN/keys/id_test safe yourself" "$RUN/err" \
    && ok "--no-ssh-key: no key block and no key material, a note that names the key to keep" || bad "--no-ssh-key: rc=$rc $(cat "$RUN/err")"
(( ! have_kg )) || { grep -q 'BEGIN pbo-known-hosts' "$F2" && ok "--no-ssh-key: the known_hosts entries stay (no secret)" || bad "--no-ssh-key known_hosts: $(cat "$F2")"; }
# no -i in the command: ssh's default keys of HOME that exist
cfg "RESTIC_OFFSITE_REPO=sftp:pbo@backup.example:pbo"
cp "$RUN/keys/id_test" "$RUN/home/.ssh/id_ed25519"; chmod 600 "$RUN/home/.ssh/id_ed25519"
printf 'backup.example %s\n' "$KHKEY" > "$RUN/home/.ssh/known_hosts"
K key export --to "$RUN/out/default.txt"
[[ $rc == 0 && "$(block "$RUN/out/default.txt" ssh-key)" == "$(cat "$RUN/keys/id_test")" ]] && grep -q "^# BEGIN pbo-ssh-key $RUN/home/.ssh/id_ed25519 " "$RUN/out/default.txt" \
    && ! grep -q '^RESTIC_SFTP_COMMAND=' "$RUN/out/default.txt" \
    && ok "sftp without RESTIC_SFTP_COMMAND: ssh's default key in HOME's .ssh" || bad "default key: rc=$rc $(cat "$RUN/err")"
(( ! have_kg )) || { [[ "$(block "$RUN/out/default.txt" known-hosts)" == "backup.example $KHKEY" ]] && ok "... and the entry for the host on port 22 from HOME's known_hosts" || bad "default known_hosts: $(block "$RUN/out/default.txt" known-hosts)"; }
rm -f "$RUN/home/.ssh/id_ed25519" "$RUN/home/.ssh/known_hosts"
# a key the command names that is not there: 78, nothing written
cfg_sftp
SFTPCMD0="$SFTPCMD"; SFTPCMD="${SFTPCMD/id_test/id_gone}"; cfg_sftp; SFTPCMD="$SFTPCMD0"
K key export --to "$RUN/out/gone.txt"
[[ $rc == 78 && ! -e "$RUN/out/gone.txt" ]] && grep -q "the SSH key $RUN/keys/id_gone that the SFTP target is reached with is missing or unreadable; nothing was written ('--no-ssh-key' exports without it)" "$RUN/err" \
    && ok "a key the command names that is missing: 78, nothing written, --no-ssh-key named" || bad "missing key: rc=$rc $(cat "$RUN/err")"
K key export --to "$RUN/out/gone.txt" --no-ssh-key
[[ $rc == 0 && -f "$RUN/out/gone.txt" ]] && ok "... --no-ssh-key exports without it" || bad "missing key, --no-ssh-key: rc=$rc"
# a command that is not ssh: its key is not looked for, said so
cfg "RESTIC_OFFSITE_REPO=sftp:pbo@backup.example:pbo" "RESTIC_SFTP_COMMAND=\"sshpass -f $RUN/none/x ssh pbo@backup.example -s sftp\""
K key export --to "$RUN/out/sshpass.txt"
[[ $rc == 0 ]] && grep -q 'RESTIC_SFTP_COMMAND runs sshpass, not ssh' "$RUN/err" && ! grep -q 'BEGIN pbo-ssh-key' "$RUN/out/sshpass.txt" \
    && ok "a RESTIC_SFTP_COMMAND that does not run ssh: no key looked for, a note says so" || bad "sshpass: rc=$rc $(cat "$RUN/err")"

# --- which SSH key: ssh's default keys, the Proxmox node's cluster key, --ssh-key ---------------
sshd="$RUN/home/.ssh"
rsaline='RSAnodeKEYmaterialLINEqq0123456789'; edline='EDdefaultKEYmaterialLINEzz9876543210'
printf '%s\n' '-----BEGIN OPENSSH PRIVATE KEY-----' "$rsaline" '-----END OPENSSH PRIVATE KEY-----' > "$sshd/id_rsa"
printf '%s\n' '-----BEGIN OPENSSH PRIVATE KEY-----' "$edline" '-----END OPENSSH PRIVATE KEY-----' > "$sshd/id_ed25519"
chmod 600 "$sshd/id_rsa" "$sshd/id_ed25519"
printf 'ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCnodekeytest root@pve1\n' > "$sshd/id_rsa.pub"
mkdir -p "$RUN/pve/priv"
# pmxcfs' authorized_keys with the node key in it: id_rsa is the cluster's root key
printf '%s\n' 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIotherkey admin@ws' \
    'ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCnodekeytest root@pve1' > "$RUN/pve/priv/authorized_keys"
cfg "RESTIC_OFFSITE_REPO=sftp:pbo@backup.example:pbo"
F="$RUN/out/nodekey.txt"
K key export --to "$F"
[[ $rc == 0 && "$(block "$F" ssh-key)" == "$(cat "$sshd/id_ed25519")" ]] && ! grep -qF "$rsaline" "$F" && ! grep -q "^# BEGIN pbo-ssh-key $sshd/id_rsa " "$F" \
    && grep -q "note: $sshd/id_rsa is this Proxmox node's cluster key (root login on the nodes of the cluster): not in it" "$RUN/err" \
    && grep -q "the SSH private key $sshd/id_ed25519 (one of ssh's default keys: it may be the SFTP login)" "$RUN/err" \
    && ok "no -i, id_rsa and id_ed25519 in the passwd home, id_rsa the node's cluster key (pmxcfs' authorized_keys): only id_ed25519, as a key that may be the login; a note names the cluster key" \
    || bad "node key: rc=$rc $(grep -c "$rsaline" "$F" 2>&1) $(cat "$RUN/err")"
# id_rsa that is not the node key: two default keys, none named: pbo does not guess
printf '%s\n' 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIotherkey admin@ws' > "$RUN/pve/priv/authorized_keys"
K key export --to "$RUN/out/two.txt"
[[ $rc == 78 && ! -e "$RUN/out/two.txt" ]] && grep -q "names no key (-i) and ssh's default keys $sshd/id_rsa $sshd/id_ed25519 exist here: pbo does not guess" "$RUN/err" \
    && grep -q -- '--ssh-key FILE' "$RUN/err" \
    && ok "no -i and two of ssh's default keys (neither the cluster key): 78, both named, -i or --ssh-key named, nothing written" || bad "two keys: rc=$rc $(cat "$RUN/err")"
K key export --to "$RUN/out/two.txt" --no-ssh-key
[[ $rc == 0 ]] && ! grep -q 'BEGIN pbo-ssh-key' "$RUN/out/two.txt" && ! grep -qF -e "$rsaline" -e "$edline" "$RUN/out/two.txt" \
    && grep -q "keep ssh's default keys $sshd/id_rsa $sshd/id_ed25519 (the command names none: put -i <key> in RESTIC_SFTP_COMMAND) safe yourself" "$RUN/err" \
    && ok "... --no-ssh-key: no key, the note lists both" || bad "two keys --no-ssh-key: rc=$rc $(cat "$RUN/err")"
rm -f "$RUN/out/two.txt"
K key export --to "$RUN/out/two.txt" --ssh-key "$sshd/id_ed25519"
[[ $rc == 0 && "$(block "$RUN/out/two.txt" ssh-key)" == "$(cat "$sshd/id_ed25519")" ]] && ! grep -qF "$rsaline" "$RUN/out/two.txt" \
    && [[ "$(grep -c '^# BEGIN pbo-ssh-key ' "$RUN/out/two.txt")" == 1 ]] \
    && ok "... --ssh-key FILE: that key only" || bad "--ssh-key: rc=$rc $(cat "$RUN/err")"
K key export --to "$RUN/out/z.txt" --ssh-key "$sshd/id_ed25519" --no-ssh-key
[[ $rc == 64 && ! -e "$RUN/out/z.txt" ]] && ok "--ssh-key with --no-ssh-key: 64" || bad "--ssh-key --no-ssh-key: rc=$rc"
# the cluster key named with -i: the operator's choice, exported
printf '%s\n' 'ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCnodekeytest root@pve1' > "$RUN/pve/priv/authorized_keys"
cfg "RESTIC_OFFSITE_REPO=sftp:pbo@backup.example:pbo" "RESTIC_SFTP_COMMAND=\"ssh pbo@backup.example -i $sshd/id_rsa -s sftp\""
K key export --to "$RUN/out/rsa-i.txt"
[[ $rc == 0 && "$(block "$RUN/out/rsa-i.txt" ssh-key)" == "$(cat "$sshd/id_rsa")" ]] && ! grep -qF "$edline" "$RUN/out/rsa-i.txt" \
    && ! grep -q 'cluster key' "$RUN/err" \
    && ok "-i naming id_rsa (the cluster key): exported, it is the login the command names; no other key" || bad "-i id_rsa: rc=$rc $(cat "$RUN/err")"
rm -f "$sshd/id_rsa" "$sshd/id_rsa.pub"
# HOME elsewhere (sudo -E): ssh's home is the passwd entry's, so is pbo's
mkdir -p "$RUN/otherhome/.ssh"; printf '%s\n' '-----BEGIN OPENSSH PRIVATE KEY-----' 'OTHERHOMEkeyLINE55' '-----END OPENSSH PRIVATE KEY-----' > "$RUN/otherhome/.ssh/id_ed25519"
chmod 600 "$RUN/otherhome/.ssh/id_ed25519"
cfg "RESTIC_OFFSITE_REPO=sftp:pbo@backup.example:pbo"
out="$(HOME="$RUN/otherhome" "$BIN" key export --to "$RUN/out/home.txt" 2>"$RUN/err")"; rc=$?
[[ $rc == 0 && "$(block "$RUN/out/home.txt" ssh-key)" == "$(cat "$sshd/id_ed25519")" ]] && ! grep -q 'OTHERHOMEkeyLINE55' "$RUN/out/home.txt" \
    && grep -q "^# BEGIN pbo-ssh-key $sshd/id_ed25519 " "$RUN/out/home.txt" \
    && ok "HOME pointing at another home: the key from the passwd home ($sshd), as ssh reads it" || bad "passwd home: rc=$rc $(cat "$RUN/err")"

# --- ssh's own config: an alias with its host, port and key; an -F file of the command ----------
if (( have_ssh )); then
    bkline='BACKUPkeyFROMsshCONFIGline77'
    printf '%s\n' '-----BEGIN OPENSSH PRIVATE KEY-----' "$bkline" '-----END OPENSSH PRIVATE KEY-----' > "$sshd/backup_key"; chmod 600 "$sshd/backup_key"
    printf 'Host backupbox\n    HostName u1.example\n    Port 23\n    IdentityFile ~/.ssh/backup_key\n' > "$RUN/ssh_config"
    printf '%s\n' "backupbox $KHKEY" "[u1.example]:23 $KHKEY" > "$sshd/known_hosts"
    cfg "RESTIC_OFFSITE_REPO=sftp:backupbox:/pbo"
    : > "$MOCK_LOG"
    K key export --to "$RUN/out/alias.txt"
    [[ $rc == 0 && "$(block "$RUN/out/alias.txt" ssh-key)" == "$(cat "$sshd/backup_key")" ]] && ! grep -qF "$edline" "$RUN/out/alias.txt" \
        && [[ "$(block "$RUN/out/alias.txt" known-hosts)" == "[u1.example]:23 $KHKEY" ]] && grep -q '^ssh -G backupbox$' "$MOCK_LOG" \
        && grep -q "ssh's config (.*) gives the SFTP host backupbox: IdentityFile $sshd/backup_key, HostName u1.example, Port 23; a new host needs the same Host block" "$RUN/err" \
        && ok "an ssh config alias (no command): ssh -G's key only (not the default id_ed25519), the [host]:port entry, a note that the new host needs the Host block" \
        || bad "alias: rc=$rc $(cat "$RUN/err") $(block "$RUN/out/alias.txt" known-hosts)"
    printf '# the ssh config of the test\n' > "$RUN/ssh_config"
    printf '%s\n' '-----BEGIN OPENSSH PRIVATE KEY-----' 'BB2keyLINE' '-----END OPENSSH PRIVATE KEY-----' > "$RUN/keys/bb2_key"; chmod 600 "$RUN/keys/bb2_key"
    printf '%s\n' '# the backup target' 'Host bb2' '    HostName u2.example' '    Port 2200' "    IdentityFile $RUN/keys/bb2_key" \
        "    UserKnownHostsFile $RUN/kh_bb2" > "$RUN/pbo_ssh_config"
    printf '%s\n' "[u2.example]:2200 $KHKEY" > "$RUN/kh_bb2"
    cfg "RESTIC_OFFSITE_REPO=sftp:bb2:pbo" "RESTIC_SFTP_COMMAND=\"ssh -F $RUN/pbo_ssh_config bb2 -s sftp\""
    K key export --to "$RUN/out/f.txt"
    [[ $rc == 0 && "$(block "$RUN/out/f.txt" ssh-key)" == "$(cat "$RUN/keys/bb2_key")" && "$(block "$RUN/out/f.txt" known-hosts)" == "[u2.example]:2200 $KHKEY" ]] \
        && [[ "$(block "$RUN/out/f.txt" ssh-config)" == "$(grep -v '^#' "$RUN/pbo_ssh_config")" ]] && grep -q "^# BEGIN pbo-ssh-config $RUN/pbo_ssh_config (" "$RUN/out/f.txt" \
        && grep -q "(from the -F file, which is in it)" "$RUN/err" && ! grep -qF "$edline" "$RUN/out/f.txt" \
        && ok "a command with -F: the key and known_hosts file of its Host block, the file itself as a block (comments left out)" \
        || bad "-F: rc=$rc $(cat "$RUN/err") $(grep -v '^RESTIC' "$RUN/out/f.txt")"
    rm -f "$sshd/backup_key" "$sshd/known_hosts"
else
    skip "ssh's own config: an alias, an -F file (ssh is not installed)"
fi

# --- rest-server, local directory, RESTIC_ENV_FILE ------------------------------------------------
cfg_rest
F="$RUN/out/rest.txt"
K key export --to "$F"
[[ $rc == 0 ]] && grep -qx 'RESTIC_OFFSITE_REPO=rest:https://backup.example:8000/pve1/pbo' "$F" && grep -qx 'RESTIC_REST_USERNAME=pve1' "$F" \
    && grep -qx "RESTIC_REST_PASSWORD=$RESTPW" "$F" && grep -qx "RESTIC_CACERT=$RUN/ca.pem" "$F" && grep -qx "RESTIC_PASSWORD=$DRKEY" "$F" \
    && ! grep -q '^RESTIC_CACHE_REPO=' "$F" && ! grep -q '^# BEGIN' "$F" \
    && ok "rest-server: the repo, the login (user and password), RESTIC_CACERT's path, the DR key; no cache repo (LOCAL_REPO=false), no block" || bad "rest: rc=$rc $(grep -v '^#' "$F")"
[[ "$(kf "$F")" == "$DRKEY" ]] && ok "the wizard's DR key step takes the key (rest-server export)" || bad "wizard reader rest: $(kf "$F")"
nosecret "rest-server: no secret in stderr, the log or the audit lines" "$RUN/err" "$RUN/log/pbo.log" "$RUN/log/audit.log" "$RUN/log/audit.jsonl"
cfg_local
F="$RUN/out/local.txt"
K key export --to "$F"
[[ $rc == 0 ]] && [[ "$(grep -v '^#' "$F")" == "RESTIC_OFFSITE_REPO=$RUN/offsite-dir"$'\n'"RESTIC_CACHE_REPO=$RUN/cache/repo"$'\n'"RESTIC_PASSWORD=$DRKEY" ]] \
    && ok "a local directory: the two repos and the DR key, nothing else" || bad "local: rc=$rc $(grep -v '^#' "$F")"
[[ "$(kf "$F")" == "$DRKEY" ]] && ok "the wizard's DR key step takes the key (local export)" || bad "wizard reader local: $(kf "$F")"
cfg_env
F="$RUN/out/env.txt"
K key export --to "$F"
[[ $rc == 0 && "$(block "$F" restic-env)" == "AWS_ACCESS_KEY_ID=AKIDtestexample"$'\n'"AWS_SECRET_ACCESS_KEY=$ENVSECRET" ]] \
    && grep -q "^# BEGIN pbo-restic-env $RUN/restic.env (save it there, mode 0600" "$F" && grep -qx 's3:https://s3.example/bucket/pbo' <(sed -n 's/^RESTIC_OFFSITE_REPO=//p' "$F") \
    && grep -q "RESTIC_ENV_FILE $RUN/restic.env: AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY" "$RUN/err" \
    && ok "RESTIC_ENV_FILE: its lines in a block (comments left out), the names on stderr" || bad "env: rc=$rc $(cat "$F") $(cat "$RUN/err")"
[[ "$(kf "$F")" == "$DRKEY" ]] && ok "the wizard's DR key step takes the key (env-file export)" || bad "wizard reader env: $(kf "$F")"
nosecret "env file: no secret in stderr, the log or the audit lines" "$RUN/err" "$RUN/log/pbo.log" "$RUN/log/audit.log" "$RUN/log/audit.jsonl"
# the files RESTIC_ENV_FILE names for credentials go in as blocks; what only a
# default location holds is named in a note
credsecret='GCSprivateKEYsecret-31x'
printf '{"type": "service_account", "project_id": "proj-1", "private_key": "%s"}\n' "$credsecret" > "$RUN/gcs.json"; chmod 600 "$RUN/gcs.json"
printf '%s\n' "GOOGLE_PROJECT_ID=proj-1" "GOOGLE_APPLICATION_CREDENTIALS=$RUN/gcs.json" > "$RUN/gs.env"; chmod 600 "$RUN/gs.env"
cfg "RESTIC_OFFSITE_REPO=gs:bucket:/pbo" "RESTIC_ENV_FILE=$RUN/gs.env" "LOCAL_REPO=false"
F="$RUN/out/gs.txt"
K --json key export --to "$F"
[[ $rc == 0 && "$(block "$F" credentials)" == "$(cat "$RUN/gcs.json")" ]] && grep -q "^# BEGIN pbo-credentials $RUN/gcs.json (save it there, mode 0600: GOOGLE_APPLICATION_CREDENTIALS in RESTIC_ENV_FILE names it)" "$F" \
    && jq -e --arg d "the credentials file $RUN/gcs.json (GOOGLE_APPLICATION_CREDENTIALS in RESTIC_ENV_FILE)" 'any(.contents[]; .item == "credentials" and .detail == $d)' >/dev/null 2>&1 <<<"$out" \
    && ! grep -qF "$credsecret" "$RUN/err" && [[ "$out" != *"$credsecret"* ]] \
    && ok "gs: the file GOOGLE_APPLICATION_CREDENTIALS names, as a block (its path in the contents, never its content)" || bad "gs creds: rc=$rc $out $(cat "$RUN/err")"
printf '%s\n' "GOOGLE_PROJECT_ID=proj-1" "GOOGLE_APPLICATION_CREDENTIALS=$RUN/none/gcs.json" > "$RUN/gs.env"
K key export --to "$RUN/out/gs2.txt"
[[ $rc == 0 ]] && ! grep -q 'BEGIN pbo-credentials' "$RUN/out/gs2.txt" \
    && grep -q "note: GOOGLE_APPLICATION_CREDENTIALS in RESTIC_ENV_FILE names $RUN/none/gcs.json, which is missing, empty or unreadable: not in it; a new host needs that file too" "$RUN/err" \
    && ok "gs: a credentials file that is missing: a note names it" || bad "gs missing: rc=$rc $(cat "$RUN/err")"
cfg "RESTIC_OFFSITE_REPO=rclone:remote:bucket/pbo" "LOCAL_REPO=false"
K --json key export --to "$RUN/out/rclone.txt"
[[ $rc == 0 ]] && grep -q "note: an rclone: repo: rclone's own config ($RUN/home/.config/rclone/rclone.conf, unless RCLONE_CONFIG says otherwise) holds the remote's login and is not in it" "$RUN/err" \
    && jq -e 'any(.notes[]; test("rclone.s own config"))' >/dev/null 2>&1 <<<"$out" \
    && ok "rclone: a note (stderr, JSON) that rclone's own config is not in it" || bad "rclone note: rc=$rc $(cat "$RUN/err")"
cfg "RESTIC_OFFSITE_REPO=s3:https://s3.example/bucket/pbo" "LOCAL_REPO=false"
K key export --to "$RUN/out/s3.txt"
[[ $rc == 0 ]] && grep -q "note: an s3: repo and RESTIC_ENV_FILE sets no AWS_ACCESS_KEY_ID: the login may be in $RUN/home/.aws/credentials, which is not in it" "$RUN/err" \
    && ok "s3 without keys in RESTIC_ENV_FILE: a note names ~/.aws/credentials" || bad "s3 note: rc=$rc $(cat "$RUN/err")"
cfg_env
K key export --to "$RUN/out/s3k.txt"
[[ $rc == 0 ]] && ! grep -q 'aws/credentials' "$RUN/err" && ok "... with the keys in RESTIC_ENV_FILE: no such note" || bad "s3 keys note: $(cat "$RUN/err")"
nosecret "credentials: no secret in stderr, the log or the audit lines" "$RUN/err" "$RUN/log/pbo.log" "$RUN/log/audit.log" "$RUN/log/audit.jsonl"

# --- stdout, the dry run, --json -----------------------------------------------------------------
cfg_sftp
K key export --to -
[[ $rc == 0 && "$(head -n 1 <<<"$out")" == "# pbo DR export of node pve1 "* && "$(sed 1d <<<"$out")" == "$(sed 1d "$RUN/out/sftp.txt")" ]] \
    && grep -q 'printed to stdout (nothing was written on this host)' "$RUN/err" \
    && ok "--to -: the export on stdout and nothing else (the file's content), the list on stderr" || bad "--to -: rc=$rc $(head -c 300 <<<"$out")"
grep -q 'key export to=stdout contents=' "$RUN/log/audit.log" && ok "--to -: audited as to=stdout" || bad "stdout audit: $(grep 'key export' "$RUN/log/audit.log" | tail -1)"
K --dry-run key export --to "$RUN/out/dry.txt"
[[ $rc == 0 && -z "$out" && ! -e "$RUN/out/dry.txt" ]] && grep -q "dry run, nothing shown or written: it would write $RUN/out/dry.txt (mode 0600)" "$RUN/err" \
    && ok "dry run: nothing written, nothing on stdout, the list of what it would hold" || bad "dry run: rc=$rc $(cat "$RUN/err")"
K --dry-run key export --to -
[[ $rc == 0 && -z "$out" ]] && ok "dry run --to -: no secret shown either" || bad "dry run stdout: rc=$rc $(head -c 200 <<<"$out")"
K --json key export --to "$RUN/out/json.txt"
if [[ $rc == 0 && "$(grep -c . <<<"$out")" == 1 ]] && jq -e --arg p "$RUN/out/json.txt" '.schema == 1 and .command == "key" and .ok and .status == "ok"
        and .path == $p and .written and .mode == "0600" and .ssh_key
        and ((.contents | map(.item)) as $i | ["dr-key", "offsite-repo", "ssh-key", "sftp-command"] | all(. as $k | $i | index($k) != null))
        and all(.contents[]; (.detail | type) == "string")' >/dev/null 2>&1 <<<"$out"; then
    ok "--json: one object with the path, written, the mode and the contents (item, detail)"
else bad "--json: rc=$rc $out"; fi
printf '%s' "$out" > "$RUN/json.out"
nosecret "--json: no secret in the JSON object or stderr" "$RUN/json.out" "$RUN/err"
K --json key export --to -
[[ $rc == 64 ]] && jq -e '.ok == false and .exit == 64' >/dev/null 2>&1 <<<"$out" && ok "--json with --to -: refused (64), the JSON error object" || bad "json stdout: rc=$rc $out"

# --- the target: symlink, existing file, --force, the directory --------------------------------------
cfg_sftp
: > "$RUN/out/elsewhere"; ln -s "$RUN/out/elsewhere" "$RUN/out/link.txt"
K key export --to "$RUN/out/link.txt"
[[ $rc == 73 && -L "$RUN/out/link.txt" && ! -s "$RUN/out/elsewhere" ]] && grep -q 'is a symlink: the export is never written through one' "$RUN/err" \
    && ok "a symlink as the target: refused (73), nothing written where it points" || bad "symlink: rc=$rc $(cat "$RUN/err")"
K key export --to "$RUN/out/link.txt" --force
[[ $rc == 73 && -L "$RUN/out/link.txt" && ! -s "$RUN/out/elsewhere" ]] && ok "... with --force too" || bad "symlink --force: rc=$rc"
printf 'old export\n' > "$RUN/out/exists.txt"; chmod 644 "$RUN/out/exists.txt"
K key export --to "$RUN/out/exists.txt"
[[ $rc == 73 && "$(cat "$RUN/out/exists.txt")" == 'old export' ]] && grep -q 'exists: --force replaces it; nothing was written' "$RUN/err" \
    && ok "an existing file: refused (73), left as it was" || bad "exists: rc=$rc $(cat "$RUN/err")"
K key export --to "$RUN/out/exists.txt" --force
[[ $rc == 0 && "$(stat -c %a "$RUN/out/exists.txt")" == 600 ]] && grep -qx "RESTIC_PASSWORD=$DRKEY" "$RUN/out/exists.txt" \
    && ok "--force: replaced, mode 0600 (the old file was 0644)" || bad "--force: rc=$rc $(stat -c %a "$RUN/out/exists.txt")"
mkdir -p "$RUN/out-gw" "$RUN/out-ow"; chmod 0775 "$RUN/out-gw"; chmod 1777 "$RUN/out-ow"
K key export --to "$RUN/out-gw/x.txt"
r1=$rc; K key export --to "$RUN/out-ow/x.txt"
[[ $r1 == 73 && $rc == 73 && -z "$(find "$RUN/out-gw" "$RUN/out-ow" -mindepth 1 2>/dev/null)" ]] && grep -q 'is writable by group or others (mode 1777)' "$RUN/err" \
    && ok "a directory group (0775) or others (1777) can write: refused (73), nothing in it" || bad "writable dir: $r1 $rc $(cat "$RUN/err")"
K key export --to "$RUN/out/nodir/x.txt"
[[ $rc == 73 && ! -e "$RUN/out/nodir" ]] && ok "a directory that does not exist: refused (73), not made" || bad "nodir: rc=$rc"
# the directory: resolved once, every directory above it checked too (another
# user who can rename one of them could swap the directory between the check
# and the write)
mkdir -p "$RUN/tgt/real"; chmod 0755 "$RUN/tgt"; chmod 0700 "$RUN/tgt/real"; ln -s "$RUN/tgt/real" "$RUN/tgt/link"
K key export --to "$RUN/tgt/link/x.txt"
[[ $rc == 73 && -z "$(ls -A "$RUN/tgt/real")" ]] && grep -q "$RUN/tgt/link is a symlink: the export is never written through one" "$RUN/err" \
    && ok "a symlink as the directory: refused (73), nothing written where it points" || bad "dir symlink: rc=$rc $(cat "$RUN/err")"
mkdir -p "$RUN/gwa/sub"; chmod 0775 "$RUN/gwa"; chmod 0700 "$RUN/gwa/sub"
K key export --to "$RUN/gwa/sub/x.txt"
[[ $rc == 73 && -z "$(ls -A "$RUN/gwa/sub")" ]] && grep -q "$RUN/gwa, above $RUN/gwa/sub, is writable by group or others (mode 775) and not sticky" "$RUN/err" \
    && ok "a directory above the target that group or others can write (not sticky): refused (73)" || bad "gw ancestor: rc=$rc $(cat "$RUN/err")"
mkdir -p "$RUN/sticky/sub"; chmod 1777 "$RUN/sticky"; chmod 0700 "$RUN/sticky/sub"
K key export --to "$RUN/sticky/sub/x.txt"
[[ $rc == 0 && -f "$RUN/sticky/sub/x.txt" ]] && ok "... a sticky one above it (as /tmp): written" || bad "sticky ancestor: rc=$rc $(cat "$RUN/err")"
if [[ "$(id -u)" == 0 ]]; then
    # a directory of another user's above a root-owned 0700 one, also reached
    # through a symlink below it (the check follows the real path)
    mkdir -p "$RUN/nob/sub" "$RUN/nob/priv"; chmod 0755 "$RUN/nob"; chmod 0700 "$RUN/nob/sub" "$RUN/nob/priv"; chown 65534 "$RUN/nob"
    ln -s "$RUN/nob/priv" "$RUN/nob/link"
    K key export --to "$RUN/nob/sub/x.txt"; r1=$rc
    K key export --to "$RUN/nob/link/x.txt"
    [[ $r1 == 73 && $rc == 73 && -z "$(find "$RUN/nob/sub" "$RUN/nob/priv" -mindepth 1)" ]] && grep -q "$RUN/nob/link is a symlink" "$RUN/err" \
        && ok "a directory above the target that belongs to another user (uid 65534): refused (73), directly and through a symlink" || bad "foreign ancestor: $r1 $rc $(cat "$RUN/err")"
    K key export --to "$RUN/nob/sub/x.txt"
    grep -q "$RUN/nob, above $RUN/nob/sub, belongs to uid 65534" "$RUN/err" && ok "... the message names it" || bad "foreign ancestor text: $(cat "$RUN/err")"
else
    skip "a directory above the target owned by another user (needs root to chown)"
fi
K key export; r1=$rc; K key export --to "$RUN/out/z.txt" --bogus; r2=$rc; K key bogus; r3=$rc
[[ $r1 == 64 && $r2 == 64 && $r3 == 64 && ! -e "$RUN/out/z.txt" ]] && ok "usage: no --to, an unknown flag, an unknown subcommand: 64" || bad "usage: $r1 $r2 $r3"
mv "$RUN/pass" "$RUN/pass.keep"
K key export --to "$RUN/out/nopass.txt"
[[ $rc == 78 && ! -e "$RUN/out/nopass.txt" ]] && grep -q "the DR key $RUN/pass is missing or unreadable" "$RUN/err" && ok "no DR key file: 78, nothing written" || bad "no pass: rc=$rc $(cat "$RUN/err")"
: > "$RUN/pass"; chmod 600 "$RUN/pass"
K key export --to "$RUN/out/nopass.txt"
[[ $rc == 78 && ! -e "$RUN/out/nopass.txt" ]] && ok "an empty DR key file: 78" || bad "empty pass: rc=$rc"
mv "$RUN/pass.keep" "$RUN/pass"

# --- atomic: a write that fails part way leaves nothing ------------------------------------------
# a cat in PATH that writes 64 bytes of the export into pbo's temp file, then
# fails (a full disk): only for the export's temp file, the real cat otherwise
REAL_CAT="$(command -v cat)"
{ printf '#!%s\n' "$(command -v bash)"
  printf 'o="$(readlink /proc/$$/fd/1 2>/dev/null)"\n'
  printf 'if [[ "$o" == */.%s.pbo.* ]]; then head -c 64; exit 1; fi\n' "atomic.txt"
  printf 'exec %q "$@"\n' "$REAL_CAT"; } > "$RUN/failbin/cat"
chmod 0755 "$RUN/failbin/cat"
out="$(PATH="$RUN/failbin:$PATH" "$BIN" key export --to "$RUN/out/atomic.txt" 2>"$RUN/err")"; rc=$?
[[ $rc == 73 && ! -e "$RUN/out/atomic.txt" && -z "$(find "$RUN/out" -name '.atomic.txt.pbo.*')" ]] && grep -q 'could not be written' "$RUN/err" \
    && ok "a write that fails part way: 73, no file and no temp file left" || bad "atomic: rc=$rc $(ls -A "$RUN/out") $(cat "$RUN/err")"
printf 'the export before\n' > "$RUN/out/atomic.txt"; chmod 600 "$RUN/out/atomic.txt"
out="$(PATH="$RUN/failbin:$PATH" "$BIN" key export --to "$RUN/out/atomic.txt" --force 2>"$RUN/err")"; rc=$?
[[ $rc == 73 && "$(cat "$RUN/out/atomic.txt")" == 'the export before' && -z "$(find "$RUN/out" -name '.atomic.txt.pbo.*')" ]] \
    && ok "... with --force over an export: the old one stays whole" || bad "atomic force: rc=$rc $(cat "$RUN/out/atomic.txt")"

# --- no secret in the arguments of any program pbo starts --------------------------------------------
# a shim for every command in PATH (the mocks first): each logs its name and
# arguments, then runs the real one. pbo starts with PATH holding the shims only.
REAL_PATH="$PATH"
{ printf '#!%s\n' "$(command -v bash)"
  printf '%s\n' 'n="${0##*/}"' 'IFS=: read -r -a ds <<<"$ARGV_REAL_PATH"' \
      'for d in "${ds[@]}"; do' \
      '    if [[ -f "$d/$n" && -x "$d/$n" ]]; then printf "%s" "$n" >> "$ARGV_LOG"; printf " %s" "$@" >> "$ARGV_LOG"; printf "\n" >> "$ARGV_LOG"; exec "$d/$n" "$@"; fi' \
      'done' 'echo "argv recorder: $n not found" >&2; exit 127'; } > "$RUN/rec/argv-rec"
chmod 0755 "$RUN/rec/argv-rec"
IFS=: read -r -a pdirs <<<"$REAL_PATH"
if command -v perl >/dev/null 2>&1; then
    perl -e 'my ($rec, $dir, @ds) = @ARGV; my %seen;
        for my $d (@ds) { opendir(my $h, $d) or next;
            for my $n (readdir $h) { next if $n =~ /^\./ || $seen{$n}++; next unless -f "$d/$n" && -x _; symlink($rec, "$dir/$n") } }' \
        "$RUN/rec/argv-rec" "$RUN/rec/bin" "${pdirs[@]}"
else
    for d in "${pdirs[@]}"; do for f in "$d"/*; do [[ -f "$f" && -x "$f" && ! -e "$RUN/rec/bin/${f##*/}" ]] && ln -s "$RUN/rec/argv-rec" "$RUN/rec/bin/${f##*/}"; done; done
fi
cfg_sftp "RESTIC_REST_USERNAME=pve1" "RESTIC_REST_PASSWORD_FILE=$RUN/rest-pass" "RESTIC_ENV_FILE=$RUN/restic.env"
: > "$RUN/argv"; n_a=0
for args in "key export --to $RUN/out/argv.txt" "--json key export --to $RUN/out/argv-j.txt" "key export --to -"; do
    n_a=$((n_a+1))   # here: the redirections below are made in the child
    # shellcheck disable=SC2086  # the words are the point
    PATH="$RUN/rec/bin" ARGV_REAL_PATH="$REAL_PATH" ARGV_LOG="$RUN/argv" "$BIN" $args > "$RUN/argv.stdout.$n_a" 2>"$RUN/argv.err.$n_a"
done
grep -qx "RESTIC_PASSWORD=$DRKEY" "$RUN/argv.stdout.3" && ok "argv recorder runs: the third (--to -) printed the export" || bad "argv runs: $(head -c 200 "$RUN/argv.stdout.3")"
grep -qF -e "$DRKEY" "$RUN/out/argv.txt" && grep -qF "$RESTPW" "$RUN/out/argv.txt" && grep -qF "$KEYLINE" "$RUN/out/argv.txt" && grep -qF "$ENVSECRET" "$RUN/out/argv.txt" \
    && grep -q '^bash ' "$RUN/argv" && grep -q '^mktemp ' "$RUN/argv" && grep -q '^mv ' "$RUN/argv" && grep -q '^cat' "$RUN/argv" \
    && ok "argv recorder: the export holds all four secrets, and the recorder saw pbo's programs (bash, mktemp, cat, mv, ...: $(cut -d' ' -f1 "$RUN/argv" | sort -u | wc -l) of them)" \
    || bad "argv recorder setup: $(head -c 300 "$RUN/argv") $(cat "$RUN/argv.err.1")"
nosecret "no secret in the arguments of any program pbo started (file, --json, stdout)" "$RUN/argv"
nosecret "... nor in their stderr, the JSON object, the log or the audit lines" "$RUN/argv.err.1" "$RUN/argv.err.2" "$RUN/argv.err.3" \
    "$RUN/argv.stdout.1" "$RUN/argv.stdout.2" "$RUN/log/pbo.log" "$RUN/log/audit.log" "$RUN/log/audit.jsonl"
! grep -q '^restic ' "$RUN/argv" && ok "the export runs no restic" || bad "restic ran: $(grep '^restic' "$RUN/argv" | head -2)"
# a command with quotes (an sshpass password in a ProxyCommand): pbo's reader
# splits by blanks, so nothing is taken from it: the password is in no
# argument of a program pbo starts (ssh, ssh-keygen), no message, no JSON
pw='PROXYpasswordWORD-5150'
cfg "RESTIC_OFFSITE_REPO=sftp:u@backup.example:pbo" \
    "RESTIC_SFTP_COMMAND=\"ssh -o 'ProxyCommand=sshpass -p $pw ssh -W %h:%p jump.example' u@backup.example -i $RUN/keys/id_test -s sftp\""
: > "$RUN/argv"
PATH="$RUN/rec/bin" ARGV_REAL_PATH="$REAL_PATH" ARGV_LOG="$RUN/argv" "$BIN" key export --to "$RUN/out/quoted.txt" > "$RUN/q.out" 2>"$RUN/q.err"; r1=$?
PATH="$RUN/rec/bin" ARGV_REAL_PATH="$REAL_PATH" ARGV_LOG="$RUN/argv" "$BIN" --json key export --to "$RUN/out/quoted-j.txt" > "$RUN/qj.out" 2>"$RUN/qj.err"; r2=$?
[[ $r1 == 0 && $r2 == 0 ]] && grep -q 'RESTIC_SFTP_COMMAND has quoted words, which pbo does not split as restic does: the SSH key and the server' "$RUN/q.err" \
    && ! grep -q 'BEGIN pbo-ssh-key\|BEGIN pbo-known-hosts' "$RUN/out/quoted.txt" && ! grep -qE '^(ssh|ssh-keygen) ' "$RUN/argv" \
    && ok "a command with quoted words: not read (no ssh -G, no ssh-keygen), a note naming no value" || bad "quoted: $r1 $r2 $(cat "$RUN/q.err") $(grep -E '^ssh' "$RUN/argv")"
! grep -qF "$pw" "$RUN/argv" "$RUN/q.err" "$RUN/qj.err" "$RUN/qj.out" "$RUN/q.out" "$RUN/log/pbo.log" "$RUN/log/audit.log" \
    && ok "... the password is in no program's arguments, stderr, the JSON object, the log or the audit lines" || bad "quoted pw leaked: $(grep -lF "$pw" "$RUN/argv" "$RUN/q.err" "$RUN/qj.err" "$RUN/qj.out" "$RUN/q.out" "$RUN/log/pbo.log" "$RUN/log/audit.log")"

# --- the menu's Export DR key: the command, with a path asked for -----------------------------------
cfg_sftp
out="$(printf '4\n2\n%s\n\n0\n' "$RUN/out/menu.txt" | "$BIN" menu 2>&1)"; rc=$?
[[ $rc == 0 && -f "$RUN/out/menu.txt" && "$(stat -c %a "$RUN/out/menu.txt")" == 600 ]] && grep -qx "RESTIC_PASSWORD=$DRKEY" "$RUN/out/menu.txt" \
    && [[ "$out" != *"$DRKEY"* ]] && grep -q "key export to=$RUN/out/menu.txt contents=" "$RUN/log/audit.log" \
    && ok "menu -> Export DR key -> write to a file: pbo key export (0600, audited), no secret on screen" \
    || bad "menu export: rc=$rc $(tail -5 <<<"$out")"
# (read -p shows the prompt with its default on a terminal only: the suggestion itself)
sug="$(bash -c 'source lib/cluster.sh; source lib/menu.sh; _menu_export_default' 2>&1)"
[[ "$sug" == /root/pbo-dr-key-pve1.txt ]] && ok "menu: the file suggested is /root/pbo-dr-key-<node>.txt" || bad "menu suggestion: $sug"
m1="$(stat -c %y "$RUN/out/menu.txt")"
out="$(printf '4\n2\n%s\nn\n\n0\n' "$RUN/out/menu.txt" | "$BIN" menu 2>&1)"; rc=$?
[[ $rc == 0 && "$(stat -c %y "$RUN/out/menu.txt")" == "$m1" && "$(grep -c "key export to=$RUN/out/menu.txt" "$RUN/log/audit.log")" == 1 ]] \
    && ok "menu: an existing file, and a no to replacing it: no export run" || bad "menu exists no: rc=$rc $(tail -5 <<<"$out")"
out="$(printf '4\n2\n%s\ny\n\n0\n' "$RUN/out/menu.txt" | "$BIN" menu 2>&1)"; rc=$?
[[ $rc == 0 && "$(grep -c "key export to=$RUN/out/menu.txt" "$RUN/log/audit.log")" == 2 ]] && grep -qx "RESTIC_PASSWORD=$DRKEY" "$RUN/out/menu.txt" \
    && ok "menu: ... and a yes replaces it (--force)" || bad "menu exists yes: rc=$rc $(tail -5 <<<"$out")"
out="$(printf '4\n1\ny\n\n0\n' | "$BIN" menu 2>&1)"; rc=$?
[[ "$out" == *"RESTIC_PASSWORD=$DRKEY"* ]] && ok "menu -> show: the export on screen after a yes" || bad "menu show: $(tail -5 <<<"$out")"


# --- the harness: what key export reads lies in the run directory -------------------------------
# (the checkout's root has no .ssh: nothing real is read even if the guard failed)
cfg "RESTIC_OFFSITE_REPO=sftp:pbo@backup.example:pbo"
out="$(HOME="$ROOT" MOCK_PASSWD_HOME="$ROOT" "$BIN" key export --to "$RUN/out/guard1.txt" 2>"$RUN/err")"; rc=$?
[[ $rc == 99 && ! -e "$RUN/out/guard1.txt" ]] && grep -q "run_dir_guard: the ssh home '$ROOT' (key export looks for ssh's keys and known_hosts there) is outside" "$RUN/err" \
    && ok "harness: an ssh home outside the run directory stops the export (99) before it looks there" || bad "guard home: rc=$rc $(cat "$RUN/err")"
cfg "RESTIC_OFFSITE_REPO=sftp:pbo@backup.example:pbo" "RESTIC_SFTP_COMMAND=\"ssh pbo@backup.example -i $ROOT/no-such-key -s sftp\""
K key export --to "$RUN/out/guard2.txt"
[[ $rc == 99 && ! -e "$RUN/out/guard2.txt" ]] && grep -q "run_dir_guard: the file $ROOT/no-such-key (key export reads it) is outside" "$RUN/err" \
    && ok "harness: a key path outside the run directory stops the export (99) before it is read" || bad "guard key: rc=$rc $(cat "$RUN/err")"
# --- a janitor has no export ---------------------------------------------------------------------
cfg "PBO_ROLE=janitor" "LOCAL_REPO=false" "RESTIC_OFFSITE_REPO=$RUN/offsite-dir"
PBO_JANITOR_ALLOW_ROOT=1 K key export --to "$RUN/out/janitor.txt"
[[ $rc == 64 && ! -e "$RUN/out/janitor.txt" ]] && grep -q "'key export' is not available on a janitor (PBO_ROLE=janitor): its repo is this server's own directory" "$RUN/err" \
    && ok "a janitor: refused (64) with the reason, nothing written" || bad "janitor: rc=$rc $(cat "$RUN/err")"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
