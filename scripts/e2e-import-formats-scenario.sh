#!/usr/bin/env bash
# `check && pass || fail` is safe throughout: pass only prints and returns 0.
# shellcheck disable=SC2015
# Unattended scenario against the RUNNING dev app: audio and video files of
# several formats, each imported the way a person does it (the menu's
# "Process Audio/Video Files..." and the open panel), each driven to its end.
# Asserts that every file the guest can produce in a format the picker offers
# reaches done with a transcript, which decoder tier read it, and that a file
# no tier can read ends in the error state instead of hanging.
#
# Made for a throwaway VM (scripts/vm/run-gui-e2e.sh --lane import-formats):
# it leaves the imported jobs and their transcripts behind. The fixtures are
# made in the guest from a cut of the test fixture with what a stock macOS
# has: afconvert for the audio containers and codecs, AVFoundation for the
# video (scripts/make-video-fixture.swift). MP3 is not among them: no encoder
# for it ships with macOS, and the guest has no ffmpeg.
#
# Decoder tiers (docs/architecture/pipeline.md, audio loading;
# AudioMixer.loadAudioAsFloat32): AVAudioFile, then AVAsset, then ffmpeg.
# The import's 16 kHz conversion (AudioMixer.resampleFile, stage 1) reads a
# file through that chain unless it is already mono 16 kHz PCM WAV, which it
# copies. A step down the chain logs "AVAudioFile failed for ..., trying
# AVAsset fallback" and "AVAsset failed for ..., trying ffmpeg fallback", read
# here through GET /log, so the tier that read a file is checked, not assumed.
#
# Usage: bash scripts/e2e-import-formats-scenario.sh [--bundle-id ID]
#            [--seconds N]
#   --seconds  length of the fixture cut (default 8): short, so each job
#              finishes in seconds with the baked models
#
# Exit: 0 all checks passed, 1 a check failed, 2 usage, 3 the host lacks the
# Accessibility grant.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/bundle-ids.sh
source "$ROOT/scripts/lib/bundle-ids.sh"
BUNDLE_ID="$DEV_BUNDLE_ID"
SECS=8
while [ $# -gt 0 ]; do
    case "$1" in
        --bundle-id) BUNDLE_ID="$2"; shift ;;
        --seconds) SECS="$2"; shift ;;
        -h | --help) sed -n '4,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown arg: $1" >&2; exit 2 ;;
    esac
    shift
done

DATA="$HOME/Library/Application Support/MeetingTranscriber"
SNAPSHOT="$DATA/ipc/pipeline_queue.json"
FIXTURE="$ROOT/app/MeetingTranscriber/Tests/Fixtures/two_speakers_de.wav"
# shellcheck source=lib/gui-scenario.sh
source "$ROOT/scripts/lib/gui-scenario.sh"
WORK="$(mktemp -d)"
trap 'gd answer --button Cancel --window open-panel >/dev/null 2>&1 || true; rm -rf "$WORK"' EXIT
set +e

# The jobs of the saved queue as "title<TAB>state<TAB>id".
snapshot_jobs() { jq -r '.[] | "\(.meetingTitle)\t\(.state)\t\(.id)"' "$SNAPSHOT" 2>/dev/null; }
# The id of the job titled $1 that no earlier step has taken (SEEN).
SEEN=" "
job_id() { snapshot_jobs | awk -F'\t' -v t="$1" -v seen="$SEEN" '$1 == t && index(seen, " " $3 " ") == 0 { print $3; exit }'; }
has_job() { [ -n "$(job_id "$1")" ]; }
words() { wc -w <"$1" | tr -d ' '; }
job() { rpc GET "/v1/jobs/$1"; }

# Speaker naming is skipped as it comes up (/action/skipNaming); the job's
# own state on GET /v1/jobs/<id> is the end condition (done or error).
JOB_STATE=""
job_terminal() {
    if state_matches '.pipeline.pendingNamingJobCount > 0'; then rpc POST /action/skipNaming >/dev/null; fi
    JOB_STATE="$(job "$1" | jq -r '.state // empty' 2>/dev/null)"
    [ "$JOB_STATE" = "done" ] || [ "$JOB_STATE" = error ]
}

