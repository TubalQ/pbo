#!/usr/bin/env bash
export PBO_TESTING=1   # the test hooks count (lib/config_schema.sh CS_TEST_HOOKS)
export PBO_NO_NOTIFY=1   # tests must never reach a real ntfy server
# tests/init_flow.sh: `pbo init` as the whole setup (0.7, lib/init.sh).
#  - the guide (a terminal: the TTY test is replaced by TEST_INIT_TTY=1 in the
#    test copy of pbo, and proven once on a real pty): a first setup in the
#    order of the steps, its stamp for doctor's grace period, the timers
#    through `pbo timers enable` (the restore test off), the export through
#    `pbo key export`, the first backup through `systemctl start --no-block
#    pbo.service`; a rerun with Enter everywhere changes no byte of the
#    config, storage.cfg or vzdump.conf and calls no systemctl that changes
#    state and no pvesm;
#  - the notifications step: the matchers a pbo alert reaches (Proxmox's
#    built-in default-matcher included), none listed when ntfy takes them;
#  - the 0.6 `pbo init` without a terminal (its JSON, 75 during a cache move,
#    78 without a key, the line on stderr), --json never the guide, the lock
#    (a real guide holds it; a second one: 75), `pbo setup` without a
#    terminal or answers (64, nothing written), with flags (the answers path);
#    secrets typed on a real pty are not echoed;
#  - the plan (--plan, --dry-run init and setup): writes nothing (every writer
#    of pbo stops it, TEST_GUARD_NO_WRITE; no state-changing call in the mock
#    log), the integration and an integrated first backup only listed; its
#    JSON keeps the 0.6.1 fields; an answer no question takes is named;
#  - the answers path: a first setup through an answers file (SFTP to a stub)
#    and through flags (a local directory repo), both with the integration
#    (both, register --gui), the timers, the export to a file; without --yes
#    the plan and 64; with --json one object whatever happens; every refusal
#    of the answers file (78, nothing written; a secret value never
#    repeated); INIT_* never in the config, which pbo 0.6.0's config check
#    takes; no secret in the arguments of restic, env or curl, nor in the
#    audit record; a secret file read once; no tier at all refused (78);
#    remote first setups (SFTP pinned, rest-server with a user, s3) against a
#    fake restic that needs their files; on a configured host every answer of
#    the target step applied;
#  - integrated mode: no guest step, pbo.timer in the default set, the first
#    backup as a PVE task (pvesh, stubbed) in the guest's own mode;
#  - the completion stamp: never on a rerun of a host set up before 0.7.
# pbo runs as a copy of the entry point that sources
# tests/fixtures/run_dir_guard.sh: it stops (99) when a path it resolved lies
# outside run-init-flow/, or a writer would write outside it.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
ROOT="$PWD"
pass=0; fail=0
ok()   { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }
skip() { printf '  SKIP %s\n' "$1"; }
command -v jq >/dev/null 2>&1 || { echo "jq not installed, skipping init flow tests"; exit 77; }

printf 'pbo: init flow tests\n'
RUN="$ROOT/run-init-flow"; rm -rf "$RUN"
mkdir -p "$RUN"/{bin,tree,etc,w,pve,home/.ssh,keys,ans,exp,units,sysd,plugin,none,lxc,qemu,tmp,rec,mnt,fs/big,old/lib}
chmod 0700 "$RUN/ans" "$RUN/exp" "$RUN/etc" "$RUN/home" "$RUN/home/.ssh"
W="$RUN/w"
real_ssh="$(command -v ssh 2>/dev/null)"; real_getent="$(command -v getent 2>/dev/null)"
for m in systemctl systemd-run pvesh pvesm pct qm vzdump dpkg-query pveum ssh getent; do install -m 0755 "tests/mocks/$m" "$RUN/bin/"; done
# findmnt: the mount table of the test (the cache step lists the filesystems)
printf '%s\n' '#!/usr/bin/env bash' '[ -n "${MOCK_LOG:-}" ] && echo "findmnt $*" >> "$MOCK_LOG"' \
    'types="" cols=""; while [ $# -gt 0 ]; do case "$1" in -t) types="$2"; shift 2 ;; -o) cols="$2"; shift 2 ;; *) shift ;; esac; done' \
    'awk -v t=",$types," -v c="$cols" '"'"'(t == ",," || index(t, "," $2 ",")) { if (c == "TARGET") print $1; else print }'"'"' "${MOCK_FINDMNT:-/dev/null}"' > "$RUN/bin/findmnt"
printf '%s\n' "/ ext4 100000000000 50000000000 rw,relatime /dev/sda1" "$RUN/fs/big xfs 4000000000000 3000000000000 rw,relatime /dev/sdb1" > "$RUN/mounts"
# ssh-keyscan: one host key; sftp: the login works (MOCK_SFTP_RC); curl: no network
printf '%s\n' '#!/usr/bin/env bash' 'p=22; while [ $# -gt 1 ]; do case "$1" in -p) p="$2"; shift 2 ;; *) shift ;; esac; done' \
    'h="$1"; [ "$p" = 22 ] || h="[$1]:$p"' \
    'echo "$h ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOkMPvH2qbRSg0iTs8SnP+zxek/d782eT11yYblwtzqQ"' > "$RUN/bin/ssh-keyscan"
printf '%s\n' '#!/usr/bin/env bash' '[ -n "${MOCK_LOG:-}" ] && echo "sftp $*" >> "$MOCK_LOG"' 'cat >/dev/null; exit "${MOCK_SFTP_RC:-0}"' > "$RUN/bin/sftp"
printf '%s\n' '#!/usr/bin/env bash' '[ -n "${MOCK_LOG:-}" ] && echo "curl $*" >> "$MOCK_LOG"' 'cat >/dev/null 2>&1; exit 7' > "$RUN/bin/curl"
# the fake restic: a repo is a directory below FAKE_RESTIC_DIR named after the
# repo string, made by init with the key it was given; `cat config` exits 10
# without one, 12 with another key (restic >= 0.17); snapshots: none
cat > "$RUN/bin/restic-fake" <<'EOF'
#!/usr/bin/env bash
for a; do case "$a" in version) echo "restic 0.18.0 compiled with go1.24 on linux/amd64"; exit 0 ;; --help) exit 0 ;; esac; done
repo=''; for ((i = 1; i < $#; i++)); do [[ "${!i}" == -r ]] && { j=$((i + 1)); repo="${!j}"; }; done
d="${FAKE_RESTIC_DIR:?}/$(printf '%s' "$repo" | tr -c 'A-Za-z0-9._-' '_')"
pf=''; for ((i = 1; i < $#; i++)); do [[ "${!i}" == --password-file ]] && { j=$((i + 1)); pf="${!j}"; }; done
key="$(cat -- "${pf:-${RESTIC_PASSWORD_FILE:-/dev/null}}" 2>/dev/null)"
case " $* " in
    *" init "*) [[ ! -e "$d/config" ]] || { echo "Fatal: config file already exists" >&2; exit 1; }
               mkdir -p "$d" && printf '%s' "$key" > "$d/key" && : > "$d/config"; exit ;;
    *" cat config "*) [[ -e "$d/config" ]] || { echo "Fatal: repository does not exist: unable to open config file" >&2; exit 10; }
               [[ "$key" == "$(cat "$d/key")" ]] || { echo "Fatal: wrong password or no key found" >&2; exit 12; }
               echo '{"version":2}' ;;
    *" snapshots "*|*" forget "*) echo "[]" ;;
    *" stats "*) echo '{"total_size":0,"total_file_count":0}' ;;
esac
exit 0
EOF
# the argv recorder: restic (RESTIC_BIN) and env log their arguments to
# MOCK_LOG, as the mocks of curl, ssh, sftp, systemctl, pvesm and pvesh do
real_env="$(command -v env)"
printf '%s\n' '#!/usr/bin/env bash' 'printf "restic %s\n" "$*" >> "$MOCK_LOG"' "exec '$RUN/bin/restic-fake' \"\$@\"" > "$RUN/bin/restic-rec"
printf '%s\n' '#!/bin/sh' '[ -n "${MOCK_LOG:-}" ] && printf "env %s\n" "$*" >> "$MOCK_LOG"' "exec '$real_env' \"\$@\"" > "$RUN/bin/env"
# the strict fake: it needs what the real restic needs to reach a target,
# then is the fake above. sftp: ssh as the sftp.command restic gets would run
# it: the -i key exists; the host's key is in its UserKnownHostsFile (without
# one ~/.ssh/known_hosts), else StrictHostKeyChecking=yes (and ask, ssh's
# default, without a terminal) fails host key verification, and accept-new
# records it there. rest with RESTIC_REST_USERNAME: RESTIC_REST_PASSWORD is
# FAKE_REST_PW (else 401). s3: AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY set.
cat > "$RUN/bin/restic-strict" <<'EOF'
#!/usr/bin/env bash
printf 'restic %s\n' "$*" >> "$MOCK_LOG"
for a; do case "$a" in version|--help) exec "${0%/*}/restic-fake" "$@" ;; esac; done
repo='' cmd=''; args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
    case "${args[i]}" in
        -r) repo="${args[i+1]}" ;;
        -o) [[ "${args[i+1]}" == sftp.command=* ]] && cmd="${args[i+1]#sftp.command=}" ;;
    esac
done
fail() { echo "Fatal: unable to open repository at $repo: $1" >&2; exit 1; }
case "$repo" in
    sftp:*)
        host="${repo#sftp:}"; host="${host#*@}"; host="${host%%:*}"
        kh="$HOME/.ssh/known_hosts" strict=ask key='' port=22
        read -r -a w <<<"$cmd"
        for ((i = 0; i < ${#w[@]}; i++)); do
            case "${w[i]}" in
                -o) case "${w[i+1]}" in UserKnownHostsFile=*) kh="${w[i+1]#*=}" ;; StrictHostKeyChecking=*) strict="${w[i+1]#*=}" ;; esac ;;
                -i) key="${w[i+1]}" ;;
                -p) port="${w[i+1]}" ;;
            esac
        done
        hk="$host"; [[ "$port" == 22 ]] || hk="[$host]:$port"
        [[ -z "$key" || -f "$key" ]] || fail "ssh: Warning: Identity file $key not accessible: No such file or directory; Permission denied (publickey)"
        if ! grep -qF -- "$hk " "$kh" 2>/dev/null; then
            if [[ "$strict" == accept-new ]]; then
                mkdir -p "${kh%/*}" && printf '%s ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOkMPvH2qbRSg0iTs8SnP+zxek/d782eT11yYblwtzqQ\n' "$hk" >> "$kh"
            else
                fail "ssh: Host key verification failed."
            fi
        fi ;;
    rest:*)
        [[ -z "${RESTIC_REST_USERNAME:-}" || "${RESTIC_REST_PASSWORD:-}" == "${FAKE_REST_PW:-}" ]] || fail "unexpected HTTP response (401): 401 Unauthorized" ;;
    s3:*)
        [[ -n "${AWS_ACCESS_KEY_ID:-}" && -n "${AWS_SECRET_ACCESS_KEY:-}" ]] || fail "s3.getCredentials: no credentials found" ;;
