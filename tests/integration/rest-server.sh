#!/usr/bin/env bash
export PBO_NO_NOTIFY=1   # tests must never reach a real ntfy server
# tests/integration/rest-server.sh: the append-only setup (ADR 0004) against a
# REAL rest-server: a host that backs up to a server started with
# --append-only, and a janitor on that server that prunes the repo as the
# server's own user.
#
# Not part of tests/all.sh: it adds a system user and starts a server. CI runs,
# on a throwaway machine (setup refuses anywhere else: it needs GitHub
# Actions, a container, or PBO_IT_THROWAWAY=1 set by whoever runs it on a
# machine they can throw away; stop removes none of what setup made):
#
#   sudo tests/integration/rest-server.sh setup DIR   # rest-server on 127.0.0.1:8000
#   tests/integration/rest-server.sh test DIR         # as a plain user (sudo -n for the janitor)
#   sudo tests/integration/rest-server.sh stop DIR
#
# setup: a system user (default pborest) owns the data directory
# /srv/pbo-rest and runs rest-server with --append-only --private-repos and an
# htpasswd file (a bcrypt login for the host, user pve1). The janitor is set
# up as on a real server: this checkout copied to /opt/pbo-it (root's, so the
# server user can run it and not change it), a janitor config
# /etc/pbo-it/janitor.conf (0640 root:<user>, PBO_ROLE=janitor,
# JANITOR_USER=<user>, the repo as a local path) and its directories, owned by
# the server user. DIR gets the host's settings (DIR/env), the login and the
# repo password, owned by the user that ran sudo. Needs restic, rest-server,
# htpasswd (apache2-utils), jq and curl on PATH.
#
# test: Proxmox mocked (tests/mocks), restic and rest-server real:
#  1. pbo init: the offsite repo made through the server (creating is allowed)
#  2. two backups: both snapshots copied to the server
#  3. doctor proves the server refuses deletes (its test DELETE gets a 403)
#  4. the host's own prune leaves the append-only offsite repo alone
#  5. a forget --prune from the host is refused (the snapshots stay), and a
#     DELETE of the repo's config gets a 403
#  6. the janitor prune, started as root as its timer would: pbo drops to the
#     server user, applies the retention on the local path, and leaves no file
#     in the repo owned by anyone else (rest-server could not read it)
#  7. a host backup after the janitor prune, and the janitor's verify
set -uo pipefail
cmd="${1:-}" dir="${2:-}"
[[ ( "$cmd" == setup || "$cmd" == test || "$cmd" == stop ) && -n "$dir" ]] \
    || { echo "usage: $0 setup|test|stop DIR" >&2; exit 64; }
port="${PBO_IT_REST_PORT:-8000}" suser="${PBO_IT_REST_SERVER_USER:-pborest}"
data=/srv/pbo-rest etc=/etc/pbo-it opt=/opt/pbo-it hostuser=pve1

if [[ "$cmd" == stop ]]; then
    (( EUID == 0 )) || { echo "$0: run as root (sudo)" >&2; exit 64; }
    [[ ! -f "$etc/rest-server.pid" ]] || kill "$(cat "$etc/rest-server.pid")" 2>/dev/null || true
    exit 0
fi

