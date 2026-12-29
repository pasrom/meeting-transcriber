#!/usr/bin/env bash
# `check && pass || fail` is safe throughout: pass only prints and returns 0.
# shellcheck disable=SC2015
# Unattended scenario for the welcome window, in a throwaway VM only: it moves
# the app's data and preferences aside to make the account a new one, and it
# refuses to run anywhere but in a VM.
#
# Run, on the machine that hosts the VMs:
#   scripts/vm/run-gui-e2e.sh --app APP --repo REPO --lane first-start --out OUT/heard
#   scripts/vm/run-gui-e2e.sh --app APP --repo REPO --lane first-start --out OUT/denied \
#       --deny audio-capture,screen-capture -- --expect-app Silent
# The second run denies both grants, since Screen Recording alone also lets the tap hear.
#
# A new user is made here, a fresh clone is none any more: the launch before this
# scenario leaves preferences.
# new_account() runs with the app quit. It moves the data folder, ~/.meeting-transcriber, the
# logs and the saved windows into a folder of their own, and deletes the
# preferences under both bundle identifiers.
#
# Steps: 1 new account: the window opens as tall as its content or as the
# screen, languages are those of the Mac, no notes provider. 2 quit from the
# menu with it open: it comes back. 3 red button, relaunch: it stays closed. 4
# Settings > General opens it again; quit, and it stays closed. 5 existing
# preferences: no window, German and the default provider stay. 6 preferences
# deleted, data kept: like a new account. 7 test recording: the verdict of both tracks,
# the last one in sight, no job, no recording, no sound file left. 8 a
# recording started during the test: the test ends and the recording has a
# microphone track. 9 Start Watching during a test: the window closes, the app
# watches, the test is over.
#
# Not covered: the question by macOS itself (the VM's grants are written, no
# prompt comes up) and its Quit & Reopen.
set -euo pipefail

[[ "$(sysctl -n hw.model)" == VirtualMac* ]] || { echo "only in a virtual machine" >&2; exit 2; }
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/bundle-ids.sh
source "$ROOT/scripts/lib/bundle-ids.sh"
BUNDLE_ID="$DEV_BUNDLE_ID"
APP_PATH="${APP_PATH:-}" EXPECT_APP=Works
while [ $# -gt 0 ]; do
    case "$1" in
        --app) APP_PATH="$2"; shift ;;
        --expect-app) EXPECT_APP="$2"; shift ;;
        *) echo "Unknown arg: $1" >&2; exit 2 ;;
    esac
    shift
done
[ -d "$APP_PATH" ] || { echo "--app PATH or APP_PATH is required" >&2; exit 2; }
# shellcheck source=lib/gui-scenario.sh
source "$ROOT/scripts/lib/gui-scenario.sh"
trap restore_output EXIT
set +e

DATA="$HOME/Library/Application Support/MeetingTranscriber"
RECORDINGS="$DATA/recordings"
WINDOW=first-start
ASIDE="$HOME/first-start-aside"
mkdir -p "$ASIDE"

# The preferences decide (InstallTraces.swift); the data goes too, as a new
# account has none, and so do the windows macOS would restore.
new_account() {
    local n i=0; n="$(mktemp -d "$ASIDE/XXXXXX")"
    for p in "$DATA" "$HOME/.meeting-transcriber" "$HOME/Library/Logs/MeetingTranscriber" \
        "$HOME/Library/Saved Application State/$BUNDLE_ID.savedState"; do
        # Numbered: the data and the log folder have the same name.
        i=$((i + 1)); [ ! -e "$p" ] || mv "$p" "$n/$i" || fail "could not move $p aside"
    done
    defaults delete "$BUNDLE_ID" 2>/dev/null
    defaults delete com.meetingtranscriber.dev 2>/dev/null
    true
}
sound_is_off() { ! pgrep -x afplay >/dev/null; }
is_open() { gd wait-window "$WINDOW" --timeout "${1:-15}" >/dev/null; }
# An absence needs time to be one: the window opens right after the launch.
stays_away() { sleep 6; gd wait-window "$WINDOW" --gone --timeout 1 >/dev/null; }
pending() { [ "$(defaults read "$BUNDLE_ID" firstStartPending 2>/dev/null)" = 1 ]; }
# The window is as tall as its content, or as tall as the screen lets it be; its
# buttons are in sight either way.
opens_tall_enough() {
    gd wait-visible --id firstStartWatchButton --window "$WINDOW" --timeout 5 >/dev/null || return 1
    gd wait-visible --title "Audio from other apps" --window "$WINDOW" --timeout 1 >/dev/null 2>&1 \
        && { echo "  the last row is in sight"; return 0; }
    local size height room
    size="$(gd window-room --window "$WINDOW" | tail -1)"; echo "  the page scrolls, $size"
    height="${size#height=}"; height="${height% room=*}"; room="${size#*room=}"
    [ "$height" -ge $((room - 1)) ]
}
languages_are() {
    await_state .settings.transcription.whisperLanguage "$1" 5 && await_state .settings.protocolGeneration.language "$2" 5
}
provider_is() { await_state .settings.protocolGeneration.provider "$1" 5; }
MAC="$(defaults read -g AppleLanguages | sed -n 's/^ *"\{0,1\}\([a-z][a-z]*\).*/\1/p' | head -1)"
[ "$MAC" = en ] || echo "NOTE the Mac's language is '$MAC', step 1 expects en"

preflight