esac
exec "${0%/*}/restic-fake" "$@"
EOF
chmod 755 "$RUN"/bin/*
printf 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOkMPvH2qbRSg0iTs8SnP+zxek/d782eT11yYblwtzqQ pbo@test\n' > "$RUN/keys/id_ed25519.pub"
printf 'not a real key\n' > "$RUN/keys/id_ed25519"; chmod 600 "$RUN/keys/id_ed25519"
printf '{"nodename":"pve1","version":3,"cluster":{"name":"lab","version":1,"nodes":1,"quorate":1},"nodelist":{"pve1":{"id":1,"online":1,"ip":"192.0.2.11"}}}\n' > "$RUN/pve/.members"
printf '[{"vmid":101,"name":"web","type":"lxc","node":"pve1","status":"running","maxdisk":1000000000}]\n' > "$RUN/resources.json"
printf 'arch: amd64\nhostname: web\nunprivileged: 1\nrootfs: local:subvol-101-disk-0,size=1G\n' > "$RUN/lxc/101.conf"
printf '# stand-in for PboPlugin.pm\n' > "$RUN/plugin/PboPlugin.pm"
printf '# the ssh config of the test\n' > "$RUN/ssh_config"
{ sed '$d' pbo; printf '%s\n' 'source "$SELF_DIR/../../tests/fixtures/run_dir_guard.sh"'; tail -n 1 pbo; } > "$RUN/tree/pbo"
chmod 755 "$RUN/tree/pbo"; ln -s "$ROOT/lib" "$RUN/tree/lib"; ln -s "$ROOT/templates" "$RUN/tree/templates"
BIN="$RUN/tree/pbo"
export PATH="$RUN/bin:$PATH" HOME="$RUN/home" TMPDIR="$RUN/tmp" MOCK_LOG="$RUN/calls" TEST_RUN="$RUN" \
    TEST_GUARD_KEYS="PBO_KNOWN_HOSTS RESTIC_REST_PASSWORD_FILE PBO_PVE_PLUGIN_PATH METRICS_FILE AUDIT_JSON TR_HISTORY" \
    MOCK_SYSTEMCTL_DIR="$RUN/sysd" MOCK_SYSTEMCTL_ENABLED="" MOCK_STORAGE_CFG="$RUN/pve/storage.cfg" MOCK_PVESH_JSON="$RUN/resources.json" \
    MOCK_CONF_DIR="$RUN/lxc" MOCK_QM_CONF_DIR="$RUN/qemu" MOCK_FINDMNT="$RUN/mounts" FAKE_RESTIC_DIR="$W/frepos" \
    PBO_PVE_PLUGIN_CHECK=true PBO_INTEGRATE_ALLOW_NONROOT=1 PBO_PVE_TEMPLATE_DIR="$RUN/none/templates" \
    MOCK_REAL_SSH="$real_ssh" MOCK_REAL_GETENT="$real_getent" MOCK_SSH_CONFIG="$RUN/ssh_config" MOCK_PASSWD_HOME="$RUN/home" \
    PBO_CONFIG="$RUN/etc/config"
: > "$MOCK_LOG"

# cfg <extra lines...>: the config, every path in the run directory
# (CFG_PLUGIN: where the storage plugin is, default a file that exists)
cfg() {
    printf '%s\n' "CACHE_DIR=$W/cache" "LOG_DIR=$W/log" "STATE_DIR=$W/state" "LOCK_DIR=$W/lock" \
        "RESTIC_PASSWORD_FILE=$W/pass" "RESTIC_CACHE_DIR=$W/rcache" "RESTIC_BIN=$RUN/bin/restic-rec" \
        "RESTIC_ENV_FILE=$W/restic.env" "NTFY_CREDS_FILE=$RUN/none/ntfy.env" "NOTIFY_PVE=false" \
        "PBO_PVE_LXC_DIR=$RUN/lxc" "PBO_PVE_QEMU_DIR=$RUN/qemu" "PBO_PVE_CFS_DIR=$RUN/pve" \
        "PVE_STORAGE_CFG=$RUN/pve/storage.cfg" "PBO_PVE_STORAGE_CFG=$RUN/pve/storage.cfg" "VZDUMP_CONF=$RUN/vzdump.conf" \
        "VZDUMP_LOCK=$RUN/vzdump.lock" "PBO_CATALOG=$W/state/catalog/index.json" "PVE_CATALOG_MOUNT_DIR=$RUN/mnt/restic" \
        "PBO_PERMS_PARENTS_TOP=$RUN" "PBO_PERMS_CONFIG_DIR=$RUN/etc" "PBO_SYSTEMD_DIR=$RUN/units" \
        "PBO_KNOWN_HOSTS=$W/known_hosts" "PBO_PVE_PLUGIN_PATH=${CFG_PLUGIN:-$RUN/plugin/PboPlugin.pm}" "METRICS_FILE=$W/state/pbo.prom" \
        "AUDIT_JSON=$W/log/audit.jsonl" "TR_HISTORY=$W/state/restore-tests.jsonl" "$@" > "$RUN/etc/config"
    chmod 600 "$RUN/etc/config"
}
# fresh: a host without a setup (no key, no repo, no stamp, no timer), the
# PVE files as Proxmox ships them
fresh() {
    rm -rf "$W" "$RUN/units" "$RUN/exp"/*; mkdir -p "$W" "$RUN/units"; rm -f "$RUN"/sysd/*
    printf 'dir: local\n\tpath /var/lib/vz\n\tcontent iso,vztmpl,backup\n' > "$RUN/pve/storage.cfg"
    printf '# vzdump default settings\n\n#tmpdir: DIR\nmode: snapshot\n' > "$RUN/vzdump.conf"
    : > "$MOCK_LOG"
}
# G <answer>...: the guide (TEST_INIT_TTY=1) with these answers, one per line,
# then the end of the input; output in $out, exit status in $rc
G() { out="$(printf '%s\n' "$@" | TEST_INIT_TTY=1 "$BIN" init 2>&1)"; rc=$?; }
# GE: the guide with Enter at every question (a rerun)
GE() { out="$(yes '' | head -n 300 | TEST_INIT_TTY=1 "$BIN" init 2>&1)"; rc=$?; }
# P <args...>: pbo without a terminal (stdin closed)
P() { out="$("$BIN" "$@" </dev/null 2>&1)"; rc=$?; }
noguard() { [[ "$out" != *run_dir_guard* ]]; }
sums() { sha256sum "$RUN/etc/config" "$RUN/pve/storage.cfg" "$RUN/vzdump.conf" 2>/dev/null; }
rdc() { env -i bash -c 'source "$1" >/dev/null 2>&1; printf %s "${!2-}"' _ "${2:-$RUN/etc/config}" "$1"; }   # KEY as bash reads the config
# state-changing calls in the mock log: systemctl verbs that change a unit,
# any pvesm (the mock logs reads too: none is expected where this is asked),
# a pvesh that creates, sets or deletes (a vzdump task)
changing() { grep -E '^systemctl (enable|disable|start|stop|restart|reload|daemon-reload|clean|mask|unmask)|^pvesm |^pvesh (create|set|delete)' "$MOCK_LOG"; }
# onejson TEXT RC: TEXT is exactly one JSON object whose ok and exit match RC
onejson() { [[ "$(jq -s 'length' <<<"$1" 2>/dev/null)" == 1 ]] && jq -e --argjson rc "$2" '.ok == ($rc == 0) and .exit == $rc' >/dev/null 2>&1 <<<"$1"; }
# the pty helper: runs ARGV on a new terminal and prints what the terminal
# showed; once PTY_WAIT appears it types PTY_SEND (default ^D, the end of the
# input). Exits with the program's status.
cat > "$RUN/init-pty-helper.py" <<'EOF'
import os, pty, select, sys, time
pid, fd = pty.fork()
if pid == 0:
    os.execv(sys.argv[1], sys.argv[1:])
send = os.environ.get("PTY_SEND", "\x04").encode()
out, sent, end = b"", False, time.time() + 90
while time.time() < end:
    r, _, _ = select.select([fd], [], [], 0.2)
    if fd in r:
        try:
            data = os.read(fd, 4096)
        except OSError:
            break
        if not data:
            break
        out += data
        if not sent and os.environ["PTY_WAIT"].encode() in out:
            time.sleep(0.2)
            os.write(fd, send)
            sent = True
_, st = os.waitpid(pid, 0)
sys.stdout.write(out.decode("utf-8", "replace"))
sys.exit(os.WEXITSTATUS(st) if os.WIFEXITED(st) else 128 + os.WTERMSIG(st))
EOF


# --- the guide: a first setup ---------------------------------------------------------------
# standalone (the storage plugin is not installed): a directory as the offsite
# target, a new DR key, the cache kept, guest 101, the default timers, the
# export to a file, the first backup
fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg
#   type 3, its path, generate, local cache repo, CACHE_DIR, auto? n, the
#   list, advanced, schedule, timers, test restore, host backup, export (2), its file, first backup
G 3 "$W/offsite" "" "" "" n 101 "" "" "" "" "" "" "$RUN/exp/dr.txt" ""
printf '%s\n' "$out" > "$RUN/first.out"
noguard && [[ "$out" == *"=== PBO · Proxmox Backup Offsite: pbo init ==="* && "$out" == *"first setup."* ]] \
    && ok "guide: a first setup runs on a terminal (the guard never stopped it)" || bad "guide first: rc=$rc $(tail -20 <<<"$out")"
o_pre="${out%%— Offsite target —*}" o_tgt="${out#*— Offsite target —}"
order=''; for h in 'Preflight (read only)' 'Offsite target' 'DR key (repo password)' 'Cache' 'Repos' 'Guests' \
    'Backup mode, retention, notifications' 'Proxmox integration' 'Notifications (read only)' 'Schedule' 'Timers' 'Export the DR key' 'First backup' \
    'Health check (pbo doctor --fix)' 'Summary'; do order+="$(grep -n -- "— $h —" <<<"$out" | head -1 | cut -d: -f1) "; done
[[ "$(tr ' ' '\n' <<<"$order" | grep -c .)" == 15 && "$(tr ' ' '\n' <<<"$order" | grep . | sort -n | paste -sd' ')" == "${order% }" ]] \
    && ok "guide: the steps in the plan's order (preflight, target, DR key, cache, repos, guests, advanced, integration, notifications, schedule and timers, export, first backup, check, summary)" \
    || bad "guide order: $order"
[[ "$(rdc RESTIC_OFFSITE_REPO)" == "$W/offsite" && "$(rdc BACKUP_ORDER)" == 101 && -s "$W/pass" && "$(stat -c %a "$W/pass")" == 600 ]] \
    && [[ -e "$W/frepos/$(printf '%s' "$W/offsite" | tr -c 'A-Za-z0-9._-' '_')/config" && -e "$W/frepos/$(printf '%s' "$W/cache/repo" | tr -c 'A-Za-z0-9._-' '_')/config" ]] \
    && ok "guide: the target, a new DR key (0600), the repos and the guest set are written" || bad "guide writes: $(cat "$RUN/etc/config" | grep -v PBO_) $(ls "$W/frepos" 2>&1)"
grep -qx 'systemctl enable --now pbo.timer' "$MOCK_LOG" && grep -qx 'systemctl enable --now pbo-prune.timer' "$MOCK_LOG" && grep -qx 'systemctl enable --now pbo-verify.timer' "$MOCK_LOG" \
    && ! grep -q 'pbo-test-restore' <(changing) && [[ "$out" == *"pbo timers enable"* || "$out" == *"enabled and started"* ]] \
    && ok "guide timers: the default set enabled through pbo timers enable (yes by default on a first setup), the restore test not (no by default)" \
    || bad "guide timers: $(changing)"
! grep -q 'pbo-host-backup' <(changing) && grep -Eq '^ +pbo-host-backup\.timer +off$' <<<"$out" \
    && ok "guide timers: a first setup asks for pbo-host-backup.timer, no by default (strictly opt-in), and leaves it off" || bad "guide host-backup timer: $(changing)"
grep -qx 'systemctl start --no-block pbo.service' "$MOCK_LOG" && [[ "$out" == *"journalctl -fu pbo.service"* ]] \
    && ok "guide first backup: systemctl start --no-block pbo.service (the timer's path), and how to follow it" || bad "guide first backup: $(grep 'pbo.service' "$MOCK_LOG")"
[[ -s "$RUN/exp/dr.txt" && "$(stat -c %a "$RUN/exp/dr.txt")" == 600 ]] && grep -q "^RESTIC_PASSWORD=$(cat "$W/pass")\$" "$RUN/exp/dr.txt" \
    && grep -q 'audit: key export' "$W/log/pbo.log" \
    && ok "guide export: pbo key export wrote the DR export to the file given (0600, audited)" || bad "guide export: $(ls -l "$RUN/exp" 2>&1)"
[[ -f "$W/state/init_completed_at" && ! -e "$W/state/init_pending" ]] && grep -q 'guest 101 not backed up yet' <<<"$out" \
    && ok "guide check: the setup stamp is written before doctor (the marker of the first setup removed), whose grace period makes guest 101 without a snapshot a WARN" \
    || bad "guide stamp: $(ls "$W/state") $(grep -i 'guest 101' <<<"$out")"
[[ $rc == 0 && "$out" == *"Setup complete."* && "$out" == *"— Summary —"* && "$out" == *"target:   $W/offsite"* \
   && "$out" == *"DR key:   $W/pass, exported to $RUN/exp/dr.txt"* && "$out" == *"pbo.timer                on, next run"* && "$out" == *"pbo-test-restore.timer   off"* \
   && "$out" == *"pbo restore <vmid> <timestamp> --to <new vmid>"* ]] \
    && ok "guide: a summary (target, cache, key, guests, mode, each timer with its next run, the restore commands) and 'Setup complete' (exit 0)" \
    || bad "guide end: rc=$rc $(sed -n '/— Summary —/,$p' <<<"$out")"
! grep -q '^INIT_' "$RUN/etc/config" && ok "guide: no INIT_* key in the config" || bad "INIT in config: $(grep INIT_ "$RUN/etc/config")"
grep -q '^getent passwd' "$MOCK_LOG"; true

# a doctor run of its own sees the grace period (WARN, not FAIL)
P doctor
[[ $rc == 0 && "$out" == *"WARN"*"guest 101 not backed up yet"* && "$out" != *"FAIL  guest 101"* ]] \
    && ok "doctor after the guide: guest 101 without a snapshot is a WARN until the first scheduled run (the stamp the guide wrote)" || bad "doctor grace: rc=$rc $out"

# --- the guide: a rerun, Enter everywhere ------------------------------------------------------
s0="$(sums)"; st0="$(stat -c %Y "$W/state/init_completed_at")"; : > "$MOCK_LOG"
GE
[[ "$(sums)" == "$s0" && -z "$(changing)" && "$out" == *"rerun: nothing changes unless you say so"* && "$out" == *"Keeping the offsite repo"* \
   && "$out" == *"Keeping the existing DR key"* && "$out" == *"Enabled: pbo.timer pbo-prune.timer pbo-verify.timer (left as they are)"* ]] && noguard \
   && [[ "$(stat -c %Y "$W/state/init_completed_at")" == "$st0" && ! -e "$RUN/sysd/pbo-test-restore.timer.enabled" ]] \
    && ok "guide rerun, Enter everywhere: the config, storage.cfg and vzdump.conf byte for byte as they were, no systemctl that changes state, no pvesm, the stamp kept" \
    || bad "guide rerun: rc=$rc $(diff <(printf '%s\n' "$s0") <(sums)) $(changing) $(tail -30 <<<"$out")"
[[ "$out" == *"Skipped (pbo key export --to FILE exports it)"* && "$out" == *"Not now: pbo.timer runs it"* ]] \
    && ok "guide rerun: the export is 'already done' and the first backup 'no' by default" || bad "guide rerun defaults: $(sed -n '/— Export/,/— Health/p' <<<"$out")"

# --- the notifications step (read only): this node's matchers -----------------------------------
# notifications.cfg in the run directory's pmxcfs: two targets, matchers that
# do and do not reach a pbo notification of pve1 (type=pbo, hostname=pve1)
printf '%s\n' 'sendmail: mail-to-root' '	comment the default target' '' 'gotify: alerts' '	server https://gotify.example' '' \
    'matcher: default-matcher' '	mode all' '	target mail-to-root' '' \
    'matcher: only-vzdump' '	match-field exact:type=vzdump' '	target alerts' '' \
    'matcher: pbo-errors' '	match-field exact:type=pbo' '	match-severity error' '	target alerts' '' \
    'matcher: other-node' '	match-field exact:hostname=pve2' '	target alerts' '' \
    'matcher: not-pbo' '	match-field exact:type=pbo' '	invert-match true' '	target alerts' '' \
    'matcher: switched-off' '	disable 1' '	target alerts' > "$RUN/pve/notifications.cfg"
cp "$RUN/pve/notifications.cfg" "$RUN/notifications.before"
CFG_PLUGIN="$RUN/plugin/none.pm" cfg "RESTIC_OFFSITE_REPO=$W/offsite" "BACKUP_ORDER=101" "NOTIFY_PVE=true"
s0="$(sums)"
# PBO_PERL_BIN: the Proxmox notification module "loads" (pbo's check of it)
out="$(yes '' | head -n 300 | PBO_PERL_BIN=true TEST_INIT_TTY=1 "$BIN" init 2>&1)"; rc=$?
nt="$(sed -n '/— Notifications (read only) —/,/— Schedule —/p' <<<"$out")"
[[ "$nt" == *"WARN  Proxmox notification templates missing"* && "$nt" == *"default-matcher: warning/error -> mail-to-root (sendmail)"* \
   && "$nt" == *"pbo-errors: error -> alerts (gotify)"* && "$nt" != *only-vzdump* && "$nt" != *other-node* && "$nt" != *not-pbo:* && "$nt" != *switched-off* \
   && "$nt" == *"This is this node only"* ]] && cmp -s "$RUN/pve/notifications.cfg" "$RUN/notifications.before" && [[ "$(sums)" == "$s0" ]] \
    && ok "notifications (read only): the template check, and which matchers of this node's notifications.cfg a pbo warning or error reaches (exact field, severity, hostname, invert, disable) with their targets; the file never written" \
    || bad "notifications: rc=$rc $nt"
# Proxmox's built-in default-matcher (every notification to mail-to-root)
# applies unless the file names it: a file with other matchers only, and no
# file at all; `disable 1` on it in the file switches it off
printf '%s\n' 'gotify: alerts' '	server https://gotify.example' '' 'matcher: only-vzdump' '	match-field exact:type=vzdump' '	target alerts' > "$RUN/pve/notifications.cfg"
out="$(yes '' | head -n 300 | PBO_PERL_BIN=true TEST_INIT_TTY=1 "$BIN" init 2>&1)"; rc=$?
nt="$(sed -n '/— Notifications (read only) —/,/— Schedule —/p' <<<"$out")"
r1=''; [[ "$nt" == *"default-matcher (built-in): warning/error -> mail-to-root (sendmail)"* && "$nt" != *"none:"* && "$nt" != *only-vzdump:* ]] || r1="file without it: $nt; "
printf '%s\n' 'matcher: default-matcher' '	mode all' '	target mail-to-root' '	disable 1' '' 'matcher: only-vzdump' '	match-field exact:type=vzdump' '	target alerts' > "$RUN/pve/notifications.cfg"
out="$(yes '' | head -n 300 | PBO_PERL_BIN=true TEST_INIT_TTY=1 "$BIN" init 2>&1)"; rc=$?
nt="$(sed -n '/— Notifications (read only) —/,/— Schedule —/p' <<<"$out")"
[[ "$nt" == *"none: no matcher reaches a pbo warning or error from this node"* && "$nt" != *"default-matcher"*"->"* ]] || r1+="switched off: $nt; "
rm -f "$RUN/pve/notifications.cfg"
out="$(yes '' | head -n 300 | PBO_PERL_BIN=true TEST_INIT_TTY=1 "$BIN" init 2>&1)"; rc=$?
nt="$(sed -n '/— Notifications (read only) —/,/— Schedule —/p' <<<"$out")"
[[ "$nt" == *"No $RUN/pve/notifications.cfg yet: Proxmox's built-in default-matcher sends pbo's warnings and errors to mail-to-root"* \
   && "$nt" == *"default-matcher (built-in): warning/error -> mail-to-root (sendmail)"* && "$nt" != *"none:"* && ! -e "$RUN/pve/notifications.cfg" ]] || r1+="no file: $nt; "
[[ -z "$r1" ]] && ok "notifications: Proxmox's built-in default-matcher to mail-to-root counts where the file does not name it (no file at all, too); 'none' only once the file switches it off" \
    || bad "notifications built-in: $r1"
# NOTIFY_PVE=auto with ntfy set up: pbo sends through ntfy alone (the rule of
# the sending path), so no matcher is said to reach pbo's alerts, in the guide
# nor in the plan
CFG_PLUGIN="$RUN/plugin/none.pm" cfg "RESTIC_OFFSITE_REPO=$W/offsite" "BACKUP_ORDER=101" "NOTIFY_PVE=auto" "NTFY_URL=https://ntfy.example" "NTFY_TOPIC=pbo-alerts-topic"
out="$(yes '' | head -n 300 | PBO_PERL_BIN=true TEST_INIT_TTY=1 "$BIN" init 2>&1)"; rc=$?
nt="$(sed -n '/— Notifications (read only) —/,/— Schedule —/p' <<<"$out")"
out2="$(PBO_PERL_BIN=true TEST_GUARD_NO_WRITE=1 "$BIN" init --plan </dev/null 2>&1)"
[[ "$nt" == *"pbo sends its alerts through ntfy, not Proxmox notifications"* && "$nt" != *"Matchers in"* && "$nt" != *"default-matcher"* ]] \
   && grep -q '^  notifications  keep     read only: pbo sends its alerts through ntfy' <<<"$out2" && [[ "$out2" != *"reach the matcher"* ]] \
    && ok "notifications: NOTIFY_PVE=auto with ntfy set up: pbo's alerts go through ntfy, no matcher listed as reaching them (the guide and the plan row)" \
    || bad "notifications ntfy: $nt / $(grep -A1 '^  notifications' <<<"$out2")"

# --- the TTY test itself, on a real pty -------------------------------------------------------
if command -v python3 >/dev/null 2>&1; then
    fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg
    out="$(PTY_WAIT="Type of target" timeout 120 python3 -I "$RUN/init-pty-helper.py" "$BIN" init 2>&1)"; rc=$?
    out2="$("$BIN" init </dev/null 2>&1)"; rc2=$?
    [[ $rc == 64 && "$out" == *"=== PBO · Proxmox Backup Offsite: pbo init ==="* && "$out" == *"Type of target [1]:"* && "$out" == *"The input ended at the question"* ]] \
       && [[ "$out2" != *"=== PBO"* && "$out2" == *"not set up yet:"* ]] \
        && ok "TTY test: on a real terminal pbo init is the guide (the end of the input stops it, 64); the same command without one sets up the repos alone" \
        || bad "pty: rc=$rc $(tail -c 600 <<<"$out") / rc2=$rc2 $out2"
    # --dr-key-stdin on a terminal reads the key without echo: the terminal
    # would show what is typed otherwise (a pipe never echoes, so only a pty
    # can tell)
    fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg
    DRT='Echo-DRKEY-tty-5d4c3b2a'
    out="$(PTY_WAIT='The DR key (the repo password; not shown): ' PTY_SEND="$DRT"$'\n' timeout 150 python3 -I "$RUN/init-pty-helper.py" \
        "$BIN" init --dr-key-stdin --set INIT_TARGET_TYPE=dir --set "RESTIC_OFFSITE_REPO=$W/offsite" --set INIT_EXPORT=done --set INIT_FIRST_BACKUP=n --yes 2>&1)"; rc=$?
    [[ "$out" == *"The DR key (the repo password; not shown): "* && "$out" != *"$DRT"* && "$(cat "$W/pass" 2>/dev/null)" == "$DRT" && "$(stat -c %a "$W/pass" 2>/dev/null)" == 600 ]] && noguard \
        && ok "--dr-key-stdin on a real terminal: the key typed is never echoed (the terminal shows nothing of it) and lands in the 0600 key file" \
        || bad "dr-key-stdin pty: rc=$rc $(cat "$W/pass" 2>&1) $(head -c 800 <<<"$out")"
elif command -v script >/dev/null 2>&1; then
    fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg
    out="$(printf '' | timeout 120 script -qec "$BIN init" /dev/null 2>&1)"; rc=$?
    [[ "$out" == *"=== PBO · Proxmox Backup Offsite: pbo init ==="* ]] && ok "TTY test (script): on a real terminal pbo init is the guide" || bad "script pty: rc=$rc $out"
else
    skip "the TTY test on a real pty (neither python3 nor script here)"
fi

# --- without a terminal: the 0.6 pbo init ------------------------------------------------------
fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg "RESTIC_OFFSITE_REPO=$W/offsite"
printf 'k-0.6\n' > "$W/pass"; chmod 600 "$W/pass"
out="$("$BIN" --json init </dev/null 2>"$RUN/err")"; rc=$?
[[ $rc == 0 && "$(jq -c 'keys' <<<"$out")" == '["command","dry_run","engine","ok","schema","status"]' && "$(jq -c '{status,ok,engine}' <<<"$out")" == '{"status":"ok","ok":true,"engine":"restic"}' ]] \
   && [[ "$(grep -c 'not set up yet: the timers' "$RUN/err")" == 1 && "$(cat "$RUN/err")" != *"=== PBO"* ]] \
    && ok "pbo --json init without a terminal: exactly the 0.6 object (status, ok, engine), the steps not set up yet named once on stderr" \
    || bad "0.6 json: rc=$rc $out $(cat "$RUN/err")"
out="$(TEST_INIT_TTY=1 "$BIN" --json init </dev/null 2>"$RUN/err")"; rc=$?
[[ $rc == 0 && "$(jq -c '{status,ok,engine}' <<<"$out")" == '{"status":"ok","ok":true,"engine":"restic"}' && "$(cat "$RUN/err")" != *"=== PBO"* ]] \
    && ok "--json init on a terminal never runs the guide: the 0.6 object" || bad "json tty: rc=$rc $out $(head -5 "$RUN/err")"
P init --repos-only
[[ $rc == 0 && "$out" == *"repo(s) initialized/ready"* && "$out" != *"not set up yet"* ]] && ok "init --repos-only: the repos alone, as in 0.6" || bad "repos-only: rc=$rc $out"
printf '{"version":1,"state":"copying","old":"%s","new":"%s"}\n' "$W/cache" "$W/cache2" > "$W/state/cache-move.json"
P init; r1=$rc; P --json init; r2=$rc; j2="$out"
rm -f "$W/state/cache-move.json"
[[ $r1 == 75 && $r2 == 75 ]] && ok "init without a terminal during a cache move: 75, as in 0.6" || bad "0.6 75: $r1 $r2 $j2"
mv "$W/pass" "$W/pass.away"
out="$("$BIN" --json init </dev/null 2>/dev/null)"; rc=$?
mv "$W/pass.away" "$W/pass"
[[ $rc == 78 && "$(jq -r '.status, .exit' <<<"$out" | paste -sd' ')" == "error 78" ]] && ok "init without a readable DR key: 78 and the JSON error, as in 0.6" || bad "0.6 78: rc=$rc $out"

# --- the lock: one guided init at a time -------------------------------------------------------
# the holder is a real guide, waiting at its first question on a FIFO that
# never ends (this shell keeps it open for writing): it holds the lock for its
# whole run and records itself in init.lock; a second guide exits 75 and names
# it. Neither a plan nor the 0.6 init of the repos alone waits for it.
rm -f "$RUN/fifo"; mkfifo "$RUN/fifo"; exec 8<>"$RUN/fifo"
TEST_INIT_TTY=1 "$BIN" init <"$RUN/fifo" >"$RUN/g1.out" 2>&1 &
g1=$!
for _ in $(seq 100); do grep -q "^pid $g1, " "$W/lock/init.lock" 2>/dev/null && break; sleep 0.1; done
s0="$(sums)"
G ""
r1=''
grep -Eq "^pid $g1, user [^,]+, started [0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]{8}\$" "$W/lock/init.lock" || r1+="the lock file: $(cat "$W/lock/init.lock" 2>&1); "
[[ $rc == 75 && "$out" == *"another pbo init is running (pid $g1, user "*", started 20"* && "$(sums)" == "$s0" ]] || r1+="second guide: rc=$rc $out; "
P init --repos-only; [[ $rc == 0 ]] || r1+="repos-only blocked: rc=$rc $out; "
P init --plan; [[ $rc == 0 && "$out" == *"pbo init: the plan"* ]] || r1+="plan blocked: rc=$rc $(head -c 300 <<<"$out"); "
kill "$g1" 2>/dev/null; wait "$g1" 2>/dev/null; exec 8>&-; rm -f "$RUN/fifo"
[[ -z "$r1" ]] && ok "lock: a guide holds init.lock for its whole run and records itself (pid, user, start); a second guide exits 75 naming it, nothing changed; a plan and init --repos-only are not blocked" \
    || bad "lock: $r1 $(tail -5 "$RUN/g1.out")"

# --- pbo setup without a terminal and without answers -------------------------------------------
fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg
s0="$(sums)"
out="$(printf '%s\n' "" 1 backup.example 2222 pbo | TEST_GUARD_NO_WRITE=1 "$BIN" setup 2>&1)"; rc=$?
[[ $rc == 64 && "$out" == *"no longer reads answers from stdin"* && "$out" == *"pbo init --answers FILE --yes"* && "$out" == *"KEY=value"* ]] && noguard \
   && [[ "$(sums)" == "$s0" && -z "$(find "$W" -mindepth 1 -print -quit)" ]] \
    && ok "pbo setup with answers piped one per line: refused (64) with the way to an answers file, nothing read, mapped or written" || bad "setup refused: rc=$rc $out"
out="$(TEST_INIT_TTY=1 "$BIN" setup --plan </dev/null 2>&1)"; rc=$?
[[ $rc == 0 && "$out" == *"pbo init: the plan"* ]] && ok "pbo setup takes init's flags (an alias): --plan" || bad "setup alias: rc=$rc $out"
# the refusal is for stdin answers only: `pbo setup` with flags and without a
# terminal is the answers path (its plan, 64 without --yes), never refused
out="$(TEST_GUARD_NO_WRITE=1 "$BIN" setup --set INIT_TARGET_TYPE=dir --set "RESTIC_OFFSITE_REPO=$W/offsite" </dev/null 2>&1)"; rc=$?
[[ $rc == 64 && "$out" == *"pbo init: the plan"* && "$out" == *"needs --yes"* && "$out" != *"no longer reads answers"* ]] && noguard \
   && [[ "$(sums)" == "$s0" && -z "$(find "$W" -mindepth 1 -print -quit)" ]] \
    && ok "pbo setup with flags and no terminal: the answers path (its plan, 64 without --yes), not the refusal of stdin answers; nothing written" \
    || bad "setup flags: rc=$rc $out"

# --- the plan writes nothing -------------------------------------------------------------------
# (the mock log as well: no systemctl that changes a unit, no pvesm, no
# pvesh that creates a task, none of the mock systemd's state files)
fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg
s0="$(sums)"; res=''
for a in "init --plan" "--dry-run init" "--dry-run setup" "setup --plan" "--json init --plan"; do
    : > "$MOCK_LOG"
    # shellcheck disable=SC2086  # the words are the point
    out="$(TEST_GUARD_NO_WRITE=1 "$BIN" $a </dev/null 2>&1)"; rc=$?
    [[ $rc == 0 ]] && noguard && [[ -z "$(find "$W" -mindepth 1 -print -quit)" && -z "$(changing)" && -z "$(ls -A "$RUN/sysd")" && "$(sums)" == "$s0" ]] \
        || res+="$a: rc=$rc $(changing) $(head -c 300 <<<"$out"); "
done
[[ -z "$res" ]] && ok "plan: init --plan, --dry-run init, --dry-run setup, setup --plan, --json: exit 0 on a first setup, nothing written (every writer stops pbo, the run directory empty, no state-changing systemctl, pvesm or pvesh call)" \
    || bad "plan writes: $res"
# the plan of the integration step (the storage plugin there: both by
# default on a first setup), and of an integrated first backup: the prepare,
# register and vzdump commands listed, none run
fresh; cfg
s0="$(sums)"; res=''; : > "$MOCK_LOG"
out="$(TEST_GUARD_NO_WRITE=1 "$BIN" init --plan </dev/null 2>&1)"; rc=$?
[[ $rc == 0 && "$out" == *'$ pbo integrate prepare both --yes'* && "$out" == *'$ pbo integrate register --yes'* ]] || res+="both: rc=$rc $(grep -A12 '^  integration' <<<"$out"); "
noguard && [[ -z "$(find "$W" -mindepth 1 -print -quit)" && -z "$(changing)" && -z "$(ls -A "$RUN/sysd")" && "$(sums)" == "$s0" ]] || res+="both wrote: $(changing); "
: > "$MOCK_LOG"
out="$(TEST_GUARD_NO_WRITE=1 "$BIN" init --plan --set INIT_INTEGRATION=integrated --set INIT_FIRST_BACKUP=y --set INIT_FIRST_BACKUP_GUEST=101 </dev/null 2>&1)"; rc=$?
[[ $rc == 0 && "$out" == *'$ systemd-run --unit pbo-first-backup-101 --collect --quiet pvesh create /nodes/pve1/vzdump --vmid 101 --storage pbo --mode snapshot --compress 0'* ]] || res+="integrated: rc=$rc $(grep -A4 '^  first-backup' <<<"$out"); "
noguard && [[ -z "$(find "$W" -mindepth 1 -print -quit)" && -z "$(changing)" && -z "$(ls -A "$RUN/sysd")" && "$(sums)" == "$s0" ]] && ! grep -qE '^(pvesh create|systemd-run)' "$MOCK_LOG" \
    || res+="integrated wrote: $(changing); "
[[ -z "$res" ]] && ok "plan with the storage plugin: the integration step (prepare and register both) and an integrated first backup (pvesh create .../vzdump) listed with their commands, none run, nothing written" \
    || bad "plan integration: $res"
out="$(TEST_GUARD_NO_WRITE=1 "$BIN" init --plan </dev/null 2>&1)"
[[ "$out" == *"preflight      keep     first setup"* && "$out" == *"target         ask      INIT_SFTP_HOST: "*"(needs an answer)"* && "$out" == *"INIT_TARGET_TYPE             sftp"* \
   && "$out" == *"dr-key         create   $W/pass (0600): a new random DR key"* && "$out" == *'$ pbo init --repos-only'* \
   && "$out" == *"enable   pbo.timer pbo-prune.timer pbo-verify.timer"* && "$out" == *'$ pbo timers enable pbo.timer pbo-prune.timer pbo-verify.timer'* \
   && "$out" == *'$ systemctl start --no-block pbo.service'* && "$out" == *'$ pbo doctor --fix'* && "$out" == *"INIT_TIMERS"*"default"* ]] \
    && ok "plan: a table of each step's action (keep, create, enable, run, ask) with the command it would run, and each question's key and source" \
    || bad "plan table: $out"
out="$(TEST_GUARD_NO_WRITE=1 "$BIN" --dry-run --json init </dev/null 2>/dev/null)"; rc=$?
[[ $rc == 0 && "$(jq -r '[.status, .ok, .engine, .dr_key, (.repos | length), (.steps | length > 10), (.steps | map(.step) | unique | length)] | map(tostring) | join(" ")' <<<"$out")" == "dry_run true restic false 1 true 13" ]] \
   && jq -e '.steps[] | select(.step == "repos" and .action == "create" and .command == "pbo init --repos-only")' >/dev/null <<<"$out" \
    && ok "plan --json: the fields of pbo --dry-run --json init (status, ok, engine, dr_key, repos) and a steps array (13 steps)" || bad "plan json: rc=$rc $out"
s0="$(sums)"
out="$(TEST_GUARD_NO_WRITE=1 "$BIN" init --set INIT_TARGET_TYPE=dir --set "RESTIC_OFFSITE_REPO=$W/offsite" </dev/null 2>&1)"; rc=$?
[[ $rc == 64 && "$out" == *"pbo init: the plan"* && "$out" == *"RESTIC_OFFSITE_REPO=$W/offsite"* && "$out" == *"flag --set"* && "$out" == *"needs --yes"* ]] && noguard \
   && [[ "$(sums)" == "$s0" && -z "$(find "$W" -mindepth 1 -print -quit)" ]] \
    && ok "answers without --yes and without a terminal: the plan (each decision with its source) and 64, nothing written" || bad "answers no yes: rc=$rc $out"

# --- the answers path with --json: one object on stdout, whatever happens ----------------------------
# its ok and exit are the process's: a plan that needs an answer (--yes),
# no --yes without a terminal (a clean plan, and one with an ask), and a plan
# confirmed on a terminal (the steps' object alone; the plan is text on stderr)
fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg
s0="$(sums)"; res=''
out="$("$BIN" --json init --set INIT_TARGET_TYPE=sftp --yes </dev/null 2>/dev/null)"; rc=$?
[[ $rc == 64 ]] && onejson "$out" "$rc" || res+="ask --yes: rc=$rc $out; "
out="$("$BIN" --json init --set INIT_TARGET_TYPE=dir --set "RESTIC_OFFSITE_REPO=$W/offsite" </dev/null 2>"$RUN/err")"; rc=$?
[[ $rc == 64 ]] && onejson "$out" "$rc" && grep -q 'pbo init: the plan' "$RUN/err" || res+="no --yes: rc=$rc $out; "
out="$("$BIN" --json init --set INIT_TARGET_TYPE=sftp </dev/null 2>/dev/null)"; rc=$?
[[ $rc == 64 ]] && onejson "$out" "$rc" || res+="ask, no --yes: rc=$rc $out; "
[[ "$(sums)" == "$s0" && ! -e "$W/pass" && ! -e "$W/frepos" && ! -e "$W/state/init_pending" ]] || res+="wrote: $(find "$W" -mindepth 1 | head -9); "
out="$(printf 'y\n' | TEST_INIT_TTY=1 "$BIN" --json init --set INIT_TARGET_TYPE=dir --set "RESTIC_OFFSITE_REPO=$W/offsite" --set INIT_EXPORT=done --set INIT_FIRST_BACKUP=n 2>"$RUN/err")"; rc=$?
onejson "$out" "$rc" && [[ "$(jq -r .engine <<<"$out")" == restic && "$(rdc RESTIC_OFFSITE_REPO)" == "$W/offsite" ]] && grep -q 'pbo init: the plan' "$RUN/err" \
    || res+="terminal, y: rc=$rc $out $(tail -5 "$RUN/err"); "
[[ -z "$res" ]] && ok "answers with --json: stdout is exactly one JSON object whose ok and exit are the process's (a plan with an ask and --yes, no --yes without a terminal, a plan confirmed on a terminal)" \
    || bad "answers json: $res"

# --- no local cache repo and no offsite repo: nothing to back up into ------------------------------
# the target "none" leaves the cache repo the only one: a no to it stops init
# (78) before it is written, in the plan of the answers (nothing changed) and
# on a terminal (asked again)
fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg
s0="$(sums)"
out="$("$BIN" init --set INIT_TARGET_TYPE=none --set LOCAL_REPO=false --yes </dev/null 2>&1)"; rc=$?
[[ $rc == 78 && "$out" == *"nothing to back up into"* && "$out" == *"nothing was changed"* && "$(sums)" == "$s0" && ! -e "$W/pass" && ! -e "$W/frepos" ]] && noguard \
    && ok "target none and no local cache repo (answers): 78 at the cache step of the plan, nothing written" || bad "no tier answers: rc=$rc $(tail -12 <<<"$out")"
fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg
G 5 "" n
[[ $rc == 64 && "$out" == *"No offsite repo is set up: without the local cache repo there is nothing to back up into"*"The input ended at the question \"Keep a local cache repo"* \
   && "$(rdc LOCAL_REPO)" != false && "$(rdc OFFSITE_ENABLED)" == false ]] && noguard \
    && ok "target none and a no to the cache repo on a terminal: refused and asked again, LOCAL_REPO never written false" || bad "no tier guide: rc=$rc $(tail -15 <<<"$out")"

# --- answers whose question is not asked: named, never dropped without a word -------------------------
fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg "RESTIC_OFFSITE_REPO=$W/offsite"
printf 'k-unused\n' > "$W/pass"; chmod 600 "$W/pass"
out="$(TEST_GUARD_NO_WRITE=1 "$BIN" init --plan --set INIT_SFTP_PIN=y --set INIT_FIRST_BACKUP_GUEST=101 </dev/null 2>&1)"; rc=$?
out2="$(TEST_GUARD_NO_WRITE=1 "$BIN" --json init --plan --set INIT_SFTP_PIN=y </dev/null 2>/dev/null)"
[[ $rc == 0 && "$out" == *"answer INIT_SFTP_PIN (flag --set) is not used: its question is not asked in this run"* \
   && "$out" == *"answer INIT_FIRST_BACKUP_GUEST (flag --set) is not used"* && "$out" == *"target         keep     directory $W/offsite"* ]] \
   && [[ "$(jq -c '.unused_answers' <<<"$out2")" == '[{"key":"INIT_SFTP_PIN","source":"flag --set"}]' ]] && noguard \
    && ok "an answer no question of the run takes (a kept target's SFTP pin, the guest of an integrated first backup in standalone mode) is named in the plan and its JSON (unused_answers)" \
    || bad "unused answers: rc=$rc $(tail -8 <<<"$out") / $(jq -c .unused_answers <<<"$out2")"

# --- the answers path: a first setup through an answers file -----------------------------------
# SFTP to a stub (the login works, the host key is pinned), the integration
# both with the storage added in the GUI (register --gui), the default timers,
# the export to a file, no first backup
fresh; cfg
cat > "$RUN/ans/a1" <<EOF
# answers of pbo init (KEY=value; the keys: pbo init --plan)
INIT_TARGET_TYPE=sftp
INIT_SFTP_HOST=backup.example
INIT_SFTP_PORT=2222
INIT_SFTP_USER=pbo
INIT_SFTP_KEY=$RUN/keys/id_ed25519
INIT_INTEGRATION=both
INIT_REGISTER=gui
INIT_TIMERS=y
INIT_EXPORT=file
INIT_EXPORT_FILE=$RUN/exp/a1.txt
INIT_FIRST_BACKUP=n
BACKUP_ORDER=101
KEEP_LOCAL=3
EOF
chmod 600 "$RUN/ans/a1"
cp "$RUN/pve/storage.cfg" "$RUN/storage.cfg.before"
out="$("$BIN" init --answers "$RUN/ans/a1" --yes </dev/null 2>&1)"; rc=$?
printf '%s\n' "$out" > "$RUN/a1.out"
noguard && [[ "$out" == *"The answers path: each question takes its answer, or its default."* && "$out" != *"The input ended"* ]] \
    && ok "answers file: init ran every step without a question" || bad "answers a1: rc=$rc $(tail -30 <<<"$out")"
# the guest step comes before the integration: with the storage plugin it says
# what the list still does in integrated mode; without the plugin (the first
# guide run above) it says nothing of it
[[ "$out" == *"With the Proxmox integration (asked below) a PVE backup job can own guests"* ]] \
   && ! grep -q 'With the Proxmox integration (asked below)' "$RUN/first.out" \
    && ok "the guest step: with the storage plugin a note that in integrated mode the job chooses the guests and the list shapes the job; none without the plugin" \
    || bad "guest step note: $(grep -A4 -- '— Guests —' <<<"$out" | head -6)"
[[ "$(rdc RESTIC_OFFSITE_REPO)" == "sftp:pbo@backup.example:pbo" \
   && "$(rdc RESTIC_SFTP_COMMAND)" == "ssh pbo@backup.example -p 2222 -i $RUN/keys/id_ed25519 -o UserKnownHostsFile=$W/known_hosts -o StrictHostKeyChecking=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=4 -o BatchMode=yes -s sftp" ]] \
   && grep -q '^\[backup.example\]:2222 ssh-ed25519 ' "$W/known_hosts" && grep -q '^sftp .*backup.example' "$MOCK_LOG" \
   && [[ "$(rdc KEEP_LOCAL)" == 3 && "$(rdc BACKUP_ORDER)" == 101 && "$out" == *"SFTP server (host name, IPv4 or IPv6 address): backup.example  (answers $RUN/ans/a1:3)"* ]] \
    && ok "answers file: the SFTP target (port, user, key, the host key pinned, the login tested), KEEP_LOCAL (the advanced step: yes since the answers give a key of it), BACKUP_ORDER; each answer shown with its file and line" \
    || bad "answers sftp: $(grep -E 'OFFSITE|SFTP|KEEP|ORDER' "$RUN/etc/config") $(grep -c sftp "$MOCK_LOG")"
[[ "$(rdc PBO_INTEGRATION)" == both && -f "$W/state/pve-ready.pbo" ]] && cmp -s "$RUN/pve/storage.cfg" "$RUN/storage.cfg.before" \
   && ! grep -q '^pvesm add' "$MOCK_LOG" && grep -q "^script: $RUN/tree/lib/vzdump-hook" "$RUN/vzdump.conf" \
   && [[ "$out" == *"Sub-step 1 of 2, prepare"* && "$out" == *"Datacenter -> Storage -> Add"* && "$out" == *"The backup job to create"* ]] \
    && ok "answers file: the integration both in two sub-steps: prepare (the hook line, the readiness stamp), then register --gui (no pvesm, storage.cfg unchanged, the GUI path and the backup job printed)" \
    || bad "answers integration: $(grep PBO_INTEGRATION "$RUN/etc/config") $(grep pvesm "$MOCK_LOG") $(sed -n '/Proxmox integration —/,/Notifications/p' <<<"$out" | tail -20)"
grep -qx 'systemctl enable --now pbo.timer' "$MOCK_LOG" && ! grep -q 'pbo-test-restore' <(changing) && ! grep -q 'start --no-block pbo.service' "$MOCK_LOG" \
    && [[ -s "$RUN/exp/a1.txt" && "$(stat -c %a "$RUN/exp/a1.txt")" == 600 ]] && grep -q '^# BEGIN pbo-ssh-key' "$RUN/exp/a1.txt" \
    && ok "answers file: the default timers on, the restore test off, the export (with the SFTP key) in the file given, no first backup" \
    || bad "answers timers/export/backup: $(changing) $(ls -l "$RUN/exp") $(grep -c BEGIN "$RUN/exp/a1.txt" 2>&1)"
! grep -q 'INIT_' "$RUN/etc/config" && ok "answers file: no INIT_* key reaches the config" || bad "INIT in config: $(grep INIT_ "$RUN/etc/config")"
cp "$RUN/etc/config" "$RUN/config.a1"

# --- through flags: a local directory repo, the DR key from a file ----------------------------
# (as `pbo setup`, the alias: its --yes path through main() as well)
fresh; cfg
printf 'DRKEY-flag-0123456789abcdef\n' > "$RUN/ans/drkey"; chmod 600 "$RUN/ans/drkey"
out="$("$BIN" setup --set INIT_TARGET_TYPE=dir --set "RESTIC_OFFSITE_REPO=$W/offsite" --set INIT_INTEGRATION=both --set INIT_REGISTER=gui \
    --set INIT_EXPORT=file --set "INIT_EXPORT_FILE=$RUN/exp/f1.txt" --set INIT_FIRST_BACKUP=n --password-file "$RUN/ans/drkey" --yes </dev/null 2>&1)"; rc=$?
[[ "$(rdc RESTIC_OFFSITE_REPO)" == "$W/offsite" && "$(cat "$W/pass")" == DRKEY-flag-0123456789abcdef && "$(stat -c %a "$W/pass")" == 600 ]] \
   && [[ "$(rdc PBO_INTEGRATION)" == both && -s "$RUN/exp/f1.txt" ]] && grep -qx 'systemctl enable --now pbo.timer' "$MOCK_LOG" && ! grep -q '^pvesm add' "$MOCK_LOG" \
   && [[ "$out" != *DRKEY-flag* && "$out" == *"Generate a random repo password (recommended)? (y/n): n  (default)"* ]] && noguard \
   && ! grep -qF DRKEY-flag "$MOCK_LOG" && grep -q '^restic ' "$MOCK_LOG" \
    && ok "flags, through pbo setup: a local directory repo, the DR key from --password-file (not generated, never shown, never in the argv of restic or env: the recorder), the integration both (register --gui), the timers, the export" \
    || bad "flags: rc=$rc $(grep -E 'OFFSITE|INTEGRATION' "$RUN/etc/config") $(tail -25 <<<"$out")"
# a plan that stops (a DR key that does not open the repo there: 78) says so
# in its stop line, with no "stopped unexpectedly" from pbo's exit on top
cp "$W/pass" "$RUN/pass.f1"; printf 'another-key\n' > "$W/pass"
out="$("$BIN" --dry-run init </dev/null 2>&1)"; rc=$?
cp "$RUN/pass.f1" "$W/pass"
[[ $rc == 78 && "$out" == *"init would stop here (exit 78)"* && "$out" != *"stopped unexpectedly"* ]] \
    && ok "pbo --dry-run init that ends with 78 (a key that does not open the repo): the plan's stop line, no 'stopped unexpectedly' on top" \
    || bad "dry-run 78: rc=$rc $out"
! grep -q 'INIT_' "$RUN/etc/config" && ok "flags: no INIT_* key reaches the config" || bad "INIT in config (flags): $(grep INIT_ "$RUN/etc/config")"
cp "$RUN/etc/config" "$RUN/config.f1"

# the configs the answers wrote are read by pbo 0.6.0's checker (its strict
# reader and schema, taken from the tag): no error, no unknown key
if git -C "$ROOT" rev-parse -q --verify 'v0.6.0^{commit}' >/dev/null 2>&1; then
    for f in config_parse.sh config_schema.sh; do git -C "$ROOT" show "v0.6.0:lib/$f" > "$RUN/old/lib/$f"; done
    res=''
    for c in "$RUN/config.a1" "$RUN/config.f1"; do
        r="$(bash -c 'source "$1/config_schema.sh"; source "$1/config_parse.sh"; _cfg_reset; _cfg_parse_file "$2" local; _cfg_check_values host
                printf "E %s\n" "${CFG_ERRORS[@]}"; printf "W %s\n" "${CFG_WARNINGS[@]}"; printf "U %s\n" "${CFG_UNKNOWN[@]}"' _ "$RUN/old/lib" "$c" 2>&1)"
        grep -qE '^(E|U) .' <<<"$r" && res+="${c##*/}: $r; "
        grep -qE '^W .*(unknown|INIT_)' <<<"$r" && res+="${c##*/}: $r; "
    done
    [[ -z "$res" ]] && ok "the configs written through answers and flags pass pbo 0.6.0's config check (its reader and schema from v0.6.0)" || bad "0.6.0 check: $res"
