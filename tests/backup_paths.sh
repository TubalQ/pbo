#!/usr/bin/env bash
export PBO_TESTING=1   # the test hooks count (lib/config_schema.sh CS_TEST_HOOKS)
export PBO_NO_NOTIFY=1   # tests must never reach a real ntfy server
# tests/backup_paths.sh: the failure paths of a backup, a batch and an ingest
# against two REAL local restic repos (cache + offsite):
#  - a repo is created by `pbo init` only: backup, batch and ingest stop on a
#    missing cache repo (a disk that is not mounted) and create nothing; the
#    repo id recorded per tier refuses another repo at the same place, and an
#    upgrade records the id of the repo that is there (trust on first use);
#  - vzdump fails, vzdump writes no archive, the offsite copy fails: the exit
#    code, the message, what is left below CACHE_DIR, the snapshots;
#  - a failed offsite copy is recorded, the cache retention keeps that
#    snapshot, run-schedule copies it, a record whose snapshot is gone is
#    never counted as copied, doctor names cache-only snapshots;
#  - restic exit 3 leaves no snapshot, ingest never makes a duplicate;
#  - an ingest cut off after its move: the archive goes back to the spool;
#  - the snapshot's type comes from the archive's name;
#  - an interrupted ingest that cannot go back to the spool keeps its archive;
#  - a snapshot restic cannot list is never forgotten as incomplete;
#  - an append-only offsite is never forgotten in from the host;
#  - copy records without an offsite tier pin nothing and are removed.
# pbo runs as a copy of the entry point that sources
# tests/fixtures/run_dir_guard.sh: every path it resolves lies in
# run-backup-paths/ (it stops with 99 otherwise); pct, qm, vzdump, pvesh,
# pvesm and systemctl are mocks.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
ROOT="$PWD"
pass=0; fail=0
ok()   { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }
command -v restic >/dev/null 2>&1 || { echo "restic not installed, skipping backup path tests"; exit 77; }
command -v jq >/dev/null 2>&1 || { echo "jq not installed, skipping backup path tests"; exit 77; }

printf 'pbo: backup failure path tests\n'
RUN="$ROOT/run-backup-paths"; rm -rf "$RUN"
W="$RUN/w"
mkdir -p "$RUN"/{bin,tree,tmp,none,sysd,units} "$W"/{pve/lxc,pve/qemu-server,state,log,lock}
for m in systemctl pvesh pvesm pct qm vzdump; do install -m 0755 "tests/mocks/$m" "$RUN/bin/"; done
export HOME="$RUN/none" PATH="$RUN/bin:$PATH" MOCK_LOG="$RUN/calls" MOCK_CONF_DIR="$W/pve/lxc" MOCK_SYSTEMCTL_DIR="$RUN/sysd" \
    TMPDIR="$RUN/tmp" TZ=UTC MOCK_SYSTEMCTL_ENABLED="" TEST_INIT_TTY=0
export PBO_PVE_TEMPLATE_DIR="$RUN/none/templates" RESTIC_ENV_FILE="$RUN/none/restic.env" NTFY_CREDS_FILE="$RUN/none/ntfy.env" \
    TEST_GUARD_CACHE_DEFAULT="$W/dcache" MOCK_SPOOL="$W/cache/spool"
# no fstab or mount table of this machine: the suite's own (the mount point check)
export PBO_TEST_FSTAB="$RUN/fstab" PBO_TEST_MOUNTINFO="$RUN/mountinfo"
printf '%s\n' '# test fstab' > "$RUN/fstab"
printf '%s\n' '21 1 0:20 / / rw,relatime - ext4 /dev/vda1 rw' > "$RUN/mountinfo"
: > "$MOCK_LOG"
printf '{"nodename":"pve1","version":3,"cluster":{"name":"lab","version":1,"nodes":1,"quorate":1},"nodelist":{"pve1":{"id":1,"online":1,"ip":"192.0.2.11"}}}\n' > "$W/pve/.members"
printf 'testpass\n' > "$W/pass"; chmod 600 "$W/pass"
printf 'arch: amd64\nhostname: ct8001\nrootfs: teststore:8001/vm-8001-disk-0.raw,size=1G\nunprivileged: 0\n' > "$W/pve/lxc/8001.conf"
printf 'dir: local\n\tpath /var/lib/vz\n' > "$W/storage.cfg"
: > "$W/vzdump.conf"; : > "$W/vzdump.lock"
# restic: the real one; exit 3 after a backup that worked while $RUN/rc3 exists
# (a snapshot made, as when a file could not be read); `ls` fails while
# $RUN/lsfail exists (a network or I/O error while listing a snapshot)
cat > "$RUN/bin/restic-wrap" <<EOF
#!/usr/bin/env bash
if [[ -e "$RUN/lsfail" ]]; then for a in "\$@"; do [[ "\$a" == ls ]] && exit 1; done; fi
rc=0; restic "\$@" || rc=\$?
if [[ \$rc == 0 && -e "$RUN/rc3" ]]; then for a in "\$@"; do [[ "\$a" == backup ]] && exit 3; done; fi
exit \$rc
EOF
chmod 0755 "$RUN/bin/restic-wrap"

