#!/usr/bin/env bash
export PBO_TESTING=1   # the test hooks count (lib/config_schema.sh CS_TEST_HOOKS)
export PBO_NO_NOTIFY=1   # tests must never reach a real ntfy server
# tests/fileio.sh: the shared building blocks pbo's writers and checks use.
#  - _atomic_write (lib/common.sh): every state, stamp and config-adjacent file
#    is written to a temporary file in the same directory, flushed, renamed over
#    the old one and the directory flushed; the mode is the caller's (or the
#    old file's with --keep), a symlink is refused with --no-symlink, a failed
#    check leaves the old file and no temporary file behind;
#  - _same_fs / _same_mount (lib/common.sh): one disk versus one mount (a rename
#    across two bind mounts of one filesystem fails with EXDEV);
#  - the timer catalogue (lib/timers.sh): the unit lists init, integrate,
#    install, the completion and the package derive from it agree with it;
#  - init --plan enforced below the steps (_atomic_write and _setup_pbo_run
#    refuse in a plan), step results without globals;
#  - where the setup code lives: the guide's steps in lib/init_steps.sh, the
#    menu without them, the config writers in lib/config.sh.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
ROOT="$PWD"
pass=0; fail=0
ok()   { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }

printf 'pbo: file writing, filesystem and catalogue helper tests\n'
run="$ROOT/run/fileio"; rm -rf "$run"; mkdir -p "$run"
# aw ARGS...: _atomic_write in a fresh shell (stdin is the content); prints rc
# and the error
aw() { bash -c 'set -u; source lib/common.sh; _atomic_write "$@"; rc=$?; printf "rc=%s err=%s\n" "$rc" "$_AW_ERR"' _ "$@"; }

# --- _atomic_write ---------------------------------------------------------------------------------
out="$(printf 'one\n' | aw "$run/a.json" 0640)"
[[ "$out" == "rc=0 err=" && "$(cat "$run/a.json")" == one && "$(stat -c %a "$run/a.json")" == 640 ]] \
    && ok "_atomic_write: a new file with its content and the mode asked for" || bad "new file: $out $(stat -c %a "$run/a.json" 2>&1)"
ino="$(stat -c %i "$run/a.json")"
out="$(printf 'two\n' | aw "$run/a.json" 0600)"
[[ "$out" == "rc=0 err=" && "$(cat "$run/a.json")" == two && "$(stat -c %a "$run/a.json")" == 600 && "$(stat -c %i "$run/a.json")" != "$ino" ]] \
    && ok "_atomic_write: an existing file is replaced by a rename (a new inode), never rewritten in place" || bad "replace: $out"
chmod 0604 "$run/a.json"
out="$(printf 'three\n' | aw --keep "$run/a.json" 0600)"
[[ "$out" == "rc=0 err=" && "$(cat "$run/a.json")" == three && "$(stat -c %a "$run/a.json")" == 604 ]] \
    && ok "_atomic_write --keep: the old file's mode (and owner, as root) is kept" || bad "keep: $out $(stat -c %a "$run/a.json")"
printf 'target\n' > "$run/real"; ln -s "$run/real" "$run/link"
out="$(printf 'x\n' | aw --no-symlink "$run/link" 0600)"
[[ "$out" == "rc=1 err=$run/link is a symlink: not written" && -L "$run/link" && "$(cat "$run/real")" == target ]] \
    && ok "_atomic_write --no-symlink: a symlinked file is refused, its target untouched" || bad "symlink: $out"
mkdir -p "$run/realdir"; ln -s "$run/realdir" "$run/linkdir"
out="$(printf 'x\n' | aw --no-symlink "$run/linkdir/f" 0600)"
[[ "$out" == "rc=1 err=$run/linkdir is a symlink: not written" && -z "$(ls -A "$run/realdir")" ]] \
    && ok "_atomic_write --no-symlink: a symlinked directory is refused" || bad "symlink dir: $out"
mkdir -p "$run/isdir"
out="$(printf 'x\n' | aw "$run/isdir" 0600)"
[[ "$out" == "rc=1 err=$run/isdir exists and is not a regular file: not written" && -d "$run/isdir" ]] \
    && ok "_atomic_write: a directory in the file's place is refused" || bad "not regular: $out"
out="$(printf 'x\n' | aw "$run/missing/f" 0600)"
[[ "$out" == "rc=1 err=$run/missing does not exist" && ! -e "$run/missing" ]] \
    && ok "_atomic_write: a missing directory is an error without --mkdir" || bad "no mkdir: $out"