else
    skip "pbo 0.6.0's config check (the tag v0.6.0 is not in this checkout)"
fi

# --- the answers file: what is refused (78, nothing written) -------------------------------------
fresh; cfg
s0="$(sums)"
refuse() {   # refuse LABEL FILE WANT: init --answers FILE --yes exits 78 naming WANT, nothing written
    out="$("$BIN" init --answers "$2" --yes </dev/null 2>&1)"; rc=$?
    if [[ $rc == 78 && "$out" == *"$3"* && "$out" == *"nothing was changed"* && "$(sums)" == "$s0" ]] && noguard \
       && [[ ! -e "$W/pass" && ! -e "$W/frepos" && ! -e "$W/lock/init.lock" ]]; then return 0; fi
    errs+="$1: rc=$rc $(tail -c 400 <<<"$out"); "; return 1
}
errs=''
printf 'INIT_TARGET_TYPE=dir\nRESTIC_OFFSITE_REPO=%s/offsite\n' "$W" > "$RUN/ans/ok"; chmod 600 "$RUN/ans/ok"
ln -sf "$RUN/ans/ok" "$RUN/ans/link"
refuse symlink "$RUN/ans/link" "is a symlink"
cp "$RUN/ans/ok" "$RUN/ans/wide"; chmod 644 "$RUN/ans/wide"
refuse "mode 0644" "$RUN/ans/wide" "has mode 644"
cp "$RUN/ans/ok" "$RUN/etc/answers"; chmod 600 "$RUN/etc/answers"
refuse "below the config directory" "$RUN/etc/answers" "lies below $RUN/etc: backup-host backs that directory up"
printf 'INIT_TARGET_TYPE=dir\nINIT_NO_SUCH=1\n' > "$RUN/ans/unk"; chmod 600 "$RUN/ans/unk"
refuse "unknown INIT key" "$RUN/ans/unk" "unknown key INIT_NO_SUCH"
printf 'FOO_BAR=1\n' > "$RUN/ans/unk2"; chmod 600 "$RUN/ans/unk2"
refuse "unknown key" "$RUN/ans/unk2" "unknown key FOO_BAR"
printf 'NTFY_TOPIC=very-secret-topic\n' > "$RUN/ans/sec"; chmod 600 "$RUN/ans/sec"
refuse "secret schema key" "$RUN/ans/sec" "NTFY_TOPIC is a secret: no answer carries one"
[[ "$out" != *very-secret-topic* ]] || errs+="the secret value is repeated: $out; "
printf 'RESTIC_PASSWORD=x\n' > "$RUN/ans/sec2"; chmod 600 "$RUN/ans/sec2"
refuse "RESTIC_PASSWORD" "$RUN/ans/sec2" "a secret is never an answer"
printf 'LOG_DIR=%s/elsewhere\n' "$RUN" > "$RUN/ans/nokey"; chmod 600 "$RUN/ans/nokey"
refuse "a key the setup does not set" "$RUN/ans/nokey" "LOG_DIR is not a key the setup sets"
printf 'INIT_SFTP_PORT=abc\n' > "$RUN/ans/bad"; chmod 600 "$RUN/ans/bad"
refuse "a value its type refuses" "$RUN/ans/bad" "'abc' is not a port"
printf 'export INIT_TARGET_TYPE=dir\n' > "$RUN/ans/exp"; chmod 600 "$RUN/ans/exp"
refuse "an export line" "$RUN/ans/exp" "export"
printf 'INIT_TARGET_TYPE=$(id)\n' > "$RUN/ans/shell"; chmod 600 "$RUN/ans/shell"
refuse "shell code" "$RUN/ans/shell" "command substitution"
if [[ "$EUID" == 0 ]]; then
    cp "$RUN/ans/ok" "$RUN/ans/foreign"; chmod 600 "$RUN/ans/foreign"; chown 65534 "$RUN/ans/foreign"
    refuse "a foreign owner" "$RUN/ans/foreign" "belongs to uid 65534"
