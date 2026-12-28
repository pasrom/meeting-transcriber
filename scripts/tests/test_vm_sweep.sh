#!/bin/bash
# Regression test: the cleanup of a CI job in scripts/vm/lib.sh deletes what
# runs left behind, but nothing of a run started by hand that is still going:
# its VM may be in use, or its staging folder may wait for CI to finish. Uses a
# made-up `tart` that answers from a list and records what it was asked to do,
# and a sleeping script under the name of the real one as the run by hand.
#
# No EXIT trap: without one an abort of this file exits non-zero, so it needs
# no completion sentinel.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PASSED=0
FAILED=0
ok()  { echo "$1 ... PASS"; PASSED=$(( PASSED + 1 )); }
bad() { echo "$1 ... FAIL: $2"; FAILED=1; }

TMP="$(mktemp -d)"
cat >"$TMP/tart" <<'EOF'
#!/bin/bash
if [ "$1" = list ]; then
    printf '%s\n' mt-e2e-golden $NAMES | python3 -c 'import json,sys; print(json.dumps([{"Name": n} for n in sys.stdin.read().split()]))'
else
    echo "$*" >>"$CALLS"
fi
EOF
# `read` instead of `sleep`: no child is left when the script is ended.
printf '#!/bin/bash\nread -r _\n' >"$TMP/run-gui-e2e.sh"
chmod +x "$TMP/tart"
mkfifo "$TMP/hold"

# in_lib GITHUB_ACTIONS_VALUE COMMAND: runs it with the library loaded.
in_lib() {
    GITHUB_ACTIONS="$1" MT_VM_ROOT="$TMP/root" TART="$TMP/tart" \
        bash -c 'set -euo pipefail; source "$0"; eval "$1"' "$ROOT/scripts/vm/lib.sh" "$2"
}

bash "$TMP/run-gui-e2e.sh" <>"$TMP/hold" &
GOING=$!
bash -c 'exit 0' &
ENDED=$!
wait "$ENDED"

# shellcheck disable=SC2016  # expanded by in_lib's shell
{
    CI_RUN="$(in_lib true 'echo "$RUN_PREFIX"')20260101-000000-$GOING"
    HAND_GOING="$(in_lib "" 'echo "$RUN_PREFIX"')20260101-000000-$GOING"
    HAND_ENDED="$(in_lib "" 'echo "$RUN_PREFIX"')20260101-000000-$ENDED"
}
export NAMES="$CI_RUN $HAND_GOING $HAND_ENDED" CALLS="$TMP/calls"
: >"$CALLS"
for name in $NAMES; do mkdir -p "$TMP/root/runs/$name.abcd"; done

in_lib true sweep_run_clones >/dev/null

# swept / spared NAME RUN: what the sweep did to the clone and the folder.
swept() {
    if ! grep -q "^delete $2\$" "$CALLS"; then bad "$1" "$2 was not deleted"
    elif [ -e "$TMP/root/runs/$2.abcd" ]; then bad "$1" "the staging folder of $2 is still there"
    else ok "$1"; fi
}

spared() {
    if grep -q -- "$2" "$CALLS"; then bad "$1" "touched: $(grep -- "$2" "$CALLS" | tr '\n' ';')"
    elif [ -n "${3:-}" ] && [ ! -e "$3" ]; then bad "$1" "$3 is gone"
    else ok "$1"; fi
}

swept "a run of CI is swept, even with a live process of its number" "$CI_RUN"
spared "a run by hand that is still going is left alone" "$HAND_GOING" "$TMP/root/runs/$HAND_GOING.abcd"
swept "what a killed run by hand left behind is swept" "$HAND_ENDED"
spared "the golden image is left alone" mt-e2e-golden

echo >"$TMP/hold"
wait "$GOING"
rm -rf "$TMP"
echo "$PASSED passed"
exit "$FAILED"
