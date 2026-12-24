# ADR 0010, `pbo init` as the one entry point, and who turns timers on

- **Status:** Accepted with the 0.7.0 release. Proposed 2026-11-26.
- **Decision:** `pbo init` is the whole setup, and the only way pbo sets a host up.
  On a terminal it is a guide through every step in one order; without one it takes
  its answers from a file or flags; `--plan` shows what each step would do and
  writes nothing. `pbo setup` is an alias. Without a terminal and without answers
  `pbo init` is still what it was in 0.6: the repos alone, with the same JSON and
  exit codes. Timers are turned on and off by `pbo init` and by the operator (`pbo
  timers enable|disable`), never by an installation, an upgrade or another command.
- **Builds on:** [ADR 0007](0007-install-modes.md) (the modes and `pbo integrate`),
  [ADR 0009](0009-config-schema-and-cache-move.md) (the config writer, the cache
  move and the 0.6 wizard).

## Context

How a host got set up in 0.6:

- **Two installations that ended differently.** install.sh asked for the
  integration mode, ran the permission pass and `timers apply`, and offered the
  wizard on a terminal. The .deb ran neither the permission pass nor anything else
  and put the integration in a separate package the install instructions did not
  name. Both said "run `pbo setup`".
- **`pbo init` only created the repos.** It is what `pbo job start init`, the
  janitor and scripts call, so its JSON and exit codes are a contract.
- **`pbo setup` was the wizard**, with no flags and no answers file: a script piped
  one answer per line into it, in the order of its questions. 0.6.1 fixed its worst
  traps (it returned 0 after a failed step, offered a new DR key against a repo that
  already had one, and did not track the end of its input), but kept the shape: the
  guest question in integrated mode, the restore-test timer (which boots a guest)
  offered with yes, no first backup, and a first doctor run that failed for every
  guest because none had a snapshot yet.
- **Timers were turned on in one place, the wizard, with `systemctl enable --now`.**
  Every pbo timer has `Persistent=true`, so a timer that was off past its calendar
  time started its job the moment it was enabled.
- **`pbo integrate enable` added the storage before the vzdump hook line**, so a
  check in the storage plugin (planned for 0.7.1) that wants the node ready before
  the storage is added would refuse pbo's own enable: `pvesm add` goes through the
  same API as the GUI.

## Decision

### 1. One entry point, four ways it runs

`pbo init` decides by what it was given:

| Given | It runs |
|---|---|
| stdin and stdout a terminal, no `--json`, no `--repos-only`, no answers | the guide: the steps below, one question at a time |
| `--answers FILE\|-` or a configuration flag (`--set`, `--password-file`, `--rest-pass-file`, `--env-file`, `--ssh-key`, `--dr-key-stdin`) | the same steps, each question answered from that source or taking its default; without a terminal it needs `--yes` (else the plan and 64) |
| `--plan`, or the global `--dry-run` | the preflight and every step's decision logic, printed as a table; nothing written |
| anything else (no terminal, `--json`, `--repos-only`) | the 0.6 `pbo init`: the repos alone, its JSON and exit codes, plus one line on stderr naming what is not set up yet |

The last row is what keeps every 0.6 caller working: `pbo job start init`, the
janitor and scripts never reach a question. `pbo setup` is the same command with
one difference: without a terminal and without answers it is refused (64), because
0.6 read positional answers there and the questions now come in another order. A
mapping would put an answer on the wrong question without a sound; the refusal
names `pbo init --answers FILE --yes`.

### 2. The steps and their order

1. preflight (read only), 2. the offsite target, 3. the DR key, 4. the cache,
5. the repos, 6. the guests, 7. backup mode, retention and ntfy (behind one
question), 8. the Proxmox integration, 9. the notifications (read only), 10. the
schedule and the timers, 11. the export of the DR key, 12. a first backup, 13. the
check (doctor) and a summary.

The order follows what each step needs: the target is probed before the key is
chosen (a repo that is there gets its own key, never a new one), the cache and the
key exist before a repo is made, the integration's prepare refreshes a catalogue
that needs the repos, the timers come once the mode is known, the export once the
key is final, the first backup once the timers and the integration are in place,
doctor last.