else
    skip "an answers file of another owner (chown needs root)"
fi
printf 'k\n' > "$RUN/ans/wide-key"; chmod 640 "$RUN/ans/wide-key"; chmod g+w "$RUN/ans/wide-key"
out="$("$BIN" init --set INIT_TARGET_TYPE=dir --password-file "$RUN/ans/wide-key" --yes </dev/null 2>&1)"; rc=$?
[[ $rc == 78 && "$out" == *"--password-file <the path given> has mode 660"* && ! -e "$W/pass" ]] || errs+="a secret file group-writable: rc=$rc $out; "
[[ -z "$errs" ]] && ok "answers refused (78, nothing written, before any step): a symlink, mode 0644, below the config directory, an unknown key, a secret key (its value never repeated), a key the setup does not set, a bad value, export, shell code$( [[ "$EUID" == 0 ]] && printf ', a foreign owner'), a group-writable secret file" \
    || bad "answers refused: $errs"
# a secret pasted where its file belongs (the DR key as INIT_DR_KEY_FILE's
# value, as a relative --password-file): refused (78), its value in no
# message, no JSON, no log and no audit record
errs=''
for mk in DRKEYMARKER7c1d9e2f "$RUN/ans/DRKEYMARKER-abs-9b8a"; do
    printf 'INIT_TARGET_TYPE=dir\nINIT_DR_KEY_FILE=%s\n' "$mk" > "$RUN/ans/mk"; chmod 600 "$RUN/ans/mk"
    out="$("$BIN" init --answers "$RUN/ans/mk" --yes </dev/null 2>&1)"; rc=$?
    out2="$("$BIN" --json init --answers "$RUN/ans/mk" --yes </dev/null 2>"$RUN/err")"; rc2=$?
    [[ $rc == 78 && $rc2 == 78 && "$out" == *"INIT_DR_KEY_FILE"* && "$(jq -r .exit <<<"$out2")" == 78 ]] || errs+="$mk: rc=$rc/$rc2 $out; "
    [[ "$out" != *DRKEYMARKER* && "$out2" != *DRKEYMARKER* ]] && ! grep -q DRKEYMARKER "$RUN/err" && ! grep -rq DRKEYMARKER "$W/log" 2>/dev/null \
        || errs+="$mk repeated: $out $out2; "
