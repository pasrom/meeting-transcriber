#!/usr/bin/env bash
# `check && pass || fail` is safe throughout: pass only prints and returns 0.
# shellcheck disable=SC2015
# Unattended scenario against the RUNNING dev app: a microphone recording ends
# in a clean quit, then in a SIGKILL, and the app is started again each time.
# Asserts what the code and the docs promise for each end: the previous-exit
# notice, the crash signature on disk, the recovered recording entering the
# pipeline (with the offset a recording sidecar carries), and the age guard
# that keeps a recording that may still be written out of recovery. Every
# expectation names its source; none is taken from what a run showed.
#
# Made for a throwaway VM (scripts/vm/run-gui-e2e.sh --lane crash-recovery):
# it kills and relaunches the app, routes the output into BlackHole so the
# microphone hears the test fixture, and drives every job it causes to its end
# (speaker naming skipped), so later steps find the queue replaceable.
#
#   clean quit  the counter-test: a recording stopped by the menu's Quit is
#               finished and enqueued, the next launch reports nothing and
#               restores its job, and nothing is "recovered"; its job is then
#               driven to its end, which also writes the processed-recordings
#               ledger an established install has
#   crash       SIGKILL mid-recording: crash signature on disk, little audio
#               lost, the notice at relaunch, no recovery while the tracks are
#               younger than the age guard, recovery once they are older, the
#               job titled after the recording and processed to its end
#   sidecar     two staged recordings whose job was lost, seeded before the
#               relaunch: the one whose recording sidecar names its mix takes
#               that mic offset, the one whose sidecar names another mix runs
#               at zero
#
# Usage: bash scripts/e2e-crash-recovery-scenario.sh --app PATH [--bundle-id ID]
#            [--first-recording]
#   --app              the installed dev app, relaunched after each end
#   --first-recording  skip the clean-quit part, so the crash happens to the
#                      first recording of a fresh install, before any job ever
#                      finished (no processed-recordings ledger yet), and expect
#                      it recovered all the same; skips the sidecar and the
#                      age-guard checks
#
# Exit: 0 all checks passed, 1 a check failed, 2 usage, 3 the host lacks the
# Accessibility grant.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/bundle-ids.sh
source "$ROOT/scripts/lib/bundle-ids.sh"
BUNDLE_ID="$DEV_BUNDLE_ID"
APP_PATH="" FIRST=false
while [ $# -gt 0 ]; do
    case "$1" in
        --app) APP_PATH="$2"; shift ;;
        --bundle-id) BUNDLE_ID="$2"; shift ;;
        --first-recording) FIRST=true ;;
        -h | --help) sed -n '4,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown arg: $1" >&2; exit 2 ;;
    esac
    shift
done
[ -d "$APP_PATH" ] || { echo "--app PATH (the installed dev app) is required" >&2; exit 2; }

DATA="$HOME/Library/Application Support/MeetingTranscriber"
RECORDINGS="$DATA/recordings"
SNAPSHOT="$DATA/ipc/pipeline_queue.json"
LEDGER="$DATA/ipc/processed_recordings.json"
LIVENESS="$DATA/$BUNDLE_ID.running"
FIXTURE="$ROOT/app/MeetingTranscriber/Tests/Fixtures/two_speakers_de.wav"
NOTICE_TITLE="Meeting Transcriber was not running"
# shellcheck source=lib/gui-scenario.sh
source "$ROOT/scripts/lib/gui-scenario.sh"
SWITCH=/opt/homebrew/bin/SwitchAudioSource
WORK="$(mktemp -d)"
PLAYER_PID="" OUTPUT0=""