if [[ "$(tail -n 1 pbo)" != 'main "$@"' ]]; then
    bad "the entry point no longer ends in main \"\$@\": the harness needs a new hook"
    printf '\n%d passed, %d failed\n' "$pass" "$fail"; exit 1
fi
{ sed '$d' pbo; printf '%s\n' 'source "$SELF_DIR/../../tests/fixtures/run_dir_guard.sh"'; tail -n 1 pbo; } > "$RUN/tree/pbo"
chmod 755 "$RUN/tree/pbo"; ln -s "$ROOT/lib" "$RUN/tree/lib"
export TEST_RUN="$RUN"
BIN="$RUN/tree/pbo"

CFG="$RUN/config"
# cfg [KEY=value ...]: the suite's config, extra lines appended
# shellcheck disable=SC2120  # every call uses the defaults today
cfg() {
    printf '%s\n' "CACHE_DIR=$W/cache" "LOG_DIR=$W/log" "STATE_DIR=$W/state" "LOCK_DIR=$W/lock" "RESTIC_PASSWORD_FILE=$W/pass" \
        "RESTIC_CACHE_DIR=$W/rcache" "RESTIC_BIN=$RUN/bin/restic-wrap" "LOCAL_REPO=true" "OFFSITE_ENABLED=true" \
        "RESTIC_CACHE_REPO=$W/cache/repo" "RESTIC_OFFSITE_REPO=$W/offsite" "RESTIC_RETRY_LOCK=2s" "KEEP_LOCAL=1" \
        "BACKUP_ORDER=8001" "STORAGE_BOX_SNAPSHOTS_CONFIRMED=true" "NOTIFY_PVE=false" "INGEST_PENDING_MIN=1" \
        "PBO_PVE_LXC_DIR=$W/pve/lxc" "PBO_PVE_QEMU_DIR=$W/pve/qemu-server" "PBO_PVE_CFS_DIR=$W/pve" \
        "PVE_STORAGE_CFG=$W/storage.cfg" "PBO_PVE_STORAGE_CFG=$W/storage.cfg" "VZDUMP_CONF=$W/vzdump.conf" \
        "VZDUMP_LOCK=$W/vzdump.lock" "PBO_CATALOG=$W/state/catalog/index.json" "PVE_CATALOG_MOUNT_DIR=$RUN/none/mnt" \
        "PVE_SPOOL_DIR=$W/cache/spool" "PVE_STAGING_DIR=$W/cache/staging" \
        "PBO_PERMS_PARENTS_TOP=$RUN" "PBO_PERMS_CONFIG_DIR=$RUN" "PBO_SYSTEMD_DIR=$RUN/units" "$@" > "$CFG"
    chmod 600 "$CFG"
}
cfg; export PBO_CONFIG="$CFG"
R() { local repo="$1"; shift; RESTIC_PASSWORD_FILE="$W/pass" RESTIC_CACHE_DIR="$W/rcache" restic -r "$repo" "$@"; }
# nsnap <repo> [tags]: how many snapshots (with those tags)
nsnap() { R "$1" snapshots --json ${2:+--tag "$2"} 2>/dev/null | jq 'length' 2>/dev/null || echo x; }
loose() { find "$W/cache/8001" -maxdepth 1 -name 'vzdump-*' -printf '%f ' 2>/dev/null; }
# spool_archive: a fresh archive of 8001 in the spool (as a PVE job writes it), its path on stdout
spool_archive() {
    local before after; mkdir -p "$W/cache/spool/dump"
    before="$(ls "$W/cache/spool/dump")"; sleep 1.1   # archives are named by the second
    vzdump 8001 --storage pbo --compress 0 >/dev/null 2>&1
    after="$(ls "$W/cache/spool/dump")"
    comm -13 <(printf '%s\n' "$before" | sort) <(printf '%s\n' "$after" | sort) | grep -E '\.(tar|vma)$' | head -1 | sed "s|^|$W/cache/spool/dump/|"
}

# --- A: a missing cache repo stops backup, batch and ingest; nothing is created
out="$($BIN backup 8001 2>&1)"; rc=$?
[[ $rc == 69 && ! -e "$W/cache" ]] && grep -q 'cannot be there: CACHE_DIR .* does not exist' <<<"$out" \
    && ok "A: backup with no CACHE_DIR: 69, CACHE_DIR is not created" || bad "A: no CACHE_DIR: rc=$rc $(ls "$W") $out"