done
out="$("$BIN" init --set INIT_TARGET_TYPE=dir --password-file DRKEYMARKER0flag55 --yes </dev/null 2>&1)"; rc=$?
[[ $rc == 78 && "$out" == *"--password-file <the path given> does not exist"* && "$out" != *DRKEYMARKER* ]] && ! grep -rq DRKEYMARKER "$W/log" 2>/dev/null \
    || errs+="flag: rc=$rc $out $(grep -rh DRKEYMARKER "$W/log" 2>/dev/null | head -c 300); "
[[ -z "$errs" && ! -e "$W/pass" && "$(sums)" == "$s0" ]] && ok "a secret given as the value of a secret file's key or flag (relative, or an absolute path that is no file): 78, the value never repeated (output, JSON, log, audit record)" \
    || bad "secret value repeated: $errs"
out="$(printf 'INIT_TARGET_TYPE=dir\n' | "$BIN" init --answers - --dr-key-stdin --yes 2>&1)"; rc=$?
[[ $rc == 64 && "$out" == *"both read stdin"* && "$(sums)" == "$s0" ]] && ok "--answers - with --dr-key-stdin: 64 (one stdin)" || bad "one stdin: rc=$rc $out"
out="$("$BIN" init --repos-only --set INIT_TARGET_TYPE=dir </dev/null 2>&1)"; rc=$?
[[ $rc == 64 ]] && ok "--repos-only with answers: 64" || bad "repos-only answers: rc=$rc $out"

