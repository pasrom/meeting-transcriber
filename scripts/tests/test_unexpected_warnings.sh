#!/bin/bash
# Regression test for unexpected_warnings and assert_no_unexpected_warnings in
# scripts/lib/e2e-helpers.sh: which warnings of a finished job fail a lane.
#
# No EXIT trap: without one an abort of this file exits non-zero, so it needs
# no completion sentinel.
# shellcheck disable=SC2016  # the patterns hold $ literally
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/e2e-helpers.sh
source "$ROOT/scripts/lib/e2e-helpers.sh"
FAILED=0

# job <warning...>: a finished job with these warnings.
job() { jq -cn '{state: "done", warnings: $ARGS.positional}' --args "$@"; }

expect() {
    if [ "$3" = "$2" ]; then echo "$1 ... PASS"; else echo "$1 ... FAIL: expected '$2', got '$3'"; FAILED=1; fi
}

protocol="$E2E_WARNING_NO_PROTOCOL" mic="$E2E_WARNING_SILENT_MIC"
expect "a job without warnings is clean" "" "$(unexpected_warnings "$(job)")"
expect "allowed warnings are not reported" "" "$(unexpected_warnings "$(job "$mic" "$protocol")" "$protocol" "$mic")"
expect "the microphone warning is reported where it is not allowed" "$mic" \
    "$(unexpected_warnings "$(job "$mic" "$protocol")" "$protocol")"
expect "another warning is reported next to allowed ones" "App track diarization failed" \
    "$(unexpected_warnings "$(job "$mic" "App track diarization failed" "$protocol")" "$protocol" "$mic")"
expect "an allowed text does not cover a longer one" "$protocol, twice" "$(unexpected_warnings "$(job "$protocol, twice")" "$protocol")"
expect "with nothing allowed every warning is reported" "$protocol" "$(unexpected_warnings "$(job "$protocol")")"
expect "a job without the field is not clean" "the job carries no list of warnings" "$(unexpected_warnings '{"state":"done"}' "$protocol")"
expect "no job is not clean" "the job carries no list of warnings" "$(unexpected_warnings null)"
expect "an unreadable answer is not clean" "the job could not be read" "$(unexpected_warnings 'not json')"
expect "an empty answer is not clean" "the job could not be read" "$(unexpected_warnings "")"

log() { :; }
fail() { echo "$*"; exit 1; }
if out="$(assert_no_unexpected_warnings lane "$(job "$mic")" "$protocol")"; then st=0; else st=1; fi
expect "the lane fails on an unexpected warning" 1 "$st"
case "$out" in *"$mic"*) echo "and names it ... PASS" ;; *) echo "and names it ... FAIL: $out"; FAILED=1 ;; esac
if (assert_no_unexpected_warnings lane "$(job "$protocol")" "$protocol"); then st=0; else st=1; fi
expect "the lane goes on without one" 0 "$st"

# The texts are the app's. Reworded there, they would fail every lane at once,
# an hour after the change instead of here.
for text in "$protocol" "$mic" "$E2E_WARNING_TRANSCRIPT_KEPT"; do
    if grep -rqF -- "\"$text\"" "$ROOT/app/MeetingTranscriber/Sources/Pipeline"; then echo "the app still says '$text' ... PASS"
    else echo "the app still says '$text' ... FAIL: not in the sources; update scripts/lib/e2e-helpers.sh"; FAILED=1; fi
done

# Every lane that finishes an ordinary job asks. The lanes left out assert
# warnings of their own (echo, protocol, mic-stall) or end before the job does.
for lane in run_one_meeting run_one_reimport run_flac_meeting run_upload run_crash_recovery run_naming_confirm run_naming_switch \
    _ug_assert_restored_job _ug_relaunch_and_assert; do
    # Read first, then searched: `awk | grep -q` under pipefail fails now and
    # then on a match, when grep leaves before awk has written everything.
    body="$(awk -v f="$lane() {" '$0 == f { on = 1 } on && /^}/ { exit } on' "$ROOT/scripts/e2e-app.sh")"
    if grep -q '^    assert_no_unexpected_warnings ' <<<"$body"; then echo "$lane asks ... PASS"
    else echo "$lane asks ... FAIL: it does not call assert_no_unexpected_warnings"; FAILED=1; fi
done
# The kept transcript is one job's; the two imports of that lane allow nothing.
expect "one job may keep its transcript" 1 "$(grep -c '^    assert_no_.*"$E2E_WARNING_TRANSCRIPT_KEPT"$' "$ROOT/scripts/e2e-app.sh")"
expect "both imports of the upgrade lane allow nothing" 2 "$(grep -c '^    assert_no_unexpected_warnings "$label" "$_UG_STATUS"$' "$ROOT/scripts/e2e-app.sh")"
exit "$FAILED"