# the disk is not mounted: its mount point is an empty directory
mkdir -p "$W/cache"
out="$($BIN backup 8001 2>&1)"; rc=$?
[[ $rc == 69 && ! -e "$W/cache/repo" && -z "$(ls -A "$W/cache")" ]] && grep -q 'does not open .*is the disk it is on mounted' <<<"$out" \
    && ok "A: backup with an empty CACHE_DIR: 69 (is the disk mounted?), no repo created, nothing dumped" || bad "A: empty cache: rc=$rc $(ls -A "$W/cache") $out"
printf '/dev/sdx1 %s ext4 defaults 0 2\n' "$W/cache" >> "$RUN/fstab"
out="$($BIN backup 8001 2>&1)"; rc=$?
[[ $rc == 69 ]] && grep -q "$W/cache is a mount point in $RUN/fstab with nothing mounted on it" <<<"$out" \
    && ok "A: the error names the fstab mount point with nothing mounted on it" || bad "A: mount hint: rc=$rc $out"
out="$($BIN doctor 2>&1)"
grep -q "WARN  CACHE_DIR $W/cache is below $W/cache, a mount point in $RUN/fstab with nothing mounted on it" <<<"$out" \
    && ok "A: doctor warns about CACHE_DIR below a mount point with nothing mounted" || bad "A: doctor mount: $(grep CACHE_DIR <<<"$out")"
printf '%s\n' "40 21 0:41 / $W/cache rw,relatime - ext4 /dev/sdx1 rw" >> "$RUN/mountinfo"
out="$($BIN doctor 2>&1)"
! grep -q 'with nothing mounted' <<<"$out" && ok "A: mounted: doctor says nothing about it" || bad "A: doctor mounted: $(grep CACHE_DIR <<<"$out")"
a="$(spool_archive)"
out="$($BIN ingest --vmid 8001 --archive "$a" 2>&1)"; rc=$?
[[ $rc == 69 && -f "$a" && ! -e "$W/cache/repo" ]] && ok "A: ingest with no cache repo: 69, the archive stays in the spool, no repo created" \
    || bad "A: ingest: rc=$rc $(ls "$W/cache") $out"
rm -f "$a"
out="$($BIN run-schedule --batch 2>&1)"; rc=$?
[[ $rc == 69 && ! -e "$W/cache/repo" && -z "$(loose)" ]] && ok "A: run-schedule --batch with no cache repo: 69, no repo, no dump" || bad "A: batch: rc=$rc $out"

# --- init creates the repos and records their ids --------------------------
$BIN init >"$RUN/init.out" 2>&1; rc=$?
[[ $rc == 0 && -f "$W/cache/repo/config" && -f "$W/offsite/config" ]] && ok "init creates both repos" || bad "init: rc=$rc $(tail -3 "$RUN/init.out")"
cid="$(R "$W/cache/repo" cat config 2>/dev/null | jq -r .id)"
[[ -n "$cid" && "$(head -1 "$W/state/repo-id/cache" 2>/dev/null)" == "$cid" && -s "$W/state/repo-id/offsite" ]] \
    && ok "init records the repo id of each tier in STATE_DIR/repo-id" || bad "init record: $(cat "$W/state/repo-id/cache" 2>&1)"
$BIN backup 8001 >"$RUN/b1.out" 2>&1; rc=$?
[[ $rc == 0 && "$(nsnap "$W/cache/repo")" == 1 && "$(nsnap "$W/offsite")" == 1 && -z "$(loose)" ]] \
    && ok "backup into the repos init made" || bad "backup: rc=$rc $(tail -3 "$RUN/b1.out")"
# an upgrade: no record yet, the repo that is there is taken (trust on first use)
rm -rf "$W/state/repo-id"
$BIN backup 8001 >"$RUN/b2.out" 2>&1; rc=$?
[[ $rc == 0 && "$(head -1 "$W/state/repo-id/cache" 2>/dev/null)" == "$cid" && -s "$W/state/repo-id/offsite" ]] \
    && ok "no record (an upgrade): the backup runs and records the ids of the repos it uses" || bad "TOFU: rc=$rc $(tail -3 "$RUN/b2.out")"
# another repo at the same place (a new disk with an empty repo on it)
mv "$W/cache/repo" "$W/cache/repo.orig"
R "$W/cache/repo" init >/dev/null 2>&1
out="$($BIN backup 8001 2>&1)"; rc=$?
[[ $rc == 78 && "$(nsnap "$W/cache/repo")" == 0 ]] && grep -q "has the id .*, but pbo backed up to ${cid:0:12}" <<<"$out" \
    && ok "another repo at the cache's place: backup refuses it (78), nothing written into it" || bad "foreign repo: rc=$rc $out"