# --- no secret in the arguments of a program: restic, env, curl, ssh ----------------------------
# a rest-server (its password from --rest-pass-file), the DR key on stdin
# (--dr-key-stdin), ntfy with a token in NTFY_CREDS_FILE
fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg "NTFY_CREDS_FILE=$RUN/ans/ntfy.creds"
DRK='DRKEY-stdin-9f8e7d6c5b4a3210' RPW='RESTPW-file-a1b2c3d4e5' NTK='NTFYTOKEN-zz9988776655' NTT='ntfy-topic-secret-4455'
printf '%s\n' "$RPW" > "$RUN/ans/restpw"; chmod 600 "$RUN/ans/restpw"
printf 'NTFY_URL=https://ntfy.example\nNTFY_TOPIC=%s\nNTFY_TOKEN=%s\n' "$NTT" "$NTK" > "$RUN/ans/ntfy.creds"; chmod 600 "$RUN/ans/ntfy.creds"
out="$(printf '%s\n' "$DRK" | "$BIN" init --set INIT_TARGET_TYPE=rest --set INIT_REST_URL=https://rest.example:8000/pve1/pbo --set RESTIC_REST_USERNAME=pve1 \
    --set "RESTIC_REST_PASSWORD_FILE=$W/rest-pass" --rest-pass-file "$RUN/ans/restpw" --dr-key-stdin --set INIT_EXPORT=done --set INIT_FIRST_BACKUP=n --yes 2>&1)"; rc=$?
# (PBO_NO_NOTIFY: nothing is sent to ntfy, so its token and topic are only
# checked where pbo could put them on its own. The topic is part of the ntfy
# URL curl gets by design: it is no argument of restic or env. A rest target
# runs no ssh.)
leak=''
for sv in "$DRK" "$RPW" "$NTK" "$NTT"; do
    case "$sv" in
        "$NTT") grep -E '^(restic|env) ' "$MOCK_LOG" | grep -qF -- "$sv" && leak+="argv: ${sv%%-*}; " ;;
        *) grep -qF -- "$sv" "$MOCK_LOG" && leak+="argv: ${sv%%-*}; " ;;
    esac
    [[ "$out" != *"$sv"* ]] || leak+="output: ${sv%%-*}; "
    grep -rqF -- "$sv" "$W/log" 2>/dev/null && leak+="log: ${sv%%-*}; "