if [[ "$cmd" == setup ]]; then
    # first, before anything else: setup adds a user, writes below /etc, /opt,
    # /srv and /var and starts a server, and nothing undoes it
    [[ -n "${GITHUB_ACTIONS:-}" || -f /.dockerenv || -f /run/.containerenv || -n "${container:-}" || "${PBO_IT_THROWAWAY:-0}" == 1 ]] \
        || { echo "$0: refusing to change this machine outside CI or a container (set PBO_IT_THROWAWAY=1 on a throwaway machine)" >&2; exit 64; }
    set -e
    (( EUID == 0 )) || { echo "$0: run as root (sudo), on a throwaway machine" >&2; exit 64; }
    for t in restic rest-server htpasswd curl jq runuser; do command -v "$t" >/dev/null 2>&1 || { echo "$0: $t not installed" >&2; exit 1; }; done
    src="$(cd "$(dirname "$0")/../.." && pwd)"
    owner="${SUDO_USER:-root}"
    mkdir -p "$dir"
    id "$suser" >/dev/null 2>&1 || useradd --system --user-group --no-create-home --home-dir / --shell /usr/sbin/nologin "$suser"
    install -d -m 0755 "$etc"
    install -d -o "$suser" -g "$suser" -m 0700 "$data"
    # the host's login (bcrypt) and the repo password the host and the
    # janitor share
    rest_pass="rest-$(head -c 18 /dev/urandom | base64 | tr -dc 'A-Za-z0-9')"
    repo_pass="repo-$(head -c 18 /dev/urandom | base64 | tr -dc 'A-Za-z0-9')"
    htpasswd -B -b -c "$etc/htpasswd" "$hostuser" "$rest_pass" >/dev/null 2>&1
    chown "$suser:$suser" "$etc/htpasswd"; chmod 0600 "$etc/htpasswd"
    ( umask 077; printf '%s\n' "$rest_pass" > "$dir/rest-pass"; printf '%s\n' "$repo_pass" > "$dir/repo-pass" )
    install -m 0640 -o root -g "$suser" "$dir/repo-pass" "$etc/repo-pass"
    # the janitor's pbo: root's copy, readable by the server user
    rm -rf "$opt"; install -d -m 0755 "$opt"
    cp -R "$src/pbo" "$src/lib" "$src/etc" "$opt/"
    [[ ! -d "$src/templates" ]] || cp -R "$src/templates" "$opt/"
    chown -R root:root "$opt"; chmod -R u+rwX,go+rX,go-w "$opt"
    # its directories, the server user's
    for d in /var/lib/pbo-it /var/log/pbo-it /var/cache/pbo-it; do install -d -o "$suser" -g "$suser" -m 0750 "$d"; done
    {
        printf '%s\n' PBO_CONFIG_VERSION=1 PBO_ROLE=janitor "JANITOR_USER=$suser" LOCAL_REPO=false OFFSITE_ENABLED=true \
            "RESTIC_OFFSITE_REPO=$data/$hostuser/pbo" "RESTIC_PASSWORD_FILE=$etc/repo-pass" \
            STATE_DIR=/var/lib/pbo-it LOG_DIR=/var/log/pbo-it CACHE_DIR=/var/cache/pbo-it LOCK_DIR=/var/lib/pbo-it/lock \
            RESTIC_CACHE_DIR=/var/lib/pbo-it/restic-cache NTFY_URL= NTFY_CREDS_FILE=/nonexistent \
            METRICS_FILE=/var/lib/pbo-it/pbo.prom AUDIT_JSON=/var/log/pbo-it/audit.jsonl \
            KEEP_OFFSITE_DAILY=1 KEEP_OFFSITE_WEEKLY=0 KEEP_OFFSITE_MONTHLY=0 KEEP_OFFSITE_YEARLY=0
    } > "$etc/janitor.conf"
    chown "root:$suser" "$etc/janitor.conf"; chmod 0640 "$etc/janitor.conf"
    # the server: append-only, each user below its own name (--private-repos)
    runuser -u "$suser" -- rest-server --path "$data" --listen "127.0.0.1:$port" --append-only --private-repos \
        --htpasswd-file "$etc/htpasswd" > "$etc/rest-server.log" 2>&1 &
    echo $! > "$etc/rest-server.pid"
    for _ in $(seq 50); do
        code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$port/" 2>/dev/null || true)"
        [[ "$code" == 000 || -z "$code" ]] || break
        sleep 0.2
    done
    [[ "$code" != 000 && -n "$code" ]] || { cat "$etc/rest-server.log" >&2; echo "$0: rest-server did not start" >&2; exit 1; }
    printf '%s\n' "PBO_IT_REST_URL=http://127.0.0.1:$port/$hostuser/pbo/" "PBO_IT_REST_USER=$hostuser" \
        "PBO_IT_REST_DATA=$data/$hostuser/pbo" "PBO_IT_REST_SERVER_USER=$suser" \
        "PBO_IT_JANITOR_CONFIG=$etc/janitor.conf" "PBO_IT_JANITOR_PBO=$opt/pbo" > "$dir/env"
    chown -R "$owner" "$dir"
    echo "rest-server $(rest-server --version 2>/dev/null | head -1) on 127.0.0.1:$port (--append-only --private-repos), data $data, user $suser"
    exit 0
fi

# --- test -------------------------------------------------------------------------------------
cd "$(dirname "$0")/../.." || exit 1
ROOT="$PWD"; BIN="$ROOT/pbo"
pass=0; fail=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }
[[ -r "$dir/env" ]] || { echo "$0: no $dir/env (sudo $0 setup $dir first)" >&2; exit 64; }
for t in restic jq curl sudo; do command -v "$t" >/dev/null 2>&1 || { echo "$t not installed" >&2; exit 1; }; done
# the settings, read as data (KEY=value lines), never run
while IFS='=' read -r k v; do
    case "$k" in PBO_IT_REST_URL|PBO_IT_REST_USER|PBO_IT_REST_DATA|PBO_IT_REST_SERVER_USER|PBO_IT_JANITOR_CONFIG|PBO_IT_JANITOR_PBO) printf -v "$k" '%s' "$v" ;; esac
