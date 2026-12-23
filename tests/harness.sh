#!/usr/bin/env bash
export PBO_NO_NOTIFY=1
# tests/harness.sh: the test harness itself. A suite that cannot run here
# exits 77 (never 0) after a line that says why; tests/all.sh reports such a
# suite as skipped, never as passed, counts the single checks skipped inside
# the suites, and with PBO_TEST_STRICT=1 (CI, packaging/release.sh) a skipped
# suite fails the run. Reports made from logs under run-harness/; no suite is
# run and nothing outside the run directory is written.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
ROOT="$PWD"
pass=0; fail=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }
printf 'pbo: test harness\n'
RUN="$ROOT/run-harness"; rm -rf "$RUN"; mkdir -p "$RUN/logs"
# shellcheck source=tests/fixtures/suite_report.sh
source tests/fixtures/suite_report.sh

# fake logs: a passes (with one skipped check), b skipped as a whole, c fails
lg="$RUN/logs"
printf '  PASS one\n  SKIP groff not installed\n' > "$lg/a.log"; echo 0 > "$lg/a.rc"
printf 'restic not installed, skipping b tests\n' > "$lg/b.log"; echo 77 > "$lg/b.rc"
printf '  FAIL two\n' > "$lg/c.log"; echo 1 > "$lg/c.rc"
out="$(suite_report "$lg" 0 a b)"; rc=$?
[[ $rc == 0 && "$out" == *"=== b ==="*"skipping b tests"*"SKIP suite b did not run here"* \
   && "$out" == *"=== skipped ==="*"SKIP 1 suite(s) did not run: b"* && "$out" == *"1 single check(s) skipped"* ]] \
    && ok "a suite that exits 77 is named as skipped (under its header and at the end), never as passed; the run itself passes" || bad "skip report: rc=$rc $out"
out="$(suite_report "$lg" 1 a b)"; rc=$?
[[ $rc != 0 && "$out" == *"FAIL"*"1 suite(s) did not run: b (PBO_TEST_STRICT=1"* ]] \
    && ok "PBO_TEST_STRICT=1: a skipped suite fails the run" || bad "strict: rc=$rc $out"
out="$(suite_report "$lg" 1 a)"; rc=$?
[[ $rc == 0 && "$out" == *"every suite ran"* && "$out" == *"1 single check(s) skipped"* ]] \
    && ok "PBO_TEST_STRICT=1, every suite ran: the run passes, the skipped checks inside are counted" || bad "strict all ran: rc=$rc $out"
out="$(suite_report "$lg" 0 a c)"; rc=$?
[[ $rc != 0 && "$out" == *"(suite c exited 1)"* ]] && ok "a failing suite fails the run" || bad "failing suite: rc=$rc $out"
out="$(suite_report "$lg" 0 a nosuch)"; rc=$?
[[ $rc != 0 && "$out" == *"(suite nosuch exited missing)"* ]] && ok "a suite without an exit status fails the run" || bad "missing rc: rc=$rc $out"

# every suite that skips as a whole exits 77 (a skip that exits 0 is a pass)
left="$(grep -nE '(skipping|SKIP)[^"]*"; *(rm -rf "\$RUN"; *)?exit 0' tests/*.sh || true)"
[[ -z "$left" ]] && ok "no suite skips with exit 0" || bad "suites that skip with exit 0: $left"
n77="$(grep -lE 'exit 77' tests/*.sh | grep -cv -e tests/harness.sh -e tests/all.sh)"
(( n77 >= 30 )) && ok "the suites that can skip exit 77 ($n77 of them)" || bad "only $n77 suites exit 77"
# all.sh reports through suite_report, and CI and the release run strict
grep -q 'suite_report "$logs" "${PBO_TEST_STRICT:-0}"' tests/all.sh && ok "tests/all.sh reports through suite_report with PBO_TEST_STRICT" || bad "all.sh does not use suite_report"
grep -q 'PBO_TEST_STRICT=1' .github/workflows/ci.yml && grep -q 'PBO_TEST_STRICT=1' packaging/release.sh \
    && ok "CI and packaging/release.sh run the suites with PBO_TEST_STRICT=1" || bad "PBO_TEST_STRICT=1 missing in CI or release.sh"
