# Backlog

## Shipped
- **restic is the only engine.** The tar.zst + rclone engine and the frozen
  Textual/whiptail TUI were removed; there is one code path. See
  [`docs/adr/0001-restic-as-backup-engine.md`](adr/0001-restic-as-backup-engine.md).
- **Interfaces = the CLI (`pbo init`, `pbo menu`, `--json`) and the Proxmox
  GUI through the integration.** See
  [`docs/adr/0003-tui.md`](adr/0003-tui.md) and
  [`docs/adr/0008-remove-web-ui.md`](adr/0008-remove-web-ui.md).
- **VM + cluster.** QEMU VMs (`.vma`/`qmrestore`) and cluster awareness (each node
  backs up its own guests into one shared repo, Model A) are implemented in
  `lib/guest.sh` and `lib/cluster.sh`. See
  [`docs/adr/0002-vm-and-cluster-support.md`](adr/0002-vm-and-cluster-support.md).
- **Scheduled retention.** `pbo-prune.timer` prunes weekly, gated by
  `_is_prune_owner` so one node prunes in a cluster.
- **Repo-password rotation.** `pbo rotate-key` (menu → Rotate DR key): `restic key
  add` → verify → `restic key remove`, instant, no re-encryption.
- **Health check.** `pbo doctor`: repo reachable, DR key perms, timer, provider
  snapshots, and per-guest newest-snapshot age.
- **Stale-lock recovery.** `pbo unlock`, plus an auto-clear before backup/prune when
  no live pbo run holds the lock.
- **CI.** shellcheck + the test suite run on every push/PR.
- **Host backup.** `pbo backup-host` stores the host's own config + rebuild
  metadata into the same repo (`type=host`, shown as `host-<node>`); by hand, or
  daily with the opt-in `pbo-host-backup.timer` (`pbo timers enable host-backup`
  or `pbo init`; not in the default set). SSH keys and the DR key are excluded on purpose. `restore-host`
  does a file restore to a directory (never `pct restore`).
- **Numbered restore pickers.** `pbo menu` → Restore now picks the guest and the
  snapshot from numbered lists (age/size), instead of typing a raw timestamp.

- **Append-only offsite + janitor.** rest-server `--append-only` as the offsite
  repo, `OFFSITE_APPEND_ONLY=true` on the host, retention on a separate
  `PBO_ROLE=janitor` box (`install.sh --janitor`, `pbo-janitor.timer`), doctor
  probes that deletes are refused. See
  [`docs/adr/0004-append-only-offsite-and-janitor.md`](adr/0004-append-only-offsite-and-janitor.md).

- **Scheduled deep verify.** `verify --scheduled` + `pbo-verify.timer`, rotating
  `--read-data-subset n/VERIFY_ROTATE`; result in `STATE_DIR/verify.last`, shown by
  doctor.
- **Releases.** semver, `CHANGELOG.md`, signed tags via `packaging/release.sh`, `.deb`
  via `packaging/build-deb.sh` (CI builds it and attaches it to tag releases),
  `PBO_CONFIG_VERSION` + unknown-key warnings in doctor.
- **Integration test on real Proxmox.** `tests/integration/pve.sh`.
- **Threat model.** `SECURITY.md`.
- **Proxmox VE integration.** A native PVE storage type `pbo`: PVE lists and
  restores pbo's snapshots, and Datacenter -> Backup jobs can target it through a
  spool and `pbo ingest`. Optional per host (`PBO_INTEGRATION=standalone|both|integrated`,
  one owner per guest). First released in 0.6.0. See
  [`docs/adr/0006-pve-native-storage.md`](adr/0006-pve-native-storage.md) and
  [`docs/adr/0007-install-modes.md`](adr/0007-install-modes.md).
- **The web UI removed.** pbo-web (0.4.x) is gone since 0.5; the Proxmox GUI and
  the CLI are the interfaces. See
  [`docs/adr/0008-remove-web-ui.md`](adr/0008-remove-web-ui.md).
- **Config schema and cache move.** Every key described once, a reader that runs
  nothing, one config writer, and `CACHE_DIR` moved by `pbo config set` (0.6.0).
  See [`docs/adr/0009-config-schema-and-cache-move.md`](adr/0009-config-schema-and-cache-move.md).
- **`pbo init` as the one entry point.** The whole setup in one guide, and timers
  turned on only by init or the operator (0.7.0). See
  [`docs/adr/0010-init-entry-point-and-timers.md`](adr/0010-init-entry-point-and-timers.md).
- Later releases: see [`CHANGELOG.md`](../CHANGELOG.md).

## Open
No open items are tracked here. New work starts as an ADR in `docs/adr/` or a
pull request; the newest entry of `CHANGELOG.md` records what is done.
