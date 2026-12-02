# Changelog

Versions follow [semver](https://semver.org/). Until 1.0, a minor bump can change
behaviour; the entry says so when it does.

## 0.7.5 (unreleased)

### Added

- **`pbo config migrate [--check] [--yes]`** rewrites the deprecated forms
  of the local config to what replaces them (pbo 0.5's `NTFY_ON_SUCCESS`
  becomes `NOTIFY_LEVEL`) through the config writer, with a copy of the
  file as it was in `<file>.pre-migrate`. It only makes changes that leave
  what pbo does on the node as it is: the notification level the node uses
  now is the level it uses after, also when the cluster-shared file sets
  the old key. What would change something (`RETENTION_GROUP_BY=paths`: the
  retention) or sits in the cluster-shared file is listed with the command
  that does it and never done. `--check` writes nothing and exits 1 when
  there is something to do; without a terminal it needs `--yes`. The
  packages do not run it: an upgrade never rewrites the config.
- **A preinst guard in both packages** for config forms a version no longer
  reads (`packaging/config-refused.tsv`, embedded at build time, since the
  new pbo is not unpacked when the preinst runs). From 0.8.0 on, a
  `RETENTION_GROUP_BY=paths` line in `/etc/pbo/config` or the cluster-shared
  file stops the upgrade before either package is unpacked, with the
  command that fixes it; the installed pbo keeps running. 0.7.x refuses
  nothing. The container test builds this tree as 0.8.0 and checks both.

- **A signed apt repository**: `https://tubalq.github.io/pbo/apt`, suites
  `stable` (the releases) and `testing` (the release candidates too), built
  from the packages of every published release and signed with pbo's own
  OpenPGP key (primary `B7A96A8DB1D1217E8332E726B0B7819F481FB306`, offline;
  CI signs with its subkey). A third package, **pbo-archive-keyring**,
  installs the public key in `/usr/share/keyrings/pbo-archive-keyring.pgp`
  and the deb822 source with `Signed-By` (a conffile), so apt trusts the key
  for this repository only. `packaging/build-apt-repo.sh` builds the tree
  (one pool per suite, Packages for amd64 and arm64, `Acquire-By-Hash`,
  `InRelease` and `Release.gpg` with SHA-512, no `Valid-Until` yet) and
  verifies every signature with sqv against the committed key;
  `packaging/publish-apt-repo.sh` and `.github/workflows/apt.yml` sign with
  the CI secret and publish to GitHub Pages after a release tag's CI. The
  deb job builds the repository with a throwaway key on every push, and apt
  in a Debian container installs pbo from it and refuses a changed index and
  a repository signed by another key (`tests/container/apt-repo.sh`).
  SECURITY.md has the fingerprints and the supply chain; README installs
  from the repository first.

- **The packages check the storage plugin after a Proxmox VE upgrade.**
  pbo-pve-storage has a file trigger on `/usr/share/perl5/PVE/Storage.pm`: an
  upgrade that replaces PVE::Storage runs its postinst again, which runs the
  hidden `pbo _plugin-check` (also after the package's own install or
  upgrade). When PVE::Storage does not load the plugin (PVE then skips it:
  the pbo storage is gone from the GUI and its backup jobs fail) it prints a
  loud warning, logs an error and sends an alert at error level (ntfy and/or
  Proxmox notifications, as configured). It never fails: a postinst that
  fails would leave apt half done in the middle of a PVE upgrade. doctor
  reports the same as a FAIL, as before.
- **Removing pbo turns its timers off first** (prerm, on remove, not on an
  upgrade: `pbo timers disable all`; offline where systemd does not run), so
  no timer is left to start a unit whose program is gone.
- **Purging pbo removes what pbo wrote itself**: the timers' schedule
  drop-ins (`schedule.conf`) and the janitor's `User=` drop-in, and the
  notification templates in `/etc/pve` that are still byte for byte the ones
  it shipped, on a single node only (pmxcfs shares them with every node of a
  cluster, where others may still use pbo). A drop-in of the admin's own, a
  template the admin changed, `/etc/pbo` (the DR key), the cache (the local
  repo), the state and the logs stay; purge says so.

### Changed

- **One place for the PVE versions**: `lib/pve_versions.sh` holds the
  integration's minimums and the tested set. install.sh, `lib/integrate.sh`
  and pbo-pve-storage's `Depends` (build-deb.sh) read them from there;
  `tests/docs.sh` checks that they do and that README names the same pair,
  and `tests/integrate.sh` holds the plugin's `%TESTED` to the tested set.
- The fix doctor names for `RETENTION_GROUP_BY=paths` is in the right order
  now: set it to `guest`, then `pbo --dry-run prune` before the next prune
  shows what it forgets (with `paths` still set, the dry run showed the
  0.5 retention).

- **Package hygiene, lintian clean**: both packages carry `DEBIAN/md5sums`,
  `Installed-Size`, a `changelog.gz` in Debian's format (pointing at the
  compressed CHANGELOG.md) and a machine-readable copyright file with the
  licence text; `Depends: util-linux (>= 2.38)` (an essential package needs a
  version), `Breaks: pbo-web (<< 0.6~)`; the maintainer scripts call `pbo`
  through PATH; a lintian override for pbo-mount.service, which is started on
  demand and never enabled. CI runs lintian in the Debian container and fails
  on an error.
- The container test covers the rest of the packages' life: lintian, the
  file trigger (a stand-in PVE upgrade that breaks PVE::Storage: a warning,
  apt still ends with 0, nothing half configured), the removal guard of
  pbo-pve-storage, remove (the timers disabled) and purge (only pbo's own
  files go).

## 0.7.4 (2026-12-01)

### Added

- **Manual pages: `pbo(8)` and `pbo.conf(5)`**, generated from this tree by
  the hidden, stateless `pbo _man 8|5` (lib/manpage.sh, run by
  `packaging/gen-man.sh`): pbo(8) from the help text (the global flags,
  every command with its synopsis and description, the exit codes) plus the
  files and the environment; pbo.conf(5) from the config schema (every key
  of a host and a janitor by section, with its type, default and
  description, secret and per-node keys marked) and from init's table of
  answer keys (the answers file, its rules, every `INIT_*` key). The pages
  are ASCII, have no date or version (a release does not make them stale),
  and are committed in `man/`; tests/complete.sh and CI fail when they
  differ from what the tree generates, or when groff warns.
- **Bash completion**, as Proxmox's own commands do it: `complete -o
  default -C 'pbo _complete' pbo`. The hidden `pbo _complete` reads no
  config, writes nothing and needs no privilege: the commands, subcommands
  and flags come from the help text; config keys and the values of a bool or
  enum key from the schema; vmids from this node's guest configs; snapshot
  times (after `pbo restore <vmid>`) and archives from the catalogue (with the
  Proxmox integration); job ids, storage ids, timer sets and integration
  modes. A flag that takes a file gives no word, so bash offers file names.
- The packages install `/usr/share/man/man8/pbo.8.gz`,
  `/usr/share/man/man5/pbo.conf.5.gz` and
  `/usr/share/bash-completion/completions/pbo`; install.sh the same below
  `/usr/local/share`. The units have `Documentation=man:pbo(8)`. The
  container test checks the files and runs the completion as root and as
  nobody without a config.

## 0.7.3 (2026-12-01)

### Changed

- **The guest step of `pbo init` says what its answer does with the Proxmox
  integration** when the storage plugin is installed: the integration step
  comes after it, and in integrated mode the PVE backup job chooses the
  guests; the list then shapes the job init prints and the guest a first
  backup offers. Found on the test node: a first setup in integrated mode
  asked about guests without saying why.

### Tested

- **pbo 0.7.2 on a fresh Proxmox VE 9.3.1 node** (a nested test node,
  rolled back to a clean state before each run): both packages and
  install.sh from zero without a terminal (the status block, no config, no
  timer); `pbo init --plan`; `pbo init` from an answers file (a directory
  target, the integration both registered at once, the default timers, the
  DR export, a first backup through pbo.service) and from flags; the guide
  rerun with Enter on a real terminal (config, storage.cfg, vzdump.conf,
  timers and drop-ins byte for byte the same); `pbo restore`, a restore
  through the pbo storage with the API the GUI uses, `pbo test-restore`
  (the marker of the container each time); `pbo notify-test` delivered by
  mail through Proxmox's built-in default matcher; `apt remove
  pbo-pve-storage` refused while the storage is configured; the storage
  edited and removed through the API (doctor names `pbo integrate
  register`, which adds it again); the upgrade from 0.6.0 of a node set up
  with it (config, DR key, storage.cfg, vzdump.conf, timers and drop-ins
  byte for byte the same, the snapshots kept). Integrated mode: the first
  backup as a Proxmox task (`pvesh create /nodes/<node>/vzdump` in a
  transient unit), marked UNVERIFIED in 0.7.0, ends OK and pbo's hook
  ingests the archive; doctor fails "no owner" until the backup job init
  prints is created, then reports no problem.

## 0.7.2 (2026-12-01)

### Changed

- **The storage plugin is tested with pve-container 6.1.29** (Proxmox VE
  9.3.1, libpve-storage-perl 9.1.26, qemu-server 9.2.24 as before): the
  plugin's `%TESTED` and `INTEG_TESTED` say so, after
  `tests/integration/pve-storage.sh --load-only` and `--full` on such a
  host. doctor and the task log no longer warn about a newer pve-container
  there.

### Fixed

- **`pbo integrate prepare` named `pbo integrate register` as the next
  step also when the storage was in storage.cfg already** (a node set up
  before 0.7, or one registered before). It now says that nothing more is to
  add, and that register only brings the storage in line if it differs.

## 0.7.1 (2026-12-01)

### Tested

- **SFTP against a real server**, in CI: OpenSSH on the runner with an
  account chrooted with sftp only (as on a Storage Box: relative paths), with
  restic 0.14.0 (RESTIC_MIN) and 0.18.0 (`tests/integration/sftp.sh`, started
  by `tests/integration/sftp-server.sh`): init, backup and `restic copy`
  offsite, list, fetch (byte for byte), verify reading every pack, prune,
  doctor, `pbo key export` (the key and host key `ssh -G` names), `pbo
  init`'s target step from answers (ssh-keyscan's pin, the login test, the
  ssh command written and read back, a rerun that changes nothing) and a
  pinned host key that is not the server's (refused, nothing made there).
  Until now SFTP was tested against mocks only.
- **VMs on a real host**: a running VM with the QEMU guest agent and no
  network, backed up in snapshot mode (the agent freezes its filesystems),
  restored with `pbo restore` to a new vmid that boots and holds a marker
  written before the backup, `pbo test-restore` (the agent answers), and
  through the storage plugin Show Configuration and a restore of the `.vma`
  with the API the GUI uses. README's compatibility table says so.

### Fixed

- **The menu's detailed status never said "(prunes next)"**: it read the
  `keep` flag of `pbo --json list --reasons` with jq's `//`, which takes a
  `false` for a missing value, so every snapshot counted as kept. And a
  snapshot that no retention rule keeps has an empty retention code, so
  reading its row by tabs (which count as whitespace) moved the flag into the
  code's place. Both are fixed; the code shows as `[?]` there, as before.
- **A restored VM had no console** (`pbo restore`, `pbo test-restore`): the
  isolation removed `serial0: socket`, which is the VM's own socket and binds
  nothing to the host, and left `vga: serial0` pointing at it. A serial port
  that is a socket is kept now; a host device (`/dev/ttyS0`) is still
  removed, and a display on a removed port goes back to the default.
- **A backup of its own did not show in the Proxmox GUI until the next
  catalogue run** (up to 15 minutes): `pbo backup` now refreshes the
  catalogue when the integration is on, as run-schedule and prune do.
  run-schedule's per-guest backups leave it to run-schedule, which refreshes
  once at the end.
- **`pbo init` pinned a comment line into known_hosts** along with the
  server's key: OpenSSH 10's ssh-keyscan prints the server's banner as
  `# host:port SSH-2.0-...` on stdout. ssh ignores it, but each server
  upgrade added another; only the key lines are kept now. Found by the SFTP
  test against a real server.
- **install.sh on a janitor said "installed, NOT enabled"** and listed the
  first-time steps also when pbo-janitor.timer was enabled already (a
  reinstall or an upgrade). It now says whether the timer is enabled, and
  shows the steps only while it is not.

## 0.7.0 (2026-12-01)

`pbo init` is the one entry point of a setup: on a terminal it walks through
every step in one order (the target, the DR key, the cache, the repos, guests,
the Proxmox integration, the timers, the export of the DR key, a first
backup), safe to run again; without one it takes its answers from a file or
flags, and `--plan` shows what each step would do. `pbo setup` is its alias.
Around it: which timers run, a cache directory that appears only once it is
used, a doctor that does not fail a setup that has not had its first backup
yet, one common end for every installation, the Proxmox integration in two
steps (the node made ready first, the storage added after), and one command
for the disaster-recovery export. Without a terminal, with `--json` (`pbo job
start init`, the janitor, scripts) `pbo init` still sets up the repos alone,
as in 0.6.

### Added