restore() {
    [ -z "$PLAYER_PID" ] || kill "$PLAYER_PID" 2>/dev/null || true
    [ -z "$OUTPUT0" ] || "$SWITCH" -t output -s "$OUTPUT0" >/dev/null 2>&1 || true
    if [ -n "$(app_pids)" ] && [ "$(jstate .isManualRecording 2>/dev/null)" = true ]; then
        rpc_json POST /v1/record '{"action":"stop"}' >/dev/null 2>&1 || true
    fi
    # The run's after-state needs an app that answers.
    [ -n "$(app_pids)" ] || launch_app >/dev/null 2>&1 || true
    rm -rf "$WORK"
}
trap restore EXIT
set +e

# The jobs of the saved queue as "title<TAB>state<TAB>micDelay<TAB>id".
snapshot_jobs() { jq -r '.[] | "\(.meetingTitle)\t\(.state)\t\(.micDelay)\t\(.id)"' "$SNAPSHOT" 2>/dev/null; }
snapshot_has() { snapshot_jobs | grep -q "^$1	"; }
job_field() { snapshot_jobs | awk -F'\t' -v t="$1" -v f="$2" '$1 == t { print $f; exit }'; }
# The staged files of one recording, for a failure message.
staged() { (cd "$RECORDINGS" && echo "$1"*); }
# The notification bodies posted with TITLE since this launch.
notice_bodies() { printf '[.notifications[] | select(.title == "%s") | .body]' "$1"; }

# Drives every job of the queue to its end: speaker naming is skipped
# (/action/skipNaming), the rest is the pipeline's own work.
pipeline_idle() {
    if state_matches '.pipeline.pendingNamingJobCount > 0'; then rpc POST /action/skipNaming >/dev/null; fi
    state_matches '.pipeline.isProcessing == false and .pipeline.activeJobCount == 0 and .pipeline.waitingJobCount == 0 and .pipeline.pendingNamingJobCount == 0'
}
# A wait of minutes: polled once a second, not at POLL_INTERVAL.
drain() { POLL_INTERVAL=1 poll "${1:-300}" "the pipeline to finish every job" pipeline_idle; }

# Starts a microphone recording and waits until its track holds SECS seconds:
# 16 kHz mono 16-bit (MicCaptureHandler converts to 16 kHz mono), so
# 32000 bytes a second after the 4 KB header AVAudioFile writes
# (DualSourceRecorder.emptyTrackBytes). Sets STEM and T_START.
record_for() {
    local secs="$1" mark="$WORK/mark.$RANDOM"
    touch "$mark"
    T_START="$(now)"
    rpc_json POST /v1/record '{"action":"start"}' >/dev/null
    await_state .isManualRecording true 15 || { fail "no recording started"; return 1; }
    poll 10 "the recording's _mic.wav" new_mic_track "$mark" || { fail "no _mic.wav appeared"; return 1; }
    STEM="$(basename "${MIC%_mic.wav}")"
    poll $((secs + 20)) "${secs}s of audio in ${STEM}_mic.wav" track_holds "$secs" \
        && pass "recording $STEM holds ${secs}s" || fail "the track did not grow to ${secs}s"
}
new_mic_track() { MIC="$(find "$RECORDINGS" -maxdepth 1 -name '*_mic.wav' -newer "$1" | head -1)"; [ -n "$MIC" ]; }
track_holds() { [ "$(stat -f %z "$MIC")" -ge $((4096 + 32000 * $1)) ]; }

# Seconds of PCM in a WAV whose header a crash may have left unfinalized: from
# the start of its data chunk to the end of the file, at the rate and frame
# size its fmt chunk names (the sizes in the header cannot be trusted).
pcm_seconds() {
    python3 -c '
import struct, sys
data = open(sys.argv[1], "rb").read()
pos, rate, frame = 12, None, None
while pos + 8 <= len(data):
    cid, size = data[pos:pos + 4], struct.unpack("<I", data[pos + 4:pos + 8])[0]
    if cid == b"fmt ":
        channels, rate = struct.unpack("<HI", data[pos + 10:pos + 16])
        frame = channels * struct.unpack("<H", data[pos + 22:pos + 24])[0] // 8
    if cid == b"data":
        print("%.2f" % ((len(data) - pos - 8) / (rate * frame)))
        sys.exit(0)
    pos += 8 + size + (size & 1)
sys.exit(1)
' "$1"
}