step "1 a new account"
quit_app_from_menu && pass "quit" || fail "the app did not quit"
new_account
launch_app && pass "launched" || fail "the app does not answer"
is_open && pass "the welcome window is open" || fail "no welcome window"
opens_tall_enough && pass "the window has the height it needs or all there is" || fail "the window is too low"
languages_are en English && pass "transcript and notes in the Mac's language" || fail "languages differ"
provider_is none && pass "no notes until a provider is chosen" || fail "a notes provider is set"
gd tree --window "$WINDOW"

step "2 a quit with the window open"
quit_app_from_menu && pass "quit" || fail "the app did not quit"
pending && pass "the mark is still there" || fail "the quit cleared the mark"
launch_app; is_open && pass "it came back" || fail "it did not come back"

step "3 the red button"
gd close --window "$WINDOW" >/dev/null || fail "no close button found; see the tree above"
gd wait-window "$WINDOW" --gone --timeout 5 >/dev/null && pass "closed" || fail "still open"
quit_app_from_menu; launch_app
stays_away && pass "it stays closed after a relaunch" || fail "it opened again"

step "4 from Settings"
open_settings && gd select-row --id settings-tab-general --window settings >/dev/null \
    && gd press --id showWelcomeWindowButton --window settings >/dev/null
is_open 5 && pass "Settings opens it" || fail "Settings did not open it"
quit_app_from_menu; launch_app
stays_away && pass "a quit with it open does not bring it back here" || fail "it opened without being asked for"

step "5 existing preferences without a stored language"
quit_app_from_menu; new_account
defaults write "$BUNDLE_ID" autoWatch -bool false
launch_app
stays_away && pass "no welcome window" || fail "an existing user sees it"
languages_are de German && pass "German stays" || fail "the languages changed"
provider_is claudeCLI && pass "the notes provider stays" || fail "the notes provider changed"

step "6 preferences deleted, data kept"
quit_app_from_menu
defaults delete "$BUNDLE_ID"
# A file from before the launch: the launch makes the folder itself.
echo kept >"$DATA/first-start-kept" || fail "no data folder to keep"
launch_app
[ "$(cat "$DATA/first-start-kept" 2>/dev/null)" = kept ] && pass "the data is still there" || fail "the data is gone"
is_open && pass "the welcome window is open" || fail "no welcome window"
languages_are en English && pass "transcript and notes in the Mac's language" || fail "languages differ"
provider_is none && pass "no notes until a provider is chosen" || fail "a notes provider is set"
gd close --window "$WINDOW" >/dev/null || fail "no close button found"
gd wait-window "$WINDOW" --gone --timeout 5 >/dev/null && pass "closed" || fail "still open"

step "7 the test recording, app side expected: $EXPECT_APP"
route_output_to_blackhole
open_settings && gd select-row --id settings-tab-general --window settings >/dev/null \
    && gd press --id showWelcomeWindowButton --window settings >/dev/null
is_open 5 || fail "no window"
MARK="$(log_mark)"
gd press --id recordingTestButton --window "$WINDOW" >/dev/null
await_log "Test recording: mic" "$MARK" 40 && log_lines "$MARK" | grep "Test recording"
log_has "app $EXPECT_APP" "$MARK" && pass "app side: $EXPECT_APP" || fail "app side is not '$EXPECT_APP'"
# The output runs into BlackHole, which is the microphone, so it hears the chime.
log_has "mic Works" "$MARK" && pass "microphone works" || fail "the microphone did not pass"
gd tree --window "$WINDOW" | grep recordingTestVerdict
gd wait-visible --id recordingTestVerdict.app --window "$WINDOW" --timeout 3 >/dev/null \
    && pass "its last verdict is in sight" || fail "the last verdict is out of sight"
if [ "$EXPECT_APP" = Silent ]; then
    gd wait-visible --id recordingTestPaneButton.app.audioPermissions --window "$WINDOW" --timeout 3 >/dev/null \
        && pass "the button to the permission is in sight" || fail "the button to the permission is out of sight"
fi
screencapture -x "$HOME/first-start-verdict.png"
state_matches '.pipeline.activeJobCount == 0 and .pipeline.waitingJobCount == 0' && pass "no job" || fail "a job came of it"
[ -z "$(find "$RECORDINGS" -name '*.wav' 2>/dev/null)" ] && pass "no recording" || fail "a recording was left"
[ ! -e "$(getconf DARWIN_USER_TEMP_DIR)MeetingTranscriberTestSound.wav" ] && pass "no sound file" || fail "the sound file was left"
pgrep -x afplay >/dev/null && fail "afplay still runs" || pass "afplay ended"

step "8 a recording during the test"
gd press --id recordingTestButton --window "$WINDOW" >/dev/null
sleep 2
start_mic_recording "$HOME/first-start-mark" && poll 15 "3 s of microphone track" track_holds 3 \
    && pass "the recording has its microphone" || fail "the recording has no microphone track"
gd wait-element --id recordingTestVerdict.app --window "$WINDOW" --gone --timeout 1 >/dev/null \
    && pass "the test ended without a verdict" || fail "the test went on"
rpc_json POST /v1/record '{"action":"stop"}' >/dev/null
await_state .watchState null 20 || fail "the recording did not stop"

step "9 Start Watching during a test"
gd press --id recordingTestButton --window "$WINDOW" >/dev/null
sleep 1
gd press --id firstStartWatchButton --window "$WINDOW" >/dev/null || fail "no Start Watching"
gd wait-window "$WINDOW" --gone --timeout 5 >/dev/null && pass "the window closed" || fail "still open"
await_state .watchState watching 20 && pass "watching" || fail "watching did not start"
poll 3 "the sound to stop" sound_is_off && pass "the test ended" || fail "afplay still runs"

summary