# Imports PATH through the menu and the open panel: Go to Folder (the one
# step that needs HID key events and the app frontmost, see
# scripts/e2e-gui-scenario.sh) to the file, then Open.
import_via_panel() {
    local path="$1"
    gd pick --title 'Process Audio/Video Files...' >/dev/null
    gd wait-window open-panel --timeout 10 >/dev/null || { echo "  no open panel"; return 1; }
    gd key --key g --mods cmd,shift --front --global >/dev/null
    gd wait-element --id PathTextField --window open-panel --timeout 5 >/dev/null || { echo "  no Go to Folder sheet"; return 1; }
    gd set-value --id PathTextField --window open-panel --value "$path" >/dev/null
    gd wait-value --id PathTextField --window open-panel --value "$path" --timeout 5 >/dev/null
    gd key --key return --front --global >/dev/null
    gd wait-element --id PathTextField --window open-panel --gone --timeout 5 >/dev/null
    gd wait-value --id OKButton --window open-panel --enabled true --timeout 5 >/dev/null \
        || { echo "  Open never enabled for $path"; return 1; }
    gd press --id OKButton --window open-panel >/dev/null
    gd wait-window open-panel --gone --timeout 10 >/dev/null || { echo "  the panel stayed open"; return 1; }
}

preflight
step "preconditions"
await_pred '.pipeline.activeJobCount == 0 and .pipeline.waitingJobCount == 0 and .pipeline.pendingNamingJobCount == 0' 10 \
    && pass "the pipeline is idle" || fail "the pipeline is busy before the scenario"
command -v afconvert >/dev/null && pass "afconvert present" || fail "no afconvert in the guest"
if command -v ffmpeg >/dev/null; then echo "  note: ffmpeg is present ($(command -v ffmpeg)); the error case may read differently"; fi

# ---- fixtures ---------------------------------------------------------------
#
# One cut of the fixture (16 kHz mono 16-bit WAV, German, two speakers),
# converted per format. Each name is the job's title (an import is titled
# after its file's stem, PipelineController.enqueueFiles).

step "make the fixtures"
python3 -c '
import sys, wave
with wave.open(sys.argv[1], "rb") as r:
    p = r.getparams(); f = r.readframes(p.framerate * int(sys.argv[3]))
with wave.open(sys.argv[2], "wb") as w:
    w.setparams(p); w.writeframes(f)
' "$FIXTURE" "$WORK/import_wav_16k_mono.wav" "$SECS"
# name<TAB>afconvert arguments: container, data format, channels
FORMATS="import_wav_44k_stereo.wav	-f WAVE -d LEI16@44100 -c 2
import_wav_48k_float.wav	-f WAVE -d LEF32@48000 -c 2
import_aiff_44k.aiff	-f AIFF -d BEI16@44100 -c 1
import_aac.m4a	-f m4af -d aac@44100 -c 1
import_alac.caf	-f caff -d alac@48000 -c 2"
NAMES=(import_wav_16k_mono.wav)
while IFS='	' read -r name args; do
    # shellcheck disable=SC2086  # the arguments are words
    if afconvert $args "$WORK/import_wav_16k_mono.wav" "$WORK/$name" 2>"$WORK/err"; then
        NAMES+=("$name")
    else fail "afconvert $args: $(cat "$WORK/err")"; fi
done <<<"$FORMATS"
# The compiler's deprecation warnings go to a file, shown only on failure.
VIDEO_TOOL="$(swift_tool "$ROOT/scripts/make-video-fixture.swift" 2>"$WORK/swiftc.log")" \
    || fail "make-video-fixture.swift does not compile: $(cat "$WORK/swiftc.log")"
for name in import_video_mov.mov import_video_mp4.mp4; do
    if "$VIDEO_TOOL" --audio "$WORK/import_aac.m4a" --out "$WORK/$name" >/dev/null 2>"$WORK/err"; then
        NAMES+=("$name")
    else fail "make-video-fixture $name: $(cat "$WORK/err")"; fi
