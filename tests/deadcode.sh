#!/usr/bin/env bash
# tests/deadcode.sh: static checks against code and dependencies nothing
# uses. Every function pbo defines (pbo, lib/*.sh, lib/vzdump-hook) is called
# somewhere in that code; a function only reached through a name built at run
# time has its prefix listed below, and that prefix must really be dispatched.
# No function
# outside the command layer (cmd_*) is a bare forwarder to an rdo_* function:
# the command layer calls the engine directly. The packages pbo installs are
# the tools it runs. Reads files only.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
pass=0; fail=0
ok()  { printf '  \033[32mPASS\033[0m %s\n' "$1"; pass=$((pass+1)); }
bad() { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }

printf 'pbo: dead code\n'
SRC=(pbo lib/*.sh lib/vzdump-hook)

# names built at run time: "<prefix> <where it is dispatched (an ERE)>"
dyn=('_init_step_ "_init_step_\$\{'
     '_cm_step_ fn="_cm_step_\$\{'
     '_cfgdef_ "_cfgdef_\$')
# called only by the tests, on purpose (each says so where it is defined)
test_only=' _cs_default '

# the code without comment-only lines (a commented-out call is no call)
code="$(for f in "${SRC[@]}"; do grep -vE '^[[:space:]]*#' "$f"; done)"

out=""
for d in "${dyn[@]}"; do
    p="${d%% *}" re="${d#* }"
    grep -qE "$re" <<<"$code" || out+="$p(not dispatched) "
done
[[ -z "$out" ]] && ok "every run-time dispatch prefix the scan allows is dispatched in the code" || bad "stale dispatch prefixes: $out"

out=""
while read -r fn; do
    skip=0
    for d in "${dyn[@]}"; do [[ "$fn" == "${d%% *}"* ]] && skip=1; done
    (( skip )) && continue
    [[ "$test_only" == *" $fn "* ]] && continue
    n="$(grep -cE "(^|[^A-Za-z0-9_])${fn}([^A-Za-z0-9_]|\$)" <<<"$code")"
    defs="$(grep -cE "^[[:space:]]*${fn}\(\)" <<<"$code")"
    # a line that only defines it does not count; one that defines and calls
    # it elsewhere on the same line is rare enough to list by hand
    (( n > defs )) || out+="$fn "
done < <(grep -hoE '^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*\(\)' "${SRC[@]}" | tr -d ' ()' | sort -u)
[[ -z "$out" ]] && ok "every function defined in pbo, lib/ and the vzdump hook is called by that code" || bad "functions nothing calls: $out"

# a test-only helper must still exist and still be used by a test
out=""
for fn in $test_only; do
    grep -qE "^[[:space:]]*${fn}\(\)" "${SRC[@]}" || out+="$fn(gone) "
    grep -qwE "$fn" tests/*.sh || out+="$fn(unused by the tests) "
done
[[ -z "$out" ]] && ok "the test-only helpers exist and the tests use them" || bad "test-only list: $out"

# forwarders: name() { rdo_x "$1" ...; } outside cmd_* (the engine layer of
# the removed tar engine: cmd_ -> do_ -> rdo_)
out="$(grep -nE '^[[:space:]]*[A-Za-z_][A-Za-z0-9_]*\(\)[[:space:]]*\{[[:space:]]*rdo_[A-Za-z0-9_]+([[:space:]]+"\$(\{?[0-9@]\}?|\{[0-9]:-\})")*[[:space:]]*;[[:space:]]*\}[[:space:]]*$' "${SRC[@]}" \
       | grep -vE '^[^:]+:[0-9]+:[[:space:]]*cmd_')"
[[ -z "$out" ]] && ok "no forwarder layer between the commands and the engine (no do_* -> rdo_* shims)" || bad "forwarders: $out"

# dependencies: every tool install.sh installs when it is missing is one the
# code runs (outside doctor --report's list of tools it looks for), and the
# pbo package depends on the same packages (and bash)
pairs="$(sed -n '/^inst_deps()/,/^}/p' install.sh | grep -oE '\[[a-z0-9-]+\]=[a-z0-9-]+')"
runs="$(grep -v '^readonly REPORT_TOOLS=' <<<"$code")"
out=""
while IFS='=' read -r t p; do
    t="${t#\[}"; t="${t%\]}"
    grep -qE "(^|[^A-Za-z0-9_.-])${t}([^A-Za-z0-9_-]|\$)" <<<"$runs" || out+="$t "
done <<<"$pairs"
[[ -n "$pairs" && -z "$out" ]] && ok "install.sh installs only tools pbo runs" || bad "tools installed but never run: ${out:-<no package map found>}"
want="$( { echo bash; cut -d= -f2 <<<"$pairs"; } | sort -u | paste -sd' ' -)"
got="$(sed -n 's/^Depends: //p' packaging/build-deb.sh | head -n 1 | tr ',' '\n' | sed -E 's/^[[:space:]]+//; s/[[:space:]].*//' | sort -u | paste -sd' ' -)"
[[ "$got" == "$want" ]] && ok "the pbo package depends on what install.sh installs (and bash): $got" || bad "Depends [$got] vs install.sh [$want]"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
(( fail == 0 ))