Each step is detect (read only), plan (what it would change) and apply, and the
apply is an existing command or writer: `pbo config set`, `pbo init --repos-only`,
`pbo integrate prepare|register|disable`, `pbo timers enable|disable`, `pbo key
export`. init adds no second way to change anything.

### 3. A rerun changes nothing unless told to

Every question offers the current setting and Enter keeps it; a kept value is not
written; a configured repo is kept by default; an existing key is never replaced;
the cluster-shared config is never written. Enter all the way through on a
configured host leaves the config, storage.cfg, vzdump.conf and the timer state
byte for byte as they were, and runs no `systemctl` that changes state and no
`pvesm`. This is tested with checksums and a log of every mocked call.

### 4. Answers have stable keys; secrets go in by path

Every question has one answer key: the schema key it sets, or an `INIT_*` name for
init's own questions (`INIT_TARGET_TYPE`, `INIT_INTEGRATION`, `INIT_TIMERS`,
`INIT_FIRST_BACKUP`, ...; the table is in lib/init.sh). `INIT_*` never reaches the
config, so pbo 0.6 never meets an unknown key. No flag and no answer takes a secret
value: the DR key, passwords, credentials and SSH keys go in as file paths (or the
DR key on stdin). The answers file follows the rules of a secret file (a regular
file owned by root or by the user pbo runs as, no `mode & 027`, not below `/etc/pbo`) and is read by the strict
config reader. The plan runs first in every case, so an answer that is missing or a
stop it foresees ends init before anything changes.

### 5. One exit status, one "Setup complete"

0 only when every step succeeded; otherwise the first failure's status (64 usage or
short input, 69 target unreachable or a doctor FAIL, 75 locked or a cache move
running, 78 config, key or permission error, or the failing command's own). A step
that cannot go on stops init there; the integration, timers, export, first backup
and doctor let the steps after them run and are named at the end. "Setup complete"
is printed only with 0. One init runs at a time (`LOCK_DIR/init.lock`); a plan and
the repos-only init take no lock.

### 6. Who turns timers on and off

Only `pbo init` and the operator (`pbo timers enable|disable`) enable or disable a
pbo timer. An installation, an upgrade, `pbo _post-install`, `timers apply`,
`doctor --fix` and the repos-only `pbo init` never do. The one exception is the
integration's own timer: `pbo integrate prepare` enables pbo-catalog.timer and
`disable` turns it off, both through the same switch. This replaces "pbo never
enables or starts a timer of its own accord" (ADR 0009) with "only init or the
operator".

- A first setup offers the default set, pbo.timer, pbo-prune.timer and
  pbo-verify.timer, with yes as the default. pbo.timer is in the set in every mode:
  in integrated mode it backs up no guest but runs the only scheduled `ingest
  --pending` and the catalogue refresh.
- pbo-test-restore.timer boots a copy of a guest, so it is a question of its own
  with no as the default, and no implicit set includes it.
- On a rerun active timers stay as they are and every "enable" defaults to no;
  only an explicit answer (`INIT_TIMERS=n`) turns one off.
- Enabling clears a stopped timer's last-trigger stamp first, so its first run is
  the next one of its calendar, not a run missed while it was off.
- On a janitor `pbo timers enable default` writes the `User=` drop-in from
  JANITOR_USER before it enables pbo-janitor.timer.

### 7. Every installation ends the same way

install.sh and the postinst of both packages end with `pbo _post-install`: the
config check, the permission pass and `timers apply` (only when a config exists),
the template check, and a status block (the version and layout, configured or not,
the timers that run, the next command: `pbo init` or `pbo doctor`). It asks
nothing, writes nothing of its own, never enables a timer, never touches the
integration and always exits 0, so it cannot fail a package's configure. install.sh
no longer asks for the integration mode: `--integration` installs the files of a
mode, init's integration step chooses it.
(0.7.6: on a package install it writes one file, `/etc/logrotate.d/pbo` from the
template `/usr/share/pbo/logrotate`, and only when there is none; see ADR 0004's
later additions.)

### 8. The integration in two steps