done
# Noise under an audio name: no tier can decode it.
head -c 200000 /dev/urandom >"$WORK/import_corrupt.m4a"
for name in "${NAMES[@]}"; do
    echo "  $name: $(afinfo "$WORK/$name" 2>/dev/null | grep -E 'File type ID|Data format' | sed 's/^ *//' | tr '\n' ' ')"
done
pass "${#NAMES[@]} fixtures made"

# ---- each format through the panel ------------------------------------------
#
# Content check: every transcript must hold at least 70 % of the words the
# 16 kHz mono WAV, which the import copies without decoding, gave. A decode
# that delivered silence or the wrong rate transcribes to nothing or to
# something much shorter; the tolerance covers the encoders' losses. The base
# itself has a floor, so a transcription that fails every format alike cannot
# set a bar of two words (the 8 s cut gave 16 words in the VM).

BASE_WORDS="" MIN_BASE_WORDS=10
for name in "${NAMES[@]}" import_corrupt.m4a; do
    title="${name%.*}"
    step "import $name"
    mark="$(log_mark)"
    import_via_panel "$WORK/$name" && pass "imported through the open panel" || { fail "the panel import failed"; continue; }
    poll 15 "a job titled $title in the saved queue" has_job "$title" \
        || { fail "no job for $title: $(snapshot_jobs | tr '\n' ';')"; continue; }
    id="$(job_id "$title")"
    SEEN="$SEEN$id "
    POLL_INTERVAL=1 poll 300 "job $title to end" job_terminal "$id" || { fail "job $title still '$JOB_STATE' after 300 s"; continue; }
    body="$(job "$id")"
    if [ "$name" = import_corrupt.m4a ]; then
        # The documented end of a file nothing can read: state error with a
        # message (docs/automation-api.md, JobStatusDTO), after both fallbacks
        # were tried.
        [ "$JOB_STATE" = error ] && [ -n "$(jq -r '.error // empty' <<<"$body")" ] \
            && pass "error: $(jq -r .error <<<"$body")" || fail "state '$JOB_STATE': $body"
        log_has "trying AVAsset fallback" "$mark" && log_has "trying ffmpeg fallback" "$mark" \
            && pass "every tier was tried: AVAudioFile, AVAsset, ffmpeg" \
            || fail "the fallback chain was not walked: $(log_lines "$mark" | grep -F 'failed for' | tr '\n' ';')"
        continue
    fi
    transcript="$(jq -r '.transcriptPath // empty' <<<"$body")"
    [ "$JOB_STATE" = "done" ] && pass "done" || fail "state '$JOB_STATE': $(jq -r '.error // empty' <<<"$body")"
    if [ -s "$transcript" ]; then
        n="$(words "$transcript")"
        pass "transcript: $n words in $(basename "$transcript")"
        if [ "$name" = import_wav_16k_mono.wav ]; then
            BASE_WORDS="$n"
            [ "$n" -ge "$MIN_BASE_WORDS" ] && pass "the base holds at least $MIN_BASE_WORDS words" \
                || fail "the base transcript holds $n words, under $MIN_BASE_WORDS: $(head -c 300 "$transcript")"
        elif [ -z "$BASE_WORDS" ]; then fail "no base transcript from import_wav_16k_mono.wav to compare $n words against"
        elif [ $((n * 10)) -ge $((BASE_WORDS * 7)) ]; then pass "$n words against $BASE_WORDS from the WAV it was made from"
        else fail "$n words against $BASE_WORDS from the WAV it was made from: $(head -c 300 "$transcript")"; fi
    else fail "no transcript at '$transcript'"; fi
    if log_lacks "trying AVAsset fallback" "$mark"; then
        pass "read by the first tier (no fallback logged)"
    else fail "AVAudioFile could not read $name, or the log did not answer: $(log_lines "$mark" | grep -F 'trying AVAsset' | head -1)"; fi
done

summary