# a refusal before the content is read still reads it: a writer that is slower
# than the refusal (a pipe, < <(printf ...)) gets no broken pipe (exit 141)
out="$({ sleep 0.3; printf 'x\n'; } | bash -c 'set -u; source lib/common.sh; _atomic_write "$1" 0644; printf "rc=%s " "$?"' _ "$run/nodir/f" 2>&1; printf 'writer=%s' "${PIPESTATUS[0]}")"
[[ "$out" == "rc=1 writer=0" ]] \
    && ok "_atomic_write: a refusal still reads its input, so the writer gets no broken pipe" || bad "refusal drain: $out"
out="$(printf 'x\n' | aw --mkdir 0750 "$run/made/sub/f" 0600)"
[[ "$out" == "rc=0 err=" && "$(stat -c %a "$run/made/sub")" == 750 && "$(cat "$run/made/sub/f")" == x ]] \
    && ok "_atomic_write --mkdir: the directory is made with the mode asked for" || bad "mkdir: $out $(stat -c %a "$run/made/sub" 2>&1)"
printf 'good\n' > "$run/c.conf"
cat > "$run/check" <<'EOF'
#!/usr/bin/env bash
grep -q '^good' "$1" || { echo "bad content"; exit 1; }
EOF
chmod 0755 "$run/check"
out="$(printf 'evil\n' | aw --check "$run/check" "$run/c.conf" 0600)"
[[ "$out" == "rc=1 err=$run/c.conf not written: bad content" && "$(cat "$run/c.conf")" == good && -z "$(find "$run" -maxdepth 1 -name '.*.pbo.*')" ]] \
    && ok "_atomic_write --check: a failed check keeps the old file and leaves no temporary file" || bad "check: $out $(ls -A "$run")"
out="$(printf 'good two\n' | aw --check "$run/check" "$run/c.conf" 0600)"
[[ "$out" == "rc=0 err=" && "$(cat "$run/c.conf")" == "good two" ]] && ok "_atomic_write --check: a passed check writes" || bad "check ok: $out"
out="$(bash -c 'set -u; source lib/common.sh; _atomic_write "$1" 0600 < <(printf "x\n"); sync() { echo "SYNC $*"; }
    _atomic_write "$1" 0600 < <(printf "y\n")' _ "$run/s.json")"
[[ "$(grep -c '^SYNC ' <<<"$out")" == 2 && "$out" == *"SYNC -- $run/.s.json.pbo."* && "$out" == *"SYNC -- $run"$'\n'* || "$out" == *"SYNC -- $run" ]] \
    && ok "_atomic_write: the temporary file is flushed before the rename, the directory after it" || bad "sync: $out"

# the state records restic.sh keeps (the repo id of each tier, the last verify
# and its slice) go through _atomic_write too: a file planted at the old
# predictable "<file>.tmp" is never written through, and a failure is named
mkdir -p "$run/rstate"
out="$(bash -c 'set -u; source lib/common.sh; source lib/restic.sh; STATE_DIR="$1"; audit_log() { :; }
    f="$(_repo_id_file cache)"; mkdir -p "${f%/*}"; ln -s "$1/victim" "$f.tmp"
    _repo_id_write cache /srv/repo abcdef0123456789 test; echo "rc=$? mode=$(stat -c %a "$f")"; cat "$f"
    [[ -e "$1/victim" ]] && echo "followed the symlink"
    _verify_record true structure cache; jq -r .ok "$1/verify.last"
    rm -rf "${f%/*}"; : > "${f%/*}"; _repo_id_write offsite /srv/repo2 0123 test 2>&1' _ "$run/rstate" 2>&1)"
[[ "$out" == "rc=0 mode=600"$'\n'"abcdef0123456789"$'\n'"/srv/repo"$'\n'"true"$'\n'*"could not record the offsite repo's id in $run/rstate/repo-id/offsite (cannot create $run/rstate/repo-id)"* \
    && -z "$(find "$run/rstate" -name '.*.pbo.*')" ]] \
    && ok "the repo-id record and verify.last are written by _atomic_write (no predictable temp file followed; a failure names why)" || bad "restic state writers: $out"
