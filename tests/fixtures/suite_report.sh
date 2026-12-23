# shellcheck shell=bash
# tests/fixtures/suite_report.sh: sourced by tests/all.sh (and tests/harness.sh,
# which tests it). How a run of the suites is reported and judged.
#
# A suite that cannot run here (restic, jq or perl missing, a filesystem
# without POSIX ACLs, a run directory below a directory another user owns)
# prints one line that says why and exits 77, automake's "skipped". A skip
# never looks like a pass: each one is named under its suite and in the
# "skipped" section at the end, with the count of the single checks the suites
# skipped (their "  SKIP ..." lines). With PBO_TEST_STRICT=1 (CI and
# packaging/release.sh set it) a suite that skipped fails the run: there every
# suite must run.

# suite_report LOGDIR STRICT SUITE...: each suite's log (LOGDIR/<suite>.log)
# under its "=== <suite> ===" header, then the skip summary. Returns 1 when a
# suite failed (an exit other than 0 and 77, or no exit status at all), or
# when one skipped and STRICT is 1.
suite_report() {
    local logs="$1" strict="$2" s rc n fail=0 partial=0
    local -a skipped=()
    shift 2
    for s in "$@"; do
        printf '\n=== %s ===\n' "$s"
        cat "$logs/$s.log" 2>/dev/null
        rc="$(cat "$logs/$s.rc" 2>/dev/null || echo missing)"
        case "$rc" in
            0) ;;
            77) skipped+=("$s")
                printf '  SKIP suite %s did not run here (exit 77; the line above says why)\n' "$s" ;;
            *) fail=1; printf '  (suite %s exited %s)\n' "$s" "$rc" ;;
        esac
        [[ "$rc" == 77 ]] && continue
        n="$(grep -cE '^[[:space:]]*SKIP ' "$logs/$s.log" 2>/dev/null)" || n=0
        partial=$((partial + n))
    done
    printf '\n=== skipped ===\n'
    if (( ${#skipped[@]} == 0 )); then
        printf '  every suite ran\n'
    elif [[ "$strict" == 1 ]]; then
        fail=1
        printf '  \033[31mFAIL\033[0m %d suite(s) did not run: %s (PBO_TEST_STRICT=1: every suite must run here; install what they need)\n' \
            "${#skipped[@]}" "${skipped[*]}"
    else
        printf '  SKIP %d suite(s) did not run: %s (not a pass: PBO_TEST_STRICT=1 makes this a failure)\n' "${#skipped[@]}" "${skipped[*]}"
    fi
    printf '  %d single check(s) skipped inside the suites that ran (their SKIP lines above)\n' "$partial"
    return "$fail"
}