preflight
step "preconditions"
await_pred '.pipeline.activeJobCount == 0 and .pipeline.waitingJobCount == 0 and .pipeline.pendingNamingJobCount == 0' 10 \
    && pass "the pipeline is idle" || fail "the pipeline is busy before the scenario"
[ -f "$LIVENESS" ] && pass "liveness marker present while running (LivenessMarker.arm)" \
    || fail "no liveness marker at $LIVENESS"
if $FIRST; then
    [ ! -f "$LEDGER" ] && pass "no processed-recordings ledger yet: a fresh install" \
        || fail "--first-recording needs a clone where no job ever finished"
fi
OUTPUT0="$("$SWITCH" -t output -c)"
"$SWITCH" -t output -s "BlackHole 2ch" >/dev/null
( while :; do afplay "$FIXTURE"; done ) &
PLAYER_PID=$!

# ---- clean quit: the counter-test --------------------------------------------
#
# A quit stops a running recording and waits until it is enqueued
# (WatchingController+Quit.swift 37-52, WatchLoop.finishForQuit 247-252), so
# the stop builds the mix and removes the in-progress marker
# (DualSourceRecorder+BuildRecording.swift 351), and the snapshot is flushed
# before exit (AppState+Termination.swift 13-15). The liveness marker is removed
# by AppKit's termination path, so the next launch is PreviousExit.clean and
# posts nothing (permissions-lifecycle.md, unclean exit;
# MeetingTranscriberApp.reportPreviousExit). The queue build at the next watch
# start restores the job; a recording with a mix and no marker is no crash
# (DualSourceRecorder.crashedRecordingStems), so nothing is titled
# "Recovered Recording".

if ! $FIRST; then
    step "clean quit during a recording"
    record_for 5
    quit_app_from_menu && pass "quit from the menu" || fail "the app did not quit"
    [ -f "$RECORDINGS/${STEM}_mix.wav" ] && [ ! -f "$RECORDINGS/${STEM}_recording.marker" ] \
        && pass "the recording was finished: mix written, no in-progress marker" \
        || fail "staging: $(staged "$STEM")"
    [ ! -f "$LIVENESS" ] && pass "liveness marker removed by the quit" || fail "the liveness marker survived a clean quit"
    snapshot_has "Microphone Recording" && pass "the job was saved before exit" \
        || fail "no saved job: $(snapshot_jobs | tr '\n' ';')"
    CLEAN_STEM="$STEM"

    step "relaunch after the clean quit"
    launch_app && pass "relaunched" || fail "the app does not answer"
    # The permission check runs after launch, well after the notice would be
    # posted (in MeetingTranscriberApp.init): the barrier for "nothing posted".
    await_pred '.permissionHealth.microphone != "unknown"' 30
    state_matches "$(notice_bodies "$NOTICE_TITLE") | length == 0" \
        && pass "no '$NOTICE_TITLE' notice" || fail "a clean quit was reported as an unclean exit"
    mark="$(log_mark)"
    rpc_json POST /v1/watch '{"action":"start"}' >/dev/null
    await_log "Restored 1 jobs from snapshot" "$mark" 20 \
        && pass "the queue build restored the job" || fail "the job was not restored"
    log_lacks "orphaned recording" "$mark" && pass "nothing recovered" \
        || fail "something was recovered, or the log did not answer: $(log_lines "$mark" | grep -F orphaned)"
    snapshot_has "Recovered Recording ($CLEAN_STEM)" && fail "the quit recording was recovered as a crash" \
        || pass "no 'Recovered Recording ($CLEAN_STEM)' job"

    step "drive the restored job to its end"
    drain 300 && pass "the pipeline finished it" || fail "the restored job did not finish"
    # The orphan scan runs in a task started after the "Restored" line and logs
    # nothing when it finds nothing, so the check above may have run before it.
    # The pipeline's drain is long past it: ask again with the same mark.
    log_lacks "orphaned recording" "$mark" && pass "still nothing recovered once the queue drained" \
        || fail "something was recovered after the queue build, or the log did not answer: $(log_lines "$mark" | grep -F orphaned)"
    poll 10 "the processed-recordings ledger" test -f "$LEDGER" \
        && pass "the ledger exists, as on an established install" || fail "no ledger after a finished job"
    rpc_json POST /v1/watch '{"action":"stop"}' >/dev/null
    await_state .watchState null 10 || fail "watching did not stop"
