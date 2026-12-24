# pbo

This backs up Proxmox guests (LXC and QEMU) to an SFTP server (or any other restic
repository) using [restic](https://restic.net/). That's it. It is not trying to be Proxmox Backup
Server, and if PBS works for you, go use PBS.

The point is an encrypted offsite copy without standing up yet another server for it.
restic already does dedup, encryption and incremental backups over plain SFTP, so pbo
is mostly glue: it runs `vzdump`, throws the archive into a restic repo, and pushes it
offsite. Restore does the reverse and feeds the archive to `pct restore` or
`qmrestore`, always into a new VMID. Drive it from `pbo menu`, the individual
commands, or the Proxmox GUI itself (see [Proxmox GUI](#proxmox-gui)).

> This is beta. It backs up and restores real machines and there's a test suite, but
> things still move around, so don't make it the only copy of anything important just
> yet.

## Screenshots

A quick look at the interface before you clone it (rendered from a demo setup with
made-up guests and data). The main menu:

![The pbo main menu](docs/img/menu.svg)

And the status screen, showing both tiers with the next scheduled run:

![Status, both tiers with the next scheduled run](docs/img/status.svg)

## Why restic

restic already solved the hard parts, so there's no reason to reinvent them. It speaks
SFTP itself, so there's no FUSE mount and no rclone in the middle. Everything goes into
one repo no matter how many guests or nodes you have. The repo password is both the
encryption key and the recovery key, so if you lose it the data is gone for good. Keep
a copy somewhere safe.

## Requirements

Nothing exotic:

- A Proxmox host (`pct`, `qm`, `vzdump`).
- `restic` 0.14.0 or newer (`RESTIC_MIN`; a rest-server login needs 0.16.1), `jq`,
  `curl`, `openssl`, `openssh-client`, `acl` (`setfacl`, `getfacl`) and
  `util-linux` (`flock`, `setpriv`, `findmnt`). pbo never compresses: vzdump
  writes uncompressed archives for restic to deduplicate, so `zstd` is not needed. `install.sh` installs whatever's
  missing and refuses a restic older than the config needs; `pbo doctor` checks both.
- A restic repository: an SFTP target you can log into with a key (Storage Box paths
  are relative because the account is chrooted, which is expected), a rest-server
  (append-only, see below), a local or mounted directory, or any other restic backend
  (S3, B2, Azure, GCS, rclone, ...), whose credentials go in `RESTIC_ENV_FILE`.

## Compatibility

What the test suite and CI cover, and what has not been tested. `pbo doctor --report`
prints the same facts about your host (versions, filesystem, backend types, tools; no
host name, URL, path or secret), for a bug report.

| Area | Tested | Not tested |
|---|---|---|
| Proxmox VE | The Proxmox integration (`pbo integrate`, the storage plugin) needs pve-manager >= 9.2.29 and libpve-storage-perl >= 9.1.18 (install.sh checks them); `tests/integration/` runs on a real PVE host (9.3 for the 0.7.0 release). On a fresh PVE 9.3.1 node (0.7.2): both packages and install.sh from zero without a terminal, `pbo init` from an answers file, from flags and its guide rerun with Enter (nothing changed), the integration both and integrated (the first backup as a PVE task, ingested), the plugin's restore and its Add, Edit and Remove through the API the GUI uses, a notification delivered through Proxmox's default matcher, the package refusing removal while its storage is in use, and the upgrade from 0.6.0 of a set-up node (config, storage.cfg, vzdump.conf and timers byte for byte the same). CI runs every suite against mocks of `pct`, `qm`, `vzdump`, `pvesh`, `pvesm` and stub PVE perl modules. | PVE 8 and older. Standalone mode only uses `pct`, `qm` and `vzdump` and may work there, but no release is tested on it. |
| restic | The suites pin one release (0.18.0, see `.github/workflows/ci.yml`) and use real local repositories; the SFTP job also runs with `RESTIC_MIN` (0.14.0), and the rest-server job with 0.16.1, the oldest a rest-server login runs with. | The versions in between, and the suites themselves on anything but the pinned release. |
| Install layouts | Both: install.sh (`/usr/local/lib/pbo`) and the .deb (`/usr/lib/pbo`); every systemd unit is checked in each layout. | Other prefixes. |
| CACHE_DIR filesystem | ext4-like filesystems with POSIX ACLs, a filesystem without ACL support (mocked), the ACL mask, an unprivileged CT's mapped root passing the parents (as root). | ZFS with `acltype=posixacl`, btrfs and xfs on real hardware; NFS and CIFS (a cache move refuses them unless `--force`; a cache that is already there, or an empty one set with `config set`, is not checked, and ACLs and renames there are untested). |
| Backends | Local directory repositories (real restic). `tests/integration/pve.sh` runs backup, restore and prune on a PVE host and, with a janitor, the append-only path against a real rest-server. `RESTIC_ENV_FILE` is checked to reach restic and nothing else. SFTP against a real OpenSSH server in CI (`tests/integration/sftp.sh`; an account chrooted with sftp only, as on a Storage Box; restic 0.14.0 and 0.18.0): init, backup and the copy offsite, list, fetch byte for byte, verify reading every pack, prune, doctor, the DR export, `pbo init`'s target step (the host key pinned, the login tested, the ssh command written and read back) and a pinned host key that is not the server's (refused). | A Storage Box itself (its snapshots, its limits), S3, B2, Azure, GCS, rclone and the other restic backends against real services. |
| Guests | Containers, privileged and unprivileged, with and without fuse: backup, restore to a new vmid, the restore test that boots an isolated copy, and through the storage plugin the Proxmox GUI restore and Show Configuration (`tests/integration/pve.sh`, `pve-storage.sh --full`). VMs (QEMU): `tests/integration/pve.sh` backs up a throwaway VM (`.vma`), restores it to a new vmid and checks a marker on its disk. On a PVE 9.3 host, a running VM (Fedora, QEMU guest agent, no network): the backup in snapshot mode (the agent freezes and thaws its filesystems), `pbo restore` to a new vmid that boots and holds the marker written before the backup, `pbo test-restore` that boots the copy and gets the agent's answer, and through the storage plugin Show Configuration and a restore of the `.vma` with the API the GUI uses, which boots with the marker. | A VM without the guest agent in the restore test: only that it started is proven. A VM on another cluster node. |
| Clusters | Which node backs up which guest, from mocked cluster views; the cluster-shared config (`/etc/pve/pbo/config`); per-node storage ids, `pbo integrate` and job ownership with a mocked member list of one and three nodes. | A real multi-node cluster. |
| Time zones | Archive names, the catalogue's times and the timers' next run under UTC, +05:30 and -03:00; retention, which restic plans by the local day each snapshot recorded, with snapshots taken in each of those zones. | Daylight-saving transitions. |
| Users | The suites run as a plain user in CI; run as root they also cover owners, `setpriv` and `chown`. | |

## Install

Two ways in, one end: the installation copies files and sets nothing up. It finishes
with a short status block (the version, "Not configured.", which timers run, "Next:
pbo init"), enables no timer and leaves the Proxmox integration alone. `pbo init` does
the setup.

From pbo's apt repository, signed with the key `B7A9 6A8D B1D1 217E 8332 E726 B0B7
819F 481F B306` (see [SECURITY.md](SECURITY.md), "Supply chain"); apt keeps pbo up to
date from then on:

```bash
curl -fsSLo /usr/share/keyrings/pbo-archive-keyring.pgp https://tubalq.github.io/pbo/apt/pbo-archive-keyring.pgp
gpg --show-keys /usr/share/keyrings/pbo-archive-keyring.pgp   # check the fingerprint above
cat > /etc/apt/sources.list.d/pbo.sources <<'EOF'
# pbo's apt repository: stable (the releases); testing adds the release candidates
Types: deb
URIs: https://tubalq.github.io/pbo/apt
Suites: stable
Components: main
Signed-By: /usr/share/keyrings/pbo-archive-keyring.pgp
EOF
apt update
apt install pbo pbo-archive-keyring   # pbo-pve-storage too for the Proxmox integration
pbo init
```

`pbo-archive-keyring` then owns the key and that source file (the file is the
package's, line for line, so dpkg takes it over without asking; the suite `testing`
adds the release candidates). Or the packages of a
[release](https://github.com/TubalQ/pbo/releases) by hand (built by CI,
`packaging/build-deb.sh` builds the same locally; each has a `.sha256`):

```bash
apt install ./pbo_<version>_all.deb               # pulls restic, jq, curl, ...
apt install ./pbo-pve-storage_<version>_all.deb   # optional: the Proxmox integration
pbo init
```

`pbo` installs to `/usr/lib/pbo` and is all a standalone host needs.
`pbo-pve-storage` adds the Proxmox integration: the storage plugin (the storage type
`pbo`, see [Proxmox GUI](#proxmox-gui)), the vzdump hook and the catalogue units.
Installing it changes nothing in storage.cfg or vzdump.conf; `pbo init` offers the
integration once it is there. Purge leaves `/etc/pbo` alone (the DR key lives there).
Releases are signed tags; see `CHANGELOG.md`.

Or from a clone:

```bash
git clone https://github.com/TubalQ/pbo
cd pbo
sudo ./install.sh                         # standalone; --integration both also installs the integration's files
```

It goes into `/usr/local`, asks nothing, and on a terminal ends with "Run pbo init now?
[Y/n]".

Upgrading changes the program files only, by either way: the config, the timers and
the integration stay as they are, and a configured host needs no `pbo init` after it
(its status block says "Next: pbo doctor"). From 0.6, one thing changes for scripts:
`pbo setup` no longer reads answers piped to it (they would land on the wrong
questions, the order changed); it refuses (64) and names `pbo init --answers FILE
--yes`, described below.

Upgrading from 0.5: pbo 0.6 reads the config instead of running it, and refuses a
config with shell code in it. Check yours first; the steps are in RUNBOOK,
"Upgrading to 0.6".

From 0.7.6, for scripts: `pbo backup`, `run-schedule`, `backup-host` and `ingest`
no longer create a repo that is missing (they stop with 69; run `pbo init` or `pbo
init --repos-only` first); a usage error (64), or any command run on a terminal,
sends no alert (run it without one, `</dev/null`, to get one); `pbo backup-host`
refuses any argument but `--queue` (64); and `install.sh` no longer makes the
`lxc-offsite` link (the old name). A link an older install left still runs pbo;
remove it once no script calls it.

Both ways install the manual pages, `man pbo` (every command, its flags and the
exit codes) and `man pbo.conf` (every config key, and the answer keys of `pbo
init`), and bash completion for the commands, their flags, the config keys and
their values, this node's guests and their snapshot times (`pbo restore 101
<Tab>`).

Removing: the packages with `apt remove` (the prerm of `pbo` disables every pbo
timer first; that of `pbo-pve-storage` refuses while a `pbo` storage or the hook
line is configured, then stops the catalogue mount and disables its timer). An
install from a clone ends with the steps that remove it, in order: `pbo timers
disable all` first (so no timer starts a removed program), `pbo integrate
disable`, then the files it installed (the program, the units and their drop-in
directories, the plugin, the manual pages, the completion, the logrotate file, an
`lxc-offsite` link an older install left) and `systemctl daemon-reload`, and on a
single node the notification templates in
`/etc/pve/notification-templates/default/` (a cluster shares them). `/etc/pbo`
stays either way: the DR key lives there.

## Quick start

```bash
pbo init          # the whole setup, step by step; safe to run again
pbo init --plan   # what each step would do; writes nothing
```

`pbo init` on a terminal walks through one setup, in this order:

1. **Preflight** (read only): root, Proxmox VE and the node, the versions, the config,
   repos, DR key and mode, and whether this is a first setup or a rerun ("nothing
   changes unless you say so").
2. **Offsite target**, by type:
   - an **SFTP server**, any host (IPv6 too), port, user and key: the repo is
     `sftp:<user>@<host>:<path>`. It generates an SSH key if you don't have one, shows
     how to install it on the server, pins the server's host key and tests the
     connection before it writes anything; a login that fails stops init there (exit
     69: fix the server side and run `pbo init` again). The ssh command
     (`RESTIC_SFTP_COMMAND`) is written only when the port, the key, the pinned host
     key, options of your own (a `ProxyJump`, kept) or a host key ssh has not seen yet
     needs it. That command has keepalives and BatchMode (`-o ServerAliveInterval=30
     -o ServerAliveCountMax=4 -o BatchMode=yes`): a connection that dies mid-upload
     ends after about two minutes instead of hanging the night's run, and a lost key
     fails at once instead of waiting at a password prompt. A Storage Box is
     recognised by its host name (port 23, the account as the user, and whether the
     box takes snapshots);
   - a **rest-server** (URL, user, a password file, append-only or not);
   - a **local or mounted directory**;
   - **another restic backend** (`s3:`, `b2:`, `azure:`, `gs:`, `swift:`, `rclone:`):
     you give the repository string, it names the variables that backend reads and
     writes them to `RESTIC_ENV_FILE` (0600; read without echo, never shown).
3. **DR key**: it never overwrites an existing one, and it checks the target first. A
   repo that is already there (another node made it, or you restore after a loss)
   gets no new key: init asks for that repo's key (a file, the export of `pbo key
   export`, or typed without echo) and keeps it only once it opens the repo (78
   otherwise).
4. **Cache**: it lists the local filesystems with their free space, suggests the one
   with the most (`<mount>/pbo-cache`; the default on a first setup, a hint after
   that), and warns when the root filesystem is smaller than 1.5 times your largest
   guest (all its disks). The directory is set with `pbo config set CACHE_DIR`, so a
   cache that already holds data is moved, after you have seen the plan.
5. **Repos**: creates or checks them (`pbo init --repos-only`), and records each
   repo's id. Only init creates a repo: a backup that finds none (a disk not
   mounted) stops with 69, and one that finds another repo at the same place
   stops with 78 until init takes it.
6. **Guests**: `auto` or a list (skipped in integrated mode, where the Proxmox backup
   jobs choose).
7. **Backup mode, retention and ntfy**, behind one "Adjust ...? [y/N]": Enter skips all
   three and changes nothing.
8. **Proxmox integration**, when `pbo-pve-storage` (or `install.sh --integration`)
   put the plugin there: both by default on a first setup, the mode in use on a
   rerun. It goes in two steps: the node is made ready (`pbo integrate prepare`,
   after you have seen its dry run; when vzdump.conf already runs a hook of your
   own, it asks whether to move it into the chain, `--chain-hook`, no by default,
   see [Proxmox GUI](#proxmox-gui)), then the storage is added, now (`pbo integrate
   register`, which runs `pvesm add`) or by you in the GUI (`--gui` prints what to
   enter). Either prints the Proxmox backup job to create. pbo never creates
   backup jobs itself.
9. **Notifications** (read only): whether the notification templates are in place,
   and which matchers of this node's notifications.cfg a pbo warning or error
   reaches, with their targets, or that none does. It never writes
   notifications.cfg.
10. **Schedule and timers**, through `pbo timers enable`: on a first setup the
    default set (pbo.timer, pbo-prune.timer, pbo-verify.timer; pbo.timer in
    integrated mode too, it runs the ingest sweep and the catalogue refresh) with
    yes as the default; pbo-test-restore.timer is a question of its own with no as
    the default, because it boots a copy of a guest, and so is pbo-host-backup.timer
    (the daily `pbo backup-host`), no by default on every run. On a rerun every timer stays as
    it is unless you say otherwise.
11. **Export the DR key** (`pbo key export`): show it, or write it to a file
    (`/root/pbo-dr-key-<node>.txt` suggested). Don't skip this: it is the only thing
    that can decrypt the offsite data. Store it off the host.
12. **First backup**, yes by default on a first setup: standalone and both start
    pbo.service in the background (`journalctl -fu pbo.service`, `pbo status` to
    follow it); integrated mode offers one guest as a Proxmox task (no by default).
13. **Check**: `pbo doctor --fix` and a summary (the target, masked, the cache, where
    the key lives, the guests, the mode, each timer and its next run, the commands of
    a first restore). Until pbo.timer's first scheduled run after a first setup (plus
    12 hours; a fixed window in integrated mode) doctor reports a guest without a
    snapshot as a warning, not a failure.

Run it again whenever you want to change something: every question offers the current
setting and Enter keeps it, a configured offsite repo is kept unless you choose to
change it, and an answer that keeps a setting writes nothing. Enter all the way
through leaves the config, storage.cfg, vzdump.conf and the timers as they were.
Numbers, choices and schedules are checked against the config schema and asked again
until they are valid; all changes go through `pbo config set`. The end of the input
stops init at that question (exit 64). It says "Setup complete" and exits 0 only when
every step worked; otherwise it names what failed and exits with the first failure's
status (64 usage or short input, 69 target unreachable or a doctor FAIL, 75 locked or
a cache move running, 78 config, key or permission error). One init runs at a time.

The one thing it can't do for you is get the public key onto an SFTP server — it prints
the key and the exact command, you run that once, and the connection test confirms it
took.

**Without a terminal** (provisioning, a second node), the same steps take their
answers from a file of `KEY=value` lines, flags, or the defaults, and secrets only by
path:

```bash
pbo init --answers /root/pbo-answers --plan    # each decision, its answer and where it comes from
pbo init --answers /root/pbo-answers --yes
pbo init --set RESTIC_OFFSITE_REPO=/mnt/backup/pbo --password-file /root/pbo-dr-key.txt --yes
```

The keys are the config keys init sets plus a few `INIT_*` names for its own questions
(`INIT_TIMERS`, `INIT_FIRST_BACKUP`, ...); `pbo init --plan` lists the ones it would
ask. The file must belong to root, be closed to others and to group writes (no
`mode & 027`) and lie outside `/etc/pbo`. Without `--yes` init prints the plan and exits 64. `pbo init` with no
terminal and no answers (or with `--json`, as `pbo job start init` runs it) only
creates or checks the repos, as in 0.6.

To turn timers on or off later:

```bash
pbo timers enable default        # pbo.timer, pbo-prune.timer, pbo-verify.timer
pbo timers enable test-restore   # the weekly restore test (boots a copy of a guest)
pbo timers disable test-restore
pbo timers enable host-backup    # the daily host backup (off unless you enable it)
```

The times are config keys (`SCHEDULE_BACKUP`, 05:00 daily; `SCHEDULE_PRUNE`, Sunday
06:30; `SCHEDULE_VERIFY`, Wednesday 10:00; `SCHEDULE_TEST_RESTORE`, Saturday 10:00;
`SCHEDULE_HOST_BACKUP`, 04:30 daily; see RUNBOOK, "Changing the schedule"); the unit files keep the defaults.
Why init works this way, and why nothing else turns a timer on: [ADR
0010](docs/adr/0010-init-entry-point-and-timers.md).

Then `pbo doctor` any time to check the repo is reachable, the timer is on, the
DR key is 0600, the last integrity check passed, the config has no unknown keys, and
every guest has a recent snapshot. It also checks the permissions of pbo's
directories and files against one table, which `pbo doctor --fix` applies (see
[Configuration](#configuration)).

## Notifications

`NOTIFY_LEVEL` decides what is sent: `fail` (default) only failures, `warn` also
warnings (a test-restore throwaway left behind, an old key still valid on an
append-only offsite after `rotate-key`), `all` also every successful run.
(`NTFY_ON_SUCCESS=true` from older configs still works and means `all`.) Two ways out:

- **Proxmox's notification system** (default when no ntfy is set up). pbo hands its
  events to the same targets and matchers as the cluster's own alerts, so they end up
  wherever those go: mail, Gotify, a webhook. Failures are severity `error`, and every
  event has the fields `type=pbo` and `hostname=<node>`, so a matcher with
  `match-field exact:type=pbo` can route them separately. `install.sh` and the `pbo`
  package put pbo's templates in `/etc/pve/notification-templates/default/`
  (cluster-wide; `pbo doctor --fix` puts back a missing one).
- **ntfy**, with `NTFY_URL`/`NTFY_TOPIC` (and `NTFY_TOKEN` for a server that needs
  one) in the config, or in a separate file, `NTFY_CREDS_FILE` (default
  `/etc/pbo/ntfy.creds`): `KEY=VALUE` lines with `NTFY_URL`, `NTFY_TOKEN` and
  `NTFY_TOPIC`, read with the same strict reader as the config (nothing in it is
  run; a line it refuses for one of those keys, a line that is no assignment,
  or a quote that runs on into the next line leaves the whole file unused, and
  doctor says why). What the config sets wins, key by key. A file that other
  tools sending to the same server already use can be shared: point
  `NTFY_CREDS_FILE` at it and, when its topic is under another key, name that
  key in `NTFY_CREDS_TOPIC_KEY` (`NTFY_CREDS_TOPIC_KEY=NTFY_TOPIC_ALERTS`); other
  keys in it are ignored, and a line of another key that the reader refuses
  (an unquoted value with spaces, as systemd's `EnvironmentFile=` allows) is
  skipped with a doctor warning. Keep it 0600, or 0640 when it sits outside
  `/etc/pbo` and the other tools read it through its group (`/etc/pbo` itself
  stays 0700; doctor checks, `doctor --fix` fixes).

`NOTIFY_PVE=true` uses both, `false` only ntfy. `pbo notify-test` sends one warning
through whatever is active, and `doctor` warns if nothing would alert at all.

What alerts, and what does not:

- **One alert per run.** A nightly `run-schedule` sends one summary (which
  guests failed, the first reason), never one per guest besides it; an error
  in a backup that worked (a guest left down after a stop-mode backup) is
  part of that summary. A run stopped by SIGTERM (its unit's time limit, a
  shutdown, `systemctl stop`) exits 143 with an error and an alert.
- **No alert for a mistyped command** (a usage error, exit 64), and none for a
  command run on a terminal or from the menu: the person running it sees the
  error there. Timers, jobs, a PVE backup job's hook, cron and scripts
  without a terminal alert as before.
- **Missing backups (a dead man's switch).** `pbo verify --scheduled` (the
  verify timer) and `pbo catalog refresh --alert-stale` (the catalogue timer
  of the Proxmox integration) alert when a guest of the backup set has no
  backup newer than `DOCTOR_MAX_AGE` (48 h), whatever the reason: a timer that
  was disabled, a node that was down, a PVE backup job that was turned off.
  The check runs on each run of its timer: with the Proxmox integration that
  is the catalogue timer, every 15 minutes; standalone it is only
  `pbo-verify.timer`, weekly by default (`SCHEDULE_VERIFY`), so a stall can
  stay silent for up to `DOCTOR_MAX_AGE` plus a week. For daily coverage
  standalone, set `HEARTBEAT_URL` or a more frequent `SCHEDULE_VERIFY`. The
  alert repeats at most once a day for the same guests;
  `FRESHNESS_ALERT=false` turns it off.
- **A dead host cannot alert itself.** `HEARTBEAT_URL` (empty by default) is
  pinged after each `run-schedule` that succeeded; a monitor outside the host
  (healthchecks.io, Uptime Kuma's push monitor, ...) reports a missed
  check-in. It is per node: one check URL per node, set in the node's local
  config (pbo ignores it in the cluster-shared config, where the check-ins of
  the other nodes would hide one that stopped). The URL is a secret: it is
  read on curl's standard input, never logged.

## Metrics and audit log

pbo writes a Prometheus textfile after every run-schedule, verify, prune and
manual backup, to `METRICS_FILE` (default `/var/lib/pbo/pbo.prom`). Point it into
node_exporter's textfile directory and it gets scraped with everything else:

```bash
pbo config set METRICS_FILE /var/lib/prometheus/node-exporter/pbo.prom
```

Per guest it reports the newest snapshot's time, duration, archive size and bytes
added (read from the snapshot summaries restic already keeps, so nothing extra runs
during the backup), plus snapshot counts, whether the repo answered, and the last
run-schedule/verify/prune with success, duration and failed guests. `pbo metrics`
prints the same. A useful alert:

```
time() - pbo_guest_last_backup_timestamp_seconds > 36*3600
```

Every pbo command also lands in `LOG_DIR/audit.jsonl`, one JSON object per line:
who ran it (`SUDO_USER` or the user), the arguments, node, exit code, duration, and
whether it only read. Restores and test-restores add an event line with the details.
The file is 0600 and logrotate keeps two years of it.

```bash
jq -c 'select(.read_only==false) | {time,user,command,args,exit}' /var/log/pbo/audit.jsonl
```

## Per-guest policy

Set it on the guest in Proxmox, as tags (GUI, or `pct set <id> --tags "..."`), and it
follows the guest when it moves to another node:

| Tag | Effect |
|---|---|
| `pbo-skip` | Left out of the nightly run. `pbo backup <id>` still works, with a warning. `doctor` lists it as skipped. |
| `pbo-stop` | vzdump `--mode stop` for this guest, like `VZDUMP_STOP_VMIDS`. |
| `pbo-keep-daily-N` | Offsite retention for this guest. Any subset of daily/weekly/monthly/yearly; |
| `pbo-keep-weekly-N` | the rest come from `KEEP_OFFSITE_*`. |
| `pbo-keep-monthly-N` | |
| `pbo-keep-yearly-N` | |

The keep tags are copied into each snapshot (`keep=d30.m12`), and prune reads them
from there. So a janitor that can't see Proxmox applies them too, and they still hold
after the guest is destroyed. The newest snapshot decides: change a tag and it counts
from the next backup. A policy that adds up to nothing keeps the newest snapshot
rather than deleting them all. The cache tier stays on `KEEP_LOCAL`.

Retention counts per guest (its `vmid` tag), not per snapshot path: when a guest's
snapshots lie under more than one path (after a cache move, or a host backup whose
path list changed), they are retained as one guest, and `pbo doctor` names such a
guest. `RETENTION_GROUP_BY=paths` keeps the 0.5 grouping, under which a guest's old
path keeps its last snapshots for ever; it is deprecated and goes in 0.8 (`pbo doctor` warns). `pbo --dry-run prune` and `pbo list --reasons`
show the plan prune would carry out.

## Integrity checks

`restic check` alone only checks structure. Reading the data back is what catches
bit rot or a provider quietly losing a pack, and reading all of it over SFTP every
week is expensive. `pbo verify --scheduled` reads the next 1/`VERIFY_ROTATE` slice
each run instead, so with the default of 12 and the weekly `pbo-verify.timer` every
pack is read about once a quarter. A failed slice is read again next time. `doctor`
shows when the last verify ran and fails if it failed.

```bash
pbo timers enable verify   # Wed 10:00 (pbo init enables it on a first setup)
```

On a janitor the same runs daily against local disk (`VERIFY_ROTATE=30`).

## Restore tests

Verify proves the bytes are intact; only a restore proves the guest comes back.
`pbo test-restore <vmid>` restores the newest snapshot to a throwaway vmid
(9000-9099, free cluster-wide, locked while in use) with its network removed,
autostart off and nothing bound to the host, boots it, waits until it answers, and
destroys it. "Answers" means `pct exec` works for a container and the qemu guest
agent replies for a VM; a VM without a configured agent can only be proven to be
running, and the record says so (`respond_check: "running"`).

`pbo-test-restore.timer` runs `test-restore --scheduled` every Saturday,
`TR_PER_RUN` guests per run, in this order: a guest whose latest test failed (at most
one per run), then never-tested guests, then the one tested longest ago. With one guest a week, a dozen guests are each tested about
once a quarter.

```bash
pbo timers enable test-restore                 # Sat 10:00, off unless you enable it
pbo restore-report                             # the evidence, last 90 days
pbo --json restore-report --days 365
```

Every test, manual or scheduled, is appended to `/var/lib/pbo/restore-tests.jsonl`
(not rotated): which guest, which snapshot (id, time, age, repo tier), where it was
restored, and each stage (fetch, restore, start, respond, `check` when the guest has
`TR_CHECK` entries, cleanup; `restricted` with `--restricted`) with its duration
and result. After each test `/var/lib/pbo/restore-report.{json,txt}` is rewritten with
the history of the window plus coverage: guests tested OK, guests whose latest test
failed, guests never tested. That file is the one to hand an auditor.

A failed test alerts like any failure and stays a `doctor` FAIL until that guest
passes again (`pbo test-restore <vmid>`). `doctor` also warns when the last test is
older than `TR_MAX_AGE` (21 days) and when a throwaway guest was left behind by a
crash (they are tagged `pbo-throwaway`). Metrics:
`pbo_guest_last_test_restore_{timestamp_seconds,success,duration_seconds}` per guest.

The throwaway needs room on `TR_STORAGE` (default: the first active storage for that
guest type) and the archive is extracted under `CACHE_DIR` first, so plan for the
biggest guest twice.

A guest that boots can still have a service that does not start (a database whose
files were broken at the dump). `TR_CHECK` (off by default) names checks per guest,
run inside the booted copy once it answers:

```bash
pbo config set TR_CHECK "101=port:5432 101=unit:postgresql.service 102=exec:/usr/local/bin/healthcheck"
```

`port:<n>` passes when the guest's own TCP table shows the port listening (the copy
has no network), `unit:<name>` when `systemctl is-active` says so, `exec:<path>` when
that program exits 0. Containers run them with `pct exec`, VMs through the guest
agent. Each check gets `TR_WAIT_TRIES` tries, `TR_WAIT_SLEEP` seconds apart, and
each try at most `TR_CHECK_TIMEOUT` seconds (60 by default): a check that hangs
counts as failed ("timed out") instead of holding the test. A failed
check fails the test at the stage `check` (after `respond`, before `cleanup`); every
result is in the record (`checks`), the text report and the alert, and `doctor` warns
about an entry that is no check.

## Clusters

There's no cluster mode to set up. Install it on every node and each node backs up its
own guests into the same repo, the same way Proxmox's own backup jobs work. No
coordinator, no node reaching across to another over SSH.

```bash
sudo ./install.sh                    # or the packages
pbo init                             # the same target: the repo is there, so init asks for its key
```

With `BACKUP_ORDER=auto` each node works out its own guests. Move a guest to another
node and that node backs it up on the next run; restic tags snapshots by vmid, so the
history isn't lost. With an explicit `BACKUP_ORDER` list, a guest of the node that
the list leaves out, that no Proxmox backup job owns and that is not tagged
`pbo-skip` is backed up by nothing: `doctor` warns about it, `pbo guests` shows it
as `NOT COVERED`, run-schedule logs it and adds it to its alert, and the metric
`pbo_guests_not_covered` counts it. Tag it `pbo-skip` if that is meant.

A few things worth getting right:

- Use the same repo password on every node, in `/etc/pbo/restic-pass`. Keep it out of
  `/etc/pve`, since pmxcfs replicates that directory in cleartext, which defeats the
  point.
- To edit the config once instead of N times, put the non-secret parts in
  `/etc/pve/pbo/config` and let pmxcfs sync it. The local file still holds the password
  and wins on conflicts.
- Prune from one node only, since it takes an exclusive lock. Set `PRUNE_OWNER` to pin
  it to a node: the prune timer runs `pbo prune --if-owner`, which skips on every
  other node. A name no node of the cluster has (a typo, a renamed node) would
  make every node skip, so it fails with 78 and alerts instead, and doctor
  warns.
- Give the nodes different backup times (`pbo config set SCHEDULE_BACKUP "*-*-*
  03:00:00"` on one, another time on the next): they share one repo, and restic's
  lock and the uplink are shared too. Set it in each node's local config: a
  schedule written with `--shared` reaches every node's config, but only the node
  that ran the command rewrites its timer (the others need `pbo timers apply`).
- With the Proxmox integration each node gets its own pbo storage, `pbo-<node>`,
  limited to that node and pointing at that node's spool (a single node keeps the id
  `pbo`), and the Proxmox backup jobs are made per node, each on its node's storage.
  A cluster that turned the integration on before 0.6 keeps its `pbo` storage; doctor
  suggests the move. Both are in RUNBOOK, "In a cluster".

## Commands

The short list; `pbo help` prints every command with all its flags (and
`tests/docs.sh` checks that the parser takes each one).

```
pbo [global flags] <command> [arguments]

Global flags:
  --json              machine-readable output
  --dry-run           show what would happen, do nothing
  -h, --help          the full command list
  -V, --version       the version

Commands:
  init [--repos-only] [--plan]
                              the whole setup, step by step on a terminal (safe to re-run: Enter
                              keeps each setting); without one, with --json or --repos-only: create
                              or verify the repos only; --plan: what each step would do, nothing written
  init --answers <file>|- [--set <KEY>=<value>] [--yes]
  init --set <KEY>=<value>... [--password-file <file>] [--rest-pass-file <file>] [--env-file <file>] [--ssh-key <file>] [--dr-key-stdin] [--yes]
                              the same steps without questions; a secret only by path (or stdin)
  setup                       the same as init (an alias)
  menu                        interactive prompt
  backup [--queue] <vmid>     back up one guest (--queue: wait for the lock instead of failing)
  preflight <vmid>            run the preflight checks only
  run-schedule [--stream|--batch]   back up this node's guests
  status                      lock holders and recent job logs (--json: also the active jobs)
  job start <command> [args]  run an action in the background, prints the job id
  job list [--limit N] | show <id> | log <id> [--from N] [--follow] | cancel <id>
  policy get <vmid>           a guest's pbo policy (skip, stop mode, own retention)
  policy set <vmid> [--skip on|off] [--stop on|off] [--keep d30.w8.m12.y2|default]
  doctor [--fix [--fix-parents]] [--perms-only]
                              health check; --fix applies the permission table and the timer
                              drop-ins first (see Configuration)
  doctor --report             the environment for a bug report (no host name, URL, path or secret)
  guests                      every guest: policy, newest snapshot, staleness, last restore test
  timers                      the pbo timers: enabled, schedule and its source, next and last run
  timers apply                write the timers' schedule drop-ins from the config (SCHEDULE_*)
  timers enable default|<name>...
                              enable and start timers: default is backup, prune and verify (on a
                              janitor its own timer, run as JANITOR_USER); the restore test and
                              host-backup only by name
  timers disable all|default|<name>...
                              disable and stop timers
  config [show]               the effective configuration (secrets never shown)
  config list [--all] | get <KEY> | template [--role host|janitor]
  config check [--file F [--shared]] [--role host|janitor] [--compare-bash]
                              read the config the way pbo does, list what it refuses or warns about
  config set <KEY> <VALUE> [<KEY> <VALUE>...] [--shared] [--yes] [--force]
  config unset <KEY>... [--shared] [--yes]
                              change the config (checked, quoted, comments and mode kept)
  config migrate [--check] [--yes]
                              rewrite deprecated keys to what replaces them (nothing pbo does changes)
  config set CACHE_DIR <dir> [--yes] [--keep-old] [--fix-parents] [--verify-data] [--force]
  config set CACHE_DIR <dir> --resume|--abort
                              move the cache with its data (see Moving the cache directory)
  version                     pbo, restic and JSON contract versions
  notify-test                 send a test alert through every active backend
  metrics [--no-write]        Prometheus metrics (also rewrites METRICS_FILE)
  list [--reasons] [vmid]     snapshots in the read repo (--reasons: why each is kept)
  usage                       repo size, dedup ratio, snapshot count
  fetch <vmid> <ts> [--tier cache|offsite]
                              extract+verify a snapshot into CACHE_DIR/fetch-<vmid>; it stays
                              there until you remove it (the output says how)
  restore <vmid> <ts> --to N [--storage S] [--yes] [--start] [--keep-network] [--tier cache|offsite]
                              restore to a new vmid (without --yes: only the plan); the copy
                              is isolated unless --keep-network (disaster recovery, refused
                              while the original exists); falls back to the other tier
  restore <vmid> <ts> --to N [--storage S] [--yes] [--start] [--isolate] [--restricted]
                              for scripts: --isolate names the default; --restricted refuses a
                              privileged container and --keep-network (see Proxmox GUI)
  verify [--scheduled]        restic integrity check (both tiers); --scheduled reads 1/N of the data
                              and alerts on guests without a fresh backup (DOCTOR_MAX_AGE)
  prune [--if-owner] [--queue]  apply retention (--if-owner: only on PRUNE_OWNER; --queue: wait
                              for a running backup)
  unlock                      clear a stale repo lock after a killed run
  rotate-key <file>           rotate the repo password to a new value
  test-restore <vmid> [--tier cache|offsite] [--restricted]
                              restore to a throwaway vmid, boot, destroy (recorded as evidence);
                              --restricted: a privileged container fails the test
  test-restore --scheduled [--tier cache|offsite]
                              test the guest that went longest without a test
  restore-report [--days N]   restore-test history and coverage per guest
  backup-host [--queue]       back up this host's config + rebuild metadata (--queue: wait for a
                              running backup, as pbo-host-backup.timer does)
  restore-host <node> <ts> --to <dir> [--path <p>] [--tier cache|offsite]
                              extract host files to a new or empty dir
  integrate status | enable <both|integrated> [--chain-hook] [--yes] | disable [--yes]
  integrate enable both --catalog-only [--yes]
  integrate prepare [both|integrated] [--chain-hook] [--yes] | register [--gui] [--yes]
                              the Proxmox integration (see Proxmox GUI); enable is prepare
                              (this node ready, the readiness stamp), then register (the storage)
  key export --to <file>|- [--force] [--no-ssh-key | --ssh-key <file>]
                              the DR export: repos, DR key, logins, the SFTP key (0600, or stdout)
  catalog refresh [--alert-stale] | show | release [--all]
                              the index the Proxmox storage plugin reads (--alert-stale: then
                              alert on guests without a fresh backup)
  ingest --pending            finish uploads that failed: spool archives of Proxmox jobs, and the
                              offsite copies of any backup (run-schedule runs it first)
  help                        the full list

Exit codes: 0 ok, 64 usage, 65 bad data, 69 unavailable (e.g. doctor found problems),
70 internal error, 73 cannot create, 75 busy (lock held or queued), 78 config error.
```

## JSON output

With `--json` every command prints exactly one JSON object on stdout (logs go to
stderr), so scripts never parse human text (`metrics` puts the
Prometheus text in `text`, `help` the usage in `usage`). Every object has:

```json
{"schema": 1, "command": "doctor", "status": "ok", "ok": true, "dry_run": false, ...}
```

- `schema` is the contract version. A breaking change bumps it and is listed in
  the CHANGELOG.
- The read views use real types (numbers, booleans, arrays, null): `doctor`
  (`problems`, `warnings`, `findings: [{level, message, vmid}]`), `guests`,
  `timers`, `config`, `status`, `list`, `usage`, `version`, `restore-report`.
  A vmid is always a string (host backups are `host-<node>`).
- Action results (`backup`, `restore`, `verify`, ...) carry string values apart
  from the envelope and the counters.
- A failure that the command did not report itself becomes
  `{"status": "error", "ok": false, "exit": <code>, "error": "<message>"}`, with
  the same exit code.
- `config` never prints a secret (only `"set": true/false`) and masks credentials
  inside URLs.

```bash
pbo --json guests | jq -r '.guests[] | select(.stale) | .vmid'
pbo --json doctor | jq -r '.findings[] | select(.level != "ok") | .message'
```

## Proxmox GUI

On Proxmox VE 9.2.29 or later (libpve-storage-perl 9.1.18) pbo can also show up
in the Proxmox GUI as a storage of type `pbo` (ADR 0006, ADR 0007). You choose at
install time:

| `install.sh --integration` | Who backs up a guest |
|---|---|
| `standalone` (default) | `pbo.timer`, as before; nothing in the Proxmox GUI |
| `both` | a Proxmox backup job to the pbo storage, if one selects the guest; `pbo.timer` the rest |
| `integrated` | only Proxmox backup jobs (doctor fails on a guest no job selects) |

`install.sh` installs the storage plugin, the vzdump hook and the units (with
.debs: the `pbo-pve-storage` package). It never touches the Proxmox config; once
the repo exists, `pbo integrate` does:

```bash
pbo --dry-run integrate enable both   # what it would change
pbo integrate enable both             # the pbo storage, the hook line in /etc/vzdump.conf, pbo-catalog.timer
pbo integrate prepare both            # the same in two steps: this node ready (hook line, timer, readiness stamp),
pbo integrate register --gui          # then the storage: pvesm add, or (--gui) the GUI path to add it
pbo integrate enable both --catalog-only   # browse and restore only, no backup target
pbo integrate status                  # mode, storage, hook, spool, jobs, who owns which guest
pbo integrate disable                 # back to standalone (refused while a Proxmox job targets pbo)
```

vzdump runs one hook script per node (`script:` in `/etc/vzdump.conf`). When that
line already names a hook of your own, `pbo integrate prepare`/`enable` refuses,
unless you move your hook into the chain: `--chain-hook` (or a yes on a terminal,
or the question in `pbo init`) sets `VZDUMP_CHAIN_HOOK` to it and puts pbo's hook
line in its place. pbo's hook then runs your hook first in every phase of every
backup on the node (Proxmox jobs to any storage, and pbo's own runs, which pass
`--script` to vzdump), with the arguments and environment vzdump gives a hook,
and its exit status counts as vzdump would count it: a failure at `backup-start`
fails the guest. pbo runs it only when it is a regular, executable file owned by
root that neither group nor others can write, in directories that are not
writable either; otherwise every backup it would run for fails and `doctor`
says why. `pbo integrate disable` puts the `script:` line back when prepare
moved it there and pbo's checks still pass (never a key you set by hand; it
then warns, and leaves vzdump.conf without the line). Without the integration
(standalone), setting `VZDUMP_CHAIN_HOOK` by hand makes pbo's own backups run
that hook instead of the `script:` of vzdump.conf (`--script` replaces it):
`doctor` warns when the two differ, so chain one hook that runs both. pbo's own
runs call your hook through pbo's vzdump hook: `install.sh` installs that in every
mode, standalone included, but of the packages only `pbo-pve-storage` ships it, so
a host installed from the packages needs `pbo-pve-storage` for `VZDUMP_CHAIN_HOOK`
(without it every backup that would run the hook fails, and `doctor` says why). A Proxmox job
with its own `script` option replaces pbo's hook for that job: set
`VZDUMP_CHAIN_HOOK` and remove it from the job.

The storage is called `pbo` on a single node and `pbo-<node>` in a cluster (see
[Clusters](#clusters)); `PVE_STORAGE_ID` sets another id. `pbo integrate status` and
`pbo config get PVE_STORAGE_ID` show the one in use.

In the GUI, under the `pbo` storage:

- **Backups** lists every snapshot in the cache and offsite repos (the catalogue
  is refreshed every 15 minutes and after each backup). The **Notes** column
  shows the guest's name and the repos that hold the snapshot, such as
  `web01 · cache+offsite` (or `offsite only`, `cache only`). The name is the
  one the guest had when it was backed up: pbo records it in the snapshot. A
  snapshot made before 0.6.2 records none and shows the guest's current name
  while that guest still exists, otherwise only the repos (`pbo: cache+offsite`).
  An archive a job wrote that pbo has not uploaded yet says `pbo: not ingested yet`.
- **Show Configuration** and **Restore** work on any of them. A cache archive is
  served through a read-only `restic mount` of the cache repo (`pbo-mount.service`,
  started on demand); an offsite-only one is copied out with `restic dump` first,
  so the GUI may ask you to retry after a few minutes.
- **Backup now** and **backup jobs** to `pbo` write to a spool; the hook hands each
  archive to `pbo ingest`, which uploads it to both repos before the job counts as
  done. Set compression to none (restic compresses and deduplicates) and use stop
  mode for guests that need it (fuse, the `pbo-stop` tag); the hook refuses
  anything else. The spool (`PVE_SPOOL_DIR`) must be on the filesystem of
  `CACHE_DIR` through the same mount: ingest renames each archive into the cache,
  and a rename across two bind mounts of one filesystem fails, so `integrate
  enable` and `doctor` refuse a spool on another mount as they refuse one on
  another disk. `ingest` refuses a spool on another disk (78, the archive stays
  in the spool); on another mount of the same disk it warns and copies the
  archive instead of renaming it.
- **Remove**, **Prune** and **Protection** are refused: retention belongs to pbo
  (`pbo prune`, the `pbo-keep-*` tags). Notes are not stored: a job's notes
  template is ignored, and the Notes column always shows the recorded name.
- The per-guest policy is plain Proxmox tags (`pbo-skip`, `pbo-stop`,
  `pbo-keep-*`, see [Per-guest policy](#per-guest-policy)), so it can be edited on the
  guest in the GUI as well.

A restore from the GUI is a normal Proxmox restore: the copy keeps the original's
network, its bind mounts (root only: Proxmox refuses anyone else) and its
`onboot` setting, so do not start it next to the original (and clear "Start at
boot" before the host reboots). A volume excluded from the backup (`backup=0`)
comes back empty. A restore from a guest's own Backup tab replaces that guest in
place. `pbo restore`
stays the isolated way (network disconnected, host bindings removed). Keep the
`pbo` storage's permissions to administrators; doctor warns about anyone else.

A script that restores for someone else (a wrapper of your own around `pbo
restore`) has two flags the removed web UI used (ADR 0008 keeps them):
`--isolate` names the isolation, which is the default anyway (a usage error with
`--keep-network`), and `--restricted` refuses a privileged container and
`--keep-network` with exit 64, since Proxmox reserves creating a privileged
container for users with Sys.Modify on `/`. `pbo test-restore <vmid>
--restricted` fails the test of a privileged container instead (stage
`restricted`). pbo checks no permission itself: `--restricted` is a limit the
caller puts on its own run, so the wrapper decides when to pass it.

pbo 0.4 had its own web UI (`pbo-web`, port 8008). It was removed in 0.5 (first released in 0.6.0): the
Proxmox GUI and the CLI cover it. `install.sh` removes an old pbo-web; with .debs
the `pbo` package breaks `pbo-web`, so apt removes it. Close TCP 8008 afterwards.

## Jobs

Long actions can run in the background and be followed from anywhere:

```bash
pbo job start backup 101          # prints the job id, returns at once
pbo job list
pbo job log 42 --follow
pbo job cancel 42
pbo --json job log 42 --from 120  # new lines since line 120 (for polling)
```

Each job runs as a transient systemd unit (`pbo-job-<id>`), so it survives a
closed terminal, and takes the same locks as on the command line:
a backup job started while the nightly run is busy waits for it and shows as
`queued`. The job's log, exit code and the command's JSON result stay in
`/var/lib/pbo/runs/<id>/` (the newest `JOB_KEEP`, default 200). `pbo job cancel`
stops the job's whole unit (vzdump and restic included) and gives it
10 minutes to finish (a stop-mode backup starts its guest again); a
cancelled job is logged as cancelled, not alerted as a failure.

A job records who started it and how (`started_by`, `via` in `pbo --json job
show`, and in the audit log): `started_by` is `PBO_AUDIT_USER`, else the
`SUDO_USER` of a `sudo pbo`, else the login; `via` is `PBO_AUDIT_VIA`, `cli`
when nothing sets it. A wrapper that runs pbo for other people sets both (and
`PBO_AUDIT_CLIENT`, their address). At most `JOB_MAX_ACTIVE` (20) jobs are
active at once, and `JOB_MAX_PER_USER` (5) per `started_by`: on a host where
everyone runs pbo as root that is one user, so the lower of the two applies.

The per-run logs of vzdump and restic in `/var/lib/pbo/jobs/` older than
`JOB_LOG_DAYS` (90, `0` keeps them all) are removed by `pbo prune` and
`run-schedule`.

## Backing up the host itself

`pbo backup-host` captures the Proxmox host's own configuration into the same
repo, tagged `type=host`, so a rebuild is not starting from a blank machine. It
stores a curated set of paths (`/etc/pve`, networking, `/etc/pbo`, systemd units,
cron, apt sources — see `HOST_BACKUP_PATHS`) plus collected rebuild metadata
(`pveversion -v`, the manual package list, storage and network layout). It is
not part of the nightly run: you run it by hand, or turn on its own timer (below).
It appears in `list`/`status`/the menu like a guest under `host-<node>`.

`pbo-host-backup.timer` runs it daily (`SCHEDULE_HOST_BACKUP`, 04:30; it waits for a
running backup). Like the restore test it is strictly opt-in: `pbo init` asks (no by
default on every run, the first setup included, so only an explicit yes turns it on),
or `pbo timers enable host-backup`. Once it is enabled, `doctor` warns when there is
no host snapshot yet or the newest one is older than `HOST_BACKUP_MAX_AGE` (3 days).

SSH keys and the restic DR key are **deliberately excluded** (`HOST_BACKUP_EXCLUDES`):
a secret never belongs in the repo it protects, and the host must keep its own
offline copy of its keys. Restore is a file restore, never `pct restore`:

```bash
pbo restore-host <node> <ts> --to /var/tmp/dr          # extract everything
pbo restore-host <node> <ts> --to /var/tmp/dr --path /etc/pve   # one path
```

Nothing is written to live host paths; you review the extracted tree and copy
what you need back by hand.

## Modes

| Setting | Effect |
|---|---|
| `LOCAL_REPO=true`  | Keep a local repo too and copy each snapshot offsite. Restores, fetch and test-restore read **offsite** first while it is enabled; restore, fetch and restore-host fall back to the local repo when offsite cannot be read or lacks the snapshot (see Disaster recovery). `--tier cache` reads the local repo first. |
| `LOCAL_REPO=false` | Only the offsite repo. Each backup still writes the guest's full, uncompressed vzdump archive to `CACHE_DIR/<vmid>` first: size `CACHE_DIR` for the largest guest (preflight checks it: `PREFLIGHT_CACHE_FREE_PCT`, 110 % of the guest's uncompressed dump by default; a size only guessed from disk sizes, or a cache on a compressing filesystem, only warns). |
| `BACKUP_MODE=stream` | One guest at a time (default). Low disk. |
| `BACKUP_MODE=batch`  | Dump everything to cache first, then upload, if it fits. |

## Disaster recovery

The point of a backup is the restore, so: the host is dead and you have a clean machine.
Install pbo, give it the same repo password (the DR key), and restore. `pbo key export
--to FILE` writes what pbo's config holds for that into one file (0600): the repos, the
DR key, a rest-server login, the SFTP command with its SSH key, the server's host keys
and an `-F` ssh config, the backend credentials of `RESTIC_ENV_FILE` and the credential
files it names. What lives elsewhere it only names, on stderr: a Host block of
`~/.ssh/config`, rclone's own config, `~/.aws/credentials`; copy those yourself. With
several default SSH keys and none named in the command it stops (78): name the login
with `-i` in `RESTIC_SFTP_COMMAND` or `--ssh-key FILE`. Keep it off the host. pbo
records when and where it last exported (`/var/lib/pbo/key-export.json`: the time,
the target and the DR key file's modification time, no secret), and doctor warns
when the DR key was never exported, or when its file changed after the last export
(`rotate-key`): the copy off the host then opens nothing. It always
restores to a new VMID and won't overwrite a running guest. And since a backup you've
never tested isn't really a backup, `test-restore` runs the whole loop for you: it
restores a throwaway copy, boots it, and throws it away.

Which tier a restore reads: `restore`, `fetch` and `restore-host` read the offsite
repo first while it is enabled, or the tier `--tier cache|offsite` names. When that
tier cannot be read (the target is down, a refused login, a lock, a damaged pack) or
does not hold the snapshot (the cache retention, `KEEP_LOCAL`, dropped it), they
read the other tier, when this host has both, and say so: a warning with restic's
own error for the tier that failed, the tier used in the result (`"tier"` in the
JSON). `--tier cache` restores from local disk instead of downloading the archive.
`test-restore` reads one tier only, offsite while it is enabled or the one `--tier`
names, and records which: it proves that tier, and a fallback would hide that it
cannot be restored from. `test-restore --scheduled` picks its guests among those with
a snapshot in that tier, so `--scheduled --tier cache` still runs while offsite is
down. The restore in `pbo menu` lists the cache tier when the offsite tier cannot be
read or holds nothing, says so, and restores from it (`--tier cache`). The environment switch `PBO_REPO=cache|offsite` reads that
tier alone, for every command. A failed restore says why: exit 69 when no tier could
be read at all, 65 when the snapshot is not there or its read failed, with restic's
last error lines in the message.

A restore extracts the archive to `CACHE_DIR/restore-<new vmid>` and removes it
whatever ends the run (also a failure or SIGTERM). `fetch` leaves its archive in
`CACHE_DIR/fetch-<vmid>` on purpose, for use by hand: it is as large as the guest
and stays until you remove it (`rm -rf` that directory; the output names it, and
the next fetch of the guest replaces it). `doctor` warns about any `fetch-*`,
`restore-*` or `testrestore-*` directory in `CACHE_DIR` older than a day.

## Hardening

Plain SFTP has no append-only mode, so a compromised host can delete its own offsite
backups. Three things close that gap, in order of effort:

- **Provider snapshots.** Turn on your Storage Box's scheduled snapshots and set
  `STORAGE_BOX_SNAPSHOTS_CONFIRMED=true`. This is the real ransomware backstop: even if
  the host wipes the repo, the provider keeps read-only copies. `pbo doctor` warns until
  you've confirmed it.
- **Pin the host key.** Setup offers to pin it for you: it runs `ssh-keyscan` against
  the target, writes the key to `/etc/pbo/known_hosts`, and points the ssh command at it
  with `-o UserKnownHostsFile=... -o StrictHostKeyChecking=yes` instead of trust-on-first-
  use. Decline it and the connection falls back to trust on first use: the command
  gets `accept-new`, unless ssh's own `~/.ssh/known_hosts` already has the key.
- **Append-only repo.** The strong version: the host can add snapshots but can't
  delete any. Put a restic rest-server in `--append-only` mode in front of the storage,
  on a machine the host has no shell on, and let that machine do retention. See
  [Append-only offsite](#append-only-offsite) below.

Rotate the repo password with `pbo rotate-key` (or menu → Rotate DR key). restic keys
wrap the master key, so it's instant and re-encrypts nothing, but the old key stops
working, so export the new one immediately.

## Append-only offsite

Two machines. The Proxmox host backs up to a restic rest-server running with
`--append-only`, so it can write new snapshots and nothing else. A second box, the
janitor, holds the repo on its own disk and runs retention there. Take the host over
and you still can't touch what's already offsite.

On the storage box, run [rest-server](https://github.com/restic/rest-server) with
`--append-only --private-repos --tls` as its own user, then:

```bash
sudo ./install.sh --janitor --user restic   # no PVE needed
# edit /etc/pbo/config: RESTIC_OFFSITE_REPO=/srv/restic/<user>/<repo>
# repo password in /etc/pbo/restic-pass, owned by restic, 0400
runuser -u restic -- pbo doctor
pbo timers enable default                   # pbo-janitor.timer, daily: prune, verify, doctor; runs as JANITOR_USER
```

From the package instead (`apt install pbo`, then the config from
`/usr/share/doc/pbo/examples/config.janitor.example`, 0640 root:restic), run
`pbo doctor --fix` once as root: it gives the janitor's directories to
`JANITOR_USER` and rewrites `/etc/logrotate.d/pbo` to rotate as that user and
create its new logs for it (the package writes the host's version, which
creates them as root, and the janitor could not write its log after the first
rotation). `pbo doctor` warns while the file is the host's. The file is not a
conffile: the package ships a template (`/usr/share/pbo/logrotate`), its
postinst writes `/etc/logrotate.d/pbo` from it only when there is none, and
never replaces an existing one, so an upgrade never stops at a conffile
prompt and keeps your edits. To take a newer template, delete the file and
reinstall the package (or copy the template over it).

`pbo-janitor.service` runs sandboxed (`NoNewPrivileges`, `ProtectSystem=full`,
a private `/tmp`, no devices, the kernel tunables read-only). The repo can be
anywhere, so `/home` and the rest of the file system stay writable for
`JANITOR_USER` as its permissions allow.

On the host, in `/etc/pbo/config`:

```bash
RESTIC_OFFSITE_REPO=rest:https://janitor:8000/<user>/<repo>
RESTIC_REST_USERNAME=<user>
RESTIC_REST_PASSWORD_FILE=/etc/pbo/rest-pass   # 0600
RESTIC_CACERT=/etc/pbo/janitor-ca.pem          # the server's cert, if self-signed
OFFSITE_APPEND_ONLY=true
```

The setting is not decoration. restic exits 0 when an append-only server refuses a
`forget`, so without it the host's prune would report success and remove nothing.
With it, the host prunes its cache only and leaves offsite to the janitor. That
includes an incomplete snapshot of a guest dump (restic exit 3) in offsite-only
mode: the host leaves it, the retry uploads a complete one, and the janitor's
retention removes the older of the two.
`rotate-key` adds the new key offsite but can't remove the old one, so it tells you
to finish that on the janitor.

`pbo doctor` on the host sends a delete for a key that can't exist and expects a
403. If the server would have accepted it, doctor fails: a host that thinks it's
protected and isn't is worse than one that knows. On the janitor, doctor checks the
newest snapshot of every guest in the repo: one older than `DOCTOR_MAX_AGE` is a
problem and an alert, so a host that stops sending is reported by a machine it can't
reach. It also fails if any repo file isn't owned by the server's
user (run manual janitor commands with `runuser -u restic --`).

The janitor has the repo password and can delete everything. Lock it down
accordingly: nothing inbound but the rest-server port, from the hosts only. And put
it somewhere else. A janitor in a container on the host it protects protects nothing:
root on the host is root in the container. Use one only for testing.
Design notes: [ADR 0004](docs/adr/0004-append-only-offsite-and-janitor.md).

## Configuration

`/etc/pbo/config` holds `KEY=VALUE` lines. Every key is described once, in the
schema `lib/config_schema.sh` (type, default, section, the roles that use it);
`etc/config.example` is generated from it (`pbo config template`, `--role janitor`
for a janitor) and documents every key. In a cluster, `/etc/pve/pbo/config` can
hold the settings all nodes share; the local file wins.

```bash
pbo config list                 # this role's keys: value, source (config, shared, env, default), type
pbo config get CACHE_DIR        # one effective value (a secret: <set> or <unset>)
pbo config check                # what the reader refuses or warns about, by file and line
```

**The config is data, not code.** pbo reads it with a strict reader and never runs
it: plain and quoted values and `${KEY}` references to keys set earlier are
accepted, shell code (`$(...)`, `KEY=a b`, functions, `source`, `export` of
anything but the proxy variables) is refused, and a refused line stops every
command with exit 78 until it is fixed. pbo 0.5 sourced the file; what changed and
how to rewrite such a line is in `CHANGELOG.md` ("Upgrading from 0.5"), the grammar
in [ADR 0009](docs/adr/0009-config-schema-and-cache-move.md). See also
[SECURITY.md](SECURITY.md) for what that protects.

**Change keys with `pbo config set` and `pbo config unset`** rather than an editor:

```bash
pbo --dry-run config set KEEP_OFFSITE_DAILY 14 KEEP_OFFSITE_WEEKLY 8   # the diff, nothing written
pbo config set KEEP_OFFSITE_DAILY 14 KEEP_OFFSITE_WEEKLY 8
pbo config unset KEEP_OFFSITE_WEEKLY                                  # back to the default
```

The values are checked against the schema and quoted, the file is rewritten
atomically with its comments, owner and mode kept, and read back before it replaces
the old one. `--shared` writes the cluster-shared file instead (no secrets, no
per-node keys, no `CACHE_DIR`; only while pmxcfs is mounted). Keys another command
manages are refused (`PBO_INTEGRATION`: `pbo integrate`). Some keys do more than
change a line:

- a new `RESTIC_OFFSITE_REPO` or `RESTIC_CACHE_REPO` needs `--yes`: pbo moves no
  snapshot, the old repo stays where it is;
- `CACHE_DIR` moves the cache with its data ([Moving the cache
  directory](#moving-the-cache-directory));
- `SCHEDULE_*` are the timers' times, written as systemd drop-ins (RUNBOOK,
  "Changing the schedule");
- `PVE_CATALOG_MOUNT` and `PVE_CATALOG_MOUNT_DIR` restart pbo-mount.service if it
  runs.

**Secrets.** The DR key (`RESTIC_PASSWORD_FILE`) is the one secret that must never
leave the host unencrypted, but the config is not harmless either: it can hold an
ntfy token and topic (on a public ntfy server the topic is the password) and the
SFTP command. Keep it 0600 and out of version control; `pbo config` never prints
those values and masks credentials in URLs. Backends that take credentials from the
environment (S3, B2, Azure, GCS, rclone) read them from `RESTIC_ENV_FILE` (default
`/etc/pbo/restic.env`, 0600), which pbo gives to restic and nothing else (RUNBOOK,
"Backends with credentials in the environment").

**Permissions.** pbo's directories and files have one rule table (owner, mode, the
CACHE_DIR ACL entry per unprivileged CT, the directories above CACHE_DIR that a
CT's mapped root must pass). `pbo doctor` checks it, `pbo doctor --fix` applies it
(`--dry-run` lists the changes first; `--fix-parents` also adds a traverse-only ACL
entry to a directory above CACHE_DIR that blocks a CT). The table is in SECURITY.md.

**Bandwidth and the backup window.** Both off by default.
`RESTIC_LIMIT_UPLOAD` and `RESTIC_LIMIT_DOWNLOAD` (KiB/s, `0` = no limit) are
passed to restic as `--limit-upload`/`--limit-download` for every remote repo
(sftp, rest, s3 and the other backends; never a local path such as the cache), so a
nightly upload leaves room on a shared uplink. `BACKUP_WINDOW_END=HH:MM` closes the
window of `run-schedule`: once the first such time after the run started has
passed, it starts no new guest (the one running finishes) and reports the guests it
left as deferred, in its log, the JSON (`deferred_vmids`), its alert (a warning)
and the metric `pbo_run_schedule_last_deferred`. The next run backs them up; `doctor`
flags them once their newest snapshot is older than
`DOCTOR_MAX_AGE`. On its own the window always runs to the next such time, so a
run that starts after it (pbo.timer catching up after the host was down at the
scheduled time, a manual `run-schedule` at noon) would back up through the day.
`BACKUP_WINDOW_START=HH:MM` (empty by default) adds the start bound: a run that
starts outside `START`-`END` (the range may wrap past midnight, e.g. 22:00-07:00)
starts no guest and reports them all as deferred.

**Nothing site-specific is fixed in the code.** Paths, names, times, limits and the
backend are keys with a default, or derived at run time. Thresholds that suit one
site but not another are advanced keys with the old fixed value as default:
`PREFLIGHT_POOL_FREE_PCT`, `PREFLIGHT_CACHE_FREE_PCT`, `BATCH_FIT_PCT`, `INGEST_PENDING_MIN`,
`PVE_SPOOL_MAX_AGE`, `PVE_JOB_WINDOW_MIN`, `CATALOG_STAGE_WAIT`,
`CACHEMOVE_SPACE_FACTOR`, and the waits and TTLs. `tests/hardcode.sh` keeps paths,
host names and clock times out of the code: each one is a schema default, derived,
or listed with its reason in `tests/hardcode.allow`.

## Moving the cache directory

`CACHE_DIR` holds the local cache repo, the vzdump archives of a running backup and,
with the Proxmox integration, the spool PVE jobs write to and the staging directory
for GUI restores. Move it with one command; the procedure (when, what to check
afterwards, what to do when it stops) is in RUNBOOK, "Moving the cache directory".

```bash
pbo --dry-run config set CACHE_DIR /srv/pbo-cache   # every check and every step, nothing changed
pbo config set CACHE_DIR /srv/pbo-cache --yes
```

`pbo init` does the same from its cache step: it shows the dry run, offers
`--fix-parents` when the plan needs it, and runs the change on a yes.

An empty cache (a new install) is simply created where you say, with its permissions.
A cache with data is moved:

1. **Checks first, all at once, nothing changed when one fails** (exit 78 for a path
   pbo will not take, 69 when the system refuses): an absolute path without symlinks,
   empty or new, not a system directory, not inside the old cache or around it; every
   directory above it owned by root and writable by root only; not tmpfs or FUSE (a
   network filesystem only with `--force`); on another filesystem enough free space
   (`CACHEMOVE_SPACE_FACTOR`, default 1.1, times the cache's size); the mapped root of
   every unprivileged CT can reach the new directory (tested with `setpriv` as that uid)
   and the filesystem takes POSIX ACLs (on ZFS: `zfs set acltype=posixacl`). A directory
   that blocks a CT is named with the exact `setfacl -m u:<uid>:x <dir>` line;
   `--fix-parents` adds those traverse-only entries for you. With the integration on,
   the pbo storage (`pbo config get PVE_STORAGE_ID`) must belong to this node alone:
   its path is in `storage.cfg`, which every node shares. No filesystem may be mounted
   below the old cache (a separate dataset for its repo, say): unmount it or merge it
   first. And nothing may run: no backup, prune, verify, ingest or restore, no vzdump,
   nothing waiting in the spool.
2. **The move**, step by step in a journal (`STATE_DIR/cache-move.json`): every pbo
   lock is taken (backups, ingest, restores and the mount get exit 75 meanwhile),
   pbo-mount.service stops, the pbo storage is disabled, staging is cleared, the new
   directory is created closed to other users with an ACL entry per CT root, and the
   data is renamed (same filesystem and mount; across bind mounts of one filesystem it
   is copied) or copied (`cp -a`, then the two trees are compared and `restic check`
   runs on the copied repo; `--verify-data` reads every pack too). Then the config is
   written in one step (`CACHE_DIR`, and the keys that follow it: a
   `RESTIC_CACHE_REPO`, `PVE_SPOOL_DIR` or `PVE_STAGING_DIR` pinned at the old default
   is removed so it derives again; one pinned elsewhere stays), the storage points at
   the new spool and is enabled, the catalogue is refreshed, the permission rules are
   applied to the new paths, the old copy is removed (only when it holds nothing but
   pbo's own directories; `--keep-old` keeps it) and the mount starts again.
3. **When something fails.** Before the config write, everything is rolled back at
   once: the old cache, the storage and the mount are as they were. After it, the move
   only goes forward (`--resume`). An interrupted move (power loss, a killed pbo) is
   finished with `--resume`, or, if it had not written the config yet, undone with
   `--abort`. Until then backups and `pbo init` refuse to run (exit 75) and `pbo
   doctor` fails, so nothing writes a new, empty repo at either place. A backup that
   was queued behind the move starts again with the new config.

Retention keeps working across the move: a guest's snapshots under the old and the new
path are retained as one guest ([Per-guest policy](#per-guest-policy)). A janitor's
cache is moved only while it is empty.

## Contributing

Patches welcome. It's plain bash with tests in `tests/`. If you change how something
behaves, please add a test that covers it. `bash tests/all.sh` runs against mocks and
local repos. The suites need bash 5, jq, restic, shellcheck and zstd (zstd only
for the vzdump mock, which writes a compressed archive the way a PVE job set to zstd
does; pbo itself never runs it), and perl and acl (`setfacl`) for the suites that
use them. A suite that needs a test hook (the variables in
`CS_TEST_HOOKS`, `lib/config_schema.sh`: a fake mount table, free space, runuser, ...) sets
`PBO_TESTING=1`; without it pbo ignores them and says so.
A suite that cannot run here (a tool missing, a filesystem without POSIX
ACLs) prints why and exits 77: `tests/all.sh` lists it as skipped, never as
passed, and counts the single checks skipped inside the suites that ran. With
`PBO_TEST_STRICT=1` a skipped suite fails the run; CI and `packaging/release.sh`
set it.
`tests/integration/pve.sh` runs the real thing on a Proxmox host:
throwaway CT and VM, backup, restore, boot, compare, prune, verify, and with
`PBO_IT_JANITOR_CT`/`PBO_IT_JANITOR_URL` the whole append-only path. It cleans up
after itself and only touches guests it created. `packaging/release.sh` runs it
before tagging when it's on a Proxmox host.

CI (`.github/workflows/ci.yml`) runs on every pull request: ShellCheck on every
shell script, the suites as a plain user and again as root in a Debian trixie
container (`tests/container/root-suite.sh`), pbo against a real SFTP server and
against a real rest-server `--append-only` with a janitor
(`tests/integration/rest-server.sh`, restic 0.16.1 and 0.18.0), and the packages
in a container: a fresh install, the upgrades from 0.6.0 and from the latest
0.7 release with timers and the integration on, and the removal. Every restic
and rest-server download is checked against a pinned sha256. Once a week
`.github/workflows/pve-plugin.yml` loads the storage plugin with the current
Proxmox VE storage library (`tests/integration/pve-storage.sh --load-only`),
so a Proxmox release that changes the storage API is seen before a node
upgrades. Security issues: see [SECURITY.md](SECURITY.md).

## License

AGPL-3.0-or-later. See `LICENSE`.
