#!/usr/bin/env bash
# Shared by the unattended scenarios that drive the RUNNING dev app
# (scripts/e2e-gui-scenario.sh, scripts/e2e-permission-scenario.sh): the
# out-of-process driver, the debug RPC client, the step report and the polls
# every step waits through.
#
# Source this, don't execute it. Expects ROOT (the checkout) to be set; gd
# reads BUNDLE_ID at call time.

TOKEN_FILE="$HOME/Library/Application Support/MeetingTranscriber/.rpc-token"
BASE="http://127.0.0.1:9876"
CACHE="${TMPDIR:-/tmp}/meetingtranscriber-gui-drive"
# Keyed on the source, so another checkout's build is never picked up.
G="$CACHE/gui-drive-$(shasum -a 256 "$ROOT/scripts/gui-drive.swift" | cut -c1-16)"

# Compiled once per source change: `swift script.swift` pays a few seconds of
# startup per call, and a scenario makes dozens of calls. No -O: the driver
# waits on AX round trips, and in a fresh VM the compile itself is the cost.
mkdir -p "$CACHE"
if [ ! -x "$G" ]; then
    swiftc -o "$G.$$" "$ROOT/scripts/gui-drive.swift" && mv -f "$G.$$" "$G"
fi
gd() { "$G" "$@" --bundle-id "$BUNDLE_ID"; }

FAILS=0
# Whole seconds since the scenario started, per step: the guest's /bin/bash is
# 3.2, without a sub-second clock.
step() { printf '\n== %s [+%ss]\n' "$*" "$SECONDS"; }
pass() { printf 'PASS %s\n' "$*"; }
fail() { printf 'FAIL %s\n' "$*"; FAILS=$((FAILS + 1)); }

# The token is re-read per call: the app writes a new one at every server start.
rpc() {
    local method="$1" path="$2"
    curl -s -m 10 -X "$method" -H "Authorization: Bearer $(cat "$TOKEN_FILE" 2>/dev/null)" "$BASE$path"
}
# rpc_json METHOD PATH BODY: the same with a JSON body (the /v1 control routes).
rpc_json() {
    curl -s -m 30 -X "$1" -H "Authorization: Bearer $(cat "$TOKEN_FILE" 2>/dev/null)" \
        -H "Content-Type: application/json" -d "$3" "$BASE$2"
}
# rpc_json_status METHOD PATH BODY OUT: the same, the response body into OUT
# and the HTTP status printed, for a check on a refusal's code.
rpc_json_status() {
    curl -s -m 30 -o "$4" -w '%{http_code}' -X "$1" -H "Authorization: Bearer $(cat "$TOKEN_FILE" 2>/dev/null)" \
        -H "Content-Type: application/json" -d "$3" "$BASE$2"
}
state() { rpc GET /state; }
jstate() { state | jq -r "$1"; }

# Every wait on the app's state is a poll with a timeout, never a fixed sleep:
# poll TIMEOUT WHAT CMD... runs CMD every POLL_INTERVAL seconds until it
# succeeds; on timeout it prints what it waited for and returns 1. `sleep` here
# is only the poll period, which bounds how late a met condition is seen.
POLL_INTERVAL=0.1
poll() {
    local timeout="$1" what="$2"; shift 2
    local deadline=$((SECONDS + timeout))
    while :; do
        "$@" && return 0
        [ $SECONDS -lt $deadline ] || break
        sleep "$POLL_INTERVAL"
    done
    echo "  timed out after ${timeout}s waiting for $what"
    return 1
}

# Fails when /state does not answer, so an expected empty value is never
# read from a silent app.
state_is() {
    local s got
    s="$(state)" && [ -n "$s" ] || return 1
    got="$(jq -r "$1" <<<"$s" 2>/dev/null)" || return 1
    [ "$got" = "$2" ]
}
state_matches() { state | jq -e "$1" >/dev/null 2>&1; }

# Polls a jq expression on /state until it prints the expected value.
await_state() {
    local expr="$1" want="$2" timeout="${3:-10}"
    poll "$timeout" "/state $expr = '$want'" state_is "$expr" "$want" \
        || { echo "  /state $expr is '$(jstate "$expr" 2>/dev/null)'"; return 1; }
}

# Polls until the jq predicate holds on /state (jq -e: true and not null).
await_pred() {
    local pred="$1" timeout="${2:-10}"
    poll "$timeout" "/state to satisfy: $pred" state_matches "$pred"
}

rpc_healthy() { [ "$(rpc GET /healthz)" = "ok" ]; }

ax_value() { gd value "$@" | sed -n 's/^value=//p'; }

# Exits 3 unless this process may use Accessibility, 1 unless the app answers
# and shows its menu bar extra.
preflight() {
    step "preflight"
    if ! "$G" trusted >/dev/null; then
        echo "HOST: this process is not trusted for Accessibility; grant the responsible app"
        echo "      (Privacy & Security > Device Control and Data Access on macOS 27)."
        exit 3
    fi
    poll 10 "RPC /healthz on $BASE" rpc_healthy || exit 1
    gd windows | grep '^statusItem=true' >/dev/null || { echo "no menu bar extra found for $BUNDLE_ID"; exit 1; }
    pass "Accessibility trusted, RPC healthy, status item present"
}

# Prints the result and exits 1 if any step failed.
summary() {
    step "summary"
    if [ "$FAILS" -eq 0 ]; then echo "ALL PASSED"; else echo "$FAILS FAILED"; exit 1; fi
}
