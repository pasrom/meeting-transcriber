#!/bin/bash
# Regression test: no script and no documented example passes the automation
# API's token to a program as an argument, where the process list shows it. The
# header goes through a pipe instead, as in
# `curl --header @<(printf 'Authorization: Bearer %s\n' "$TOKEN")`.
# A literal value (`Bearer wrong`, to test the refusal) is fine.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

# Prints the lines of the given files that put a variable or a command's output
# into an Authorization header argument.
offenders() { grep -nE -- "(-H|--header)[ =]*[\"']?Authorization: *[A-Za-z]* *[\"']*\\$" "$@" || true; }

# Control: the pattern finds the ways it was written before, and not the pipe.
probe="$(mktemp)"
cat > "$probe" <<'PROBE'
curl -H "Authorization: Bearer $TOKEN" x
curl --header "Authorization: Bearer $(cat "$TOKEN_FILE")" x
curl -H "Authorization: Bearer wrong" x
curl -H @<(printf 'Authorization: Bearer %s\n' "$TOKEN") x
printf 'Authorization: Bearer %s\n' "$(cat "$TOKEN_FILE")" | curl -H @- x
PROBE
found="$(offenders "$probe" | cut -d: -f1 | tr '\n' ' ')"
unlink "$probe"
[ "$found" = "1 2 " ] || { echo "FAIL: the pattern found lines '$found' of the control, expected '1 2 '"; exit 1; }

files=()
while IFS= read -r -d '' f; do files+=("$f"); done < <(
    cd "$ROOT" && git ls-files -z -- 'scripts/*.sh' 'docs/*.md' README.md 'tools/*.md' '.github/*.yml' '.claude/skills/*.md' \
        ':!scripts/tests/*' ':!docs/plans/*'
)
[ "${#files[@]}" -gt 50 ] || { echo "FAIL: only ${#files[@]} files to look at"; exit 1; }
bad="$(cd "$ROOT" && offenders "${files[@]}")"
if [ -n "$bad" ]; then
    echo "FAIL: the token is an argument here:"
    echo "$bad"
    exit 1
fi
# The examples are pasted into tools that run /bin/sh, which has no `<(...)`.
if (cd "$ROOT" && grep -n '@<(' docs/automation-api.md docs/stream-deck.md); then
    echo "FAIL: these examples do not work in /bin/sh"
    exit 1
fi
echo "PASS: ${#files[@]} files"
