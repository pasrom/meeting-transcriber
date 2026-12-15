#!/bin/bash
# Regression test for scripts/lib/mic-give-up.sh: the verdict on the app's
# count of microphone give-ups in /state (channelHealth.micGiveUpCount), which
# the Bluetooth headset lane and the device-change scenario judge a recording
# by instead of the app's own log.
#
# What it must get right is the side a lane cannot see: a count that is
# missing or no whole number (an app without the key, a recording stopped
# before its first health poll, no state at all) is never read as clean.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/mic-give-up.sh
source "$ROOT/scripts/lib/mic-give-up.sh"

# Set at the very end; see test_kill_and_verify_gone.sh for why a `set -u`
# abort would otherwise read as a pass.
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

# give_up <name> <want status> <want text> <state body>
give_up() {
    local got rc=0
    got="$(mic_give_up_verdict "$4")" || rc=$?
    [ "$rc" = "$2" ] && [[ "$got" == *"$3"* ]] && ok "$1" || bad "$1" "status $rc, '$got'"
}
health() { jq -cn --argjson h "$1" '{watchState: "idle", channelHealth: $h}'; }

give_up no_give_up_passes 0 "" "$(health '{"micGiveUpCount": 0, "micFault": null}')"
give_up a_give_up_fails 1 "gave up 1 time(s)" "$(health '{"micGiveUpCount": 1}')"
give_up two_give_ups_fail 1 "gave up 2 time(s)" "$(health '{"micGiveUpCount": 2}')"
# Never read as clean: an app without the key, a recording its health poll
# never looked at (the key absent), a value that is no count, no state at all.
give_up missing_count_is_not_read_as_clean 3 "no count of microphone give-ups" "$(health '{"micFault": null}')"
give_up null_count_is_not_read_as_clean 3 "micGiveUpCount: null" "$(health '{"micGiveUpCount": null}')"
give_up string_count_is_not_read_as_clean 3 "micGiveUpCount: \"0\"" "$(health '{"micGiveUpCount": "0"}')"
give_up fractional_count_is_not_read_as_clean 3 "micGiveUpCount: 0.5" "$(health '{"micGiveUpCount": 0.5}')"
give_up negative_count_is_not_read_as_clean 3 "micGiveUpCount: -1" "$(health '{"micGiveUpCount": -1}')"
give_up no_channel_health_is_not_read_as_clean 3 "no count" '{"watchState": "idle"}'
give_up empty_state_is_not_read_as_clean 3 "no count" ""
give_up unparsable_state_is_not_read_as_clean 3 "no count" "<html>"
give_up array_state_is_not_read_as_clean 3 "no count" "[]"

COMPLETED=1
echo "All $PASSED tests passed."
