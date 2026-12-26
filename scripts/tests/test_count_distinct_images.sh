#!/bin/bash
# Regression test: count_distinct_images.py tells a moving menu bar icon from
# one that stands still. The menu-icon VM lane rests on that count, in both
# directions, and runs by hand only.
#
# The pictures are the icon's own reference images, plus a few made in memory,
# so the test needs no screen and writes nothing.
#
# `A && ok || bad` is the assertion idiom of these tests; `ok` cannot fail.
# shellcheck disable=SC2015
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
COUNTER="$ROOT/scripts/lib/count_distinct_images.py"
FRAME="$ROOT/app/MeetingTranscriber/Tests/__Snapshots__/MenuBarIconSnapshotTests/testRecordingAnimationFrames.frame"

# Set at the very end; see test_kill_and_verify_gone.sh for why an abort would
# otherwise read as a pass.
COMPLETED=0
finish() {
    local rc=$?
    if [ "$COMPLETED" -ne 1 ]; then
        echo "FAIL: the test aborted before reaching its end" >&2
        exit 1
    fi
    exit "$rc"
}
trap finish EXIT
PASSED=0
ok()  { echo "$1 ... PASS"; PASSED=$(( PASSED + 1 )); }
bad() { echo "$1 ... FAIL: $2"; exit 1; }

# expect <case> <count> <frame number>...
expect() {
    local name="$1" want="$2" out number paths=(); shift 2
    for number in "$@"; do paths+=("$FRAME$number.png"); done
    out="$(python3 "$COUNTER" "${paths[@]}")" || bad "$name" "exit $?"
    [ "$out" = "distinct=$want images=$#" ] && ok "$name" || bad "$name" "$out, expected $want"
}

expect one_icon_counts_once 1 0 0 0
expect every_frame_of_the_animation_counts 6 0 1 2 3 4 5
expect a_frame_seen_again_does_not_count_again 3 0 1 2 1 0

# A white bar on grey, in the pixels the counter compares.
python3 -B - "$ROOT/scripts/lib" <<'PY' || bad what_counts_as_the_same_picture "see above"
import sys
sys.path.insert(0, sys.argv[1])
from count_distinct_images import count


def icon(bar=6, grey=60, width=24):
    return width, 24, b"".join(
        bytes([255 if 4 <= x < 8 and y < bar else grey] * 3) for y in range(24) for x in range(width))


for what, want, pictures in (
    ("a slightly brighter background", 1, [icon(), icon(grey=75)]),
    ("four changed pixels", 1, [icon(), icon(bar=7)]),
    ("eight changed pixels", 2, [icon(), icon(bar=8)]),
    ("another size", 2, [icon(), icon(width=30)]),
):
    got = count(pictures)
    if got != want:
        sys.exit(f"{what}: {got}, expected {want}")
PY
ok what_counts_as_the_same_picture

STATUS=0
OUT="$(python3 "$COUNTER" "${FRAME}0.png" "${FRAME}missing.png" 2>&1)" || STATUS=$?
[ "$STATUS" -eq 2 ] && ! grep -q distinct= <<<"$OUT" && ok a_missing_screenshot_is_an_error \
    || bad a_missing_screenshot_is_an_error "status $STATUS: $OUT"

COMPLETED=1
echo "$PASSED passed"