out="$($BIN prune 2>&1)"; rc=$?
[[ $rc != 0 ]] && grep -q 'has the id' <<<"$out" && ok "prune refuses another repo too" || bad "prune foreign: rc=$rc $out"
out="$($BIN verify 2>&1)"; rc=$?
[[ $rc != 0 ]] && grep -q 'has the id' <<<"$out" && ok "verify fails on another repo" || bad "verify foreign: rc=$rc $out"
out="$($BIN doctor 2>&1)"
grep -q "FAIL  the cache repo .* has the id" <<<"$out" && ok "doctor: FAIL on another repo" || bad "doctor foreign: $(grep -i 'cache repo' <<<"$out")"
rm -rf "$W/cache/repo"; mv "$W/cache/repo.orig" "$W/cache/repo"
out="$($BIN doctor 2>&1)"
grep -q "OK  the cache repo is the one pbo backs up to" <<<"$out" && ok "doctor: OK once the repo is back" || bad "doctor back: $(grep -i 'cache repo' <<<"$out")"
# a config that names another place was changed on purpose: that repo is taken, with a warning
R "$W/cache/repo2" init >/dev/null 2>&1
sed -i "s|^RESTIC_CACHE_REPO=.*|RESTIC_CACHE_REPO=$W/cache/repo2|" "$CFG"
out="$($BIN backup 8001 2>&1)"; rc=$?
[[ $rc == 0 && "$(sed -n 2p "$W/state/repo-id/cache")" == "$W/cache/repo2" ]] && grep -q 'the cache repo is .*repo2 now (the config changed)' <<<"$out" \
    && ok "the config names another cache repo: the backup takes it, says so, and records it" || bad "config change: rc=$rc $out"
sed -i "s|^RESTIC_CACHE_REPO=.*|RESTIC_CACHE_REPO=$W/cache/repo|" "$CFG"; rm -rf "$W/cache/repo2"
$BIN backup 8001 >/dev/null 2>&1 && [[ "$(head -1 "$W/state/repo-id/cache")" == "$cid" ]] \
    && ok "... and back: the original repo is recorded again" || bad "config back: $(cat "$W/state/repo-id/cache")"

# --- B: the failure paths of a backup ------------------------------------
n0="$(nsnap "$W/cache/repo")"
out="$(MOCK_VZDUMP_FAIL=8001 $BIN --json backup 8001 2>"$RUN/f.err")"; rc=$?
[[ $rc == 70 && "$(nsnap "$W/cache/repo")" == "$n0" && -z "$(loose)" ]] && jq -e '.ok == false and .exit == 70 and (.error | test("vzdump failed for vmid 8001"))' >/dev/null 2>&1 <<<"$out" \
    && ok "B: vzdump fails: 70, the error names it, no snapshot, the partial dump is removed" || bad "B: vzdump fail: rc=$rc [$(loose)] $out"
out="$(MOCK_VZDUMP_NOARCHIVE=8001 $BIN --json backup 8001 2>/dev/null)"; rc=$?
[[ $rc == 70 && "$(nsnap "$W/cache/repo")" == "$n0" ]] && jq -e '.exit == 70 and (.error | test("no uncompressed vzdump archive"))' >/dev/null 2>&1 <<<"$out" \
    && ok "B: vzdump writes no archive: 70, no snapshot" || bad "B: no archive: rc=$rc $out"
# offsite unreachable (an empty directory: restic fails at once)
mv "$W/offsite" "$W/offsite.away"; mkdir "$W/offsite"
out="$($BIN --json backup 8001 2>"$RUN/c.err")"; rc=$?
ts1="$(jq -r '.error' <<<"$out" 2>/dev/null | grep -oE 'ts=[0-9_-]+' | head -1 | cut -d= -f2)"
[[ $rc == 69 && "$(nsnap "$W/cache/repo")" == $((n0+1)) && -z "$(loose)" ]] && jq -e '.exit == 69 and (.error | test("copy → offsite failed for vmid 8001"))' >/dev/null 2>&1 <<<"$out" \
    && ok "B: offsite down: 69, the snapshot is in the cache, no plaintext dump left" || bad "B: offsite down: rc=$rc [$(loose)] $out $(tail -3 "$RUN/c.err")"
[[ -n "$ts1" && -e "$W/state/ingest-copy/8001_$ts1" ]] && ok "B: the failed copy is recorded for the retry" || bad "B: no record: ts=$ts1 $(ls "$W/state/ingest-copy" 2>&1)"
grep -q 'preflight: the offsite repo .* does not respond' "$RUN/c.err" && ok "B: preflight only warns about offsite in cached mode" || bad "B: preflight warning missing"

