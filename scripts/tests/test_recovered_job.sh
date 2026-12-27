#!/bin/bash
# Regression test for the helpers that tell which job the app made for a
# recovered recording (scripts/lib/recovered-job.sh).
#
# Negative-capable: another recording's recovery, another event of the same
# job, a missing log and a line cut off by a kill must not count.
#
# No EXIT trap here on purpose: without one, an abort of this file exits 1.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# shellcheck source=../lib/recovered-job.sh
source "$ROOT/scripts/lib/recovered-job.sh"
PASSED=0

ok()  { echo "$1 ... PASS"; PASSED=$(( PASSED + 1 )); }
bad() { echo "$1 ... FAIL: $2"; exit 1; }

LOG="$(mktemp)"
{
    echo '{"event":"enqueued","job_id":"JOB-LIVE","from":"-","to":"waiting"}'
    echo '{"event":"recovered","job_id":"JOB-OLD","recording":"20260311_100000","from":"-","to":"waiting"}'
    echo '{"event":"recovered","job_id":"JOB-OTHER","recording":"20260311_110000","from":"-","to":"waiting"}'
    echo '{"event":"recovered","job_id":"JOB-NEW","recording":"20260311_100000","from":"-","to":"waiting"}'
    echo '{"event":"recovered","job_id":"JOB-NAMELESS","from":"-","to":"waiting"}'
    printf '{"event":"recovered","job_id":"JOB-CUT","recor'
} >"$LOG"

got="$(recovered_job_id "$LOG" 20260311_100000)" || true
[ "$got" = JOB-NEW ] && ok latest_recovery_of_the_recording || bad latest_recovery_of_the_recording "got '$got'"
if recovered_job_id "$LOG" 20260311_120000 >/dev/null; then
    bad unknown_recording_has_no_job "found one"
else
    ok unknown_recording_has_no_job
fi
if recovered_job_id "$LOG.missing" 20260311_100000 >/dev/null; then
    bad missing_log_has_no_job "found one"
else
    ok missing_log_has_no_job
fi

for id in JOB-OLD JOB-OTHER JOB-NAMELESS; do
    is_recovered_job "$LOG" "$id" && ok "recovered_$id" || bad "recovered_$id" "not recognised"
done
for id in JOB-LIVE JOB-CUT JOB ""; do
    if is_recovered_job "$LOG" "$id"; then bad "not_recovered_$id" "taken for a recovered job"; else ok "not_recovered_$id"; fi
done
status=0; is_recovered_job "$LOG.missing" JOB-LIVE || status=$?
[ "$status" -eq 2 ] && ok missing_log_is_no_answer || bad missing_log_is_no_answer "status $status"

# --- the menu row of a recovered job ---------------------------------------

IDLE="$(printf 'item=Idle disabled\nitem=Record Microphone Recording\nitem=Quit')"
SEEDED="$(printf 'item=Idle disabled\nitem=Seeded disabled\nitem=Done disabled\nitem=Quit')"
ONE="$(printf 'item=Idle disabled\nitem=Microphone Recording disabled\nitem=Waiting disabled\nitem=Quit')"
TWO="$(printf 'item=Microphone Recording disabled\nitem=Done disabled\nitem=Microphone Recording disabled\nitem=Quit')"
gained() { menu_gained_job "Microphone Recording" "$1" "$2"; }
lacks()  { if gained "$2" "$3"; then bad "$1" "passed"; else ok "$1"; fi; }
gained "$IDLE" "$ONE" && ok menu_shows_the_recovered_job || bad menu_shows_the_recovered_job "not seen"
gained "$SEEDED" "$ONE" && ok menu_other_jobs_do_not_matter || bad menu_other_jobs_do_not_matter "not seen"
gained "$ONE" "$TWO" && ok menu_shows_it_beside_an_earlier_job || bad menu_shows_it_beside_an_earlier_job "not seen"
lacks menu_without_the_recovered_job "$IDLE" "$IDLE"
# The job that finished cleanly before it carries the same title.
lacks menu_with_only_the_earlier_job "$ONE" "$ONE"
lacks menu_listing_it_twice "$IDLE" "$TWO"
lacks menu_that_could_not_be_read_before "" "$ONE"

# --- the lanes that ask ----------------------------------------------------
#
# Their own functions, cut out of e2e-app.sh and run against a finished job:
# a missing event log has to end the lane, not pass as "not recovered".

LANE="$ROOT/scripts/e2e-app.sh"
lane_function() { sed -n "/^$1() {/,/^}/p" "$LANE"; }
RECORDS="$(mktemp -d)"
echo '[{"jobID":"JOB-LIVE","meetingTitle":"T","state":"done"}]' >"$RECORDS/terminal_jobs.json"

# Each prints what the lane said on failure, "pass" when it was satisfied.
records_verdict() (
    _UG_IPC_DIR="$RECORDS"; _APP_EVENT_LOG="$1"
    _ug_fail() { echo "failed: $1"; exit 0; }
    eval "$(lane_function _ug_assert_records)"
    _ug_assert_records test 1 && echo pass
)
# shellcheck disable=SC2034,SC2209  # read by the function cut out of the lane
tick_verdict() (
    _APP_EVENT_LOG="$1"; PRE_LAST_JOB_ID=""; label=test; ignore_recovered="$3"
    last_state=""; last_id=""; noted_recovered=""
    STATE_BODY="{\"lastJob\":{\"jobID\":\"$2\",\"state\":\"done\"},\"pipeline\":{\"activeJobCount\":0,\"isProcessing\":false,\"pendingNamingJobCount\":0}}"
    badge_note() { :; }
    log() { :; }
    fail() { echo "failed: $1"; exit 0; }
    eval "$(lane_function _lastjob_tick)"
    if _lastjob_tick; then echo pass; else echo waiting; fi
)
expect() {
    case "$3" in "$2"*) ok "$1" ;; *) bad "$1" "expected '$2', got '$3'" ;; esac
}
expect records_pass_without_a_recovery pass "$(records_verdict "$LOG")"
expect records_fail_without_a_log "failed: test: no event log" "$(records_verdict "$LOG.missing")"
expect tick_takes_the_lanes_own_job pass "$(tick_verdict "$LOG" JOB-LIVE ignore-recovered)"
expect tick_waits_past_a_recovered_job waiting "$(tick_verdict "$LOG" JOB-OLD ignore-recovered)"
expect tick_fails_without_a_log "failed: test: no event log" "$(tick_verdict "$LOG.missing" JOB-LIVE ignore-recovered)"
expect tick_needs_no_log_when_any_job_will_do pass "$(tick_verdict "$LOG.missing" JOB-LIVE "")"
echo '[{"jobID":"JOB-OLD","meetingTitle":"T","state":"done"}]' >"$RECORDS/terminal_jobs.json"
expect records_fail_on_a_recovered_job "failed: test: the seeded recording was picked up" "$(records_verdict "$LOG")"

unlink "$RECORDS/terminal_jobs.json"
rmdir "$RECORDS"
unlink "$LOG"
echo "$PASSED checks passed"
