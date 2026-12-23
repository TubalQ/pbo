#!/usr/bin/env bash
# tests/fixtures/shell_files.sh: prints every shell script of the source tree,
# one per line: each *.sh file and each file whose first line runs sh or bash
# (pbo itself, lib/vzdump-hook, the mocks). CI runs ShellCheck on this list,
# so a new script is checked without anyone adding it to a list
# (tests/harness.sh holds CI to it). The files git tracks, or, outside a git
# checkout, the files below the tree without the run directories and builds.
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 1
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    list() { git ls-files -co --exclude-standard; }
else
    list() { find . -type f ! -path './.git/*' ! -path './run*' ! -path './dist/*' ! -path './old*' | sed 's#^\./##'; }
fi
list | LC_ALL=C sort | while IFS= read -r f; do
    [[ -f "$f" ]] || continue
    case "$f" in
        *.sh) printf '%s\n' "$f" ;;
        *.pm|*.pl|*.t|*.md|*.yml|*.json|*.hbs|*.gz|*.pgp|*.[0-9]) ;;
        *) head -n1 -- "$f" 2>/dev/null | grep -qE '^#!.*[/ ](ba)?sh([[:space:]]|$)' && printf '%s\n' "$f" ;;
    esac
done