done < "$dir/env"
URL="$PBO_IT_REST_URL" U="$PBO_IT_REST_USER"
printf 'pbo: append-only against a real rest-server (%s)\n' "$(restic version | head -1)"

RUN="$ROOT/run/rest"; rm -rf "$RUN"
mkdir -p "$RUN"/{conf,bin,home,tmp,sysd} "$RUN/w"
export MOCK_CONF_DIR="$RUN/conf" MOCK_LOG="$RUN/calls" MOCK_SYSTEMCTL_DIR="$RUN/sysd" MOCK_SYSTEMCTL_ENABLED="" HOME="$RUN/home" TMPDIR="$RUN/tmp"
: > "$MOCK_LOG"
install -m 0755 tests/mocks/pct tests/mocks/qm tests/mocks/pvesh tests/mocks/pvesm tests/mocks/systemctl tests/mocks/vzdump "$RUN/bin/"
export PATH="$RUN/bin:$PATH"
printf 'arch: amd64\nhostname: t8001\nrootfs: teststore:8001/vm-8001-disk-0.raw,size=1G\nunprivileged: 1\n' > "$MOCK_CONF_DIR/8001.conf"
W="$RUN/w"
install -m 0600 "$dir/repo-pass" "$W/pass"; install -m 0600 "$dir/rest-pass" "$W/rest-pass"
printf '%s\n' "CACHE_DIR=$W/cache" "LOG_DIR=$W/log" "STATE_DIR=$W/state" "LOCK_DIR=$W/lock" \
    "BACKUP_ORDER=8001" "LOCAL_REPO=true" "RESTIC_CACHE_REPO=$W/repo-cache" "RESTIC_PASSWORD_FILE=$W/pass" \
    "RESTIC_CACHE_DIR=$W/rcache" "RESTIC_ENV_FILE=$W/restic.env" "NTFY_URL=" "NTFY_CREDS_FILE=/nonexistent" "NOTIFY_PVE=false" \
    "PBO_KNOWN_HOSTS=$W/known_hosts" "PBO_CATALOG=$W/catalog/index.json" "VZDUMP_CONF=$W/vzdump.conf" "VZDUMP_LOCK=$W/vzdump.lock" \
    "PVE_STORAGE_CFG=$W/storage.cfg" "PBO_PVE_STORAGE_CFG=$W/storage.cfg" "PBO_PVE_CFS_DIR=$W/pve" \
    "PBO_PVE_LXC_DIR=$W/none-lxc" "PBO_PVE_QEMU_DIR=$W/none-qemu" "PBO_PVE_PLUGIN_PATH=$W/none.pm" \
    "PBO_SYSTEMD_DIR=$W/units" "PBO_PERMS_CONFIG_DIR=$RUN" "PBO_PERMS_PARENTS_TOP=$RUN" \
    "METRICS_FILE=$W/state/pbo.prom" "AUDIT_JSON=$W/log/audit.jsonl" "TR_HISTORY=$W/state/restore-tests.jsonl" \
    "RESTIC_OFFSITE_REPO=rest:$URL" "RESTIC_REST_USERNAME=$U" "RESTIC_REST_PASSWORD_FILE=$W/rest-pass" "OFFSITE_APPEND_ONLY=true" \
    "KEEP_LOCAL=1" "KEEP_OFFSITE_DAILY=1" "KEEP_OFFSITE_WEEKLY=0" "KEEP_OFFSITE_MONTHLY=0" > "$RUN/config"
chmod 600 "$RUN/config"
export PBO_CONFIG="$RUN/config"
# restic straight at the server with the host's login (independent of pbo)
RR() { RESTIC_REST_USERNAME="$U" RESTIC_REST_PASSWORD="$(cat "$W/rest-pass")" RESTIC_PASSWORD_FILE="$W/pass" \
       RESTIC_CACHE_DIR="$W/rcache-it" restic -r "rest:$URL" "$@"; }
nsnap() { RR snapshots --json --tag vmid=8001 2>/dev/null | jq 'length'; }
# the janitor, started as root as its timer starts it: pbo drops to JANITOR_USER
J() { sudo -n env PBO_CONFIG="$PBO_IT_JANITOR_CONFIG" PBO_NO_NOTIFY=1 "$PBO_IT_JANITOR_PBO" "$@"; }

# --- 1. init ---------------------------------------------------------------------------------
out="$("$BIN" --json init </dev/null 2>"$RUN/init.err")"; rc=$?
[[ $rc == 0 ]] && jq -e '.ok == true' >/dev/null 2>&1 <<<"$out" && RR cat config >/dev/null 2>&1 \
    && ok "init: the offsite repo is made through the append-only server" || bad "init: rc=$rc $out $(tail -5 "$RUN/init.err")"