done
[[ "$(cat "$W/pass" 2>/dev/null)" == "$DRK" && "$(cat "$W/rest-pass" 2>/dev/null)" == "$RPW" && "$(stat -c %a "$W/rest-pass")" == 600 \
   && "$(rdc RESTIC_OFFSITE_REPO)" == "rest:https://rest.example:8000/pve1/pbo" ]] && grep -q '^restic ' "$MOCK_LOG" && grep -q '^env ' "$MOCK_LOG" \
   && grep -q '^curl .* -K - ' "$MOCK_LOG" && [[ -z "$leak" ]] && noguard \
    && ok "no secret in argv: the DR key (--dr-key-stdin) and the rest-server password (--rest-pass-file) never reach restic, env or curl (the recorder: curl takes the login on stdin, -K -); the ntfy token and topic never reach restic or env, the output or the log; both secrets are in their 0600 files" \
    || bad "argv secrets: rc=$rc leak=$leak $(grep '^curl' "$MOCK_LOG" | head -3) $(grep -E 'REST|OFFSITE' "$RUN/etc/config") $(tail -15 <<<"$out")"

# --- integrated mode -------------------------------------------------------------------------------
# (guest 101 must be backed up in stop mode, VZDUMP_STOP_VMIDS: the first
# backup's task gets that mode, as the job register prints for it; the guest
# is the default one. The pin of an SFTP host key is no question for a
# directory: the unused answer is said.)
fresh; cfg "VZDUMP_STOP_VMIDS=101"
out="$("$BIN" init --set INIT_TARGET_TYPE=dir --set "RESTIC_OFFSITE_REPO=$W/offsite" --set INIT_INTEGRATION=integrated --set INIT_REGISTER=now \
    --set INIT_EXPORT=done --set INIT_FIRST_BACKUP=y --set INIT_SFTP_PIN=y --yes </dev/null 2>&1)"; rc=$?
[[ "$(rdc PBO_INTEGRATION)" == integrated ]] && grep -q '^pvesm add pbo pbo ' "$MOCK_LOG" && grep -q '^pbo: pbo' "$RUN/pve/storage.cfg" \
   && grep -qx 'systemctl enable --now pbo.timer' "$MOCK_LOG" && ! grep -q 'pbo-test-restore' <(changing) \
   && grep -qx 'pvesh create /nodes/pve1/vzdump --vmid 101 --storage pbo --mode stop --compress 0' "$MOCK_LOG" && ! grep -q 'start --no-block pbo.service' "$MOCK_LOG" \
   && grep -qx 'systemd-run --unit pbo-first-backup-101 --collect --quiet pvesh create /nodes/pve1/vzdump --vmid 101 --storage pbo --mode stop --compress 0' "$MOCK_LOG" \
   && [[ "$out" == *"journalctl -fu pbo-first-backup-101"* ]] \
   && [[ "$(grep -c '^pvesh create' "$MOCK_LOG")" == 1 && "$(grep -c '^pvesm add' "$MOCK_LOG")" == 1 ]] \
   && [[ "$out" == *"init: warning: answer INIT_SFTP_PIN (flag --set) is not used: its question is not asked in this run"* ]] \
    && ok "integrated: the storage added once (register: pvesm add), pbo.timer in the default set (ingest --pending, the catalogue), the restore test off, the first backup one PVE task in the guest's own mode (stop: VZDUMP_STOP_VMIDS), started in a transient unit (systemd-run: pvesh waits for a task), an unused answer named before the steps" \
    || bad "integrated: rc=$rc $(grep -E '^(pvesm|pvesh create|systemctl enable)' "$MOCK_LOG") $(tail -20 <<<"$out")"
s0="$(sums)"; : > "$MOCK_LOG"
GE
[[ "$out" == *"Skipped: in integrated mode the PVE backup jobs choose the guests"* && "$out" == *"integrated: this node is prepared and the storage 'pbo' is in storage.cfg; nothing to change."* ]] \
   && [[ "$(sums)" == "$s0" && -z "$(changing)" ]] && ! grep -q '^pvesh create' "$MOCK_LOG" && noguard \
    && ok "integrated rerun, Enter everywhere: no guest step, the integration in place left alone; config, storage.cfg and vzdump.conf unchanged, no pvesm, no systemctl that changes state, no task" \
    || bad "integrated rerun: rc=$rc $(diff <(printf '%s\n' "$s0") <(sums)) $(changing) $(grep -A3 'Guests —' <<<"$out")"
# the default guest of the first backup is one the jobs back up: guest 101 is
# tagged pbo-skip, so 102 (in its own mode: VZDUMP_MODE)
printf '%s\n' '[{"vmid":101,"name":"web","type":"lxc","node":"pve1","status":"running","tags":"pbo-skip","maxdisk":1000000000},' \
    '{"vmid":102,"name":"db","type":"lxc","node":"pve1","status":"running","maxdisk":1000000000}]' > "$RUN/resources-skip.json"
: > "$MOCK_LOG"
out="$(MOCK_PVESH_JSON="$RUN/resources-skip.json" TEST_GUARD_NO_WRITE=1 "$BIN" init --plan --set INIT_FIRST_BACKUP=y </dev/null 2>&1)"; rc=$?
[[ $rc == 0 && "$out" == *'$ systemd-run --unit pbo-first-backup-102 --collect --quiet pvesh create /nodes/pve1/vzdump --vmid 102 --storage pbo --mode snapshot --compress 0'* && "$out" == *"INIT_FIRST_BACKUP_GUEST      102"* ]] \
   && ! grep -qE '^(pvesh create|systemd-run)' "$MOCK_LOG" && noguard \
    && ok "integrated first backup: the guest offered is the first one the jobs back up (101 tagged pbo-skip: 102), in its own mode" \
    || bad "first backup default guest: rc=$rc $(grep -A3 '^  first-backup' <<<"$out") $(grep INIT_FIRST <<<"$out")"

# --- a janitor: the repo alone -------------------------------------------------------------------------
# (PBO_JANITOR_ALLOW_ROOT: the suite may run as root, and a janitor started as
# root would run itself again as JANITOR_USER)
fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg "PBO_ROLE=janitor" "JANITOR_USER=$(id -un)" "LOCAL_REPO=false" "RESTIC_OFFSITE_REPO=$W/jrepo"
printf 'k-janitor\n' > "$W/pass"; chmod 600 "$W/pass"
out="$(PBO_JANITOR_ALLOW_ROOT=1 TEST_INIT_TTY=1 "$BIN" init </dev/null 2>&1)"; rc=$?
out2="$(PBO_JANITOR_ALLOW_ROOT=1 "$BIN" init --set INIT_TIMERS=y --yes </dev/null 2>&1)"; rc2=$?
[[ $rc == 0 && "$out" == *"pbo init on a janitor: the repo only"* && "$out" != *"=== PBO"* && -e "$W/frepos/$(printf '%s' "$W/jrepo" | tr -c 'A-Za-z0-9._-' '_')/config" ]] \
   && [[ $rc2 == 64 && "$out2" == *"on a janitor init sets up the repo alone and takes no answers"* ]] && noguard \
    && ok "janitor: pbo init (a terminal too) sets up the repo alone and says which steps do not apply; answers are refused (64)" \
    || bad "janitor: rc=$rc $out / rc2=$rc2 $out2"

# --- a step that fails: no "Setup complete" ------------------------------------------------------------
fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg
out="$(MOCK_SYSTEMCTL_FAIL=start "$BIN" init --set INIT_TARGET_TYPE=dir --set "RESTIC_OFFSITE_REPO=$W/offsite" --set INIT_EXPORT=done --set BACKUP_ORDER=101 --yes </dev/null 2>&1)"; rc=$?
[[ $rc == 69 && "$out" != *"Setup complete"* && "$out" == *"not everything worked"* && "$out" == *"the first backup: 'systemctl start --no-block pbo.service' failed (exit 69)"* ]] \
    && ok "a step that fails (the first backup): init goes on, names it at the end, exits 69, no 'Setup complete'" || bad "step fails: rc=$rc $(tail -12 <<<"$out")"
# a config change whose follow-up step fails (apply-schedule cannot write the
# drop-in: its directory is a symlink) is an error, as `pbo config set` exits
# 69 for it: the value is written, init goes on, names it, exits 69
fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg
mkdir -p "$RUN/elsewhere"; ln -sfn "$RUN/elsewhere" "$RUN/units/pbo.timer.d"
out="$("$BIN" init --set INIT_TARGET_TYPE=dir --set "RESTIC_OFFSITE_REPO=$W/offsite" --set INIT_EXPORT=done --set BACKUP_ORDER=101 \
    --set INIT_SCHEDULE=y --set SCHEDULE_BACKUP=03:30 --set INIT_TIMERS=n --set INIT_FIRST_BACKUP=n --yes </dev/null 2>&1)"; rc=$?
[[ $rc == 69 && "$(rdc SCHEDULE_BACKUP)" == 03:30 && "$out" != *"Setup complete"* && "$out" == *"not everything worked"* \
   && "$out" == *"the timers step: the config was written, but a follow-up step failed (exit 69"* && -z "$(ls -A "$RUN/elsewhere")" ]] \
    && ok "a config change whose follow-up step fails (the timer drop-in): written, named at the end, exit 69 as config set, no 'Setup complete'" \
    || bad "follow-up fails: rc=$rc $(rdc SCHEDULE_BACKUP) $(tail -12 <<<"$out")"
rm -f "$RUN/units/pbo.timer.d"
# another config change holds the config lock: init stops with the writer's
# own 75 (try again), not 78 (a configuration error)
fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg
mkdir -p "$W/lock"
( flock -x 9; sleep 60 ) 9>>"$W/lock/pbo.config" & lockp=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do flock -n "$W/lock/pbo.config" true 2>/dev/null || break; sleep 0.2; done
out="$("$BIN" init --set INIT_TARGET_TYPE=dir --set "RESTIC_OFFSITE_REPO=$W/offsite" --set INIT_EXPORT=done --set BACKUP_ORDER=101 --yes </dev/null 2>&1)"; rc=$?
kill "$lockp" 2>/dev/null; wait "$lockp" 2>/dev/null
[[ $rc == 75 && -z "$(rdc RESTIC_OFFSITE_REPO)" && "$out" == *"another config change is running"* && "$out" == *"init stopped in the target step"* ]] \
    && ok "the config lock held by another change: init stops with 75 (try again), nothing written, never 78" || bad "lock busy: rc=$rc $(tail -8 <<<"$out")"
fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg
out="$(MOCK_SFTP_RC=1 "$BIN" init --set INIT_SFTP_HOST=backup.example --set INIT_SFTP_USER=pbo --set "INIT_SFTP_KEY=$RUN/keys/id_ed25519" --yes </dev/null 2>&1)"; rc=$?
[[ $rc == 69 && "$out" == *"fix the server side"*"run pbo init again"* && "$out" != *"Setup complete"* && -z "$(rdc RESTIC_OFFSITE_REPO)" && ! -e "$W/pass" ]] \
    && ok "a failed SFTP login stops init (69, fix the server side and run pbo init again) before the repo, the key or anything after it is written" \
    || bad "sftp login fails: rc=$rc $(rdc RESTIC_OFFSITE_REPO) $(tail -8 <<<"$out")"

# --- a rerun of a host set up before 0.7: no stamp, doctor stays as it was -----------------------------
# (a configured host, no stamp, guest 101 without a snapshot: Enter everywhere
# writes no stamp, so doctor's FAIL is not muted into a WARN)
fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg "RESTIC_OFFSITE_REPO=$W/offsite" "BACKUP_ORDER=101"
printf 'k-old-host\n' > "$W/pass"; chmod 600 "$W/pass"
GE
P doctor
[[ $rc != 0 && ! -e "$W/state/init_completed_at" && ! -e "$W/state/init_pending" && "$out" == *"FAIL"*"101"* && "$out" != *"guest 101 not backed up yet"* ]] \
    && ok "a rerun of a host set up before (no stamp): no stamp is written, doctor's FAIL for a guest without a snapshot stays a FAIL" \
    || bad "rerun stamp: rc=$rc $(ls "$W/state") $(grep -E 'FAIL|101' <<<"$out" | head -5)"