`pbo integrate prepare` makes the node ready (the catalogue, the spool and staging,
the hook line in vzdump.conf, pbo-catalog.timer and, last, a readiness stamp in
STATE_DIR); `pbo integrate register` adds the storage (`pvesm add`, or `--gui`,
which prints the values to enter) and writes PBO_INTEGRATION last. `enable` is
prepare, then register. The storage plugin can then check the stamp before it lets
a node add the storage, and pbo's own enable passes that check. init offers both
steps and prints the Proxmox backup job to create; pbo creates no backup jobs.

### 9. A first backup, and doctor's grace period

A first setup ends with a first backup (yes by default; no on a rerun): standalone
and both start pbo.service without waiting, the timer's own path. In integrated
mode `run-schedule` backs up nothing, so init offers one guest as a Proxmox task
(no by default): `pvesh create /nodes/<node>/vzdump ...` in a transient unit,
because pvesh waits for a task until it ends.

After a first setup that init finished it writes `STATE_DIR/init_completed_at`. Until
pbo.timer's first scheduled run after that moment (plus 12 hours; a fixed window,
DOCTOR_MAX_AGE, for guests that a Proxmox job backs up) doctor reports a guest
without a snapshot as a warning instead of a failure. A host set up before 0.7
gets no stamp and sees no change.

## Consequences

- 0.6 callers of `pbo init` see no difference. A script that piped answers into `pbo
  setup` stops with 64 and a pointer to `--answers`; that break is deliberate and
  in the changelog.
- An upgraded host is unchanged: no timer, no integration, no config line changes.
  The container test in CI checks this for the packages (an upgrade from 0.6.0 with
  a config keeps it byte for byte and enables no timer).
- Two things change a timer's state, both on purpose: init and the operator. A
  timer that turns on by itself is a bug.
- `register --gui` leaves the mode set before the storage exists; doctor warns
  (not fails) until it is added.
- Limits: init sets up one node; a cluster runs it on each. A janitor is set up by
  hand (its config and `pbo timers enable default`). init shows the notification
  matchers that reach pbo's alerts but never writes notifications.cfg. The
  integrated first backup has been checked against the Proxmox VE source and API
  schema, not run on a node.

## Addendum: only init creates a repo

Backup, batch, ingest and the host backup used to run `restic init` when the
repo did not open. A cache disk that was not mounted then got a new, empty repo
on the mount point. Creating a repo is a setup step, like the timers: `pbo init`
creates repos (a cache move moves the existing cache repo, it creates none);
everything else opens the one that is there
and stops when it is missing (69). init records each repo's id
(`STATE_DIR/repo-id/<tier>`); a host upgraded from before records it on its
first backup, so it goes on working. A repo with another id at the same place is
refused (78) until init is run for it.

## Addendum: the host-backup timer

`pbo-host-backup.timer` runs `pbo backup-host --queue` daily
(`SCHEDULE_HOST_BACKUP`, 04:30, `SCHEDULE_HOST_BACKUP_DELAY` 15m; `--queue` waits
for a running backup on the global lock). Like the restore test it is in no set:
`timers enable default` leaves it alone, `timers disable all` includes it, and it
is enabled only by name (`pbo timers enable host-backup`) or by init, which asks
after the restore test (no by default on every run, the first setup included:
the timer is strictly opt-in, so no host gets it until someone says yes). install.sh installs the
unit and never enables it. Once it is enabled, doctor warns when the repo has no
host snapshot of this node or the newest is older than `HOST_BACKUP_MAX_AGE`
(3 days); while it is off, doctor only says that host backups are by hand.

## Alternatives considered

- **Keep the 0.6 wizard as a second path through 0.7.x.** Two guides to maintain,
  and the old order cannot be kept safe once the steps move.
- **Map 0.6's positional answers onto the new questions.** A wrong mapping is
  silent; a refusal is not.
- **Let an installation or upgrade enable the default timers.** That starts a
  nightly job nobody asked for, and an upgrade would change what a host does.
- **The restore test on by default.** It boots copies of guests on a production
  node.
- **pbo.timer off in integrated mode.** It would take away the only scheduled
  ingest sweep and the catalogue refresh.
- **pbo creating the Proxmox backup jobs (POST `/cluster/backup`).** A change of
  policy with unchecked permissions; init prints the job instead.
- **pbo writing a notification matcher.** Shown, not written, in 0.7.