# --- C: the retention keeps a snapshot that waits; run-schedule copies it ----
rmdir "$W/offsite"; mv "$W/offsite.away" "$W/offsite"
sleep 1.1; $BIN backup 8001 >/dev/null 2>&1; sleep 1.1; $BIN backup 8001 >/dev/null 2>&1
out="$($BIN prune 2>&1)"; rc=$?
[[ $rc == 0 && "$(nsnap "$W/cache/repo" "vmid=8001,ts=$ts1")" == 1 && "$(nsnap "$W/cache/repo")" == 2 ]] && grep -q "keeping .* (vmid=8001 ts=$ts1): its offsite copy is still pending" <<<"$out" \
    && ok "C: prune (keep-last 1) keeps the snapshot that waits for its copy, and the newest" || bad "C: prune: rc=$rc $(nsnap "$W/cache/repo") $out"
out="$($BIN run-schedule 2>&1)"; rc=$?
[[ $rc == 0 && "$(nsnap "$W/offsite" "vmid=8001,ts=$ts1")" == 1 && ! -e "$W/state/ingest-copy/8001_$ts1" ]] \
    && ok "C: run-schedule (standalone) copies the recorded snapshot offsite first" || bad "C: run-schedule: rc=$rc $(tail -5 <<<"$out")"
$BIN prune >/dev/null 2>&1
[[ "$(nsnap "$W/cache/repo" "vmid=8001,ts=$ts1")" == 0 ]] && ok "C: once offsite, the cache retention forgets it as usual" || bad "C: still kept"
# a record whose snapshot is gone from the cache: never "copied"
mkdir -p "$W/state/ingest-copy"; : > "$W/state/ingest-copy/8001_2001_01_01-00_00_00"
out="$($BIN --json ingest --pending 2>"$RUN/l.err")"; rc=$?
[[ $rc != 0 && ! -e "$W/state/ingest-copy/8001_2001_01_01-00_00_00" ]] && jq -e '.copied == 0 and .lost == 1 and .ok == false' >/dev/null 2>&1 <<<"$out" \
    && grep -q 'is no longer in the cache repo: that backup is NOT offsite' "$RUN/l.err" \
    && ok "C: --pending: a recorded snapshot gone from the cache is reported lost, not copied" || bad "C: lost: rc=$rc $out"
# a cache-only snapshot nobody recorded: doctor names it, --fix records it
mv "$W/offsite" "$W/offsite.away"; mkdir "$W/offsite"
out="$($BIN --json backup 8001 2>/dev/null)"
ts2="$(jq -r '.error' <<<"$out" 2>/dev/null | grep -oE 'ts=[0-9_-]+' | head -1 | cut -d= -f2)"
rmdir "$W/offsite"; mv "$W/offsite.away" "$W/offsite"
rm -f "$W/state/ingest-copy/8001_$ts2"
out="$($BIN doctor 2>&1)"
grep -q "WARN  1 snapshot(s) are in the cache only, newer than their guest's newest offsite snapshot, and no copy is recorded for them (8001 ts=$ts2)" <<<"$out" \
    && ok "C: doctor names a snapshot that is in the cache only" || bad "C: doctor cache-only: $(grep -i 'cache only' <<<"$out")"
$BIN doctor --fix >/dev/null 2>&1
[[ -e "$W/state/ingest-copy/8001_$ts2" ]] && ok "C: doctor --fix records it for the retry" || bad "C: --fix record"
out="$($BIN doctor 2>&1)"
grep -q 'WARN  1 snapshot(s) wait for their offsite copy' <<<"$out" && ok "C: doctor counts the recorded copies (any mode)" || bad "C: doctor pending: $(grep -i offsite <<<"$out")"
$BIN ingest --pending >/dev/null 2>&1
[[ "$(nsnap "$W/offsite" "vmid=8001,ts=$ts2")" == 1 ]] && ok "C: --pending copies it" || bad "C: pending copy"

# --- batch: the same failure paths ----------------------------------------
n0="$(nsnap "$W/cache/repo")"
out="$(MOCK_VZDUMP_FAIL=8001 $BIN run-schedule --batch 2>&1)"; rc=$?
[[ $rc != 0 && "$(nsnap "$W/cache/repo")" == "$n0" && -z "$(loose)" ]] && ok "batch: vzdump fails: a failure, no snapshot, no partial dump left" || bad "batch vzdump: rc=$rc [$(loose)]"
mv "$W/offsite" "$W/offsite.away"; mkdir "$W/offsite"
out="$($BIN run-schedule --batch 2>&1)"; rc=$?
rmdir "$W/offsite"; mv "$W/offsite.away" "$W/offsite"
nrec="$(find "$W/state/ingest-copy" -name '8001_*' | wc -l)"
[[ $rc != 0 && "$nrec" == 1 && -z "$(loose)" ]] && grep -q 'recorded for the retry' <<<"$out" \
    && ok "batch: a failed copy is recorded for the retry, no plaintext dump left" || bad "batch copy: rc=$rc rec=$nrec [$(loose)] $(grep -i copy <<<"$out" | tail -2)"