# --- 2. two backups ------------------------------------------------------------------------------
"$BIN" backup 8001 > "$RUN/b1.out" 2>&1 || bad "backup (1): $(tail -8 "$RUN/b1.out")"
sleep 1.1
"$BIN" backup 8001 > "$RUN/b2.out" 2>&1; rc=$?
n="$(nsnap)"
[[ $rc == 0 && "$n" == 2 ]] && ok "backup: two snapshots copied to the server" || bad "backup: rc=$rc offsite=$n $(tail -8 "$RUN/b2.out")"

# --- 3. doctor: the server refuses deletes -------------------------------------------------------------
"$BIN" doctor > "$RUN/d.out" 2>&1
grep -q 'offsite append-only enforced' "$RUN/d.out" \
    && ok "doctor: the server refused its test delete (append-only proved, not assumed)" || bad "doctor: $(grep -iE 'append|offsite' "$RUN/d.out" | head -5)"

# --- 4. the host's prune leaves the offsite repo alone ------------------------------------------
out="$("$BIN" --json prune 2>"$RUN/p.err")"; rc=$?
[[ "$(jq -r '.offsite_skipped // empty' <<<"$out" 2>/dev/null)" == append_only && "$(nsnap)" == 2 ]] \
    && ok "host prune: the append-only offsite repo is left to the janitor (2 snapshots kept)" || bad "host prune: rc=$rc $out $(tail -5 "$RUN/p.err")"

# --- 5. deletes from the host are refused --------------------------------------------------------
RR forget --keep-last 1 --prune > "$RUN/forget.out" 2>&1; rc=$?
n="$(nsnap)"
[[ $rc != 0 && "$n" == 2 ]] && ok "a forget --prune from the host is refused (exit $rc, 2 snapshots before and after)" \
    || bad "forget from the host: rc=$rc snapshots=$n $(tail -5 "$RUN/forget.out")"
code="$(printf 'user = "%s:%s"\n' "$U" "$(cat "$W/rest-pass")" | curl -s -o /dev/null -w '%{http_code}' -K - -X DELETE "${URL}config")"
[[ "$code" == 403 ]] && ok "a DELETE of the repo's config is refused (403)" || bad "DELETE config: HTTP $code"
code="$(curl -s -o /dev/null -w '%{http_code}' -X DELETE "${URL}config")"
[[ "$code" == 401 ]] && ok "without the login the server answers 401" || bad "DELETE without login: HTTP $code"

# --- 6. the janitor prune, as the server's user -----------------------------------------------------
out="$(J --json prune 2>"$RUN/jp.err")"; rc=$?
n="$(nsnap)"
[[ $rc == 0 && "$(jq -r .ok <<<"$out" 2>/dev/null)" == true && "$n" == 1 ]] \
    && ok "janitor prune: retention applied on the server's directory (2 snapshots of one day, KEEP_OFFSITE_DAILY=1: one left)" \
    || bad "janitor prune: rc=$rc snapshots=$n $out $(tail -8 "$RUN/jp.err")"
stray="$(sudo -n find "$PBO_IT_REST_DATA" ! -user "$PBO_IT_REST_SERVER_USER" -print -quit 2>&1)"
[[ -z "$stray" ]] && ok "every file in the repo is still the server user's ($PBO_IT_REST_SERVER_USER): the janitor ran as that user, not as root" \
    || bad "a repo file not owned by $PBO_IT_REST_SERVER_USER after the janitor prune: $stray"
jo="$(sudo -n find /var/lib/pbo-it /var/log/pbo-it -mindepth 1 ! -user "$PBO_IT_REST_SERVER_USER" -print -quit 2>&1)"
[[ -z "$jo" ]] && ok "the janitor's state and log files are the server user's too" || bad "janitor state/log owners: $jo"

# --- 7. after the janitor ------------------------------------------------------------------------------
"$BIN" backup 8001 > "$RUN/b3.out" 2>&1; rc=$?
n="$(nsnap)"
[[ $rc == 0 && "$n" == 2 ]] && ok "a host backup after the janitor prune (the server still reads every file)" || bad "backup after janitor: rc=$rc snapshots=$n $(tail -8 "$RUN/b3.out")"
J verify > "$RUN/jv.out" 2>&1; rc=$?
[[ $rc == 0 ]] && ok "janitor verify" || bad "janitor verify: rc=$rc $(tail -8 "$RUN/jv.out")"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" == 0 ]]