fi

# ---- crash: SIGKILL mid-recording -----------------------------------------------
#
# A microphone recording writes its track and the in-progress marker
# `<stem>_recording.marker` (DualSourceRecorder.swift 466; RecordingFileSuffix
# inProgress: the only crash signal for a recording without an app tap). A kill
# skips the stop, so the marker survives and no mix exists; that pair is what
# crashedRecordingStems (DualSourceRecorder.swift 247-270) reads as a crash.
# The liveness marker survives too (permissions-lifecycle.md). The track is
# written as the buffers arrive; no loss window is documented, so the check is
# that the track covers the recording up to the kill within 2 s.

step "crash: SIGKILL mid-recording"
record_for 6
VICTIMS="$(app_pids | tr '\n' ' ')"
T_KILL="$(now)"
# An empty list would make app_gone pass at once and every check below run
# against an app that was never killed.
if [ -n "${VICTIMS// /}" ]; then
    # shellcheck disable=SC2086  # one pid per word
    kill -9 $VICTIMS
    poll 10 "the killed app to be gone" app_gone && pass "killed: $VICTIMS" || fail "the app survived SIGKILL"
else
    fail "no running app under $APP_PATH to kill"
fi
[ -f "$RECORDINGS/${STEM}_recording.marker" ] && [ -f "$RECORDINGS/${STEM}_mic.wav" ] \
    && [ ! -f "$RECORDINGS/${STEM}_mix.wav" ] \
    && pass "crash signature: track and in-progress marker, no mix" \
    || fail "staging: $(staged "$STEM")"
[ -f "$LIVENESS" ] && pass "the liveness marker survived the kill" || fail "no liveness marker after a kill"
GOT="$(pcm_seconds "$RECORDINGS/${STEM}_mic.wav")"
WALL="$(python3 -c 'import sys; print("%.2f" % (float(sys.argv[1]) - float(sys.argv[2])))' "$T_KILL" "$T_START")"
python3 -c 'import sys; g, w = map(float, sys.argv[1:]); sys.exit(0 if w - 2 <= g <= w + 0.5 else 1)' "$GOT" "$WALL" \
    && pass "the track holds ${GOT}s of the ${WALL}s from start request to kill" \
    || fail "the track holds ${GOT}s of ${WALL}s"
CRASH_STEM="$STEM"
kill "$PLAYER_PID" 2>/dev/null; PLAYER_PID=""

# ---- sidecar: seeded recordings whose job was lost ----------------------------------
#
# The orphan scan takes the offset from the recording sidecar beside a staged
# mix only when its files.mix names that mix (RecordingSidecar.recordedMicDelay,
# 194-202; PipelineQueue+OrphanRecovery.swift 87-93; pipeline.md, recording
# sidecar), else zero. Seeded as six-second cuts of the fixture so their jobs
# finish fast.

if ! $FIRST; then
    python3 -c '
import sys, wave
with wave.open(sys.argv[1], "rb") as r:
    p = r.getparams(); f = r.readframes(p.framerate * 6)
with wave.open(sys.argv[2], "wb") as w:
    w.setparams(p); w.writeframes(f)
