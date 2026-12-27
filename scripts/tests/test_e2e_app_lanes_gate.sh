#!/bin/bash
# Regression test: every lane of e2e-app.yml can turn its job red. `e2e-app` is
# a required check for a stable tag, and a lane whose failure is ignored still
# shows as a green step there, which nobody can tell from a passing one.
#
# No EXIT trap: without one an abort of this file exits non-zero, so it needs
# no completion sentinel.
# shellcheck disable=SC2016  # the patterns hold $ literally
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WF="$ROOT/.github/workflows/e2e-app.yml"
FAILED=0

# ignored_failures <workflow>: each line that lets a failure pass, comments
# aside: continue-on-error anywhere but `false`, or a driver call with a
# fallback behind it.
ignored_failures() {
    grep -vE '^[[:space:]]*#' "$1" \
        | grep -E 'continue-on-error:|scripts/e2e-[a-z-]+\.sh.*(\|\||;)' \
        | grep -vE 'continue-on-error:[[:space:]]*false[[:space:]]*$' || true
}

# expect <name> <file> <text the result must hold, empty for no result>
expect() {
    local found; found="$(ignored_failures "$2")"
    if [ -z "$3" ] && [ -z "$found" ]; then echo "$1 ... PASS"
    elif [ -n "$3" ] && grep -qF -- "$3" <<<"$found"; then echo "$1 ... PASS"
    else echo "$1 ... FAIL: found '${found}'"; FAILED=1; fi
}

lanes="$(grep -cE '^ +run: bash scripts/e2e-[a-z-]+\.sh' "$WF")" || true
if [ "$lanes" -ge 10 ]; then echo "the workflow's lanes are found ($lanes) ... PASS"
else echo "the workflow's lanes are found ... FAIL: $lanes, so the check below proves nothing"; FAILED=1; fi

expect "no lane of e2e-app.yml ignores its failure" "$WF" ""

# The check itself, against a copy that has the defect.
TMP="$(mktemp -d)"
fault="scripts/e2e-channel-fault.sh --no-build"
sed "s#^\( *\)run: bash $fault#\1continue-on-error: true\n&#" "$WF" >"$TMP/soft.yml"
expect "a soft lane is found" "$TMP/soft.yml" "continue-on-error: true"
sed "s#$fault#& || true#" "$WF" >"$TMP/fallback.yml"
expect "a lane with a fallback is found" "$TMP/fallback.yml" "|| true"
rm -rf "$TMP"

# Two ways a gating lane could turn red without the app being at fault.
# uses <name> <script> <regex>
uses() {
    if grep -qE -- "$3" "$ROOT/scripts/$2"; then echo "$1 ... PASS"
    else echo "$1 ... FAIL: not in scripts/$2"; FAILED=1; fi
}
uses "the noise player ends by itself" e2e-channel-fault.sh '^"\$NOISE" .*--seconds "\$SIM_SECONDS" &$'
uses "the permission lane opens the copy the grants are for" e2e-permission-health.sh \
    '^\[ "\$NO_BUILD" = false \] \|\| APP="\$HOME/Applications/MeetingTranscriber-Dev\.app"$'

exit "$FAILED"