# a first setup that stopped (its marker) is finished by a rerun: the stamp.
# (It stopped at its SFTP login; then, as if it had stopped further on, the
# target and the key are there, so the next init is a rerun.)
fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg
out="$(MOCK_SFTP_RC=1 "$BIN" init --set INIT_SFTP_HOST=backup.example --set INIT_SFTP_USER=pbo --set "INIT_SFTP_KEY=$RUN/keys/id_ed25519" --yes </dev/null 2>&1)"; r1=$?
[[ -f "$W/state/init_pending" ]] || r1="$r1 (no marker)"
CFG_PLUGIN="$RUN/plugin/none.pm" cfg "RESTIC_OFFSITE_REPO=$W/offsite"
printf 'k-first\n' > "$W/pass"; chmod 600 "$W/pass"
GE
[[ $r1 == 69 && -f "$W/state/init_completed_at" && ! -e "$W/state/init_pending" ]] \
    && ok "a first setup that stopped, finished by a rerun (its marker STATE_DIR/init_pending): the stamp is written then, the marker removed" \
    || bad "pending stamp: r1=$r1 rc=$rc $(ls -a "$W/state")"

# --- answers on a configured host: a key of the target step is never dropped ---------------------------
# a rest-server host: RESTIC_CACERT alone changes just that (an empty
# BACKUP_ORDER= is the default, auto kept)
fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg "RESTIC_OFFSITE_REPO=rest:https://rest.example:8000/pve1/pbo"
printf 'k-rest\n' > "$W/pass"; chmod 600 "$W/pass"; printf 'a certificate\n' > "$RUN/ca.pem"
out="$("$BIN" init --set "RESTIC_CACERT=$RUN/ca.pem" --set BACKUP_ORDER= --yes </dev/null 2>&1)"; rc=$?
[[ $rc != 64 && $rc != 78 && "$(rdc RESTIC_CACERT)" == "$RUN/ca.pem" && "$(rdc RESTIC_OFFSITE_REPO)" == "rest:https://rest.example:8000/pve1/pbo" \
   && -z "$(rdc BACKUP_ORDER)" && "$out" != *"is not used"* ]] && noguard \
    && ok "answers on a configured rest-server host: RESTIC_CACERT alone is applied (the target step runs, its other values kept); BACKUP_ORDER= keeps auto" \
    || bad "configured rest cacert: rc=$rc $(grep -E 'CACERT|OFFSITE|ORDER' "$RUN/etc/config") $(tail -12 <<<"$out")"
# an SFTP host: another SFTP repo as RESTIC_OFFSITE_REPO is the new target
fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg "RESTIC_OFFSITE_REPO=sftp:pbo@old.example:pbo"
printf 'k-sftp\n' > "$W/pass"; chmod 600 "$W/pass"
out="$("$BIN" init --set RESTIC_OFFSITE_REPO=sftp:pbo@new.example:pbo --ssh-key "$RUN/keys/id_ed25519" --yes </dev/null 2>&1)"; rc=$?
[[ $rc != 64 && $rc != 78 && "$(rdc RESTIC_OFFSITE_REPO)" == "sftp:pbo@new.example:pbo" && "$out" == *"The offsite repo changes: sftp:***@old.example:pbo -> sftp:***@new.example:pbo"* ]] \
   && grep -q '^new.example ssh-ed25519 ' "$W/known_hosts" && [[ "$out" != *"is not used"* ]] && noguard \
    && ok "answers on a configured SFTP host: RESTIC_OFFSITE_REPO=sftp:...@new.example is the new target (its host the default, pinned, the repo replaced after the confirmation's default yes)" \
    || bad "configured sftp new repo: rc=$rc $(grep -E 'OFFSITE|SFTP' "$RUN/etc/config") $(tail -15 <<<"$out")"

# --- a first setup of a remote target through answers: the plan probes no target it cannot reach yet ---
# the strict fake restic needs what the real one needs (a pinned host key,
# the rest-server password, the backend's credentials); the plan only plans
# those files, so it leaves that target out (checked when init runs, once they
# are written), never asks for a key it does not need and records no host key
# on first use anywhere
fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg "RESTIC_BIN=$RUN/bin/restic-strict"
cat > "$RUN/ans/a2" <<EOF
INIT_TARGET_TYPE=sftp
INIT_SFTP_HOST=backup.example
INIT_SFTP_USER=pbo
INIT_SFTP_KEY=$RUN/keys/id_ed25519
INIT_EXPORT=done
INIT_FIRST_BACKUP=n
EOF
chmod 600 "$RUN/ans/a2"
s0="$(sums)"; res=''
out="$(TEST_GUARD_NO_WRITE=1 "$BIN" init --plan --answers "$RUN/ans/a2" </dev/null 2>&1)"; rc=$?
[[ $rc == 0 && "$out" != *"  ask  "* && "$out" == *"not probed in the plan (its host key is pinned in $W/known_hosts only when init runs)"* \
   && "$out" == *"offsite repo sftp:***@backup.example:pbo: checked when init runs"* && "$out" == *"create   $W/pass (0600): a new random DR key"* ]] \
   || res+="plan: rc=$rc $(head -c 1500 <<<"$out"); "
out="$(TEST_GUARD_NO_WRITE=1 "$BIN" init --plan --answers "$RUN/ans/a2" --set INIT_SFTP_PIN=n </dev/null 2>&1)"; rc=$?
[[ $rc == 0 && "$out" == *"trusted on first use (accept-new) only when init runs"* ]] || res+="plan tofu: rc=$rc $(head -c 800 <<<"$out"); "
[[ -z "$(find "$W" -mindepth 1 -print -quit)" && ! -e "$RUN/home/.ssh/known_hosts" && "$(sums)" == "$s0" ]] || res+="the plans wrote: $(find "$W" "$RUN/home/.ssh" -mindepth 1 | head -5); "
out="$("$BIN" init --answers "$RUN/ans/a2" --yes </dev/null 2>&1)"; rc=$?
[[ $rc == 0 && "$out" == *"Setup complete."* && -e "$W/frepos/$(printf '%s' sftp:pbo@backup.example:pbo | tr -c 'A-Za-z0-9._-' '_')/config" ]] \
   && grep -q '^backup.example ssh-ed25519 ' "$W/known_hosts" && [[ "$(rdc RESTIC_SFTP_COMMAND)" == *"UserKnownHostsFile=$W/known_hosts -o StrictHostKeyChecking=yes"* ]] \
   && [[ ! -e "$RUN/home/.ssh/known_hosts" ]] || res+="sftp: rc=$rc $(tail -15 <<<"$out"); "
fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg "RESTIC_BIN=$RUN/bin/restic-strict"
out="$(FAKE_REST_PW="$RPW" "$BIN" init --set INIT_TARGET_TYPE=rest --set INIT_REST_URL=https://rest.example:8000/pve1/pbo --set RESTIC_REST_USERNAME=pve1 \
    --set "RESTIC_REST_PASSWORD_FILE=$W/rest-pass" --rest-pass-file "$RUN/ans/restpw" --set INIT_EXPORT=done --set INIT_FIRST_BACKUP=n --yes </dev/null 2>&1)"; rc=$?
[[ $rc == 0 && "$out" == *"Setup complete."* && "$(cat "$W/rest-pass" 2>/dev/null)" == "$RPW" \
   && -e "$W/frepos/$(printf '%s' rest:https://rest.example:8000/pve1/pbo | tr -c 'A-Za-z0-9._-' '_')/config" ]] || res+="rest: rc=$rc $(tail -15 <<<"$out"); "
fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg "RESTIC_BIN=$RUN/bin/restic-strict"
printf 'AWS_ACCESS_KEY_ID=AKIAEXAMPLE0001\nAWS_SECRET_ACCESS_KEY=s3-secret-example-0001\n' > "$RUN/ans/s3.env"; chmod 600 "$RUN/ans/s3.env"
out="$("$BIN" init --set INIT_TARGET_TYPE=other --set RESTIC_OFFSITE_REPO=s3:https://s3.example/bucket/pbo --env-file "$RUN/ans/s3.env" \
    --set INIT_EXPORT=done --set INIT_FIRST_BACKUP=n --yes </dev/null 2>&1)"; rc=$?
[[ $rc == 0 && "$out" == *"Setup complete."* && "$(stat -c %a "$W/restic.env" 2>/dev/null)" == 600 ]] && grep -q '^AWS_SECRET_ACCESS_KEY=' "$W/restic.env" \
   && [[ -e "$W/frepos/$(printf '%s' s3:https://s3.example/bucket/pbo | tr -c 'A-Za-z0-9._-' '_')/config" ]] || res+="s3: rc=$rc $(tail -15 <<<"$out"); "
[[ -z "$res" ]] && noguard \
    && ok "a first setup through answers of SFTP (the host key pinned), a rest-server with a user and s3: the plan leaves the target it cannot reach yet out (no question, no host key on first use, nothing written), init checks it once its files are written and sets it up" \
    || bad "remote first setup: $res"

# --- the secret files of the answers are read once: a file swapped in later is never used -------------
# (the fake restic swaps another key file in for the one given at its first
# run: the plan's probe, long after the answers were loaded)
fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg "RESTIC_BIN=$RUN/bin/restic-swap"
printf '%s\n' '#!/usr/bin/env bash' '[ -e "$SWAP_FROM" ] && mv -f "$SWAP_FROM" "$SWAP_TO"' 'exec "${0%/*}/restic-rec" "$@"' > "$RUN/bin/restic-swap"; chmod 755 "$RUN/bin/restic-swap"
printf 'DRKEY-first-given-7777\n' > "$RUN/ans/drk1"; printf 'DRKEY-swapped-in-8888\n' > "$RUN/ans/drk2"; chmod 600 "$RUN/ans/drk1" "$RUN/ans/drk2"
out="$(SWAP_FROM="$RUN/ans/drk2" SWAP_TO="$RUN/ans/drk1" "$BIN" init --set INIT_TARGET_TYPE=dir --set "RESTIC_OFFSITE_REPO=$W/offsite" \
    --password-file "$RUN/ans/drk1" --set INIT_EXPORT=done --set INIT_FIRST_BACKUP=n --yes </dev/null 2>&1)"; rc=$?
[[ "$(cat "$RUN/ans/drk1")" == DRKEY-swapped-in-8888 && "$(cat "$W/pass" 2>/dev/null)" == DRKEY-first-given-7777 ]] && noguard \
    && ok "the DR key file of --password-file is read once, where it is checked: a file swapped in at its path later is never used (the key given is written)" \
    || bad "secret read once: rc=$rc $(cat "$W/pass" 2>&1) $(cat "$RUN/ans/drk1") $(tail -8 <<<"$out")"

# --- the audit record keeps no secret of init's arguments -----------------------------------------------
fresh; CFG_PLUGIN="$RUN/plugin/none.pm" cfg
out="$("$BIN" init --set NTFY_TOKEN=tk_x-audit-41 --yes </dev/null 2>&1)"; r1=$?
out="$("$BIN" init --set INIT_TARGET_TYPE=rest --set 'RESTIC_OFFSITE_REPO=rest:https://u:Pw-Secret-77@h.example/r' --set INIT_EXPORT=done --set INIT_FIRST_BACKUP=n --yes </dev/null 2>&1)"; rc=$?
a1="$(jq -c 'select(.command == "init") | .args' "$W/log/audit.jsonl" 2>/dev/null)"
[[ $r1 == 78 ]] && ! grep -rqF -e tk_x-audit-41 -e Pw-Secret-77 "$W/log" && [[ "$a1" == *'"NTFY_TOKEN=<secret>"'* && "$a1" == *'rest:https://***@h.example/r'* ]] \
    && ok "the audit record of pbo init --set masks a secret key's value (KEY=<secret>, also when init refuses it) and a URL's login; neither is anywhere in the log directory" \
    || bad "audit args: r1=$r1 rc=$rc $a1 $(grep -rlF -e tk_x-audit-41 -e Pw-Secret-77 "$W/log")"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
