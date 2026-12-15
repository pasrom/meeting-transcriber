# shellcheck shell=bash
# The verdict on the app's count of microphone give-ups, shared by the lanes
# that judge a recording by it: the Bluetooth headset lane
# (scripts/e2e-bt-headset.sh) and the device-change scenario
# (scripts/e2e-device-change-scenario.sh). Its own file because those two
# source different helper libraries (e2e-helpers.sh and gui-scenario.sh),
# which define functions of the same names and cannot be sourced together.
# Needs only jq.

# mic_give_up_verdict <state body>: judge a /state answer by
# `channelHealth.micGiveUpCount`: how often the app's microphone capture gave
# up for good in the recording last watched (its semantics:
# docs/architecture/recording.md, capture-restart paragraph). Read during a
# recording it is the count so far; read after the stop it also covers the
# last stretch before it. Prints one line and returns 0 when the count is 0,
# 1 when it is more, 3 when there is no whole count to read: an app without
# the key, a recording whose health poll never ran, a body that is no state.
# Never read as clean.
#
# Read from /state rather than from the app's own log (GET /log), which a
# user that is not an admin cannot read on macOS: the route answers 503 there.
mic_give_up_verdict() {
    local count
    # As JSON, so only a whole count is all digits: the case below decides.
    count="$(jq -r '.channelHealth.micGiveUpCount | tojson' <<<"$1" 2>/dev/null)" || count=""
    case "$count" in
        0) ;;
        '' | *[!0-9]*) echo "/state carries no count of microphone give-ups (channelHealth.micGiveUpCount: ${count:-unreadable}), so whether the microphone gave up was not checked"; return 3 ;;
        *) echo "the app says the microphone gave up $count time(s) in the recording"; return 1 ;;
    esac
}