! grep -nE '>[[:space:]]*"[^"]*\.tmp"' lib/*.sh lib/vzdump-hook pbo | grep -q . \
    && ok "no writer in lib/ hand-rolls a predictable <file>.tmp" || bad "hand-rolled .tmp writers: $(grep -nE '>[[:space:]]*"[^"]*\.tmp"' lib/*.sh lib/vzdump-hook pbo | head -3)"

# --- _same_fs / _same_mount --------------------------------------------------------------------------
mkdir -p "$run/m/a" "$run/m/b"
out="$(bash -c 'set -u; source lib/common.sh
    _same_fs "$1/a" "$1/b/new/deeper" && echo fs-yes
    _same_mount "$1/a" "$1/b" && echo mount-yes
    PBO_TEST_MOUNT_OF="$1/b=$1/bind" _same_mount "$1/a" "$1/b" || echo "mount-no: $_SM_WHY"
    PBO_TEST_MOUNT_OF="$1/b=$1/bind" _same_fs "$1/a" "$1/b" && echo fs-still-yes
    _same_mount "$1/a" /proc || echo "proc: $_SM_WHY"' _ "$run/m" 2>&1)"
[[ "$out" == *fs-yes* && "$out" == *mount-yes* && "$out" == *"mount-no: the same filesystem through another mount"*"a bind mount?"* \
   && "$out" == *fs-still-yes* && "$out" == *"proc: another filesystem"* ]] \
    && ok "_same_fs is one disk (a path not made yet counts by its nearest parent); _same_mount also needs one mount: a bind mount of the same filesystem is named as such, another filesystem as another" \
    || bad "same fs/mount: $out"

# --- the timer catalogue ---------------------------------------------------------------------------
out="$(bash -c 'set -u; source lib/timers.sh
    [[ "$(cut -d"|" -f2 <<<"$TIMER_NAMES")" == "$(_timer_units)" && "$(cut -d"|" -f1 <<<"$TIMER_NAMES")" == "$(_timer_catalog | cut -d"|" -f2)" ]] || echo "names differ"
    [[ "$SCHED_TIMERS" == "$(_timer_catalog | cut -d"|" -f1,3,4,5)" ]] || echo "sched differs"
    while IFS="|" read -r u n c d ro h w; do
        [[ "$u" == *.timer && -n "$n" && -n "$ro" && -n "$w" ]] || echo "row: $u"
        case "$h" in default|name|integration) ;; *) echo "how: $u $h" ;; esac
        [[ -f "systemd/${u%.timer}.timer" || -f "systemd/$u" ]] || echo "no unit file: $u"
    done < <(_timer_catalog)
    [[ "$(_timers_default_units host)" == *pbo.timer* && "$(_timers_default_units host)" != *pbo-host-backup* ]] || echo "defaults: $(_timers_default_units host | tr "\n" " ")"' 2>&1)"
[[ -z "$out" ]] && ok "the timer catalogue: TIMER_NAMES and SCHED_TIMERS are derived from it, every row is complete and has a unit file, pbo-host-backup.timer is not a default" \
    || bad "timer catalogue: $out"
# the copies that used to be hand-kept lists are gone: init's timer step,
# integrate's nearby timers, install's host timers and the package's prerm
# fallback read the catalogue
miss=''
grep -q '_timers_default_units host' lib/init.sh || miss+="init "
grep -q '_timers_default_units host' lib/integrate.sh || miss+="integrate "
! grep -q 'INTEG_NEAR_TIMERS' lib/*.sh || miss+="integrate-list "
grep -q '_timer_catalog host' install.sh || miss+="install "
grep -q 'TIMER_NAMES' lib/complete.sh && ! grep -q 'host-backup catalog janitor' lib/complete.sh || miss+="complete "
grep -q '@PBO_TIMER_UNITS@' packaging/build-deb.sh && grep -q '_timer_units' packaging/build-deb.sh || miss+="build-deb "
[[ -z "$miss" ]] && ok "init, integrate, install, the completion and the package take their timer lists from the catalogue" || bad "timer lists still kept by hand: $miss"

# --- where the setup code lives ----------------------------------------------------------------------
miss=''
! grep -qE '^_setup_[a-z_]+\(\)' lib/menu.sh || miss+="menu-has-setup "
grep -qE '^_setup_set\(\)' lib/init_steps.sh || miss+="no-init_steps "
! grep -qE '^_cfg_(set|unset|change_local)\(\)' lib/menu.sh || miss+="menu-has-writers "
grep -qE '^_cfg_change_local\(\)' lib/config.sh || miss+="no-writer-in-config "
grep -q 'lib/init_steps.sh' pbo || miss+="pbo-does-not-source "
! grep -nE 'INIT_PLAN\b' lib/*.sh | grep -vE '^[^:]+:[0-9]+:\s*#|_init_planning\(\) |INIT_PLAN=[01] ' | grep -q . || miss+="INIT_PLAN-read-directly "
[[ -z "$miss" ]] && ok "the guide's steps live in lib/init_steps.sh, the config writers in lib/config.sh, the menu holds neither; plan mode is asked through _init_planning" \
    || bad "layout: $miss $(grep -nE 'INIT_PLAN\b' lib/*.sh | grep -vE '^[^:]+:[0-9]+:\s*#|_init_planning\(\) |INIT_PLAN=[01] ' | head -5)"

# --- plan mode at the side-effect boundary, step results without globals ----------------------------
# a plan is enforced below the steps: a step that forgot its plan row and
# wrote a file, or ran pbo, fails the plan instead of changing the host; a
# side effect with a row of its own (_setup_effect) records it and runs
# nothing in a plan, and runs outside one
mkdir -p "$run/plan"
printf '#!/usr/bin/env bash\necho "$*" >> "%s/plan/calls"\n' "$run" > "$run/plan/fakepbo"; chmod 0755 "$run/plan/fakepbo"
out="$(PBO_SELF_BIN="$run/plan/fakepbo" bash -c 'set -u; source lib/common.sh; source lib/menu.sh; source lib/init_steps.sh; source lib/init.sh
    INIT_PLAN=1 INIT_STEP=timers INIT_ROWS=()
    _atomic_write "$1/plan/f" 0644 < <(printf "x\n"); echo "aw=$? err=$_AW_ERR"
    _setup_pbo_run timers enable backup 2>&1; echo "run=$?"
    _setup_effect enable pbo.timer "pbo timers enable backup" _setup_pbo timers enable backup; echo "eff=$? rows=${#INIT_ROWS[@]} ${INIT_ROWS[0]//$'"'\x1f'"'/|}"
    INIT_PLAN=0
    _setup_effect enable pbo.timer "pbo timers enable backup" _setup_pbo timers enable backup >/dev/null; echo "real=$? rows=${#INIT_ROWS[@]}"' _ "$run" 2>&1)"
[[ "$out" == *"aw=1 err=init --plan writes nothing ($run/plan/f not written)"* && ! -e "$run/plan/f" \
   && "$out" == *"init --plan runs nothing, not pbo timers enable backup"*"run=70"* \
   && "$out" == *"eff=0 rows=1 timers|enable|pbo.timer|pbo timers enable backup"* && "$out" == *"real=0 rows=1"* \
   && "$(cat "$run/plan/calls" 2>/dev/null)" == "timers enable backup" ]] \
    && ok "init --plan: a write or a pbo run that bypasses the effect functions is refused; _setup_effect records its row in a plan and runs outside one" \
    || bad "plan boundary: $out calls=$(cat "$run/plan/calls" 2>/dev/null)"
# a step's stop message and failure name live in the step runner's locals,
# the answers of the ask functions in the caller's own variable
out="$(PBO_SELF_BIN="$run/plan/fakepbo" bash -c 'set -u; source lib/common.sh; source lib/menu.sh; source lib/init_steps.sh; source lib/init.sh
    _init_step_fakestop() { _setup_stop_why "the reason"; return 78; }
    INIT_PLAN=1 INIT_STEP=x INIT_ROWS=() INIT_PLAN_RC=0 INIT_STEP_ASK=0
    _init_run_step fakestop stop
    printf "%s\n" "${INIT_ROWS[@]//$'"'\x1f'"'/|}"
    [[ -v INIT_STOP_MSG || -v INIT_FAIL_WHAT ]] && echo "a global was left"
    _setup_stop_why x; _setup_fail_why y; [[ -v INIT_STOP_MSG || -v INIT_FAIL_WHAT ]] && echo "set outside a step"
    INIT_INTERACTIVE=0; declare -A INIT_ANS=(); _init_given() { return 1; }; _init_answer() { _A="$3"; _A_SRC=default; return 0; }
    f() { local v; _setup_ask v INIT_X "keep" 4 _setup_chk_set >/dev/null; echo "v=$v"; }; f
    [[ -v v || -v _SV ]] && echo "an answer outside the caller"' 2>&1)"
[[ "$out" == *"fakestop|stop|init would stop here (exit 78): the reason|"* && "$out" == *"v=4"* && "$out" != *"global was left"* \
   && "$out" != *"set outside a step"* && "$out" != *"an answer outside"* ]] \
    && ok "init: a step's stop reason reaches the runner through its locals, nothing is left global; an answer goes into the caller's variable" \
    || bad "step results: $out"
! grep -nE '\b(_SV|_SETUP_OPS|SETUP_RERUN)\b' lib/*.sh | grep -q . \
   && ! grep -nE '(^|[;{ ])INIT_(STOP_MSG|FAIL_WHAT)=' lib/*.sh | grep -vE ':[0-9]+:\s*local |_setup_(stop|fail)_why\(\)' | grep -q . \
    && ok "init: no step result global (_SV, _SETUP_OPS, SETUP_RERUN) and no step sets INIT_STOP_MSG or INIT_FAIL_WHAT itself" \
    || bad "step result globals: $(grep -nE '\b(_SV|_SETUP_OPS|SETUP_RERUN)\b|(^|[;{ ])INIT_(STOP_MSG|FAIL_WHAT)=' lib/*.sh | grep -vE ':[0-9]+:\s*local |_setup_(stop|fail)_why\(\)' | head -5)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" == 0 ]]
