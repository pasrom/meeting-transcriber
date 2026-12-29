#!/bin/bash
# Regression test: the first-start scenario reads the Mac's first language.
# `defaults read` prints a list that begins with a line holding only "(", which
# the scenario once took for the language, so its note came up in every run.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SCENARIO="$ROOT/scripts/e2e-first-start-scenario.sh"
PASSED=0
FAILED=0

LINE="$(grep '^MAC=' "$SCENARIO")" || { echo "no MAC= line in $SCENARIO"; exit 1; }

# check WANT LANGUAGE...: the line, with `defaults` printing that list.
check() {
    local want="$1" MAC="" LIST; shift
    LIST="$(printf '(\n'; printf '    %s\n' "$@"; printf ')\n')"
    # shellcheck disable=SC2329  # called by the line under test
    defaults() { printf '%s\n' "$LIST"; }
    eval "$LINE"
    unset -f defaults
    if [ "$MAC" = "$want" ]; then echo "$* -> $want ... PASS"; PASSED=$((PASSED + 1))
    else echo "$* ... FAIL: '$MAC', expected '$want'"; FAILED=1; fi
}

check en 'en,' 'fr,' 'de'
check en '"en-US",' '"de-AT"'
check fil '"fil-PH",' '"en-US"'
check uk 'uk'

echo
if [ "$FAILED" -eq 0 ]; then echo "$PASSED checks passed"; else echo "Some checks FAILED."; fi
exit "$FAILED"
