#!/usr/bin/env bash
export PBO_NO_NOTIFY=1   # tests must never reach a real ntfy server
# tests/complete.sh: `pbo _complete` (the bash completion, lib/complete.sh)
# and `pbo _man` (the manual pages, lib/manpage.sh).
#  - completion as bash runs it (`complete -C`: the command, the current word,
#    the word before it, COMP_LINE and COMP_POINT): the commands, the global
#    flags, a command's subcommands and flags (from the help text), config
#    keys and the values of a bool or enum key (from the schema), vmids (the
#    guest config directories), snapshot times and archives (the catalogue),
#    job ids (STATE_DIR/runs), storage ids (storage.cfg), timer set names,
#    integration modes; a flag that takes a file gives nothing (bash then
#    offers file names);
#  - it reads no config and writes nothing: without a config, as the user
#    the suite runs as, nothing new below the run directory or HOME;
#  - the manual pages: the committed man/pbo.8 and man/pbo.conf.5 are what
#    `pbo _man` generates from this tree (packaging/gen-man.sh --check), every
#    command of the help text and every documented key is in them, and groff
#    reads them without a warning (when groff is installed).
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
ROOT="$PWD"; BIN="$ROOT/pbo"
pass=0; fail=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }
command -v jq >/dev/null 2>&1 || { echo "jq not installed, skipping completion tests"; exit 77; }
printf 'pbo: completion and manual pages\n'
RUN="$ROOT/run/complete"; rm -rf "$RUN"
mkdir -p "$RUN"/{lxc,qemu,state/runs/12,state/runs/7,home,tmp}
: > "$RUN/lxc/101.conf"; : > "$RUN/lxc/105.conf"; : > "$RUN/qemu/230.conf"
printf 'dir: local\n\tpath /var/lib/vz\n\ncephfs: shared-fs\n\tpath /mnt/x\n\npbo: pbo\n\tpath /x\n' > "$RUN/storage.cfg"
printf '%s\n' '{"version":1,"entries":[' \
  '{"volname":"backup/vzdump-lxc-101-2026_01_20-02_15_10.tar","vmid":101,"ts":"2026_01_20-02_15_10"},' \
  '{"volname":"backup/vzdump-lxc-101-2026_01_21-02_15_08.tar","vmid":101,"ts":"2026_01_21-02_15_08"},' \
  '{"volname":"backup/vzdump-qemu-230-2026_01_21-02_25_00.vma","vmid":230,"ts":"2026_01_21-02_25_00"}]}' > "$RUN/index.json"
export PBO_CONFIG="$RUN/none/config" HOME="$RUN/home" TMPDIR="$RUN/tmp" \
    PBO_PVE_LXC_DIR="$RUN/lxc" PBO_PVE_QEMU_DIR="$RUN/qemu" PVE_STORAGE_CFG="$RUN/storage.cfg" \
    PBO_CATALOG="$RUN/index.json" STATE_DIR="$RUN/state"
touch "$RUN/marker"; sleep 1
# C LINE: what bash completes for LINE (the cursor at its end), one word per
# line, sorted, joined by blanks
C() {
    local line="$1" cur prev w=()
    read -r -a w <<<"$line"
    if [[ "$line" == *' ' ]]; then cur=''; prev="${w[${#w[@]}-1]}"
    else cur="${w[${#w[@]}-1]}"; prev="${w[${#w[@]}-2]:-pbo}"; fi
    COMP_LINE="$line" COMP_POINT="${#line}" "$BIN" _complete pbo "$cur" "$prev" 2>&1 | sort | tr '\n' ' ' | sed 's/ $//'
}
has() { [[ " $2 " == *" $3 "* ]] && ok "$1" || bad "$1: '$3' not in: $2"; }
eqc() { [[ "$2" == "$3" ]] && ok "$1" || bad "$1: got '$2', want '$3'"; }

all="$(C 'pbo ')"
for c in init setup backup restore list doctor config timers integrate key job catalog policy help; do
    [[ " $all " == *" $c "* ]] || bad "commands: $c missing: $all"
done
[[ " $all " != *" _complete "* && " $all " != *" _man "* && " $all " != *" pbo "* && " $all " != *" _post-install "* ]] \
    && ok "commands: every command of the help text, no hidden one" || bad "commands: a hidden one or pbo: $all"