' "$FIXTURE" "$WORK/cut.wav"
    for s in 19990101_000001 19990101_000002; do
        for t in app mic mix; do cp "$WORK/cut.wav" "$RECORDINGS/${s}_$t.wav"; done
    done
    sidecar() {
        printf '{"version":3,"title":"Seeded","appName":"Seed","startedAt":"1999-01-01T00:00:00Z",'
        printf '"stoppedAt":"1999-01-01T00:00:06Z","participants":[],"micDelaySeconds":0.37,'
        printf '"files":{"mix":"%s_mix.wav","app":"%s_app.wav","mic":"%s_mic.wav"},"trigger":"manual"}' "$1" "$2" "$2"
    }
    sidecar 19990101_000001 19990101_000001 >"$RECORDINGS/19990101_000001_recording.json"
    sidecar 19990101_000099 19990101_000002 >"$RECORDINGS/19990101_000002_recording.json"
fi

# ---- relaunch: the notice ---------------------------------------------------------
#
# LivenessMarker.arm finds the marker of a process that is gone:
# PreviousExit.unclean, logged as previous_run_ended_without_quit and posted as
# "Meeting Transcriber was not running", body "It stopped without quitting at
# about ..." (MeetingTranscriberApp.swift 541-557, PreviousExitNotice.swift
# 13, 39-40; permissions-lifecycle.md). Nothing is recovered before a queue
# build: recovery runs at the first watch start or enqueue
# (MeetingTranscriberApp.swift 144-148, WatchingController.swift 251,
# PipelineController+ProductionEnvironment.swift 26-46).

step "relaunch after the kill"
mark="$(log_mark)"
launch_app && pass "relaunched" || fail "the app does not answer"
await_pred "$(notice_bodies "$NOTICE_TITLE") | any(startswith(\"It stopped without quitting at about \"))" 10 \
    && pass "notice: $NOTICE_TITLE: $(jstate "$(notice_bodies "$NOTICE_TITLE") | last")" \
    || fail "no '$NOTICE_TITLE' notice"
log_has "previous_run_ended_without_quit" "$mark" && pass "logged: previous_run_ended_without_quit" \
    || fail "previous_run_ended_without_quit not logged"
[ -f "$RECORDINGS/${CRASH_STEM}_recording.marker" ] && [ ! -f "$RECORDINGS/${CRASH_STEM}_mix.wav" ] \
    && pass "nothing recovered before a queue build" || fail "the launch alone touched the crashed recording"

# ---- the age guard, then recovery ----------------------------------------------------
#
# Staging recovery skips a stem whose tracks were written within minAge (30 s)
# of the request, since a live recording looks the same
# (DualSourceRecorder.recoverCrashedRecordings 359-383, StagingRecoveryGate
# 27-39). Older, it repairs the track's header, re-mixes the stem into a mix
# with micDelay 0 (recoverCrashedRecording 301-351: the delay is unrecoverable
# after a crash, and a one-track recording has no sidecar), removes the marker
# and the orphan scan queues it as "Recovered Recording (<stem>)"
# (PipelineQueue+OrphanRecovery.swift 104-142). The barrier for the young pass
# is the seeded recordings: the scan that queues them runs after the staging
# recovery (ProductionEnvironment 44-45). A rebuild needs a replaceable queue
# (pipeline.md, unnamed meetings on launch), hence the drain before the second.

