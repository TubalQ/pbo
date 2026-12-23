#!/usr/bin/env bash
# tests/integration/sftp-server.sh: a real OpenSSH SFTP server for
# tests/integration/sftp.sh. Run as root on a throwaway machine (CI): it adds
# a system user and starts a second sshd.
#
#   sudo tests/integration/sftp-server.sh setup DIR [USER]
#   sudo tests/integration/sftp-server.sh stop DIR
#
# setup: sshd on 127.0.0.1:${PBO_IT_SFTP_PORT:-2222} with its own config, host key and
# pid file in /etc/ssh/pbo-sftp (the machine's own sshd is not touched). The
# account (default pbosftp) logs in with a key only, is chrooted to
# /srv/pbo-sftp and gets sftp only (internal-sftp), as on a Storage Box: its
# directory is pbo/, and repo paths are relative. DIR gets the client key,
# a known_hosts line with the server's host key and DIR/env (the settings the
# test reads), owned by the user that ran sudo. setup refuses outside GitHub
# Actions or a container unless PBO_IT_THROWAWAY=1 says the machine is a
# throwaway one: nothing removes what it made (stop only ends the sshd).
set -euo pipefail
cmd="${1:-}" dir="${2:-}" user="${3:-pbosftp}" port="${PBO_IT_SFTP_PORT:-2222}"
[[ ( "$cmd" == setup || "$cmd" == stop ) && -n "$dir" ]] || { echo "usage: $0 setup|stop DIR [USER]" >&2; exit 64; }
[[ "$cmd" != setup || -n "${GITHUB_ACTIONS:-}" || -f /.dockerenv || -f /run/.containerenv || -n "${container:-}" || "${PBO_IT_THROWAWAY:-0}" == 1 ]] \
    || { echo "$0: refusing to change this machine outside CI or a container (set PBO_IT_THROWAWAY=1 on a throwaway machine)" >&2; exit 64; }
(( EUID == 0 )) || { echo "$0: run as root (sudo), on a throwaway machine" >&2; exit 64; }
etc=/etc/ssh/pbo-sftp chroot=/srv/pbo-sftp
if [[ "$cmd" == stop ]]; then
    [[ ! -f "$etc/sshd.pid" ]] || kill "$(cat "$etc/sshd.pid")" 2>/dev/null || true
    exit 0
fi
[[ -x /usr/sbin/sshd ]] || { echo "$0: no /usr/sbin/sshd (install openssh-server)" >&2; exit 1; }
owner="${SUDO_USER:-root}"
mkdir -p "$dir" /run/sshd
install -d -m 0755 "$etc"
# the account: no password login (sshd treats a locked one, "!", as no login
# at all without PAM: "*" is no password, not locked)
id "$user" >/dev/null 2>&1 || useradd --system --no-create-home --home-dir / --shell /usr/sbin/nologin "$user"
usermod -p '*' "$user"
# the chroot belongs to root and is not writable by anyone else (sshd's
# rule); the account's own directory is below it
install -d -o root -g root -m 0755 "$chroot"
install -d -o "$user" -g "$(id -gn "$user")" -m 0700 "$chroot/pbo"
[[ -f "$etc/host_ed25519" ]] || ssh-keygen -q -t ed25519 -N '' -C pbo-sftp-host -f "$etc/host_ed25519"
rm -f "$dir/client_ed25519" "$dir/client_ed25519.pub"
ssh-keygen -q -t ed25519 -N '' -C pbo-sftp-client -f "$dir/client_ed25519"
install -m 0644 "$dir/client_ed25519.pub" "$etc/authorized_keys"
cat > "$etc/sshd_config" <<EOF
Port $port
ListenAddress 127.0.0.1
HostKey $etc/host_ed25519
PidFile $etc/sshd.pid
AuthorizedKeysFile $etc/authorized_keys
AllowUsers $user
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM yes
Subsystem sftp internal-sftp
Match User $user
    ChrootDirectory $chroot
    ForceCommand internal-sftp
    AllowTcpForwarding no
    X11Forwarding no
EOF
/usr/sbin/sshd -t -f "$etc/sshd_config"
[[ ! -f "$etc/sshd.pid" ]] || kill "$(cat "$etc/sshd.pid")" 2>/dev/null || true
/usr/sbin/sshd -f "$etc/sshd_config"
printf '[127.0.0.1]:%s %s\n' "$port" "$(cut -d' ' -f1,2 "$etc/host_ed25519.pub")" > "$dir/known_hosts"
cat > "$dir/env" <<EOF
PBO_IT_SFTP_HOST=127.0.0.1
PBO_IT_SFTP_PORT=$port
PBO_IT_SFTP_USER=$user
PBO_IT_SFTP_KEY=$dir/client_ed25519
PBO_IT_SFTP_KNOWN_HOSTS=$dir/known_hosts
EOF
chown -R "$owner:" "$dir"; chmod 0600 "$dir/client_ed25519"
# up when it answers with its host key
for _ in $(seq 1 40); do
    ssh-keyscan -p "$port" 127.0.0.1 2>/dev/null | grep -q ssh-ed25519 && { echo "sshd for $user on 127.0.0.1:$port"; exit 0; }
    sleep 0.25
done
echo "$0: sshd did not answer on 127.0.0.1:$port" >&2; exit 1