# every suite file is in the run (a suite left out of par_suites/serial_suites never runs)
listed=" $(sed -nE 's/^(par|serial)_suites=\(([^)]*)\).*/\2/p' tests/all.sh | tr '\n' ' ') "
miss=''
for f in tests/*.sh; do s="${f#tests/}"; s="${s%.sh}"; [[ "$s" == all || "$listed" == *" $s "* ]] || miss+="$s "; done
[[ -z "$miss" ]] && ok "every tests/*.sh is a suite tests/all.sh runs" || bad "suites tests/all.sh never runs: $miss"

# --- CI: what it checks and what it may do -----------------------------------------
ci=.github/workflows/ci.yml
# ShellCheck and the syntax check cover every shell script: the list comes
# from tests/fixtures/shell_files.sh, which finds them (a new one is in it)
files="$(bash tests/fixtures/shell_files.sh)"
miss=''
for f in pbo install.sh lib/vzdump-hook packaging/release.sh tests/integration/pve.sh tests/integration/rest-server.sh \
         tests/fixtures/run_dir_guard.sh tests/fixtures/suite_report.sh tests/mocks/systemctl tests/container/root-suite.sh; do
    grep -qx "$f" <<<"$files" || miss+="$f "
done
nsh="$(git ls-files '*.sh' 2>/dev/null | wc -l)"
[[ -z "$miss" ]] && (( nsh == 0 || $(grep -c '\.sh$' <<<"$files") >= nsh )) \
    && ok "tests/fixtures/shell_files.sh lists every shell script (each *.sh, pbo, the hook, the mocks)" || bad "shell_files.sh misses: $miss"
grep -qx 'README.md' <<<"$files" && bad "shell_files.sh lists a non-script" || ok "shell_files.sh lists no document"
[[ "$(grep -c 'tests/fixtures/shell_files.sh' "$ci")" -ge 2 ]] && ! grep -qE 'shellcheck .*(tests/\*\.sh|lib/\*\.sh)' "$ci" \
    && ok "CI runs ShellCheck and the syntax check on that list (no hand-kept file list)" || bad "CI's ShellCheck list is not shell_files.sh"
# every binary CI downloads is checked against a pinned sha256 before it runs
dl="$(grep -cE 'curl .*-o "?/tmp/(restic|\$rs)' "$ci")"; ck="$(grep -cE 'sha256sum -c' "$ci")"
(( dl >= 4 && ck >= dl )) && ok "CI: each restic and rest-server download is checked against a pinned sha256 ($dl downloads, $ck checks)" \
    || bad "CI downloads without a checksum: $dl downloads, $ck checks"
for v in 0_14_0 0_16_1 0_18_0; do
    grep -qE "^  RESTIC_SHA256_$v: [0-9a-f]{64}$" "$ci" || bad "CI: no pinned sha256 for restic ${v//_/.}"
done
grep -qE 'sha256sum -c' tests/container/root-suite.sh && ok "the root container checks restic's sha256" || bad "root-suite.sh: no checksum"
# the token: read at the top of every workflow, write only in the release job (tags)
okp=1
for wf in .github/workflows/*.yml; do
    awk '/^permissions:/{p=1; next} p && /^[^ ]/{exit} p && /contents: read/{f=1} END{exit !f}' "$wf" || { okp=0; bad "$wf: no top-level permissions: contents: read"; }
done
writes="$(grep -n 'contents: write' "$ci" | cut -d: -f1)"
rel="$(grep -n '^  release:' "$ci" | cut -d: -f1)"
[[ -n "$rel" && -n "$writes" && "$(wc -l <<<"$writes")" == 1 && "$writes" -gt "$rel" ]] \
    && awk -v r="$rel" 'NR>r && /^  [a-z-]+:$/{exit} NR>r && /if: startsWith\(github.ref, .refs\/tags\/v.\)/{f=1} END{exit !f}' "$ci" \
    && (( okp )) && ok "workflows: the token reads by default; only the release job (tags only) may write" || bad "workflow permissions: writes at lines $writes, release at $rel"
# the jobs that catch what the plain-user suites cannot
grep -q 'tests/container/root-suite.sh' "$ci" && ok "CI runs the suites as root in a container (test-root)" || bad "no root suite job"
grep -q 'rest-server.sh test' "$ci" && grep -qE "restic: \['0\.16\.1', '0\.18\.0'\]" "$ci" \
    && ok "CI runs the append-only test against a real rest-server, restic 0.16.1 and 0.18.0" || bad "no rest-server job"
grep -q 'deb-lifecycle.sh upgrade07' "$ci" && ok "CI upgrades from the latest 0.7 release" || bad "no upgrade07 in CI"
grep -qE '^  schedule:' .github/workflows/pve-plugin.yml 2>/dev/null && grep -q 'pve-storage.sh --load-only' .github/workflows/pve-plugin.yml \
    && ok "a scheduled workflow loads the plugin with the current Proxmox storage library" || bad "no scheduled plugin workflow"
# the integration setups change the machine they run on (a system user, files
# below /etc, /opt and /srv, a server) and nothing undoes it: outside CI or a
# container they refuse before anything else. As root they run as nobody here
# (from stdin: nobody may not read the checkout), so a guard that went
# missing still writes nothing (their root check stops them) and is caught by
# the missing message.
if [[ -f /.dockerenv || -f /run/.containerenv || -n "${container:-}" ]]; then
    printf '  SKIP the integration setups refuse outside CI or a container (this is a container)\n'
else
    asme=(); (( EUID == 0 )) && asme=(setpriv --reuid=65534 --regid=65534 --clear-groups)
    for it in rest-server sftp-server; do
        rc=0; out="$(cd / && env -u GITHUB_ACTIONS -u PBO_IT_THROWAWAY "${asme[@]+"${asme[@]}"}" bash -s setup "$RUN/it-$it" \
                     < "$ROOT/tests/integration/$it.sh" 2>&1)" || rc=$?
        [[ $rc == 64 && "$out" == *"refusing to change this machine outside CI or a container (set PBO_IT_THROWAWAY=1"* && ! -e "$RUN/it-$it" ]] \
            && ok "tests/integration/$it.sh setup refuses outside CI or a container (64, nothing made)" || bad "$it.sh setup guard: rc=$rc $out"
    done
fi
# every other job gates the release: a tag whose root suites, SFTP or
# append-only job fails must not get a GitHub release (apt.yml publishes it).
# The needs: of each job, followed transitively from release
declare -A needs=()
while IFS='|' read -r j n; do needs[$j]="$n"; done < <(awk '
    /^jobs:/{in_jobs=1; next} in_jobs && /^[^ ]/{in_jobs=0}
    in_jobs && /^  [a-z0-9_-]+:[[:space:]]*$/{j=$1; sub(/:$/, "", j); print j "|"; next}
    in_jobs && j != "" && /^    needs:/{n=$0; sub(/^    needs:[[:space:]]*/, "", n); gsub(/[][,]/, " ", n); print j "|" n}' "$ci")
gated=" release " todo=(release)
while (( ${#todo[@]} )); do
    j="${todo[0]}"; todo=("${todo[@]:1}")
    read -ra nl <<<"${needs[$j]:-}"
    for n in "${nl[@]+"${nl[@]}"}"; do [[ "$gated" == *" $n "* ]] || { gated+="$n "; todo+=("$n"); }; done
done
miss=''; for j in "${!needs[@]}"; do [[ "$gated" == *" $j "* ]] || miss+="$j "; done
(( ${#needs[@]} >= 6 )) && [[ -z "$miss" ]] && ok "CI: every job gates the release (release needs them, directly or through deb)" \
    || bad "CI: jobs the release does not wait for: ${miss:-none found (${#needs[@]} jobs parsed)}"
grep -q 'apt-get install -y shellcheck jq zstd acl' "$ci" && ok "CI's test job installs acl (setfacl) explicitly" || bad "CI does not install acl"

rm -rf "$RUN"
printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