$BIN ingest --pending >/dev/null 2>&1

# --- D: restic exit 3, ingest without duplicates ---------------------------
n0="$(nsnap "$W/cache/repo")"
touch "$RUN/rc3"
out="$($BIN backup 8001 2>&1)"; rc=$?
rm -f "$RUN/rc3"
[[ $rc == 70 && "$(nsnap "$W/cache/repo")" == "$n0" ]] && grep -q 'exit 3).*forgotten again' <<<"$out" \
    && ok "D: restic exit 3 on a dump: a failure, the incomplete snapshot is forgotten" || bad "D: rc3: rc=$rc $(nsnap "$W/cache/repo")/$n0 $(grep -i 'exit 3' <<<"$out")"
a="$(spool_archive)"; cp -p "$a" "$RUN/keep.tar"; base="${a##*/}"; tsa="$(grep -oE '[0-9]{4}_[0-9]{2}_[0-9]{2}-[0-9]{2}_[0-9]{2}_[0-9]{2}' <<<"$base")"
touch "$RUN/rc3"
out="$($BIN ingest --vmid 8001 --archive "$a" 2>&1)"; rc=$?
rm -f "$RUN/rc3"
[[ $rc == 70 && -f "$a" && "$(nsnap "$W/cache/repo" "vmid=8001,ts=$tsa")" == 0 ]] \
    && ok "D: ingest with restic exit 3: the archive is back in the spool, no snapshot left" || bad "D: ingest rc3: rc=$rc $out"
$BIN ingest --vmid 8001 --archive "$a" >/dev/null 2>&1; rc=$?
cp -p "$RUN/keep.tar" "$a"
out="$($BIN --json ingest --vmid 8001 --archive "$a" 2>/dev/null)"; rc2=$?
[[ $rc == 0 && $rc2 == 0 && ! -f "$a" && "$(nsnap "$W/cache/repo" "vmid=8001,ts=$tsa")" == 1 && "$(nsnap "$W/offsite" "vmid=8001,ts=$tsa")" == 1 ]] \
    && jq -e '.already == true' >/dev/null 2>&1 <<<"$out" \
    && ok "D: the same archive ingested again: no second snapshot, the spool copy goes" || bad "D: duplicate: rc=$rc/$rc2 $(nsnap "$W/cache/repo" "vmid=8001,ts=$tsa") $out"