- **`pbo init` is the whole setup.** On a terminal (stdin and stdout), without
  `--json` and `--repos-only`, it is the guide, in this order: a preflight
  (read only: root, Proxmox VE and the node, the versions against the
  minimums, the config, repos, key and mode; "first setup" or "rerun: nothing
  changes unless you say so"); the offsite target; the DR key (the target
  probed first, as in 0.6.1); the cache (the filesystem with the most free
  space suggested); the repos (`pbo init --repos-only`); the guests (skipped
  in integrated mode); the backup mode, retention and ntfy behind one "Adjust
  ...? [y/N]" (Enter skips all three); the Proxmox integration; the
  notifications (read only); the schedule and the timers; the export of the DR
  key; a first backup; doctor and a summary. Each step is detect, plan and
  apply through an existing command or writer (`pbo config set`, `pbo
  integrate prepare|register`, `pbo timers enable|disable`, `pbo key export`),
  and every 0.6 guarantee of a rerun holds: a value kept is not written, a
  configured repo is kept by default, an existing key is never replaced, each
  config write is a locked transaction, the cluster-shared file is never
  written. Enter all the way through on a configured host leaves the config,
  storage.cfg, vzdump.conf and the timers byte for byte as they were, and runs
  no systemctl that changes state and no pvesm.
  - **The integration step** is offered when the storage plugin is installed
    (else it names how to install it on this layout, and standalone stays);
    the default on a first setup is both with the plugin, on a rerun the mode
    in use. both and integrated go in two sub-steps: prepare (its dry run
    shown, then `pbo integrate prepare <mode> [--catalog-only] --yes` on a
    yes), then register: the storage added now (`pbo integrate register`,
    pvesm add) or in the GUI (`--gui`), with the backup job register prints.
    A node already prepared and registered for that mode is left alone. A
    sub-step that fails is named, makes init's exit status non-zero, and the
    steps that do not depend on it still run. standalone from another mode:
    `pbo integrate disable` after its dry run and a yes (no by default).
  - **The notifications step** (read only) runs doctor's template check and,
    when pbo sends its alerts through Proxmox notifications (the rule the
    sending path follows: not with NOTIFY_PVE=false, and not with
    NOTIFY_PVE=auto once ntfy is set up, which it then names), shows which
    matchers of this node's notifications.cfg (PBO_PVE_CFS_DIR) a pbo warning
    or error reaches and their targets (match-severity, match-field
    exact/regex on type=pbo and hostname=<node>, mode, invert, disable; a
    match-calendar counts as matching), or that none does. Proxmox's
    built-in `default-matcher` (every notification to `mail-to-root`, root's
    email) counts unless the file names it, also when there is no
    notifications.cfg yet; `disable 1` on it in the file switches it off. It
    says that this is this node only, and never writes notifications.cfg.
  - **The timers** go through `pbo timers enable|disable`, never systemctl
    itself. A first setup offers the default set (pbo.timer, pbo-prune.timer,
    pbo-verify.timer; pbo.timer also in integrated mode: it runs the only
    scheduled `ingest --pending` and the catalogue refresh), yes by default;
    pbo-test-restore.timer is a question of its own, no by default (it boots
    a copy of a guest). On a rerun active timers stay as they are and every
    "enable" defaults to no; only an explicit `INIT_TIMERS=n` or
    `INIT_TEST_RESTORE_TIMER=n` in the answers turns an active one off (`pbo
    timers disable`).
  - **The export step**: "[1] show [2] write to a file [3] already done"
    through `pbo key export` (`--to -`, or `--to FILE` with
    `/root/pbo-dr-key-<node>.txt` suggested); 2 by default on a first setup, 3
    on a rerun.
  - **A first backup**, yes by default on a first setup, no on a rerun.
    Standalone and both: `systemctl start --no-block pbo.service` (the
    timer's own path), and how to follow it (`journalctl -fu pbo.service`,
    `pbo status`). Integrated mode, where run-schedule backs up nothing: one
    guest as a Proxmox task, no by default, through `pvesh create
    /nodes/<node>/vzdump --vmid <id> --storage <id> --mode <the guest's mode:
    stop for a fuse container, VZDUMP_STOP_VMIDS or the tag pbo-stop, else
    VZDUMP_MODE> --compress 0`, started in a transient unit (`systemd-run
    --unit pbo-first-backup-<vmid> --collect`): pvesh runs a task in the
    foreground and waits for it to end, so init goes on at once and the task's
    log is in the GUI and in that unit's journal. The guest offered is the
    first one of BACKUP_ORDER's set that is not tagged pbo-skip. The call's
    parameters and its return value are checked against the API schema of
    Proxmox VE 9.3; UNVERIFIED: it has not yet run on a real node.
  - **The check**: once the steps up to the timers ran without a stop, init
    writes `STATE_DIR/init_completed_at` on a first setup, or on a rerun that
    finishes a first setup which stopped before (its marker
    `STATE_DIR/init_pending`), so doctor's grace period counts from there. A
    rerun never moves the stamp, and a rerun of a host set up before 0.7 (or
    by hand) gets none: doctor's FAILs there stay FAILs. Then `pbo doctor
    --fix`, and a summary: the target (masked),
    the cache, where the key lives, the guests, the mode, each timer with
    on/off and its next run, and the commands of a first restore. "Setup
    complete" is printed only when the exit status is 0.
  - **Exit status**: 0 only when every step succeeded, else the first
    failure's: 64 usage or short input, 69 target unreachable or a real doctor
    FAIL, 75 locked or a cache move running, 78 config, key or permission
    error, or the failing command's own. A step that cannot go on stops init
    there (what the steps before it set stays); the integration, timers,
    export, first backup and doctor let the steps after them run and are
    listed at the end.
- **One init at a time**: the guide and the answers path hold
  `LOCK_DIR/init.lock` (flock) for their whole run; a second one exits 75 and
  names the one that runs (its pid, user, start and terminal). A plan takes no
  lock, nor does the init of the repos alone.
- **`pbo init --plan`** (and `pbo --dry-run init`, `pbo --dry-run setup`):
  the preflight and every step's decision logic as if every question took its
  default (or its answer), printed as a table: per step keep, set, change,
  create, enable, run, skip, ask (an answer no default gives) or stop, with
  the exact command each action would run, then each question's answer key,
  its answer and where it comes from. Nothing is written: no directory, lock,
  log line, audit record or JSON marker, and no pbo of its own is run. No
  terminal needed. The exit status is the one init would end with where the
  plan can tell. With `--json` the object keeps every field of 0.6.1's
  `pbo --dry-run --json init` (status, ok, engine, dr_key, repos) and adds
  `steps` (step, action, what, command), `decisions` (key, value, source),
  `unused_answers` (key, source), `exit` and `needs_answers`; nothing secret
  is in it. Where the target step only plans a file restic needs to reach a
  new offsite target (a host key it pins, a new SSH key pair, the rest-server
  password file, RESTIC_ENV_FILE), the plan does not probe that target (a
  probe without the file would fail, or record a host key on first use): its
  row says that init checks it when it runs, after the file is written, and
  stops there when a repo there needs a DR key it was not given.
- **The answers path**: `pbo init --answers FILE|-` and the configuration
  flags `--set KEY=value` (repeatable; a later one wins, a flag wins over the
  file) and the path-only flags `--password-file FILE` (the DR key, a password
  file or an export), `--rest-pass-file FILE`, `--env-file FILE` (the
  variables for RESTIC_ENV_FILE), `--ssh-key FILE` and `--dr-key-stdin` (one
  line; without echo on a terminal). No flag takes a secret value. The same
  steps, apply functions and exit codes as the guide, every question answered
  from that source or taking its step's default. Every question has a stable
  answer key, a schema key the guide sets or an `INIT_*` name (the table in
  lib/init.sh; `pbo init --plan` lists the keys of the questions it asks);
  `INIT_*` never reaches the config, so pbo 0.6 never sees an unknown key.
  The answers file is read by the strict config reader (its messages name the
  file and the line) and refused (78, before any step runs, so nothing of the
  setup changes)
  when it is a symlink or no regular file, not owned by root (or the user pbo
  runs as), has `mode & 027`, lies below /etc/pbo or the config's directory
  (backup-host backs that up), or holds an unknown key, a schema key the guide
  does not set, a secret schema key (NTFY_URL, NTFY_TOPIC, NTFY_TOKEN,
  RESTIC_SFTP_COMMAND, and names like RESTIC_PASSWORD), a value its type
  refuses, an `export` or shell code. The files of the path flags follow the
  same rules and are read by the shell, never passed in a program's
  arguments; the DR key and rest-server password files (and the answers file
  itself) are opened once, checked through that open file and read from it,
  so a file put in place of the path later is never used. A refusal never
  repeats the value of a secret file's key or flag (it may be the secret,
  typed where its file belongs), and the audit record keeps a `--set` value
  only for a key that is no secret (else `KEY=<secret>`), a URL's login
  masked. On a configured host any key of the target step in the answers
  makes the target step run (a `RESTIC_CACERT` alone changes just that), and
  an SFTP or rest-server repo given as `RESTIC_OFFSITE_REPO` gives the
  defaults of its questions. An answer that no question of the run takes (a
  step this mode skips, a thing in place already) is named in the plan and,
  before the steps, on stderr. The server and topic of ntfy are no answer: the answers path
  keeps ntfy or turns it off (a server is set up on a terminal, or in
  NTFY_CREDS_FILE). Without a terminal it needs `--yes`: without it, init
  prints the plan of these answers (each decision with its source: answers,
  flag, default or current) and exits 64; on a terminal it shows the plan and
  asks once. The plan runs first in any case: an answer it needs and does not
  have (64), or a stop it foresees, ends init before any step changes
  anything.
  `--answers -` with `--dr-key-stdin` is 64 (one stdin). `--json` gives one
  object at the end (status, ok, engine, exit, failures), the plan as text
  on stderr; a plan that stops, or a run without `--yes` and without a
  terminal, ends with the error object of its exit status (the plan as an
  object: `pbo --json init --plan --answers FILE`). Without a local cache
  repo and without an offsite repo init stops (78): the target step for a
  host that has LOCAL_REPO=false, the cache step for a no to the cache repo
  when the target is "none" (on a terminal it asks again).
- **`pbo init --repos-only`**: the 0.6 `pbo init` by name (restic_init alone,
  its JSON and exit codes; with `--plan` or `--dry-run` 0.6.1's plan).

- **`pbo timers enable <set>` and `pbo timers disable <set>`.** A set is
  `default`, `all` (disable only) or names: `backup`, `prune`, `verify`,
  `test-restore`, `catalog`, `janitor`, or the unit names. `default` is
  pbo.timer, pbo-prune.timer and pbo-verify.timer on a host and
  pbo-janitor.timer on a janitor. pbo-test-restore.timer boots a throwaway
  copy of a guest, so no implicit set enables it: only its name does. Enable
  writes the schedule drop-ins the way `timers apply` does first, so a timer
  starts on the schedule the config says (a value pbo refuses for a timer of
  the set: 78, nothing enabled), then runs `systemctl enable --now` (a timer
  that is enabled but stopped is only started). A timer that is not running
  gets its last-trigger stamp cleared first (`systemctl clean --what=state`):
  every pbo timer has `Persistent=true`, so a run its calendar had while it
  was off would otherwise start the job at once. Its first run is the next
  one of its calendar from now; a run missed while it was off is not caught
  up. Where systemd cannot clear the stamp (before 247) the timer is still
  enabled and the output, the JSON (`stamp_reset`, `note`) and the audit line
  say it may start at once. Disable runs `systemctl disable --now`. A timer already in the wanted state is left alone: no
  systemctl call changes anything. The global `--dry-run` prints the plan,
  `--json` one object (each timer's change, state and next run), the text
  output each timer, its new state and its next run; every change gets an
  audit line. Exit codes: 64 for a name that is no timer of this role, 69 when
  systemctl fails.
- **The janitor's timer runs as JANITOR_USER without `systemctl edit`.**
  `pbo timers enable default` on a janitor writes the drop-in
  `pbo-janitor.service.d/user.conf` with `User=` and `Group=` from
  JANITOR_USER before it enables pbo-janitor.timer; root, a user that does
  not exist, a user without a group of its own name, or a value that is no
  user name is refused with 78 before anything changes. A janitor started as
  root stays root for `timers enable|disable`, as for `timers apply`; the
  audit lines of these three commands go into the janitor's own audit log,
  appended by JANITOR_USER and tagged `(as root)` (root writes nothing in that
  user's log directory). Before, `timers apply` as root only printed them.
- **A grace period in doctor after a new setup.** When
  `STATE_DIR/init_completed_at` exists (the new `pbo init` writes it at the
  end of a successful first setup), a guest without a snapshot is a WARN
  `not backed up yet (next run: <time>)` instead of a FAIL until pbo.timer's
  first scheduled run after that moment plus 12 hours: that first run uploads
  every guest in full, the longest run there is, and a host that was off at
  the time runs it at boot. The run comes from the calendar systemd runs
  pbo.timer on (else SCHEDULE_BACKUP), worked out with `systemd-analyze
  calendar`; without it only a plain daily time is worked out, anything else
  is not guessed. A guest that a PVE backup job backs up (integrated mode,
  or a guest a job owns in both mode), and a calendar pbo cannot work out,
  get a fixed window instead, DOCTOR_MAX_AGE after the setup (48 h by
  default), and the message says so. After the window it is a FAIL, as
  before. A doctor run that used the grace period says until when.
- **"No verify recorded yet" and "no restore test recorded yet" name the next
  run** of pbo-verify.timer or pbo-test-restore.timer, or, when the timer is
  not enabled, the `pbo timers enable` command that enables it. Both stay
  warnings.
- **`pbo _post-install [--layout deb|source] [--quiet]`**, a hidden command
  that ends every installation. It checks the config (report only), applies
  the permission table when a config exists (`doctor --fix --perms-only`),
  writes the timer schedules as drop-ins when a config exists (`timers
  apply`, also when only the cluster-shared config does; without any, as when
  pmxcfs is not mounted, the drop-ins are left alone), checks the
  notification templates, and
  prints a status block: the version and layout, whether this node is
  configured, the timers that run and the next command (`pbo init` on a host
  without a config, `pbo doctor` on a configured one). It writes nothing of
  its own, asks nothing, never enables or disables a timer, never touches the
  Proxmox integration, and always exits 0: a problem in a step is reported.
- **doctor names a missing CACHE_DIR**: the default one not made yet points
  at `pbo init`, one the config sets asks whether its disk is mounted.
- **`pbo integrate prepare [both|integrated] [--catalog-only] [--yes]`** makes
  this node ready for its pbo storage without adding it: the preflight,
  the catalogue, the spool and staging, the hook line in vzdump.conf,
  pbo-catalog.timer (through the switch of `pbo timers enable`: its schedule
  drop-in, its last-trigger stamp cleared, an audit line) and, last, the
  readiness stamp `STATE_DIR/pve-ready.<storage id>`: 0600, written
  atomically, with the node, the storage id, the mode, the spool, hook,
  catalogue and staging paths and the pbo version. The storage plugin will
  check it (0.7.1) before it lets this node add the storage. Without a mode
  it keeps what is in use: the mode (both on a standalone host) and, in mode
  both, a storage that is catalogue only (a pbo storage without a path, as
  `enable both --catalog-only` made it), so the register after it gives that
  storage no path; `prepare both` makes it a backup target, as before. A
  second run writes nothing and changes no unit (the catalogue is refreshed
  every time). A STATE_DIR that is a symlink is followed, as for the
  catalogue below it; the stamp itself is never written through one.
- **`pbo integrate register [--gui] [--yes]`** adds the storage: `pvesm add`
  (or `pvesm set` to converge one that is there), then PBO_INTEGRATION, last;
  the mode and catalogue-only come from the stamp. Without a stamp for this
  node and storage id, or one that no longer matches the config (another
  node, another spool, hook or catalogue path, the hook line gone), it exits
  78 naming `pbo integrate prepare`, and runs no pvesm. `--gui` changes
  nothing in storage.cfg and prints the GUI path instead (Datacenter ->
  Storage -> Add -> pbo, with the ID, Path, Nodes and Content to enter, or the
  Edit to make for a storage that is there), then writes PBO_INTEGRATION all
  the same; doctor warns until the storage is in storage.cfg. Both print the
  Proxmox backup job to create: Datacenter -> Backup, this node, the storage,
  compression none, the mode VZDUMP_MODE (the hook enforces it), and which
  guests (the backup set). A guest that needs stop mode (fuse,
  VZDUMP_STOP_VMIDS, pbo-stop) is no guest of a job in another mode, which
  the hook would fail for it: it gets a job of its own with mode stop. In
  integrated mode the selection is All, or with guests to leave out All with
  "Exclude selected VMs" (the stop-mode guests, pbo-skip, those not in
  BACKUP_ORDER). JSON: the object of `integrate enable`, with `action`
  `register`; `backup_job` has `mode`, `selection` (`all`, `exclude` or
  `choose`), `exclude` and `stop_job` (`{mode:"stop", guests}`, or null).
- **`pbo key export --to FILE|- [--force] [--no-ssh-key | --ssh-key FILE]`**,
  the disaster-recovery export: the repos (offsite, and the cache repo when
  it is on), the DR key (`RESTIC_PASSWORD=`), the rest-server login,
  `RESTIC_SFTP_COMMAND`, and for an SFTP target the SSH private key the
  login uses, the server's known_hosts entries and an ssh config file the
  command names (`-F`), as delimited `# BEGIN pbo-<kind> <path>` blocks;
  `RESTIC_ENV_FILE`'s lines too, the credentials of the other backends, and
  the files it names for credentials (`GOOGLE_APPLICATION_CREDENTIALS`,
  `RCLONE_CONFIG`, `AWS_SHARED_CREDENTIALS_FILE`, `AWS_CONFIG_FILE`). What ssh
  uses is asked from `ssh -G` (the command's options, or restic's own `[-l
  user] [-p port] host` without a command; it connects nowhere): the host,
  port and HostKeyAlias the known_hosts entries are looked up under, the
  known_hosts files, and the key: the command's `-i` or the IdentityFile of
  ssh's config, else ssh's default keys in the passwd home (never HOME, which
  `sudo -E` keeps). Of those, this Proxmox node's own `id_rsa` (its public
  half in pmxcfs' `priv/authorized_keys`: root login on every node) is left
  out with a note unless the command names it; one default key left is
  exported as one that may be the login, several stop the export (78,
  nothing written) until `-i` in the command or `--ssh-key FILE` (that file
  only) names the login. Without ssh the command's own `-p`, `-i` and
  `UserKnownHostsFile` count. A command that does not run ssh, or one with
  quotes (restic splits it as a shell does, pbo by blanks: a quoted password
  would come out as a host or a port), is not read, and a note says so.
  Notes, on stderr and in the JSON, name what is not in the export: a Host
  block of ssh's own config the connection depends on, rclone's own config
  for an `rclone:` repo, `~/.aws/credentials` for an `s3:` repo without keys
  in `RESTIC_ENV_FILE`, Google's default credentials for a `gs:` repo.
  `--no-ssh-key` leaves the private key out (the host keys stay, they are no
  secret). The file is written atomically with mode 0600, never through a
  symlink (the file, or the directory `--to` names), an existing one only
  with `--force`, and only into a directory whose real path, and every
  directory above it, belongs to root (or the user pbo runs as) and is not
  writable by group or others, but for a sticky one above it such as /tmp
  (73 otherwise, nothing written); `--to -` prints it to stdout. The format
  is the menu's export of 0.6 extended: `KEY=value` lines with the value as
  it is, the `RESTIC_PASSWORD=` line before every block, so the setup
  wizard's DR key step (0.6's too) takes the file. stderr lists what it
  holds and says to store it off the host and delete it there; `--json`
  gives one object with the path and that list. No secret goes into the
  arguments of a program pbo starts, a log or audit line (the target and the
  list of contents only), the JSON object or a message. On a janitor it is
  refused (64): its repo is the server's own directory and its key the
  hosts' key, so a recovery takes the export of a Proxmox host.