eqc "a prefix narrows them" "$(C 'pbo con')" "config"
eqc "the global flags" "$(C 'pbo --')" "--dry-run --help --json --version"
has "a global flag before the command is skipped" "$(C 'pbo --json con')" config
eqc "config: its subcommands" "$(C 'pbo config ')" "check get list migrate set show template unset"
eqc "timers: its subcommands" "$(C 'pbo timers ')" "apply disable enable"
eqc "integrate: its subcommands" "$(C 'pbo integrate ')" "disable enable prepare register status"
eqc "job: its subcommands" "$(C 'pbo job ')" "cancel list log show start"
eqc "key: export" "$(C 'pbo key ')" "export"
f="$(C 'pbo init --')"
has "init: its flags (--plan)" "$f" --plan; has "init: --answers" "$f" --answers; has "init: --dr-key-stdin" "$f" --dr-key-stdin
f="$(C 'pbo restore 101 2026_01_21-02_15_08 --')"
has "restore: --to" "$f" --to; has "restore: --storage" "$f" --storage; has "restore: --start" "$f" --start
eqc "key export: its flags" "$(C 'pbo key export --')" "--force --no-ssh-key --ssh-key --to"
k="$(C 'pbo config set ')"
has "config set: the keys (CACHE_DIR)" "$k" CACHE_DIR; has "config set: KEEP_OFFSITE_DAILY" "$k" KEEP_OFFSITE_DAILY
[[ " $k " != *" PBO_PVE_STORAGE_CFG "* ]] && ok "config set: no internal test hook" || bad "config set lists a test hook"
eqc "config set: an enum key's values" "$(C 'pbo config set BACKUP_MODE ')" "batch stream"
eqc "config set: a bool key's values" "$(C 'pbo config set LOCAL_REPO ')" "false true"
has "config set: the next key after a value" "$(C 'pbo config set LOCAL_REPO true ')" KEEP_LOCAL
has "config get: the keys" "$(C 'pbo config get KEEP_O')" KEEP_OFFSITE_DAILY
eqc "backup: this node's vmids" "$(C 'pbo backup ')" "101 105 230"
eqc "restore: vmids, then that guest's snapshot times (catalogue, newest first as sorted)" "$(C 'pbo restore 101 ')" "2026_01_20-02_15_10 2026_01_21-02_15_08"
eqc "restore --storage: storage ids" "$(C 'pbo restore 101 2026_01_21-02_15_08 --to 9001 --storage ')" "local pbo shared-fs"
eqc "timers enable: the set names" "$(C 'pbo timers enable ')" "backup catalog default host-backup janitor prune test-restore verify"
has "timers disable: all" "$(C 'pbo timers disable ')" all
# every name of the timer catalogue is offered, and nothing else: a timer added
# to the catalogue is completed without an edit here
cat_names="$(bash -c 'source lib/timers.sh; cut -d"|" -f1 <<<"$TIMER_NAMES"' | sort | tr '\n' ' ' | sed 's/ $//')"
eqc "timers enable: default and the catalogue's names" "$(C 'pbo timers enable ')" "$(tr ' ' '\n' <<<"default $cat_names" | sort | tr '\n' ' ' | sed 's/ $//')"
eqc "timers disable: all, default and the catalogue's names" "$(C 'pbo timers disable ')" "$(tr ' ' '\n' <<<"all default $cat_names" | sort | tr '\n' ' ' | sed 's/ $//')"
eqc "integrate prepare: the modes" "$(C 'pbo integrate prepare ')" "both integrated"
eqc "job show: the job ids" "$(C 'pbo job show ')" "12 7"
has "catalog materialize: the archives" "$(C 'pbo catalog materialize ')" vzdump-qemu-230-2026_01_21-02_25_00.vma
eqc "policy set --skip: on, off" "$(C 'pbo policy set 101 --skip ')" "off on"
eqc "key export --to: nothing (bash offers file names)" "$(C 'pbo key export --to ')" ""
eqc "init --answers: nothing (file names)" "$(C 'pbo init --answers ')" ""
# the cursor inside the line: what is after it does not count
out="$(COMP_LINE='pbo config set BACKUP_MODE ' COMP_POINT=7 "$BIN" _complete pbo con pbo | sort | tr '\n' ' ')"
[[ "$out" == "config " ]] && ok "the cursor inside the line: only the words before it count" || bad "cursor: $out"
# stateless: no config needed, nothing written, exit 0 for anything
COMP_LINE='pbo zzz ' COMP_POINT=8 "$BIN" _complete pbo '' zzz >/dev/null 2>&1; rc=$?
[[ $rc == 0 && -z "$(find "$RUN" -newer "$RUN/marker" -mindepth 1 -print -quit)" ]] \
    && ok "an unknown command: nothing, exit 0; no file written anywhere below the run directory or HOME" || bad "stateless: rc=$rc $(find "$RUN" -newer "$RUN/marker" | head -3)"

# --- the manual pages -------------------------------------------------------------------
if bash packaging/gen-man.sh --check > "$RUN/gen.out" 2>&1; then ok "man/pbo.8 and man/pbo.conf.5 are what pbo _man generates from this tree"
else bad "stale manual pages (run packaging/gen-man.sh): $(head -20 "$RUN/gen.out")"; fi
miss=''
while read -r c; do grep -q "^\.B $c\b" man/pbo.8 || grep -q "^\.B $(sed 's/-/\\\\-/g' <<<"$c")\b" man/pbo.8 || miss+="$c "; done \
    < <(usage_cmds="$("$BIN" help | awk '/^Commands:/{on=1;next} on && /^[^ ]/{on=0} on && /^  [a-z]/{print $1}' | sort -u)"; printf '%s\n' "$usage_cmds")
[[ -z "$miss" ]] && ok "pbo.8: every command of the help text" || bad "pbo.8 misses: $miss"
miss=''
for k in CACHE_DIR RESTIC_OFFSITE_REPO KEEP_OFFSITE_DAILY PBO_INTEGRATION SCHEDULE_BACKUP JANITOR_USER; do grep -q "^\.B $k$" man/pbo.conf.5 || miss+="$k "; done
for k in INIT_TARGET_TYPE INIT_TIMERS INIT_FIRST_BACKUP; do grep -q "^\.B $k$" man/pbo.conf.5 || miss+="$k "; done
[[ -z "$miss" ]] && ok "pbo.conf.5: the keys (host and janitor) and init's answer keys" || bad "pbo.conf.5 misses: $miss"
if command -v groff >/dev/null 2>&1; then
    gw="$(groff -man -ww -z man/pbo.8 2>&1; groff -man -ww -z man/pbo.conf.5 2>&1)"
    [[ -z "$gw" ]] && ok "groff reads both pages without a warning" || bad "groff warnings: $(head -5 <<<"$gw")"
else
    printf '  SKIP groff not installed: the pages are not rendered\n'
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" == 0 ]]