if ! $FIRST; then
    step "watch start while the crashed tracks are younger than 30 s"
    AGE=$(( $(date +%s) - $(stat -f %m "$RECORDINGS/${CRASH_STEM}_mic.wav") ))
    mark="$(log_mark)"
    rpc_json POST /v1/watch '{"action":"start"}' >/dev/null
    if [ "$AGE" -lt 25 ]; then
        await_log "Recovered 2 orphaned recording(s)" "$mark" 30 \
            && pass "the seeded recordings were queued (the scan ran)" || fail "the seeded recordings were not queued"
        [ -f "$RECORDINGS/${CRASH_STEM}_recording.marker" ] && [ ! -f "$RECORDINGS/${CRASH_STEM}_mix.wav" ] \
            && ! snapshot_has "Recovered Recording ($CRASH_STEM)" \
            && pass "the ${AGE}s-old crashed recording was left alone" \
            || fail "a recording younger than the age guard was recovered"
    else
        fail "the crashed track is already ${AGE}s old; the age-guard check needs it younger than 25 s"
    fi

    step "sidecar: the seeded recordings' offsets"
    D1="$(job_field "Recovered Recording (19990101_000001)" 3)"
    D2="$(job_field "Recovered Recording (19990101_000002)" 3)"
    [ "$D1" = 0.37 ] && pass "sidecar naming its mix: micDelay $D1" || fail "micDelay '$D1', expected 0.37"
    [ "$D2" = 0 ] && pass "sidecar naming another mix: micDelay $D2" || fail "micDelay '$D2', expected 0"

    step "drive the seeded jobs to their end"
    drain 300 && pass "the pipeline finished them" || fail "the seeded jobs did not finish"
    rpc_json POST /v1/watch '{"action":"stop"}' >/dev/null
    await_state .watchState null 10 || fail "watching did not stop"
fi

step "watch start once the crashed tracks are older than 30 s"
older_than_guard() { [ $(( $(date +%s) - $(stat -f %m "$RECORDINGS/${CRASH_STEM}_mic.wav") )) -gt 31 ]; }
poll 60 "the crashed track to pass the 30 s age guard" older_than_guard
mark="$(log_mark)"
rpc_json POST /v1/watch '{"action":"start"}' >/dev/null
await_log "Recovered crashed recording" "$mark" 30 \
    && pass "logged: Recovered crashed recording" || fail "the crashed recording was not re-mixed"
if await_log "Recovered 1 orphaned recording(s)" "$mark" 30; then
    pass "logged: Recovered 1 orphaned recording(s)"
else
    fail "the re-mixed recording was not queued; the log says: $(log_lines "$mark" | grep -E 'Recover|Migration|Skipping' | tr '\n' ';')"
fi
[ ! -f "$RECORDINGS/${CRASH_STEM}_recording.marker" ] && pass "in-progress marker removed" \
    || fail "the in-progress marker is still there"
poll 10 "the recovered job in the saved queue" snapshot_has "Recovered Recording ($CRASH_STEM)" \
    && pass "queued as 'Recovered Recording ($CRASH_STEM)'" || fail "no recovered job: $(snapshot_jobs | tr '\n' ';')"
D="$(job_field "Recovered Recording ($CRASH_STEM)" 3)"
[ "$D" = 0 ] && pass "micDelay 0 (no sidecar for a one-track recording)" || fail "micDelay '$D', expected 0"

# The menu lists every queued job by its title (MenuBarView), read here out of
# process through the Accessibility API.
step "the menu shows the recovered job"
gd menubar >/dev/null
gd menu | grep -qF "item=Recovered Recording ($CRASH_STEM)" \
    && pass "menu item 'Recovered Recording ($CRASH_STEM)'" || fail "not in the menu: $(gd menu | tr '\n' ';')"
gd cancel-menu >/dev/null

# The recovered job runs the whole pipeline: GET /v1/jobs/<id> reads it live or
# finished (docs/automation-api.md).
step "the recovered job reaches done"
JOB_ID="$(job_field "Recovered Recording ($CRASH_STEM)" 4)"
drain 300 || fail "the recovered job did not finish"
JOB_STATE="$(rpc GET "/v1/jobs/$JOB_ID" | jq -r .state)"
[ "$JOB_STATE" = "done" ] && pass "job $JOB_ID done" || fail "job $JOB_ID state '$JOB_STATE'"
rpc_json POST /v1/watch '{"action":"stop"}' >/dev/null

summary