- **doctor** reports, with the fix: pbo's hook line in vzdump.conf or this
  node's readiness stamp while storage.cfg has no pbo storage for this node
  (another node's storage does not hide it; an unfinished prepare or enable:
  `pbo integrate register`, or `pbo integrate enable`, or `pbo integrate
  disable`); a readiness stamp of a storage id that is not this node's any
  more (`rm` it); a stamp that no longer matches the config (`pbo integrate
  prepare` writes it again), or whose catalogue-only differs from the
  storage, so that the next register would give the storage a path or take
  it away. `integrate status` shows the stamp (`ready`, `stale_stamps` in
  its JSON), and the prepare it names keeps the mode and catalogue only.
- **ADR 0010**: `pbo init` as the one entry point, and the rule that only init
  and the operator (`pbo timers enable|disable`) turn timers on or off. ADR 0007
  is amended (no mode prompt in install.sh; enable is prepare, then register).
- **A lifecycle test of the packages in a Debian trixie container** (CI, the
  deb job; tests/container/deb-lifecycle.sh): both packages on a fresh image
  without a terminal (the status block says "Not configured" and names `pbo
  init`, no live config, no timer enabled, no CACHE_DIR made, `pbo init --plan`
  exits 0 and writes nothing, `pbo setup` without answers is refused with 64),
  and the upgrade from the 0.6.0 packages (their sha256 pinned) with a config
  0.6.0 wrote: the config byte for byte the same, no timer enabled, "Next: pbo
  doctor", the new pbo reads the config, and `pbo --json init` without a DR key
  gives 0.6's answer (78, one object). Proxmox VE is not in the image: its two
  packages are empty stand-ins with the version numbers pbo-pve-storage depends
  on, so the test covers pbo's packaging, not Proxmox.
- **A cache move keeps the readiness stamp in step**: `pbo config set
  CACHE_DIR` rewrites this node's stamp with the new spool and staging
  (mode and catalogue-only kept) before it repoints the storage, also on a
  node prepared but not registered; a node without a stamp gets none. Such a
  node's change of CACHE_DIR is a move even when the cache holds only
  directories.

### Changed

- **CACHE_DIR is no longer created on every start.** It used to appear
  (`/var/cache/pbo` by default) as soon as any pbo command ran, before anyone
  chose where the cache should live. Now only a command that writes below it
  makes a missing one: backup, run-schedule, backup-host, ingest, fetch,
  restore, test-restore, catalog materialize, `pbo init` for a cache repo
  below it, and `integrate enable`. It gets the permission table's mode
  (closed to other users, an ACL entry per unprivileged CT) and an audit
  line. A directory that cannot be made stops the command with 73 and names
  `pbo init` and `pbo config set CACHE_DIR`. Prune and verify of a cache repo
  whose CACHE_DIR is missing say so instead of restic's "unable to open", and
  make nothing. `pbo preflight` no longer creates it either: a missing one
  passes when the backup could make it. STATE_DIR, LOCK_DIR and LOG_DIR are
  made at every start as before.
- **install.sh and both packages end with `pbo _post-install`.** install.sh
  runs it in place of its own permission pass and `timers apply`
  (`--layout source`); the postinst of `pbo` and of `pbo-pve-storage` run it
  with `--layout deb --quiet`, so the package's output is the status block
  plus any problem; its "Next: pbo init" on a host without a config is the
  whole setup.
- install.sh's closing text for a janitor enables the timer with
  `pbo timers enable default`.
- **`pbo integrate enable` is prepare, then register**, after one preflight
  and one question: the hook line and the readiness stamp exist before `pvesm
  add`, and PBO_INTEGRATION is still written last. So the plugin's check of
  0.7.1, which goes by the stamp and never by PBO_INTEGRATION, cannot refuse
  pbo's own enable (`pvesm add` goes through the same API as the GUI). Before,
  the storage came before the hook line and the timer. A step that fails
  stops it with its own exit status, and the message says which sub-step
  stopped, what is in place and what is not, and how to go on or take it
  back; each piece left is one doctor names. The JSON object gains `stamp`,
  `gui`, `gui_steps` and `backup_job`; its steps gain `stamp: <path>`.
- **`pbo integrate disable`** removes the readiness stamp right after it sets
  PBO_INTEGRATION=standalone (step `remove: <path>`), and turns
  pbo-catalog.timer off through the switch of `pbo timers disable`.
- **doctor: PBO_INTEGRATION both or integrated with no storage in storage.cfg
  is a WARN, not a FAIL**: `register --gui` leaves exactly that until the
  storage is added in the GUI. It names `pbo integrate register` and the GUI
  path with the values to enter (or `pbo integrate enable` when this node is
  not prepared). A guest that no backup reaches meanwhile is still a FAIL.
- **The menu's Export DR key runs `pbo key export`**: show it on screen
  (`--to -`) or write it to a file it asks for (`/root/pbo-dr-key-<node>.txt`
  suggested, an existing one replaced only after a yes), instead of writing
  its own copy to `/root/pbo-dr-key.txt` (which left out the cache repo, the
  SSH key and the host keys). Every hint to export the key names `pbo key
  export --to FILE` too.
- **`pbo init` writes RESTIC_SFTP_COMMAND with `-i` when more than one of
  ssh's default keys exists**, even on port 22 with a host key ssh has
  recorded: the command is then the only record of which key logs in (`pbo
  key export` exports that one; on a Proxmox node `id_rsa` is the cluster's
  root key).
- **`pbo setup` is an alias of `pbo init`**, its flags and `--dry-run` (the
  plan) included: `pbo --dry-run setup` is no longer refused (64). The one
  difference: `pbo setup` without a terminal on stdin and without answers is
  refused with 64, and nothing is read, mapped or written. 0.6 read the
  answers of its questions from stdin, one per line; the questions have a new
  order, so such answers would land on the wrong ones. The message names
  `pbo init --answers FILE --yes` and the KEY=value format.
- **`pbo init` without a terminal**, or with `--json` (`pbo job start init`,
  the janitor, scripts): the 0.6 init of the repos alone, its JSON (status,
  ok, engine) and exit codes (75 during a cache move, 78 without a readable
  key), plus one line on stderr naming what is not set up yet (the offsite
  target, the DR key, the timers), never on stdout. On a janitor `pbo init`
  stays the repo alone and says which steps do not apply there; answers are
  refused there (64).
- **`pbo --dry-run init` is the plan of every step** (above); the plan of
  the repos alone, 0.6.1's, is `pbo --dry-run init --repos-only`. Its JSON
  only gains fields.