# an incomplete snapshot of an archive (another file under its tags): forgotten, uploaded again
a="$(spool_archive)"; tsb="$(grep -oE '[0-9]{4}_[0-9]{2}_[0-9]{2}-[0-9]{2}_[0-9]{2}_[0-9]{2}' <<<"${a##*/}")"
mkdir -p "$RUN/partial"; echo x > "$RUN/partial/f"
R "$W/cache/repo" backup -q "$RUN/partial" --tag "vmid=8001" --tag "ts=$tsb" >/dev/null 2>&1
out="$($BIN ingest --vmid 8001 --archive "$a" 2>&1)"; rc=$?
[[ $rc == 0 && "$(nsnap "$W/cache/repo" "vmid=8001,ts=$tsb")" == 1 ]] && grep -q 'does not hold all of' <<<"$out" \
    && ok "D: an incomplete snapshot of the archive is replaced, never kept next to the new one" || bad "D: partial: rc=$rc $(nsnap "$W/cache/repo" "vmid=8001,ts=$tsb") $out"

# --- E: an ingest cut off after the move -------------------------------------
a="$(spool_archive)"; base="${a##*/}"; tse="$(grep -oE '[0-9]{4}_[0-9]{2}_[0-9]{2}-[0-9]{2}_[0-9]{2}_[0-9]{2}' <<<"$base")"
touch -d '1 hour ago' "$a"
mkdir -p "$W/state/ingest-inflight" "$W/cache/8001"; : > "$W/state/ingest-inflight/$base"; mv "$a" "$W/cache/8001/$base"
out="$($BIN doctor 2>&1)"
grep -q 'WARN  1 archive(s) were left in CACHE_DIR by an ingest that was cut off' <<<"$out" && ok "E: doctor names the interrupted ingest" || bad "E: doctor: $(grep -i 'cut off' <<<"$out")"
out="$($BIN backup 8001 2>&1)"; rc=$?
[[ $rc == 0 && -f "$a" && ! -e "$W/state/ingest-inflight/$base" ]] && grep -q 'it is back in the spool' <<<"$out" \
    && ok "E: a backup of the guest puts the archive back into the spool instead of deleting it" || bad "E: backup: rc=$rc $(ls "$W/cache/spool/dump") $out"
: > "$W/state/ingest-inflight/$base"; mv "$a" "$W/cache/8001/$base"
out="$($BIN --json ingest --pending 2>"$RUN/e.err")"; rc=$?
[[ $rc == 0 && ! -e "$a" && ! -e "$W/cache/8001/$base" && "$(nsnap "$W/cache/repo" "vmid=8001,ts=$tse")" == 1 ]] && jq -e '.ingested == 1' >/dev/null 2>&1 <<<"$out" \
    && ok "E: ingest --pending puts it back and uploads it in the same run" || bad "E: pending: rc=$rc $out $(tail -3 "$RUN/e.err")"

# --- F: the snapshot's type is the archive's ---------------------------------
out="$(MOCK_VZDUMP_QEMU=8001 $BIN backup 8001 2>&1)"; rc=$?
tj="$(R "$W/cache/repo" snapshots --json --tag vmid=8001 2>/dev/null | jq -r 'max_by(.time) | .tags | map(select(startswith("type="))) | .[0]')"
[[ $rc == 0 && "$tj" == type=qemu ]] && grep -q 'is a qemu backup, but the guest.s config read before the dump said lxc' <<<"$out" \
    && ok "F: a .vma archive is tagged type=qemu whatever the config read said (and that is logged)" || bad "F: type: rc=$rc $tj $(grep -i qemu <<<"$out")"

# --- G: an interrupted ingest whose archive cannot go back to the spool ------
a="$(spool_archive)"; base="${a##*/}"; tsg="$(grep -oE '[0-9]{4}_[0-9]{2}_[0-9]{2}-[0-9]{2}_[0-9]{2}_[0-9]{2}' <<<"$base")"
touch -d '1 hour ago' "$a"   # older than INGEST_PENDING_MIN, so --pending takes it
mkdir -p "$W/state/ingest-inflight" "$W/cache/8001"; : > "$W/state/ingest-inflight/$base"; mv "$a" "$W/cache/8001/$base"
mv "$W/cache/spool/dump" "$W/cache/spool/dump.away"
n0="$(nsnap "$W/cache/repo")"
out="$($BIN backup 8001 2>&1)"; rc=$?
[[ $rc == 73 && -f "$W/cache/8001/$base" && -e "$W/state/ingest-inflight/$base" && "$(nsnap "$W/cache/repo")" == "$n0" ]] \
    && grep -q 'cannot go back to the spool (see above); it is not removed' <<<"$out" \
    && ok "G: no spool to go back to: the backup stops (73) and the archive stays where it is" || bad "G: backup: rc=$rc [$(loose)] $out"
out="$($BIN run-schedule --batch 2>&1)"; rc=$?
[[ $rc != 0 && -f "$W/cache/8001/$base" && "$(nsnap "$W/cache/repo")" == "$n0" ]] \
    && grep -q 'batch: 8001: an interrupted ingest left an archive in .*skipping (it is not removed)' <<<"$out" \
    && ok "G: batch skips that guest and keeps the archive" || bad "G: batch: rc=$rc [$(loose)] $(tail -5 <<<"$out")"
mv "$W/cache/spool/dump.away" "$W/cache/spool/dump"
out="$($BIN --json ingest --pending 2>"$RUN/g.err")"; rc=$?
[[ $rc == 0 && ! -e "$W/cache/8001/$base" && ! -e "$W/state/ingest-inflight/$base" && "$(nsnap "$W/cache/repo" "vmid=8001,ts=$tsg")" == 1 ]] \
    && ok "G: once the spool is back, ingest --pending uploads it" || bad "G: pending: rc=$rc $out $(tail -3 "$RUN/g.err")"

# --- H: a snapshot that cannot be listed is not an incomplete one ------------
a="$(spool_archive)"; cp -p "$a" "$RUN/keep-h.tar"; tsh="$(grep -oE '[0-9]{4}_[0-9]{2}_[0-9]{2}-[0-9]{2}_[0-9]{2}_[0-9]{2}' <<<"${a##*/}")"
$BIN ingest --vmid 8001 --archive "$a" >/dev/null 2>&1
cp -p "$RUN/keep-h.tar" "$a"
idh="$(R "$W/cache/repo" snapshots --json --tag "vmid=8001,ts=$tsh" 2>/dev/null | jq -r '.[0].id')"
touch "$RUN/lsfail"
out="$($BIN ingest --vmid 8001 --archive "$a" 2>&1)"; rc=$?
rm -f "$RUN/lsfail"
[[ $rc == 69 && -f "$a" && "$(R "$W/cache/repo" snapshots --json --tag "vmid=8001,ts=$tsh" 2>/dev/null | jq -r '.[0].id')" == "$idh" ]] \
    && grep -q "cannot list snapshot ${idh:0:8}" <<<"$out" \
    && ok "H: restic ls fails: the ingest stops (69), the complete snapshot is kept, the archive stays in the spool" || bad "H: ls fail: rc=$rc $out"
$BIN ingest --vmid 8001 --archive "$a" >/dev/null 2>&1
[[ ! -f "$a" && "$(nsnap "$W/cache/repo" "vmid=8001,ts=$tsh")" == 1 ]] && ok "H: the retry finds the snapshot complete, no second one" || bad "H: retry: $(nsnap "$W/cache/repo" "vmid=8001,ts=$tsh")"

# --- I: offsite-only with an append-only offsite: the host forgets nothing there
cp -p "$CFG" "$RUN/config.cached"
sed -i 's/^LOCAL_REPO=.*/LOCAL_REPO=false/' "$CFG"; printf '%s\n' 'OFFSITE_APPEND_ONLY=true' >> "$CFG"
n0="$(nsnap "$W/offsite")"
touch "$RUN/rc3"
out="$($BIN backup 8001 2>&1)"; rc=$?
rm -f "$RUN/rc3"
[[ $rc == 70 && "$(nsnap "$W/offsite")" == $((n0+1)) ]] && grep -q 'exit 3).*stays for the janitor (offsite is append-only)' <<<"$out" \
    && ok "I: restic exit 3, offsite-only and append-only: a failure, the incomplete snapshot is left for the janitor" || bad "I: rc3: rc=$rc $(nsnap "$W/offsite")/$n0 $(grep -i 'exit 3' <<<"$out")"
a="$(spool_archive)"; tsi="$(grep -oE '[0-9]{4}_[0-9]{2}_[0-9]{2}-[0-9]{2}_[0-9]{2}_[0-9]{2}' <<<"${a##*/}")"
R "$W/offsite" backup -q "$RUN/partial" --tag "vmid=8001" --tag "ts=$tsi" >/dev/null 2>&1
out="$($BIN ingest --vmid 8001 --archive "$a" 2>&1)"; rc=$?
[[ $rc == 0 && ! -f "$a" && "$(nsnap "$W/offsite" "vmid=8001,ts=$tsi")" == 2 ]] && grep -q 'offsite is append-only, so it stays for the janitor' <<<"$out" \
    && ok "I: ingest over an incomplete offsite snapshot: uploaded again, nothing forgotten offsite" || bad "I: ingest: rc=$rc $(nsnap "$W/offsite" "vmid=8001,ts=$tsi") $out"
cp -p "$RUN/config.cached" "$CFG"

# --- J: copy records once offsite copying is off ------------------------------
$BIN backup 8001 >/dev/null 2>&1
tsj="$(R "$W/cache/repo" snapshots --json --tag vmid=8001 2>/dev/null | jq -r 'max_by(.time) | .tags[] | select(startswith("ts=")) | .[3:]')"
mkdir -p "$W/state/ingest-copy"; : > "$W/state/ingest-copy/8001_$tsj"; touch -d '3 days ago' "$W/state/ingest-copy/8001_$tsj"
out="$($BIN doctor 2>&1)"
grep -q 'FAIL  1 snapshot(s) are in the cache repo but not offsite, 1 for more than 24h' <<<"$out" \
    && ok "J: offsite on: a copy that waits for more than PVE_SPOOL_MAX_AGE is a FAIL in doctor" || bad "J: doctor on: $(grep -i 'offsite' <<<"$out")"
sed -i 's/^OFFSITE_ENABLED=.*/OFFSITE_ENABLED=false/' "$CFG"
sleep 1.1; $BIN backup 8001 >/dev/null 2>&1
out="$($BIN doctor 2>&1)"
grep -q "WARN  1 copy record(s) in $W/state/ingest-copy but offsite copying is off" <<<"$out" && ! grep -q 'FAIL .*not offsite' <<<"$out" \
    && ok "J: offsite off: doctor warns about the old copy records instead of failing" || bad "J: doctor: $(grep -i 'record\|offsite' <<<"$out")"
out="$($BIN prune 2>&1)"; rc=$?
[[ $rc == 0 && "$(nsnap "$W/cache/repo" "vmid=8001,ts=$tsj")" == 0 ]] && ! grep -q 'its offsite copy is still pending' <<<"$out" \
    && ok "J: offsite off: a copy record pins no cache snapshot" || bad "J: prune: rc=$rc $(nsnap "$W/cache/repo" "vmid=8001,ts=$tsj") $out"
out="$($BIN ingest --pending 2>&1)"; rc=$?
[[ $rc == 0 && ! -e "$W/state/ingest-copy/8001_$tsj" ]] && grep -q 'offsite copying is off: 1 copy record(s) removed' <<<"$out" \
    && ok "J: ingest --pending removes the records, and says so" || bad "J: pending: rc=$rc $out"
cp -p "$RUN/config.cached" "$CFG"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
