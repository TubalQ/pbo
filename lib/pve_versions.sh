# shellcheck shell=bash
# lib/pve_versions.sh: the Proxmox VE versions of pbo's integration, the one
# place for them. install.sh (its version check), lib/integrate.sh (doctor,
# integrate, the drift warning) and packaging/build-deb.sh (pbo-pve-storage's
# Depends, what apt enforces) read them from here. pve-plugin/PboPlugin.pm has
# its own %TESTED (perl reads no shell): tests/integrate.sh holds it to
# PVE_TESTED, and tests/docs.sh holds README's sentences to the minimums.
# Raise PVE_TESTED only after tests/integration/pve-storage.sh --load-only and
# --full passed on those versions.
# Plain assignments (sourced by several scripts, more than once in a test).
PVE_MIN_MANAGER=9.2.29
PVE_MIN_STORAGE=9.1.18
PVE_TESTED="pve-manager=9.3.1 libpve-storage-perl=9.1.26 qemu-server=9.2.24 pve-container=6.1.29"