- **The steps of the guide, from the 0.6 wizard**: the order above; a failed
  SFTP login stops init there (69, "fix the server side and run pbo init
  again"), with neither the repo nor its command written, where the wizard
  went on without a verified connection; a DR key that does not open the
  target's repo stops it with 78 (was 1); a cache move that fails stops it
  with its status; the ntfy server and topic are read without echo. Every
  question goes through one function with its answer key, and the end of the
  input stops the guide on a terminal as in 0.6.1 (64). The menu's Setup runs
  `pbo init`.
- **install.sh asks nothing about the integration mode**: the mode is chosen
  in init's integration step, the one place for it (`--integration` still
  installs the files of a mode). On a terminal its offer at the end is "Run
  pbo init now? [Y/n]", which runs `pbo init`; its closing texts name `pbo
  init`, and the timers by hand with `pbo timers enable`. Installing never
  enables a timer and never touches the integration, as before. The .deb's
  postinst no longer points a new host at `pbo setup`.
- **The cache step leaves out a mount point that is a file.** A container's
  /etc/hosts, /etc/hostname and /etc/resolv.conf are files bind mounted from
  the host's disk, often the filesystem with the most free space: init (and
  the 0.6 wizard) suggested `/etc/hosts/pbo-cache`, a directory that cannot be
  made, and the repo check below it waited for restic, which retries such a
  path for minutes, until it gave up (69). Found by the container test.
- **README, RUNBOOK and SECURITY describe `pbo init`**: README's install
  section (both packages, what an installation does and does not do, upgrading)
  and quick start (the steps, a rerun, the answers path, the timers); RUNBOOK's
  installing (also on a host that replaces a lost one), a new "The first hour"
  (doctor's grace period, the DR export off the host, following the first
  backup, an alert test, a first restore test, the schedule), "Running pbo init
  again" and "Upgrading to 0.7"; SECURITY's answers-file rules and the DR
  export. The timer examples use `pbo timers enable`.
- Texts that named `pbo setup` as the way to set up (the permission check,
  `pbo key export`, `pbo integrate`, the generated example config) name `pbo
  init`.
- The test suite runs no restic that keeps a cache in the invoking user's
  `~/.cache/restic` (each one points RESTIC_CACHE_DIR into its run
  directory), and tests/all.sh fails a run that leaves a new entry there.
  VZDUMP_CONF and VZDUMP_LOCK point into the run directories as the other
  PVE paths do (standalone doctor reads vzdump.conf now), and the run
  directory guard stops a test whose `key export` would read a key, an ssh
  home or a known_hosts file outside its run directory; ssh and getent have
  mocks (`ssh -G` only, with the test's config; the test's passwd home).

### Unchanged

- **A host set up before 0.7 sees no difference.** Its CACHE_DIR exists, so
  no command makes one; without `init_completed_at` doctor reports a guest
  without a snapshot as a FAIL, exactly as in 0.6.2.
- Every JSON field and exit code of 0.6.2: objects only gain fields (the
  plan of `pbo --dry-run --json init` among them). `timers apply` behaves as
  before. `integrate status|enable|disable` only gain fields, and enable
  makes the same changes as before (plus the stamp), in the new order.
- `restic_init` is its own function still: backup, batch and backup-host run
  it as before.
- Installing or upgrading never enables or disables a timer and never
  touches the Proxmox integration.

## 0.6.2 (2026-11-26)

Additions only: every JSON field, exit code, flag and config key of 0.6.1
stays as it was, and so does retention.

### Added

- **The guest's name in the Proxmox GUI.** The pbo storage's Backups view
  showed only the repo tiers in its Notes column (`pbo: cache+offsite`); a
  vzdump storage shows the guest's name there. It now shows both, such as
  `web01 · cache+offsite`. Each new snapshot records the name the guest had
  when it was backed up, from the config that is backed up (`hostname:` of a
  CT, `name:` of a VM), as a restic tag: `name=<name>` for a plain
  `[A-Za-z0-9._-]` name, `nameb64=<base64>` for any other (restic splits tags
  on commas). `pbo backup`, `run-schedule` (stream and batch), `pbo ingest`
  (the vzdump hook, `ingest --pending`) and `backup-host` (the node's name)
  write it. A name loses its control and invisible formatting characters and
  is cut to 128 characters; a guest without one gets no tag and is backed up
  as before.
- **`name` in the catalogue.** Each index entry has a `name`: the one the
  snapshot records or, for a snapshot made before 0.6.2, the name in the
  guest's current config (this node's, or another cluster node's in pmxcfs)
  while that vmid is still a guest of the same type, else `""`. The index
  stays version 1: the 0.6.1 plugin ignores the field, and this plugin reads
  an index without it as "no name". The plugin cleans the name again for the
  GUI and cuts it to 64 characters. A job's notes-template is still ignored.
- **`name` in `pbo list`.** `pbo --json list` has a `name` on each archive
  (the same name, `null` when there is none); the text output has a NAME
  column, last. The menu's restore and detailed status views show a guest's
  recorded name when the guest no longer exists, and the restore picker marks
  a snapshot taken under another name.

### Unchanged

- **Retention.** The name tag is display data: every forget (the cache and
  offsite tiers, the per-guest pass of a guest with several paths, the
  janitor's bound forget, `list --reasons`, `RETENTION_GROUP_BY=paths`) groups
  by paths or by vmid exactly as in 0.6.1, so snapshots with and without the
  tag, and a guest that was renamed, are retained as one guest.

## 0.6.1 (2026-11-26)

Fixes to 0.6.0 that change no contract: every JSON field, exit code and flag of
0.6.0 stays as it was.

### Fixed

- **`pbo --dry-run init` writes nothing.** It used to ignore `--dry-run` and
  create the repos. It now probes each repo read only (`restic cat config`
  with `--no-lock` and `--no-cache`) and prints what init would do: keep it,
  create it (with the `restic init` it would run), or fail on a key that does
  not open it. No directory, lock, log or audit line is written. The JSON
  object keeps `status`, `ok` and `engine`, with `status` `dry_run` and a
  `repos` list (tier, repo, state, action); the exit status is the one init
  would end with where the probe can tell (78 without a DR key or with one
  that does not open a repo, 75 during a cache move, 69 when a repo cannot be
  checked).
- **The setup wizard stops at the end of its input.** A question that got no
  answer used to take its default, so answers piped to `pbo setup` that ran
  short set up the rest of the host with defaults nobody chose (the
  integration step did so too). Every question now stops the wizard there
  with exit 64, names the step, and changes nothing after that question.
- **The setup wizard's exit status and closing text.** It returned 0 and said
  "Setup complete" when the repo init, the Proxmox integration step or the
  final `pbo doctor --fix` failed. A failed init stops it with init's exit
  status; a failed integration step (the plugin missing, `pbo integrate
  enable` or `disable` failing) or a doctor that finds problems lets the
  remaining steps run, and the wizard then lists what failed and exits with
  the first failure's status. "Setup complete" means every step worked. Right
  after a first setup doctor still reports each guest without a snapshot as a
  FAIL, so the wizard ends with 69 until the first backup ran; it says so.
  `install.sh` reports the wizard's status on a line of its own and keeps its
  own exit status: the install itself is complete, so a first install that
  ran the wizard still exits 0.
- **The DR key step no longer offers a new key for a repo that exists.** It
  probes the target first. When a repo is already there (a second node of a
  cluster, a host that restores after a loss) it asks for that repo's key (a
  password file, the menu's export, or typed without echo), checks that the
  key opens the repo, and writes it only then; a key that does not open it is
  refused. A new target keeps generating as the default. When the probe cannot
  tell (the target is unreachable), the wizard asks whether a repo exists
  there, yes by default; a key given there that cannot be checked either can
  be dropped for a generated one ("there is no repo there"). An existing key
  file that does not open the repo at the target stops the wizard instead of
  failing later in init. A key file is read up to its last line, also without
  a final newline. The probe reads restic's exit codes 10 and 12 (restic 0.17
  and later) and, for 0.14 to 0.16, restic's messages, each backend's
  not-exist error included. Where neither decides, a rest-server is asked for
  `<url>/config` itself (404: no repo; with restic before 0.17 it is asked
  first, since that restic retries the 404 until the probe's timeout), and a
  directory repo is judged by its config file only when that file is really
  missing (not when restic or the stat report permission denied, a stale NFS
  handle or another access error: an NFS export with root_squash reads like
  an empty directory). Anything else is "cannot tell".
- **Storage ids follow Proxmox VE's rule.** `pbo integrate enable` checks
  `PVE_STORAGE_ID` the way PVE's `parse_id` does: at least two characters, a
  letter first, letters, digits, `-`, `_` and `.` after it, and a letter or
  digit last (`pbo.node1` is valid, `pbo-` and `pbo.` are not). It refuses an
  invalid id before it takes its lock or creates anything.
- **The plugin's "newer than tested" warning.** It was written to the task log
  of every GUI restore. It is now given once per installed (package, version)
  and remembered in `/var/lib/pbo/plugin-version-drift`; a later upgrade to
  another version warns again. `pbo doctor` still names the drift on every run.
- **The Storage Box reminder.** `run-schedule` warned about Storage Box
  snapshots on every run and for every kind of target, a local directory
  included. It now warns only when the offsite target is a Storage Box whose
  snapshots are not confirmed, at most once a day (a stamp in `STATE_DIR`).
  Doctor's ransomware-backstop line says the same for every target, in words
  that name no provider.
- **Messages name the steps of the layout pbo was installed with.** The hints
  to install or remove the Proxmox integration say `apt install
  pbo-pve-storage` / `apt remove pbo-pve-storage` on the `.deb` layout
  (`/usr/lib/pbo`), `install.sh --integration ...` on the install.sh layout
  (`/usr/local/lib/pbo`), and the checkout's own `install.sh` when pbo runs
  from a source tree, instead of always both. A missing notification template
  points at `pbo doctor --fix` instead of install.sh.
- **Help texts.** `pbo help` names every kind of target (not only SFTP and an
  append-only rest-server), says what `init --dry-run` does and that setup
  and menu take no `--dry-run`, and lists the notification templates under
  doctor. The menu's help shows the configured DR key file instead of a fixed
  path, and its setup entry lists the steps the wizard really runs.
  `RETENTION_GROUP_BY=paths` was said to go in 0.7 (the schema, the examples,
  README, the 0.6.0 entry below): it goes in 0.8.

### Changed

- **`install.sh` writes no live config on a host.** It used to copy
  `etc/config.example` to `/etc/pbo/config`, which pinned every key the
  example sets (a `CACHE_DIR` line among them) and made a fresh host look
  configured. A fresh install now has no config until `pbo setup` writes one
  (pbo runs on the schema defaults until then), and the wizard's cache step
  offers its suggestion by default. The examples go to `/usr/local/share/pbo/`
  (the `.deb`: `/usr/share/doc/pbo/examples/`). A janitor still gets its
  first config from the janitor example, whose `RESTIC_OFFSITE_REPO`
  placeholder is now commented out, so the janitor points at no repo until
  one is set.
- **The `.deb`'s postinst runs the permission pass** (`pbo doctor --fix
  --perms-only`) as `install.sh` does, when a config exists. It reports what
  it finds and never fails the install.
- **`pbo doctor` checks the Proxmox notification templates** pbo installs into
  `/etc/pve/notification-templates/default` on a Proxmox node whose alerts go
  through Proxmox notifications (not with `NOTIFY_PVE=false`, nor in `auto`
  mode with ntfy configured): each one present, and whether it is the one
  this pbo ships. A missing one is a WARN, and `pbo doctor --fix` installs it
  (a plain copy into pmxcfs, which needs quorum; it warns otherwise). One
  that differs is reported without a WARN and never replaced: the directory
  is cluster-wide, and during a rolling upgrade another node's pbo may have
  installed its own (install.sh and the package install this one's). pbo
  never writes to `/usr/share/pve-manager/templates`.
- **`RETENTION_GROUP_BY=paths`** keeps working, and `pbo doctor` now warns
  that it is removed in 0.8, with the commands to check and switch.
- **CI checks the minimum Proxmox VE versions**: the `pbo-pve-storage`
  Depends, `install.sh`, `lib/integrate.sh` and README must name the same ones.
- `tests/init.sh` (new): `pbo --dry-run init` under the run-directory guard in
  a mode where every writer of pbo stops it, and the repo probe against real
  local restic repos and a stub of restic's old and new answers.
- The storage plugin is tested against pve-manager 9.3.1 and libpve-storage-perl
  9.1.26 (qemu-server 9.2.24, pve-container 6.1.28).


## 0.6.0 (2026-11-25)

The config becomes data with a schema (ADR 0009): pbo reads `/etc/pbo/config`
with a strict `KEY=VALUE` reader instead of running it as shell code, every key
is described once in `lib/config_schema.sh`, and `pbo config
list|get|set|unset|check|template` replaces editing the file by hand. On top of
that: moving the cache directory with its data (`pbo config set CACHE_DIR`),
retention per guest, one permission table with `pbo doctor --fix`, a setup
wizard that is safe to run again and asks for the type of offsite target, and
nothing that differs between installations hard-coded (timer schedules,
backend credentials, thresholds, per-node storage ids in a cluster).

### Upgrading from 0.5

These are the migration notes pbo, `install.sh` and the `.deb` point to.
0.6.0 is also the first release after 0.4.1: an upgrade from 0.4.1 picks up
the 0.5 changes as well (pbo-web removed, the optional Proxmox integration),
so read the 0.5.0 entry below first.

**What can stop the upgrade.**

- **The config is no longer run as code.** pbo 0.5 sourced `/etc/pbo/config`
  (and the cluster-shared `/etc/pve/pbo/config`). pbo 0.6 reads them with a
  strict reader that gives every accepted line exactly the value bash would,
  assigns only schema keys and refuses everything else. A refused line stops
  every pbo command, timer and the vzdump hook with exit 78, naming the first
  three lines; `pbo config check` lists them all.
- **`install.sh` refuses first.** Before it replaces any file it reads the
  existing configs with the reader of the version it installs and checks
  `RESTIC_ENV_FILE` (see Added). When pbo 0.6 would refuse either, it lists the
  findings, says "Nothing was changed" and exits. After installing missing
  dependency packages it checks the restic version (`RESTIC_MIN`, 0.14.0; 0.16.1
  with a rest-server login) and stops before any pbo file is installed if restic
  is older. `--force` installs anyway in both cases. The
  `.deb` cannot stop an upgrade that is already unpacked: its postinst runs `pbo
  config check` and prints what it finds.
- **Check before you upgrade**, with the new version from a checkout: `./pbo
  config check` reads the installed config the way 0.6 will (`--file F` reads one
  file). `--compare-bash` also sources the files the way 0.5 did, in a subshell
  with a clean environment (it runs the file), and names every key the two read
  differently.
- A config that only has `KEY=value` lines, quoted values and `${KEY}` references
  to keys set earlier (the generated example, what `pbo setup` writes) needs no
  change. What is refused, and how to write it instead:

  | Refused | Why | Write instead |
  |---|---|---|
  | `KEY=$(cmd)`, ``KEY=`cmd` `` | runs a command | the value itself (`KEY=/srv/backup`) |
  | `KEY=a b` | bash runs `b` as a command with `KEY=a` set | `KEY="a b"` |
  | `f() { ...; }`, `if`/`for`/`while`, `source file`, `. file` | code | delete them; the cluster-shared `/etc/pve/pbo/config` is read by itself |
  | `KEY+=more`, `KEY=(a b)`, `KEY[0]=a` | appends, arrays | the whole value: `KEY="a b"` |
  | `KEY=~/x`, `KEY=/a:~/x` | bash expands `~` | the full path: `KEY=/root/x` |
  | `KEY=${OTHER:-default}`, `${#X}`, `$1`, `$HOME`, `$$` | expansions other than a config key | the value: `KEY=/x`, or `KEY=${OTHER}` with `OTHER` set on an earlier line |
  | `KEY=${OTHER}` with `OTHER` not set earlier in the files | used before it is set (bash stops under `set -u`) | set `OTHER` first, or write the value |
  | `export FOO=1` (any variable but the proxy ones) | changes the environment of everything root runs | restic's variables: `RESTIC_ENV_FILE`; anything else: a systemd drop-in (`Environment=FOO=1`) |
  | `KEY="multi`<br>`line"`, a trailing `\` | a value must fit on one line | one line |

- Accepted with a warning (pbo runs; `config check` and doctor name it): `export
  KEY=...` of a config key (read, no longer exported to child processes), an
  unknown key (never assigned), a key set twice (the last wins), Windows line
  endings and a UTF-8 BOM (dropped; bash kept the CR in the value). `export` of
  `http_proxy`, `https_proxy`, `no_proxy` (and upper case) is accepted and
  exported to the programs pbo runs, as before.
- Only schema keys become variables. An environment switch set in the config
  (`PBO_REPO=cache`, `PBO_NO_NOTIFY=1`, `TMPDIR=...`) was honoured by 0.5 and is
  ignored now: set it in pbo's environment (doctor names it). `PATH`, `IFS`,
  `BASH_ENV` and pbo's own names in the config change nothing.
- In the cluster-shared `/etc/pve/pbo/config` a key flagged `exec` or
  `local-only` (`RESTIC_SFTP_COMMAND`, `RESTIC_BIN`, `PBO_VZDUMP_HOOK`,
  `RESTIC_ENV_FILE`, `PVE_STORAGE_ID`, ...) is ignored: doctor reports a FAIL and
  `config check` an error. Set it in `/etc/pbo/config` on each node.
- The file rules are unchanged: a group- or world-writable config, or one owned
  by anyone but root (or the janitor user), is refused (78).
- ntfy settings in a credentials file: the default file is now
  `/etc/pbo/ntfy.creds`, with `NTFY_URL`, `NTFY_TOKEN` and `NTFY_TOPIC`. An
  install that kept its ntfy settings in another file sets `NTFY_CREDS_FILE` to
  it (`NTFY_CREDS_FILE=/etc/ntfy/shared.env`), and `NTFY_CREDS_TOPIC_KEY` when
  the topic is under another key there; `pbo doctor` and `pbo notify-test` show
  whether alerts go out. A file that sources other files or runs commands is
  refused: write the values out. In the lines of `NTFY_URL`, `NTFY_TOKEN` and
  the topic key a value with spaces must be quoted (`KEY="a b"`), as in the
  config, or the whole file is left unused; a refused line of another key is
  only skipped (doctor names it).

**What behaves differently.**

- **Retention per guest.** `forget --group-by paths` kept each snapshot path as a
  guest of its own. A guest whose snapshots lie under more than one path (an
  earlier CACHE_DIR, a host backup whose path list changed) is now retained as
  one guest, so the next prune forgets snapshots 0.5 kept for it. A repo where no
  guest is split gets exactly the 0.5 restic calls, on the cache tier and
  offsite alike. Doctor names the split guests. `RETENTION_GROUP_BY=paths` keeps
  the 0.5 grouping; it is deprecated and removed in 0.8 (was: 0.7; see 0.6.1).
- **The `.deb`'s dependencies.** `restic (>= 0.14.0)` (was `>= 0.16`), so a
  distribution that ships 0.14 can install it, and the new `acl` (`setfacl`,
  `getfacl`) next to `util-linux`. `install.sh` installs `acl` and `util-linux`
  when `setfacl`, `getfacl`, `setpriv` or `findmnt` is missing.
- **`PVE_STORAGE_ID` in a cluster.** Its default is derived: `pbo` on a single
  node, `pbo-<node>` in a cluster, unless storage.cfg already has a pbo storage
  for this node, which keeps its id. So no installation is renamed by the
  upgrade; a node of a cluster that turns the integration on from scratch gets
  a storage of its own (`--nodes <node>`, its own spool), and `pbo integrate
  enable` pins the id in the local config. The key is per node: the
  cluster-shared file cannot set it. PVE backup jobs name a storage, so create
  them per node; pbo never edits jobs.cfg, and doctor explains the move from a
  shared `pbo` storage (RUNBOOK, "In a cluster").
- **Timers through drop-ins.** The schedules are config keys (`SCHEDULE_*`).
  `pbo config set` writes `/etc/systemd/system/<timer>.d/schedule.conf`; the
  unit files keep the defaults and are never edited. `install.sh` and the
  `.deb`'s postinst run `pbo timers apply`, so a reinstall keeps a custom
  schedule. An `override.conf` from `systemctl edit` that sets `OnCalendar=`
  (the way to change a time before 0.6) wins while the timer's key is at its
  default; doctor and `pbo timers` say so. Once the key is set, pbo's
  `schedule.conf` sorts after it and resets `OnCalendar=`, so the config wins.
  Move the time into the key and remove the override's `OnCalendar=` lines.
- **Config writes.** `pbo setup`, the menu and `pbo integrate` write through the
  same writer as `pbo config set`: values quoted, comments, owner and mode kept,
  always the local file. Running `pbo setup` again keeps every setting you do
  not change.
- **A CT's mapped root** comes from its `lxc.idmap` line, else 100000, and no
  longer from `/etc/subuid` (pve-container never reads that file). On a host
  with a custom root range there, the CACHE_DIR ACL entry moves to the uid the CT
  really runs as.
- `pbo doctor` refuses unknown arguments (64; it ignored them), and a
  group-writable CACHE_DIR is a warning (at most 0750).

**After the upgrade**, in this order:

1. `pbo config check`: no errors (warnings are named, pbo runs with them).
2. `pbo doctor`: the new checks (permissions, split guests, the timers'
   drop-ins, the storage id, the restic version) name what to do.
3. `pbo --dry-run doctor --fix`, then `pbo doctor --fix`: applies the
   permission table and writes the timer drop-ins (`install.sh` already ran
   the permission part; the `.deb` does not). Add `--fix-parents` when doctor
   says an unprivileged CT cannot pass a directory above CACHE_DIR.
4. When doctor lists a guest whose snapshots lie under more than one path:
   `pbo --dry-run prune` (or `pbo list --reasons <vmid>`) before the next prune
   shows what retention per guest will remove.

Added
- **The config schema** (`lib/config_schema.sh`): one row per key with its type,
  default (derived ones as `${KEY}` references to earlier keys, or computed),
  section, roles (host, janitor) and flags (secret, exec, local-only, internal,
  advanced, managed, follows, samefs, on_change, deprecated, template). It covers
  every key pbo reads, also those that only had an inline default before
  (`LOCK_DIR`, `CATALOG_*_WAIT`, `JOB_*`, `TR_HISTORY`, `TR_STORAGE`,
  `VERIFY_READ_DATA`, `VERIFY_SUBSET`, `PBO_KNOWN_HOSTS`, ...); the defaults are
  the ones 0.5 gave.
- `pbo config list [--all]` (each key of this role with its value, its source:
  `config`, `shared` for the cluster-shared file, `env`, `default`, and its type;
  `--all` adds the test hooks and the other role's keys), `pbo config get KEY`
  (one effective value; a secret prints `<set>` or `<unset>`; an unknown key
  exits 64) and `pbo config template [--role host|janitor]` (the example config
  generated from the schema). `pbo config show` keeps its format and JSON
  envelope; each key there now also has `type`, `section`, `default`, `flags`,
  `roles`, `description`, `managed_by` and `known`, and the envelope names
  `local_file`, the file pbo writes.
- `etc/config.example` is generated by `pbo config template` (the same active
  keys and values as before, so a new install gets the same first config); CI
  fails when it is stale. Each commented line shows the key's default, written
  out, so that removing the `#` from any one line gives a line the reader
  accepts and bash reads the same (`HOST_BACKUP_EXCLUDES` too, which 0.5 wrote
  with a `${...:-...}` the reader refuses).
- `pbo config check [--file F [--shared]] [--role host|janitor]
  [--compare-bash]`: reads the config with pbo's reader and lists every error
  and warning as `file:line` (lines pbo refuses, exec and local-only keys in the
  cluster-shared file, unknown keys, keys set twice, test hooks, values of the
  wrong type, keys the role does not use, deprecated keys, a BOM, CR line
  endings, a broken role config) and the errors of `RESTIC_ENV_FILE`. `--file F`
  reads F alone (`--shared`: as the cluster-shared file). `--compare-bash`
  (migration debugging, never the default: it runs the file) also sources the
  files as 0.5 did and names every key bash reads differently. Exit 78 when pbo
  refuses or ignores a line; `--json` gives `{status, ok, errors, warnings,
  ignored, files, compare_bash}`. Its messages never repeat a secret. On a
  janitor it stays root and asks whether `JANITOR_USER` can read each file.
- `pbo config set KEY VALUE [KEY VALUE...] [--shared] [--yes] [--force]` and
  `pbo config unset KEY... [--shared] [--yes]`: any number of changes in one
  transaction on the local config, under the lock `LOCK_DIR/pbo.config` (busy:
  75). Each value is checked against its type (78 with the reason). Refused: a
  key another command manages (`PBO_INTEGRATION`: `pbo integrate`), an unknown
  key unless `--force`, a key the role does not use, `KEY=VALUE` typed as one
  argument (named by its key only: the value may be a secret). The file is
  edited in place (the active line replaced with its end-of-line comment, else
  the commented template line, else under its section header), values are
  quoted for the reader and bash alike, the candidate is read back by both
  before it replaces the file (temp file in the same directory, fsync, rename),
  and owner, group, mode and an extended ACL are kept. `--dry-run` prints the
  diff (secret values hidden); `--json` gives each key's value before and after.
  The audit log records the change with secrets masked. `--shared` writes the
  cluster-shared file instead (not a secret, exec or per-node key, not
  `CACHE_DIR` and the keys that follow it; only while pmxcfs is mounted; a file
  another node changed meanwhile is not overwritten, 75). Hooks: a new
  `RESTIC_OFFSITE_REPO` or `RESTIC_CACHE_REPO` needs `--yes` (no data is moved);
  `PVE_CATALOG_MOUNT` and `PVE_CATALOG_MOUNT_DIR` restart pbo-mount.service if it
  runs; `SCHEDULE_*` write the timer drop-ins; `CACHE_DIR` creates an empty
  cache or moves one with data. A key that follows `CACHE_DIR` is never pinned
  at its derived default. On a janitor, set and unset run as root (root writes
  the 0640 config its user only reads).
- **Moving the cache directory**: `pbo config set CACHE_DIR <new> [--yes]
  [--keep-old] [--fix-parents] [--verify-data] [--force]`, and `--resume` or
  `--abort` for an interrupted move. Every check first, all failures at once and
  nothing changed (78 for a path pbo will not take, 69 when the system refuses):
  an absolute canonical path without symlinks, empty or new, no system
  directory, not nested with the old one, every directory above it root's and
  not writable by others; not tmpfs or FUSE, a network filesystem only with
  `--force`; enough free space on another filesystem (`CACHEMOVE_SPACE_FACTOR`,
  default 1.1, times the cache); every unprivileged CT's mapped root can pass
  every directory on the way and the filesystem takes POSIX ACLs (else the exact
  `setfacl` lines, or `--fix-parents`); with the integration on, a pbo storage
  of this node alone; no filesystem mounted below the old cache; nothing
  running. Then a journalled move (`STATE_DIR/cache-move.json`): every pbo lock,
  pbo-mount.service stopped, the storage disabled, staging cleared, the target
  created with the CACHE_DIR permissions, the data renamed (same filesystem and
  mount) or copied and verified (`cp -a`, the trees compared, `restic check` of
  the copied repo, `--read-data` with `--verify-data`), the config written in
  one transaction with the keys that follow, the storage pointed at the new
  spool and enabled, the catalogue refreshed, the permissions applied, the old
  copy removed when it holds only pbo's own directories (`--keep-old` keeps it),
  the mount started again. A failure before the config write rolls back at
  once; after it the move only goes forward (`--resume`). A move with data needs
  `--yes` (or a yes on a terminal); an empty cache is only created.
- A cache lock (`LOCK_DIR/pbo.cache`), shared by backup, ingest, fetch, restore,
  test-restore, backup-host, `catalog materialize` and pbo-mount.service and
  exclusive for a move: they exit 75 while a move runs. While a move is
  unfinished, backups, ingest, restores, the mount, the vzdump hook's
  backup-start and `restic init` stop with 75 and say how to finish it, doctor
  FAILs, and no empty repo is created at either place.
- A pbo process that waited for a lock (`backup --queue`, run-schedule, prune,
  verify) and finds that its config changed meanwhile (a cache move, `config
  set`) starts itself again with the new config, at most three times in a row.
- **Retention per guest** and `RETENTION_GROUP_BY` (advanced; `guest`, or
  `paths` for the 0.5 grouping, removed in 0.8 (was: 0.7); any other value is treated as
  `paths` and flagged, so a typo never turns on deletions). Doctor names the
  guests whose snapshots lie under more than one path (a warning with `paths`,
  whose old paths are never pruned) and a guest that shares a path with another
  vmid or with untagged snapshots (retained per path, as before). On a host whose
  offsite is append-only the janitor's setting decides there.
- **Permissions**: one rule table (`lib/perms.sh`) of path, owner, group, mode,
  ACL and class (fix, ask, check) per role, every path a config value. Doctor
  checks it: CACHE_DIR closed with an ACL entry per unprivileged CT (an entry
  counts only when the ACL mask lets it through), the directories above
  CACHE_DIR (passable by each CT's mapped root, tested with `setpriv`), the cache
  repo, spool and staging, LOCK_DIR, logs, STATE_DIR, the catalogue, the restic
  cache, the config directory and file, the DR key, the rest-server password,
  `RESTIC_ENV_FILE`, the ntfy credentials, the mount point's parent and the
  metrics directory; on a janitor the user's own paths. A filesystem without
  POSIX ACLs is named with its fix (`zfs set acltype=posixacl`); symlinks and
  shared system directories are reported, never changed.
- `pbo doctor --fix [--fix-parents] [--perms-only]`: applies the fix rules (and
  the timer drop-ins), then shows the full report. `--dry-run` lists the changes;
  each change made is audit-logged (`perms fix <path> mode 0755->0700`); `--json`
  adds `changes`. `--fix-parents` also adds a traverse-only entry `u:<uid>:--x`
  to each directory above CACHE_DIR that blocks a CT (nothing else is ever
  changed there). `--perms-only` runs the permission section alone. Every
  change goes through a file descriptor opened without following symlinks and
  checked for type, links and path. On a janitor started as root the fix runs as
  root before pbo drops to `JANITOR_USER`. `install.sh` runs `pbo doctor --fix
  --perms-only` once the files are in place.
- `RESTIC_ENV_FILE` (advanced, local-only; default `/etc/pbo/restic.env`):
  `KEY=VALUE` lines in the config grammar, given to restic and nothing else.
  This is where S3, B2, Azure, GCS and rclone credentials go; a `rest:`, `sftp:`
  or local repo needs none, and a missing file is fine. A file that is a
  symlink, owned by another user, writable by group or others or readable by
  others, or that sets `PATH`, `LD_*`, `RESTIC_PASSWORD*`, `RESTIC_REPOSITORY*`,
  `RESTIC_FROM_*`, `RESTIC_CACHE_DIR`, `RESTIC_HOST`, the rest-server login, a
  config key or one of pbo's internal names stops every command except config,
  doctor, version and help with 78, like a refused config line (`catalog
  _umount`, the mount unit's cleanup, runs too, since it runs no restic);
  `config check` lists its errors by line and doctor reports them. The values
  are set on restic's command alone, so pbo's shell, the programs it runs and
  the hooks never see them; doctor, `config list|show|check` and the report
  show the file and its key names, never a value. The permission table checks it
  (0600 or 0400).
- **Timer schedules as keys**: `SCHEDULE_BACKUP`, `SCHEDULE_PRUNE`,
  `SCHEDULE_VERIFY`, `SCHEDULE_TEST_RESTORE`, `SCHEDULE_CATALOG` (host) and
  `SCHEDULE_JANITOR` (janitor), in systemd's `OnCalendar=` syntax, with
  `SCHEDULE_*_DELAY` for the timers' `RandomizedDelaySec=`. The defaults are the
  units' own times (05:00 nightly, Sunday 06:30, Wednesday and Saturday 10:00,
  every 15 minutes, 12:30 on a janitor). A value is checked with
  `systemd-analyze` (without it, a narrow check that takes the common forms
  only); unit-file syntax (`%`, `\`, `=`, `[`, a newline) is always refused. A
  change writes the drop-in, reloads systemd and resets the timer's persistent
  state (an enabled timer is stopped, its stamp cleared with `systemctl clean
  --what=state`, and started again if it ran), so the next run is computed from
  now and a time moved earlier does not start the job at once; a disabled timer
  stays disabled. A key back at its default removes the drop-in.
- `pbo timers apply`: writes (or removes) every drop-in of the role from the
  config. Doctor warns when a drop-in does not match the config, when systemd
  has not reloaded, and when the calendar systemd runs is not the config's.
  `pbo timers` shows the calendar systemd runs, the source of the configured
  one (default, config, shared, env) and where the two differ.
- **Per-node storage ids** in a cluster (`PVE_STORAGE_ID`, see "Upgrading").
  `pbo integrate enable` refuses (69, nothing changed) to take over another
  node's pbo storage or to change the path of an entry it shares with other
  nodes; `pbo integrate disable` refuses another node's storage, and takes this
  node off a shared entry's `nodes` instead of removing it. Doctor FAILs a
  storage whose `nodes` leave this node out and, in a cluster where `pbo` serves
  more than this node, names the move node by node.
- `RESTIC_MIN` (advanced; default 0.14.0, the oldest restic with every feature
  pbo always uses; a rest-server login needs 0.16.1). Doctor reports the restic
  version and FAILs below the minimum; `install.sh` refuses before it copies any
  file and names what to install (`--force` installs anyway). Nothing is
  downloaded. `pbo list --reasons` works on restic 0.14 to 0.16 too.
- Thresholds that differ between sites are advanced keys with the old fixed
  values as defaults: `PREFLIGHT_POOL_FREE_PCT` (150), `BATCH_FIT_PCT` (85),
  `INGEST_PENDING_MIN` (10 min), `PVE_SPOOL_MAX_AGE` (24 h),
  `PVE_JOB_WINDOW_MIN` (60 min), `CATALOG_STAGE_WAIT` (10 s),
  `CACHEMOVE_SPACE_FACTOR` (1.1). A value that is not a whole number falls back
  to the default (doctor names it).
- `pbo [--json] doctor --report`: an environment report for a bug report (pbo's
  version and layout, PVE package versions, restic, kernel, perl, bash, systemd,
  OS release, UTC offset, single node or cluster, CACHE_DIR's filesystem type and
  ACL support, each repo's backend type, append-only, the integration mode,
  whether `RESTIC_ENV_FILE` exists, the optional tools). No node or host name,
  URL, user, path or secret.
- `pbo catalog _umount`, pbo-mount.service's `ExecStopPost`: lazily unmounts what
  is mounted at `PVE_CATALOG_MOUNT_DIR`, only when it is a FUSE mount. It runs no
  restic, so it also runs on a config pbo refuses.
- Doctor names a missing tool with its package: `setfacl`, `getfacl` (acl),
  `setpriv`, `findmnt` (util-linux).
- Tests: `tests/hardcode.sh`, a lint that fails on an absolute path, host name,
  IP address or clock time in what runs on a host that is not a schema default,
  a comment or an entry with its reason in `tests/hardcode.allow`;
  `tests/portability.sh` (RESTIC_ENV_FILE, both install layouts, RESTIC_MIN,
  time zones, custom idmaps, `doctor --report`); `tests/schedule_config.sh`;
  `tests/docs.sh` (every schema key in the example, every command and flag of
  `pbo help` and of the docs' code blocks, `./pbo` and `runuser` lines
  included, accepted by the parser; a trailing unknown flag refused with 64 by
  every command but a listed few whose parser ignores extra words, and whose
  documented flags are checked against a list; a `--dry-run` after the command
  refused as a doc bug).
  tests/docs.sh, tests/integrate.sh, tests/menu.sh and tests/schedule_config.sh
  run pbo through a copy that stops it (99) when it resolves a path outside
  their run directory (tests/fixtures/run_dir_guard.sh).
- `NTFY_CREDS_TOPIC_KEY` (default `NTFY_TOPIC`): which key of `NTFY_CREDS_FILE`
  holds the topic, for a credentials file shared with other tools; the file is
  read with the strict reader.

Changed
- `load_config` reads the config files with the strict reader and never sources
  them. The merge (with `PBO_CONFIG` unset the cluster-shared file, then
  `/etc/pbo/config`, which wins; with `PBO_CONFIG` that file alone), the
  precedence (file, then environment, then default; an empty value is the
  default) and the owner and mode rules stay. Only schema keys become variables;
  `set_defaults` applies the schema's defaults. Startup costs no more than the
  0.5 `source`.
- `pbo setup` is safe to run again: each question offers the effective setting
  and Enter keeps it (CACHE_DIR, LOCAL_REPO, the offsite repo and, for an sftp
  one, host, port, user, key and pinned host key read back from
  `RESTIC_SFTP_COMMAND`, retention, ntfy, `BACKUP_ORDER`, the schedules), and an
  answer that keeps a setting writes nothing. A configured offsite repo is shown
  (its login masked) and kept unless you choose to change the target; replacing
  it asks first (pbo moves no snapshot). 0.5 asked for an SFTP host on every run
  and rewrote the repo, the ssh command and the pinned host keys.
- `pbo setup` asks for the type of offsite target: an SFTP server (any host,
  port, user and key; the repo is `sftp:<user>@<host>:<path>`, with
  `RESTIC_SFTP_COMMAND` only when the port, the key, the pinned host key, kept ssh
  options or a host key ssh has not recorded yet needs it), a rest-server (URL,
  user, a 0600 password file, append-only or not; a login in a URL is moved out
  of it), a local or mounted directory, or another restic backend (the
  repository string; the variables that backend reads are named, read without
  echo and written to `RESTIC_ENV_FILE`, 0600). The Storage Box hints and its
  snapshot question (`STORAGE_BOX_SNAPSHOTS_CONFIRMED`) come only for a host
  below its domain. When the type changes, the old type's keys go.
- `pbo setup`'s cache step lists the local disk filesystems with type and free
  space, suggests `<mount>/pbo-cache` on the one with the most (the default only
  on a first setup), warns when the root filesystem is smaller than 1.5 times the
  largest guest's dump, and sets the directory with `pbo config set CACHE_DIR`
  (dry run first, then the change on a yes, `--fix-parents` offered when a CT
  could not pass a directory above it). It no longer pins `RESTIC_CACHE_REPO`.
- `pbo setup` checks numbers, choices and schedules against the schema and asks
  again until they are valid (the end of the input stops it), sets the four
  host schedules (with their drop-ins), defaults the timer questions to no on a
  re-run, and ends with `pbo doctor --fix` and its report. The files it writes
  (the DR key, a rest-server password, `RESTIC_ENV_FILE`, known_hosts) are
  written atomically, never through a symlink; an existing DR key is never
  replaced.
- The generated example shows an sftp repo as `sftp:<user>@<host>:<path>` and
  when `RESTIC_SFTP_COMMAND` is needed (it showed a provider alias).
- Doctor's config check reads the schema: every value against its type,
  deprecated keys with their replacement, and "unknown" for a key neither the
  schema nor the list of environment switches has (it was any upper-case word
  that pbo's code did not contain); in a cluster the cluster-shared file's too.
  It reports what the reader found (an ignored key in the shared file is a FAIL,
  its warnings are WARNs). A space-separated `VZDUMP_STOP_VMIDS` is a warning:
  pbo splits it on commas only.
- Doctor's permission lines come from the rule table; a fixable finding ends in
  "(pbo doctor --fix)", and the paths that pass are one line. The CACHE_DIR
  closing each backup does is the table's CACHE_DIR rule (ACL entries first,
  never closed without them, never on a shared directory or in a dry run).
- The audit.jsonl record of `pbo config set|unset` and `pbo doctor --fix` says
  `read_only: false` (a dry run: true).
- Doctor's warning about a PVE job near a pbo timer compares the job with the
  configured backup, prune and verify schedules and names the closest run and
  `PVE_JOB_WINDOW_MIN` (it said "within an hour" whatever the window).
- Guest ownership (`both`, `integrated`) counts only the pbo storages that serve
  this node: a cluster-wide job on another node's storage does not back up this
  node's guests. The catalogue, `pbo integrate` and doctor take the storage id
  from `PVE_STORAGE_ID`, never from a literal `pbo`.
- pbo-mount.service runs `pbo catalog _umount` after it stops instead of
  `umount -l` of a fixed path.
- Every restic call that opens a repo goes through one wrapper, which sets
  `RESTIC_ENV_FILE`'s variables and the rest-server login in its own subshell.
- Preflight reads storage.cfg from `PVE_STORAGE_CFG` and the node name from the
  configured pmxcfs directory; `install.sh` takes the default log, state and
  cache directories from the schema.
- `pbo help` lists the forms it was missing (`config check --file F --shared`,
  `config unset --yes`, `help` itself; `integrate enable both --catalog-only`,
  since `integrated --catalog-only` is refused) and leaves out on purpose the
  flags meant for internal callers (`backup --queue`/`--now`, `restore
  --isolate`/`--restricted`, `test-restore --restricted`).
- The storage plugin is tested against pve-manager 9.2.41, libpve-storage-perl
  9.1.25, qemu-server 9.2.24 and pve-container 6.1.28 (doctor and the plugin
  warn about newer ones; the minimum versions are unchanged).

Fixed
- `pbo config template` and `pbo help` read the machine's config (without
  `PBO_CONFIG`), created pbo's directories and appended a read-only record to
  the audit log. They now run before the config is loaded: no config file is
  needed or read, nothing is written, and they work as any user on a machine
  without `/etc/pbo`.
- `install.sh` on an upgrade said that the pbo storage was not created yet and
  listed every timer as not enabled, even when the storage, the vzdump hook
  line and the timers were in place. Its closing message now reads the state
  (systemctl is-enabled, storage.cfg, vzdump.conf; nothing is changed to find
  out): each timer enabled or not, `storage <id> present`, and the next step
  (`pbo integrate enable <mode>`) only for what is missing. A fresh install
  gets the same guidance as before. It checks the files `pbo integrate` uses
  (`VZDUMP_CONF`, and `PBO_VZDUMP_HOOK` as pbo's own hook), and a
  catalogue-only storage needs no hook (a foreign one is left as is) and gets
  `integrate enable both --catalog-only` as its next step.
- `pbo list` and `pbo metrics` took any word: a misspelt `--reasons` was read
  as a vmid (an empty list, exit 0), and a misspelt `--no-write` wrote
  METRICS_FILE. Both now refuse an unknown flag with 64.
- `pbo setup`, the menu and `pbo integrate` wrote values unquoted (a value with
  a space, `&` or `|` broke the file), dropped a replaced line's comment, forced
  mode 0600 (a janitor's 0640 root:<user> config became unreadable for its
  user), renamed a temp file from `/tmp` (not atomic), and wrote the
  cluster-shared file when no local one existed.
- The wizard wrote `NTFY_URL=` on a no to ntfy and accepted any number.
- `pbo config` showed `LOCK_DIR` and the keys that only had an inline default as
  secrets (the old key list missed them).
- With another `PVE_CATALOG_MOUNT_DIR`, stopping pbo-mount.service left a dead
  FUSE mount behind.
- `rotate-key` exported the rest-server password into pbo's own shell and ran
  restic outside the wrapper.
- The CACHE_DIR ACL entry (and doctor's check of its parents) used root's range
  from `/etc/subuid`, which pve-container ignores: with a custom range there a
  CT without an `lxc.idmap` line got the entry on the wrong uid and its vzdump
  failed.
- `pbo backup-host` always excludes `RESTIC_PASSWORD_FILE` and
  `RESTIC_REST_PASSWORD_FILE` as configured, whatever `HOST_BACKUP_EXCLUDES`
  says, so a literal exclude list cannot let the DR key into the repo after the
  password file moved.
- The check for a running vzdump (`_vzdump_running`, `ingest --pending`)
  silenced the rest of the command's error output when the vzdump lock file
  existed.
- Doctor's messages about the config file and its directory said root runs the
  config as code.
- Restores to a new vmid and restore tests of containers failed at the isolation
  step on pve-container 6.1.28 and later: those versions write a read-only `meta:`
  line (restore time, a uid) into every container config, which pbo treated as
  host-bound and could not delete. It is metadata only and now kept, as it was
  for VMs.

Docs
- ADR 0009 (config schema, reader, writer, retention per guest, permissions,
  cache move, wizard, portability).
- README: Configuration, Moving the cache directory, Compatibility (what the
  suites and CI test, and what they do not). RUNBOOK: upgrading to 0.6, changing
  the schedule, moving the cache, re-running setup, clusters, backends with
  `RESTIC_ENV_FILE`. SECURITY: the config as data, exec keys and the shared
  file, `RESTIC_ENV_FILE`, the permission table.

## 0.5.0 (not released)

0.5.0 was not released on its own: its only build was the pre-release
0.5.0-rc1, and everything below ships in 0.6.0.

Changes behaviour: pbo-web is gone, and the Proxmox integration is new (off by
default). A host that stays `standalone` and never ran pbo-web behaves as 0.4.1.

Removed
- **pbo-web, the web UI** (ADR 0008, supersedes ADR 0005): the Go code, the
  `pbo-web` package, `pbo-web.service`, `pbo-web-helper.service`, the egress rule,
  `etc/web.env.example`, `packaging/dev-build-web.sh`, the CI job and the web design
  files. The Proxmox GUI (with the integration) and the CLI cover it; isolated
  restores stay `pbo restore`. `install.sh` removes a pbo-web it installed
  (services, binary, the `pbo-web` user, `/etc/pbo/web.env`, `/etc/pbo/web-tls`);
  the `pbo` package `Breaks: pbo-web`, so apt removes the old package. Close TCP
  8008 in the firewall afterwards. The CLI options pbo-web used stay.


Added
- `PBO_INTEGRATION=standalone|both|integrated` (default `standalone`, unchanged
  behaviour, no extra `pvesh` calls) and guest ownership (lib/ownership.sh,
  ADR 0007): in `both`, run-schedule skips guests that an enabled PVE backup job
  to a `pbo` storage owns and logs which job; in `integrated` it backs up nothing.
  If the jobs cannot be read it backs up every guest (fail open) and warns.
  Doctor's freshness check and test-restore cover PVE-owned guests too.
- `guests --json` has `owner` (`pve|pbo|none`) and `owner_job`; `status --json`
  has `integration`. Doctor reports the mode and, with the integration on, flags
  an unowned guest in `integrated` (FAIL), `pbo-skip` on a PVE-owned guest, a
  guest in two pbo jobs and unknown ownership (WARN). A manual backup of a
  PVE-owned guest warns that it is an extra backup.
- New config keys for the integration (see etc/config.example); a janitor refuses
  any mode but `standalone`.
- `pbo catalog refresh|show|materialize <archive>|release [--all]` (lib/catalog.sh,
  ADR 0006 Phase 1). `refresh` reads both repo tiers with `--no-lock` and writes
  the index the PVE storage plugin will read (`PBO_CATALOG`) atomically, merged
  by vmid and timestamp, with the snapshot id per tier and an `offsite_only`
  flag; an unreadable tier fails the refresh and keeps the old index.
  `materialize` stages one archive in `PVE_STAGING_DIR` with `restic dump
  --no-lock` (cache first, offsite for offsite-only archives), or with
  by default as a symlink into `pbo-mount.service` (restic mount of the cache
  repo, layout verified in spike A; `PVE_CATALOG_MOUNT=false` for dump only).
  From a GUI request (`--background`) a cache archive is linked through the
  mount inline, waiting at most `CATALOG_MOUNT_BG_WAIT` (10 s), so Show
  Configuration answers on the first click. `release` removes staged
  archives older than `PVE_STAGING_TTL` and stops an idle mount. With the
  integration on, run-schedule and prune refresh the index at the end (a failure
  is a warning). prune and verify stop an active `pbo-mount.service` before they
  take exclusive repo locks. New units `pbo-catalog.service`/`.timer` (every
  15 minutes) and `pbo-mount.service`, not installed yet and left out of the
  `pbo` package.
- The Proxmox VE storage plugin `pve-plugin/PboPlugin.pm` (type `pbo`, ADR 0006):
  lists the catalogue's archives (and, when the storage has a `path`, archives a
  PVE job wrote to `<path>/dump` that are not ingested yet) as ordinary vzdump
  backups with a note per tier, and stages one for a restore or Show
  Configuration with `pbo catalog materialize`. `status`, `activate_storage`,
  `list_volumes` and `path` only read the index and stat the spool: no fork, no
  network, no FUSE. `list_volumes` dies with "run: pbo catalog refresh" on a
  missing index. Remove, real prune and protection changes are refused;
  `protected` is always 1 and notes are accepted and dropped. The options are
  `path` (optional, not fixed), `nodes`, `disable` and `content`; no
  `prune-backups`. A restore warns in the task log when pve-manager,
  libpve-storage-perl, qemu-server or pve-container is newer than the tested set.
- The index has `spool_dir` (informational; the plugin uses the storage's
  `path`).
- Third package `pbo-pve-storage_<version>_all.deb`: the plugin and the
  catalogue/mount units. Depends on `pbo (= version)`, `libpve-storage-perl
  (>= 9.1.18)` and `pve-manager (>= 9.2.29)`, activates the `pve-api-updates`
  trigger, never edits storage.cfg or vzdump.conf, and its prerm refuses removal
  while storage.cfg has a `pbo:` storage or vzdump.conf runs the pbo hook.
- `pbo ingest --vmid V --archive P` (lib/ingest.sh, ADR 0006 Phase 2): uploads an
  archive a PVE backup job wrote to the pbo spool (`PVE_SPOOL_DIR/dump`). The
  archive must lie in the spool itself, be a regular file (no symlink) and be
  named `vzdump-<lxc|qemu>-V-<ts>.<tar|vma>`. Ingest takes only the guest's lock
  (busy: exit 75 at once, never `pbo.global`), renames the archive into
  `$CACHE_DIR/V` (same filesystem, so the snapshot path is the same as for pbo's
  own backups), writes the `.conf` sidecar, backs it up to the cache and copies it
  offsite synchronously, and adds it to the catalogue. It sends no notification
  (PVE notifies about its job) and logs into the PVE task log. When nothing
  reached a repo the archive goes back to the spool; when only the offsite copy
  failed it exits 69 and the cache keeps the snapshot.
- `pbo ingest --pending`: ingests spool archives older than 10 minutes unless
  vzdump runs (`VZDUMP_LOCK`), then runs an unfiltered, idempotent `restic copy`
  cache → offsite. run-schedule runs it first when the integration is on (a
  failure is a warning).
- The vzdump hook `lib/vzdump-hook` (plain sh), shipped in `pbo-pve-storage` as
  `/usr/lib/pbo/vzdump-hook`. It exits 0 without starting pbo unless `STOREID` is
  a `pbo:` storage in storage.cfg (pbo's own `--dumpdir` runs have none), then
  runs the hidden `pbo _vzdump-hook`: `backup-start` refuses a compressed target
  and a guest pbo backs up in stop mode (fuse, `VZDUMP_STOP_VMIDS`, `pbo-stop`)
  in a snapshot or suspend job; `backup-end` runs `pbo ingest`; `log-end` removes
  the task log copy from the spool. The prerm guard checks for this path.
- Metrics: `pbo_ingest_last_*` (time, success, duration of the last ingest).
- `pbo integrate status|enable <both|integrated> [--catalog-only]|disable`
  (lib/integrate.sh), the one switch for the Proxmox integration. All three are
  idempotent, honour `--dry-run` (planned commands and the vzdump.conf diff) and
  are audited; enable/disable need root and are refused on a janitor.
  - `status [--json]`: mode, PVE versions against the minimums, plugin present
    and loadable, the storage (read from storage.cfg), the hook, the spool, the
    catalogue, the PVE jobs to pbo with their problems, guest ownership, ACLs,
    and the exact storage.cfg stanza and vzdump.conf line for a recipe.
  - `enable`: preflight first (versions, plugin, repos readable, spool and
    staging on CACHE_DIR's filesystem, no storage id of another type, no foreign
    `script:` in vzdump.conf unless `--catalog-only`), then a catalogue refresh,
    the spool (0755) and staging (0700), `pvesm add pbo <id> --content backup
    --nodes <node> [--path <spool>]` (or `pvesm set` to converge the path), the
    hook line after a marker comment in vzdump.conf (atomic, mode and owner kept;
    `--catalog-only` removes ours), `pbo-catalog.timer`, a warning for ACLs that
    give others than root@pam Datastore.* on the storage, and `PBO_INTEGRATION`
    written last.
  - `disable`: refused while an enabled PVE job writes to a pbo storage (pbo
    never edits jobs.cfg); `PBO_INTEGRATION=standalone` written first, then
    `ingest --pending` (refused while spool archives remain), our hook line(s)
    removed (vzdump.conf comes back byte for byte), the mount stopped and staging
    emptied, `pvesm remove`, the timer disabled.
- Doctor with the integration on: FAIL for PVE older than the minimum, a missing
  or unloadable plugin, a missing storage or one of another type, a missing,
  foreign or non-executable hook (backup target), a storage path that is not
  `PVE_SPOOL_DIR`, a spool on another filesystem than the cache, spool archives
  older than 24 h, and an enabled pbo job with its own `script`, compression,
  `prune-backups`, `protected`, or a stop-mode guest in a job of another mode;
  WARN for PVE newer than the tested set, an old or missing catalogue, a disabled
  pbo job, `notification-mode none`, a job within an hour of pbo.timer, prune or
  verify, ACLs for others than root, too little spool space and a disabled
  `pbo-catalog.timer`. In standalone it warns (reading storage.cfg, no pvesh) when
  a pbo storage is still configured.
- `pbo timers` lists `pbo-catalog.timer` too when the integration is on.
- `install.sh --integration standalone|both|integrated` (`--mode` is an alias;
  refused with `--janitor` unless standalone). Without the flag it keeps
  `PBO_INTEGRATION` from the existing config, asks on a terminal, and otherwise
  installs standalone. For both/integrated it checks pve-manager >= 9.2.29 and
  libpve-storage-perl >= 9.1.18 before copying any file, installs the plugin
  (load-tested, removed again when it does not load; the PVE daemons are reloaded
  only when the file changed), the hook in `/usr/local/lib/pbo/vzdump-hook` and
  the catalogue/mount units (not enabled). It never creates the storage. An
  explicit `--integration standalone` on a host whose config says both or
  integrated runs `pbo integrate disable` first and then removes the plugin
  (never while storage.cfg still has a pbo storage). install.sh is now a set of
  functions with a guarded main.
- `pbo setup` has a "Proxmox integration" step between the guests and the
  timers: it shows `pbo --dry-run integrate enable <mode>` and applies it after a
  yes (without the plugin it says how to install it and stays standalone).
- Test mocks: `dpkg-query`, `pveum`; `pvesm add|set|remove` edit
  `$MOCK_STORAGE_CFG`; `systemctl enable|disable|is-enabled`. New suites
  `tests/integrate.sh` and `tests/install.sh`.
- Tests: `tests/perl.sh` (Test::More against stubbed PVE modules, in
  `tests/all.sh` and CI) and the opt-in `tests/integration/pve-storage.sh`
  (`--load-only` loads the plugin against the installed PVE libraries without
  installing it; `--full` adds a temporary storage and only runs with
  `PBO_IT_PVE_STORAGE_FULL=1`). CI checks the third package's trigger and prerm.

Changed
- The upload half of a backup (restic backup of `$CACHE_DIR/<vmid>`, copy
  offsite, drop the loose archive) is one function, `_upload_dumpdir`, shared by
  `backup`, `run-schedule --batch` and `ingest`.
- A PVE backup job in stop mode uploads at `job-end` instead of `backup-end`
  (ADR 0006, amendment 14): vzdump restarts a stopped guest only after
  `backup-end`, so the guest stayed down until the offsite copy was done.
  `backup-end` now checks the archive and records it; a failed upload at
  `job-end` fails the job. Snapshot and suspend mode are unchanged.
- In a synchronous PVE API request (Show Configuration, the Restore dialog, a
  QEMU restore before its worker starts) the storage plugin no longer stages an
  archive inline: it runs `pbo catalog materialize --background` with a 20 s
  timeout, which returns a staged archive at once or starts a detached staging
  and fails the request with "retry in a few minutes". LXC restores (a worker)
  and the CLI still wait.
- `pbo-catalog.service` runs `pbo catalog release` before each refresh, and
  release also removes staged archives the catalogue no longer lists (pruned).
- prune, verify and `catalog release` do not stop `pbo-mount.service` while a
  process reads through it: prune and verify wait up to
  `CATALOG_MOUNT_BUSY_WAIT` seconds (900), then exit 75. In standalone they no
  longer look at the mount (no systemctl call).

Fixed
- CACHE_DIR (pbo's own dump directories and the Proxmox spool) was 0755, so a
  local user could read a plaintext vzdump archive while a backup ran. pbo now
  closes it to other users before every backup. vzdump's tar of an unprivileged
  CT runs as the CT's mapped root and has to reach its tmpdir under CACHE_DIR,
  so that uid gets an ACL entry (`u:<uid>:--x`) first; without `setfacl` (package
  acl) the directory stays open. Doctor warns while it is open and fails when it
  is closed without the entry for a local unprivileged CT.
- A staged symlink into the mount kept `pbo-mount.service`, and its lock on the
  cache repo, up for the whole `PVE_STAGING_TTL` (6 h). Mount links now go after
  `PVE_STAGING_LINK_TTL` (15 min) while nothing reads through the mount, and the
  idle mount stops. Help text of `ingest --pending` and `catalog release` updated;
  RUNBOOK has a section on running the integration.
- `tests/integration/pve-storage.sh --load-only` failed on a host where the plugin
  is installed (it loaded the checkout's copy over the registered one). It now
  checks that the installed file is the checkout's and tests that one, so it can
  run after every Proxmox upgrade as the RUNBOOK says.
- A GUI restore of an **unprivileged** container through the mount failed with
  "tar: -: Cannot open: Permission denied": Proxmox hands the archive's open fd to
  `lxc-usernsexec tar` (the CT's mapped root, e.g. uid 100000), and FUSE refuses
  every request from another uid without `allow_other`. `pbo-mount.service` now
  runs `restic mount --allow-other` (file modes still apply) and refuses a mount
  point whose parent is not root-only.
- Lines pbo writes into a Proxmox task log (the vzdump hook) are ASCII: the PVE API
  hands task logs out as latin1, so "→" showed up as "â" in the GUI.
- A stop-mode Proxmox job now keeps vzdump's `.log` in the snapshot: `log-end`
  leaves it in the spool for the job-end ingest. (Snapshot mode uploads at
  backup-end, before vzdump writes the log; it stays in the Proxmox task history.)
- Doctor warns when a stop-mode job's guests together (their newest archives)
  need more spool space than is free; until now it compared only the largest
  single archive.
- The question `integrate enable --catalog-only` asks now says what happens to
  `/etc/vzdump.conf`: untouched, or (when downgrading from a full enable) pbo's
  hook line removed. It used to list the file as if the hook were being added.
- The regression suite for the 0.4.0 audit fixes (now tests/regressions.sh) ran
  with the default LOCK_DIR, so as root it could take `/run/pbo/pbo.global` and
  leave lock files there; it now uses its own lock directory like the other
  suites.
- `ingest --pending` ran an unfiltered `restic copy` cache → offsite, which also
  re-uploaded cache snapshots that offsite retention had removed (for example
  old snapshots of a deleted guest). An ingest whose offsite
  copy fails now records `<vmid>_<ts>` under `STATE_DIR/ingest-copy`, and
  `--pending` copies exactly those (`--tag vmid=,ts=`, like the upload) and
  drops each record once copied. Doctor fails when a record is older than 24 h.
- `pbo restore` and `pbo test-restore` restored a **privileged** container as an
  unprivileged one. Proxmox leaves the `unprivileged:` line out of a privileged
  CT's config, and pbo read a missing line as "unprivileged", so the copy got
  shifted uids (files owned by 100000+) and `--restricted` (pbo-web without
  Sys.Modify) did not refuse it. A missing line now means privileged; with no
  config sidecar pbo reads the `pct.conf` vzdump puts in the archive. In place
  since the restic engine was added.
- `pbo --dry-run run-schedule` took REAL backups: each guest's `backup --queue`
  child never saw `--dry-run` (stop-mode guests were stopped). It now only logs
  and returns `would_backup` without starting anything (also with `--batch`).
- Doctor and `integrate status` flagged a PVE job with "Keep all backups" as a
  `prune-backups` problem: the API returns `prune-backups` as an object, which is
  now normalised (`keep-all=1` alone is fine).
- `run-schedule --batch` held no per-guest lock between dump and upload, and
  uploaded `$CACHE_DIR/<vmid>` without checking the archive was still there: an
  ingest of the same guest in between could leave an empty snapshot counted as
  OK. Batch now holds each guest's lock from dump to upload (a busy guest fails)
  and a vanished dump fails the guest.
- The prune, verify, restic, append-only and audit test suites ran the host's
  real `systemctl`; they use the mock now.
- A restic backup or copy that failed for another reason than a repo lock ended
  `backup` and `backup-host` with exit 1 and "stopped unexpectedly" instead of
  their own message and exit code (70, or 69 for the offsite copy): the lock
  check's empty result tripped errexit.
- The guest metadata cache split `pvesh` fields on tabs, and `read` merges empty
  tab-separated fields: a guest without a name had its tags read as its name, so a
  `pbo-skip` or `pbo-keep-*` tag on it was ignored.

Docs
- ADR 0006 accepted, with amendments (optional integration, a step-by-step bring-up,
  libpve-storage-perl >= 9.1.18, `pbo ingest --pending` instead of `pbo sync`).
- ADR 0007: install modes `standalone|both|integrated` (`PBO_INTEGRATION`) and one
  owner per guest. Nothing is built yet; `standalone` stays the default.

## 0.4.1 (2026-11-22)

The first packaged 0.4 release: CI failed for the v0.4.0 tag, so v0.4.0 has no
.deb. 0.4.1 is 0.4.0 plus the fixes below.

Fixed
- `restore` without `--storage` ended silently (exit 127, or pvesm's own exit
  code) when `pvesm` was missing or failed, e.g. without quorum. It now says that no
  storage was found and asks for `--storage`.
- Tests are hermetic: a `pvesm` mock, and the schedule tests no longer ask the
  real host's pvesh/pct. CI had been red because restore tests reached
  for a real `pvesm`. Root-only checks are skipped when the suite runs unprivileged.
- CI: the .deb job inspected both packages in one `dpkg-deb --info` call (it takes
  one archive) and failed as soon as pbo-web was packaged. Failing tests are now
  reported as annotations.

Docs
- ADR 0006 (proposed): pbo as a native Proxmox VE storage. PVE lists and restores
  pbo's snapshots from the GUI first. Datacenter -> Backup jobs come later, and a
  Backup Provider plugin only if needed.

## 0.4.0 (2026-11-22)

Changed (behaviour)
- **A restore is isolated by default** (CLI, menu and web): every NIC
  `link_down=1`, autostart off, and under the test-restore allowlist everything
  that reaches into the host is removed (bind/device mount points, `devN`,
  hookscripts, raw `lxc.mount`/`lxc.hook` lines, passthrough, unknown keys,
  `features` beyond nesting/keyctl/fuse, `lxc.cgroup2.devices.*`,
  `lxc.apparmor.profile`). It runs under a config lock, so the copy cannot be
  started halfway; if isolation fails the new copy is destroyed and the restore
  fails. Before, a CLI restore kept `onboot: 1`, the original's MAC/IP and its
  bind mounts, so it autostarted next to the original at the next reboot.
  `--keep-network` restores the copy exactly as the original (disaster recovery)
  and is refused while the original still exists in the cluster. `--isolate` is
  accepted (the default). `--restricted` (passed by the web UI for users without
  Sys.Modify) refuses privileged containers.
- `verify` fails when a repo tier cannot be opened (unreachable or wrong
  password); it used to skip it and report OK, so the rotating deep read silently
  passed over offsite. It also queues on the schedule lock and uses `--retry-lock`.
- Locks live in `/run/pbo` (root only; `STATE_DIR/lock` when not root) instead of
  the world-writable `/var/lock`; `doctor` warns about a world-writable `LOCK_DIR`.
- A per-guest retention tag never keeps fewer than `KEEP_OVERRIDE_MIN_LAST` (3)
  snapshots; `doctor` warns about guests below the default retention and about
  skipped (`pbo-skip`) guests.
- test-restore locks its throwaway vmid (free cluster-wide), no longer the source
  guest (whose nightly backup it used to block), uses its own temp directory, and
  clears `protection` before destroying the throwaway. The record says how the
  answer was proven (`respond_check`: exec, agent, or running for a VM without
  an agent). Privileged containers need Sys.Modify from the web UI.
- The janitor unit runs prune, verify and doctor even when one fails; on a
  janitor a guest with no new snapshot within `DOCTOR_MAX_AGE` is a problem and
  an alert (its host stopped sending).

Changed (breaking for `--json` consumers)
- The `--json` output is a versioned contract: every object carries
  `schema: 1`, there is exactly one object per command on stdout, and errors are
  JSON too (`status: "error"`, `exit`, `error`). Counters are numbers
  (`run-schedule` `backups_ok`/`backups_failed`/`duration_s`), `prune`
  `failed_tiers` is an array, `status` reports `locks.global` / `locks.schedule`
  as objects instead of `global_lock`/`lock_state` strings, and `doctor` lists its
  findings (`findings: [{level, message, vmid}]`).

Added
- Web UI (ADR 0005): `pbo-web`, an optional HTTPS UI on port 8008.
  Sign in with a Proxmox VE account (TFA included); permissions come from
  Proxmox. Dashboard, guests, snapshots, restore wizard, restore-test evidence,
  jobs with a live log, maintenance (verify, a prune plan, the real prune behind a
  typed confirmation, unlock, run the schedule, test notification), per-guest
  policy. Not yet: config editing, timers, DR key export, an audit-log page.
  At most 256 connections in all and 32 per source address.
  An unprivileged, systemd-sandboxed web process talks to a root helper on a Unix
  socket that re-checks every request against PVE and runs only allowlisted pbo
  commands. Separate `pbo-web` .deb (amd64); `install.sh` installs it when built.
- Jobs: `pbo job start <command> [args]` runs an action in the background
  and prints its id at once; `job list|show|log [--from N] [--follow]|cancel`.
  With systemd each job is a transient unit `pbo-job-<id>` (survives the caller,
  cancel stops its cgroup), otherwise its own session (`JOB_RUNNER=direct`).
  Each job keeps meta, log and result (exit code + the command's JSON result) in
  `STATE_DIR/runs/<id>/`; `JOB_KEEP` (200) finished jobs are kept. backup and
  prune jobs queue behind a running backup and show as `queued`. `status --json`
  lists the active jobs (`jobs_active`). Only actions can be jobs; arguments are
  passed as argv, never through a shell. Admission: one active prune / verify /
  run-schedule / test-restore at a time (per dry run), no duplicate job for the
  same command and guest, at most `JOB_MAX_ACTIVE` (20) active jobs and
  `JOB_MAX_PER_USER` (5) per user.
- Audit: `PBO_AUDIT_USER` (set by the job runner and the web UI) names who asked
  for an action; each `audit.jsonl` line also has `via`, the `client` address (web)
  and the `job` id, and the text `audit.log` names the same user.
- `pbo policy get|set <vmid>`: read and change a guest's policy (skip,
  stop mode, own retention) without editing Proxmox tags by hand. `set` rewrites
  only the `pbo-*` tags, keeps every other tag in order, validates `--keep`
  (d/w/m/y each at most once), supports `--dry-run` and is audited.
- `restore --start` boots the restored guest; see "Changed" for the
  isolation every restore now gets. The JSON result says `started`, `network`
  and `stripped`.
- `list --json` archives carry `ts` (the value `restore` takes), `type`, the full
  snapshot `id` and a real `age_seconds` (it was always 0).
- `NOTIFY_LEVEL=fail|warn|all`: failures only (default), plus warnings,
  plus every successful run, for ntfy and Proxmox notifications alike. Warnings
  are now actually sent at `warn`: a test-restore throwaway left behind, an old
  key still valid on an append-only offsite after `rotate-key`. `notify-test`
  reports the level. `NTFY_ON_SUCCESS=true` still works (means `all`); `doctor`
  suggests the new key and flags an unknown level.
- Read views for scripts and the web UI: `pbo guests` (policy, newest snapshot,
  staleness, last restore test per guest), `pbo timers`, `pbo config` (effective
  config, secrets never shown, URL credentials masked), `pbo version`.
  `config` prints values only for known keys that cannot carry a credential;
  tokens, topics, the ntfy URL, the SFTP command and any key pbo does not know
  are reported as set/unset only.
- Scheduled restore tests: `test-restore --scheduled` and the weekly
  `pbo-test-restore.timer` (Sat 10:00) rotate through the backup set (`TR_PER_RUN`):
  a guest whose latest test failed first (at most one per run), then
  never-tested guests, then the oldest-tested.
- Restore-test evidence: every test appends a record (snapshot, repo tier, stages
  with durations, result) to `STATE_DIR/restore-tests.jsonl`, and
  `restore-report.{json,txt}` is rewritten with history and per-guest coverage.
  `pbo restore-report [--days N]`, also in the maintenance menu.
- `doctor`: a guest whose latest restore test failed is a problem; warns when the
  last test is older than `TR_MAX_AGE` (21 days) and on leftover throwaway guests.
- Metrics: per-guest restore-test time, result and duration, and the last
  `test_restore` run.

Fixed (from a code audit)
- `rotate-key` could leave the cache repo opening only with a new key it never
  saved (a failed `key list` ended it silently after the cache was rotated; the
  menu then shredded the new key). Now: add and verify the new key on every repo
  first (undone on any failure), then install the new password file (the old one
  kept until its keys are gone), then remove the old keys. The menu never discards
  the new key on a failure.
- `setup` overwrote an existing DR key; it now keeps it.
- Batch mode dropped the per-guest `keep=` tag (the next prune used the defaults)
  and did not count phase-1 failures.
- `restore-host` extracts only into a new or empty directory, never into `/` or
  system paths.
- Jobs (and so every web action) ignored the cluster config `/etc/pve/pbo/config`.
- `list --json` printed nothing above ~460 snapshots (argv limit); the same limit
  is gone from `guests` and `metrics`. `list` with an unreadable repo is an error,
  not an empty list. `unlock` exits non-zero when a repo could not be unlocked; a
  failed space reclaim after prune is an error and an alert.
- `backup-host` stored private keys in the repo (`/etc/pve/priv`, node TLS keys,
  rest password, pbo-web's key); they are excluded now.
- Logs were 0644; they are 0600 (logrotate creates them 0600). URL credentials
  are masked in every log line, job log, alert and JSON string. The ntfy token is
  passed to curl on stdin, not on its command line. The metrics temp file is no
  longer predictable, and a metrics directory not owned by root is refused.
- The config is refused when owned by anyone but root (or the janitor user).
- A command that failed without a message (an errexit deep in a function) now
  logs and alerts, and in JSON mode prints the error object; an error raised
  inside `$(...)` no longer disappears into the captured output.
- `run_stream` wrote vzdump/restic progress nowhere but the per-run log; it goes
  to stderr (and so into web job logs) too. Children no longer inherit pbo's lock
  file descriptors (a qemu started by a restore kept the lock).
- `list --reasons` on a janitor no longer moves the prune baseline.
- `--json metrics` and `--json help` print one JSON object; `test-restore
  --scheduled` prints one summary object (also when there is nothing to test).
- `_cfg_set` (setup/menu) creates the config when missing (a .deb install had
  none) and escapes `&`, `|` and `\` in values.

Fixed
- A restore-test record reported `cleanup_ok: true` even when the throwaway
  could not be destroyed (jq `false // true`).
- `backup` tried to clear stale locks on the offsite repo even with
  `OFFSITE_ENABLED=false` (and hung when that repo was unreachable).
- `init --json` let restic's own message onto stdout, so the output was not JSON.
- test-restore booted its throwaway copy with the source guest's host bindings:
  as root, `pct restore` keeps bind and device mount points and raw
  `lxc.mount.entry`/`lxc.hook.*` lines, so the copy could write into a host
  directory the running original also uses. Isolation is now an allowlist:
  every config key of the throwaway must be known-safe (disks, mount points and
  unused entries only as volumes owned by the throwaway, an ISO only as cdrom; any
  config section, e.g. pending changes applied at start, refuses the boot);
  everything else is removed before boot and recorded
  as `stripped`. If anything unsafe remains, or network/autostart is still on,
  the test fails at the new `isolate` stage without booting.
- test-restore could destroy a guest it did not create: the throwaway vmid is
  picked before the (slow) fetch, and cleanup ran `destroy --purge` on that id
  even when the restore had failed. Cleanup now runs only after this run's own
  restore succeeded, and only for the restored guest type.

Changed
- The throwaway guest gets `onboot 0` and the tag `pbo-throwaway` before it boots.
- A failed restore test now runs and records its cleanup stage; a missing storage
  is recorded as a failed test instead of aborting before the record.

## 0.3.1 (2026-11-22)

Added
- Prometheus metrics as a node_exporter textfile (`METRICS_FILE`), rewritten after
  run-schedule/verify/prune/manual backup; per-guest values come from the snapshot
  summaries. `pbo metrics`.
- JSON audit log (`AUDIT_JSON`, `audit.jsonl`): every command with user, args,
  exit code, duration and a read-only flag, plus restore events. logrotate config.

Fixed (janitor, from a security review)
- The forget is bound to the checked snapshot set: the janitor asks restic for
  the plan first, refuses if it contains a snapshot that arrived after the
  checks, and then forgets exactly the planned ids.
- A malformed or unreadable baseline blocks prune and fails `doctor` instead of
  being treated as "nothing suspicious". Unparsable snapshot times count as
  suspicious.
- The baseline is written only after every forget succeeded, stamped with the
  time of the check.

## 0.3.0 (2026-11-21)

Added
- Per-guest policy from Proxmox tags: `pbo-skip`, `pbo-stop`,
  `pbo-keep-{daily,weekly,monthly,yearly}-N`. Keep overrides travel in the
  snapshot (`keep=` tag), so prune and the janitor apply them without Proxmox.
  `KEEP_OFFSITE_YEARLY`.
- Notifications through Proxmox's notification system (`NOTIFY_PVE`, default
  `auto` = when no ntfy is configured), fields `type=pbo`/`hostname`, templates in
  `/etc/pve/notification-templates/default/`. `pbo notify-test`. `doctor` warns
  when nothing would alert.
- Janitor hardening: keep tags may only raise retention there; prune is refused
  while snapshots are dated in the future (`FUTURE_SKEW`), and `doctor` fails on
  them; a new snapshot claiming a time before the janitor's last run (a backdated
  insert) blocks prune too; retention fails closed when the snapshot list can't be
  read.

## 0.2.0 (2026-11-21)

Added
- Append-only offsite: a restic rest-server in `--append-only` mode as the offsite
  repo (`OFFSITE_APPEND_ONLY`, `RESTIC_REST_USERNAME`, `RESTIC_REST_PASSWORD_FILE`,
  `RESTIC_CACERT`). `doctor` proves the server refuses deletes. ADR 0004.
- Janitor role (`PBO_ROLE=janitor`, `install.sh --janitor`, `pbo-janitor.timer`):
  retention and verify on the storage side, freshness check of every guest in the
  repo. Drops root and re-execs as `JANITOR_USER`.
- `verify --scheduled`: reads the next 1/`VERIFY_ROTATE` of the data per run, all of
  it every `VERIFY_ROTATE` runs. `pbo-verify.timer` (weekly). `doctor` reports the
  last verify and fails if it failed.
- `doctor` warns about config keys pbo doesn't know (typos) and about a config
  written for a newer pbo (`PBO_CONFIG_VERSION`).
- `.deb` package (`packaging/build-deb.sh`), built in CI.
- `SECURITY.md` with a threat model. Integration test against a real Proxmox host
  (`tests/integration/pve.sh`).

Changed
- sftp options are passed to sftp repos only, `--cacert` to rest repos only.
- A `PBO_CONFIG` that points at a missing file is an error (exit 78). It used to run
  on built-in defaults, against a different repo.

## 0.1.0 (2026-11-16)

First release: restic engine (vzdump archive stored in restic,
cache tier + offsite copy over native SFTP), LXC and QEMU, cluster-aware
(`BACKUP_ORDER=auto`, `PRUNE_OWNER`), `menu`/`setup`, `doctor`, `test-restore`,
`rotate-key`, `backup-host`/`restore-host`, scheduled prune with a schedule lock
so prune and backup never overlap.
