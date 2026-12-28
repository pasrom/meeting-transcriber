#!/usr/bin/env bash
# Live browser-meeting E2E driver for the Meeting Transcriber dev app (issue #503).
#
# Proves the browser-detection + capture chain end-to-end, WITHOUT a real
# meeting service, account, or second participant:
#
#   Chrome + local WebRTC-tone fixture
#     → PowerAssertionDetector (assertion "WebRTC has active PeerConnections")
#     → consent gate (watchState stays "watching", a prompt parks)
#     → RPC confirmBrowserConsent (stands in for the un-clickable notification)
#     → record-only capture (noMic)
#     → sidecar + _app.wav
#     → ASSERT: _app.wav is NOT silent (the CATap actually tapped Chrome audio)
#
# Runs on the same self-hosted Mac mini as e2e-app.sh. Detection uses the
# power-assertion path (no Screen Recording needed) and consent is answered
# over RPC (no clickable notification needed), so it works headless. Chrome
# must be installed; no mic is needed (noMic) and TCC audio-capture grants are
# the same ones e2e-app.sh relies on.
#
# See the e2e-architecture skill, and scripts/setup-self-hosted-runner.sh.

set -euo pipefail

# --- args -----------------------------------------------------------------

NO_BUILD=false     # skip build/deploy/re-sign — use ~/Applications bundle as-is
KEEP_APP=false     # leave the dev app running on exit
KEEP_CHROME=false  # leave the fixture browser instance open on exit
MODE=fixture       # meeting source: fixture (in-page loopback) | jitsi (real SFU)
JITSI_HOST=meet.ffmuc.net  # real public Jitsi (no login) for --jitsi mode
BROWSER=chrome     # which Chromium browser to drive: chrome | brave | edge | chromium

while [ $# -gt 0 ]; do
    case "$1" in
        --no-build)    NO_BUILD=true ;;
        --keep-app)    KEEP_APP=true ;;
        --keep-chrome) KEEP_CHROME=true ;;
        --jitsi)       MODE=jitsi ;;
        --jitsi-host)  shift; JITSI_HOST="$1" ;;
        --browser)     shift; BROWSER="$1" ;;
        -h|--help)
            cat <<'HELP'
Usage: e2e-browser.sh [--no-build] [--keep-app] [--keep-chrome] [--browser NAME] [--jitsi [--jitsi-host HOST]]

  --no-build     Skip build/deploy/re-sign; use ~/Applications/MeetingTranscriber-Dev.app as-is.
  --keep-app     Leave the dev app running on exit (default: quit it).
  --keep-chrome  Leave the fixture browser instance open on exit (default: quit it).
  --browser      Which Chromium browser to drive: chrome (default), brave, edge, chromium.
                 Fixture mode only.
  --jitsi        Real-meeting mode: instead of the local WebRTC fixture, join a real
                 public Jitsi room with two Chrome tabs (real 2-participant WebRTC SFU
                 meeting; getUserMedia overridden to a tone so no mic/TCC is needed).
                 Best-effort — depends on a third-party public Jitsi being reachable.
  --jitsi-host   Jitsi host for --jitsi (default meet.ffmuc.net, a no-login public instance).
HELP
            exit 0 ;;
        *) echo "unknown arg: $1" >&2; exit 2 ;;
    esac
    shift
done

# --- paths ----------------------------------------------------------------

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DEV_BUNDLE_DEPLOY="$HOME/Applications/MeetingTranscriber-Dev.app"
MTCLI_PKG="$ROOT/tools/mt-cli"
MTCLI="$MTCLI_PKG/.build/release/mt-cli"
FIXTURE="$ROOT/scripts/fixtures/webrtc-tone.html"
FIXTURE_URL="file://$FIXTURE"
FIXTURES_DIR="$ROOT/scripts/fixtures"
KEEPER="$FIXTURES_DIR/jitsi-keeper.mjs"
CDP_PORT=9222
KEEPER_PID=""
# shellcheck disable=SC2034 # read by the RPC helpers in lib/e2e-helpers.sh
RPC_TOKEN_FILE="$HOME/Library/Application Support/MeetingTranscriber/.rpc-token"
# shellcheck disable=SC2034 # read by the RPC helpers in lib/e2e-helpers.sh
RPC_BASE="http://127.0.0.1:9876"
RECORDINGS_DIR="$HOME/Downloads/MeetingTranscriber/recordings"
# Resolve the target browser. All four are Chromium forks sharing one detection
# pattern, but each is carried under its OWN identity, so the lane differs only
# in which .app it launches and how it labels diagnostics. BROWSER_LABEL is also
# the process name the fork holds its WebRTC assertion under (== the app's
# CFBundleExecutable), which the detection pattern keys on AND which the
# resulting meeting is identified by.
case "$BROWSER" in
    chrome)   BROWSER_LABEL="Google Chrome";  BROWSER_APP_NAME="Google Chrome.app" ;;
    brave)    BROWSER_LABEL="Brave Browser";  BROWSER_APP_NAME="Brave Browser.app" ;;
    edge)     BROWSER_LABEL="Microsoft Edge"; BROWSER_APP_NAME="Microsoft Edge.app" ;;
    chromium) BROWSER_LABEL="Chromium";       BROWSER_APP_NAME="Chromium.app" ;;
    *) echo "unknown --browser '$BROWSER' (expected chrome|brave|edge|chromium)" >&2; exit 2 ;;
esac
[ "$MODE" = jitsi ] && [ "$BROWSER" != chrome ] && { echo "--jitsi supports chrome only" >&2; exit 2; }
# Resolve from an explicit BROWSER_APP override, then the user Applications dir,
# then the system one. A self-hosted runner whose user can't write /Applications
# (no passwordless sudo) installs browsers under ~/Applications, so check there too.
BROWSER_APP="${BROWSER_APP:-}"
if [ -z "$BROWSER_APP" ]; then
    for candidate in "$HOME/Applications/$BROWSER_APP_NAME" "/Applications/$BROWSER_APP_NAME"; do
        [ -d "$candidate" ] && BROWSER_APP="$candidate" && break
    done
fi
# `find -newer` marker so cleanup + artifact search only touch THIS run's files.
RUN_MARKER="/tmp/e2e-browser-marker.$$"
# Isolated Chrome profile so the fixture instance is distinct from any user
# Chrome and can be quit by argv match without touching the user's windows.
# Created once the cleanup trap that removes it is armed; empty until then.
CHROME_PROFILE=""

# shellcheck source=lib/bundle-ids.sh
source "$ROOT/scripts/lib/bundle-ids.sh"
BUNDLE_ID="$DEV_BUNDLE_ID"
_CONTAINER_PLIST="$(dev_container_plist)"
_STANDARD_PLIST="$(dev_standard_plist)"

# --- timing budgets -------------------------------------------------------

RPC_READY_TIMEOUT_S=30   # dev-app cold start (model preload etc.)
DETECT_TIMEOUT_S=90      # Chrome launch + assertion + detector poll + prompt park
RECORD_SECONDS=15        # how long to let the tone record
STOP_TIMEOUT_S=120       # Chrome quit → assertion drop → a minute's wait → recorder finalize
SIDECAR_TIMEOUT_S=30     # sidecar + _app.wav appear on disk after stop

# --- helpers --------------------------------------------------------------

log()  { printf '[e2e-browser] %s\n' "$*"; }
fail() { printf '[e2e-browser] FAIL: %s\n' "$*" >&2; exit 1; }

# shellcheck source=lib/e2e-helpers.sh
source "$SCRIPT_DIR/lib/e2e-helpers.sh"
# Ends what a timed-out earlier step left running, then records this
# driver for the next (see e2e_register_driver).
e2e_register_driver
# For bundle_has_time_sensitive: the entitlement assertion below shares the
# library's definition of the check and of the key itself.
# shellcheck source=lib/signing.sh
source "$SCRIPT_DIR/lib/signing.sh"

require_command() { command -v "$1" >/dev/null || fail "missing command: $1"; }

# Read by the /state helpers (state_read in scripts/lib/e2e-helpers.sh) once
# the token file appears.
# shellcheck disable=SC2034 # read by the RPC helpers in lib/e2e-helpers.sh
RPC_TOKEN=""

# Quit only the fixture Chrome instance (its argv carries our profile dir) —
# never the user's own Chrome windows.
# Never with an empty profile path, which would match every process.
quit_chrome() { [ -z "$CHROME_PROFILE" ] || pkill -f "$CHROME_PROFILE" 2>/dev/null || true; }

# Bind the bundle id for the shared both-domain writer. Which domains a dev
# default has to be written to, and why a bare `defaults write <bundle-id>`
# reaches one the app does not read, is documented on `write_dev_default` in
# scripts/lib/e2e-helpers.sh.
_set_dev_bool() {
    local key="$1" value="$2"
    write_dev_default "$BUNDLE_ID" "$key" "$value" bool
}

# The record of the behaviour toggles this lane flips, taken under "settings"
# below, so cleanup restores each plist to exactly its own prior value. Empty
# until then, and cleanup restores only a record that exists.
DEFAULTS_RECORD=""

# --- preflight ------------------------------------------------------------

require_command curl
require_command jq
require_command swift
require_command open

[ -n "$BROWSER_APP" ] && [ -d "$BROWSER_APP" ] \
    || fail "$BROWSER_LABEL not found in ~/Applications or /Applications — install it on the runner (or set BROWSER_APP)"

# This lane's field-facing claim is "the browser users actually run still raises
# a matching WebRTC assertion". That only holds while the runner's browser tracks
# theirs, and a browser launched for one minute per night may never let its
# updater run. Logged, not asserted: staleness is a judgement call, but it should
# never be invisible.
log "$BROWSER_LABEL: $(defaults read "$BROWSER_APP/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo "unknown version") ($BROWSER_APP)"

if [ "$MODE" = fixture ]; then
    [ -f "$FIXTURE" ] || fail "fixture not found: $FIXTURE"
else
    # --jitsi: drive Chrome via CDP with puppeteer-core (node). Install it on
    # demand into scripts/fixtures (node_modules is gitignored).
    #
    # `npm ci` from the committed lockfile, never `npm install`: this runs on
    # the runner that holds the signing keychain, so what gets installed must
    # be the reviewed, integrity-pinned tree and not whatever the registry
    # resolves a version range to that day. `--ignore-scripts` because nothing
    # in the tree needs an install script, and none should get to run there.
    # The stamp records which lockfile node_modules was built from, so a
    # lockfile change reinstalls instead of silently keeping the old tree.
    require_command node
    require_command npm
    [ -f "$KEEPER" ] || fail "jitsi keeper not found: $KEEPER"
    KEEPER_LOCK="$FIXTURES_DIR/package-lock.json"
    KEEPER_STAMP="$FIXTURES_DIR/node_modules/.lock-sha256"
    [ -f "$KEEPER_LOCK" ] || fail "jitsi keeper lockfile not found: $KEEPER_LOCK"
    KEEPER_LOCK_SUM="$(shasum -a 256 "$KEEPER_LOCK" | cut -d' ' -f1)"
    if [ ! -d "$FIXTURES_DIR/node_modules/puppeteer-core" ] \
        || [ "$(cat "$KEEPER_STAMP" 2>/dev/null)" != "$KEEPER_LOCK_SUM" ]; then
        log "Installing puppeteer-core for the jitsi keeper"
        # Quiet on success, but a refused package (integrity mismatch) has to
        # be readable in the log, so npm's output is kept for the failure.
        KEEPER_INSTALL_LOG="$(cd "$FIXTURES_DIR" && npm ci --ignore-scripts --no-audit --no-fund 2>&1)" \
            || { printf '%s\n' "$KEEPER_INSTALL_LOG" >&2; fail "npm ci for the jitsi keeper failed"; }
        printf '%s\n' "$KEEPER_LOCK_SUM" > "$KEEPER_STAMP"
    fi
fi

# noMic sidesteps the mic capture path, so a virtual input device isn't
# required (unlike e2e-app.sh). Warn if absent, don't fail.
if ! system_profiler SPAudioDataType 2>/dev/null | grep -A4 "Default Input" | grep -q "Input Channels"; then
    log "WARNING: no default audio input device — fine under noMic, but check output routing exists for Chrome"
fi

# Always quit a stale instance so the UserDefaults below take effect on launch
# and the old RPC server doesn't shadow the new one.
quit_running_app

if [ "$NO_BUILD" = false ]; then
    # Reuse e2e-app.sh's full build/deploy/re-sign machinery (Developer ID or
    # self-signed dev cert, keychain re-assertion) — it rebuilds + deploys the
    # canonical bundle and exits, leaving nothing running.
    log "Building + deploying dev bundle via e2e-app.sh --redeploy-only"
    "$SCRIPT_DIR/e2e-app.sh" --redeploy-only || fail "build/deploy failed"
else
    [ -d "$DEV_BUNDLE_DEPLOY" ] || fail "--no-build given but $DEV_BUNDLE_DEPLOY doesn't exist"
    log "Skipping build/deploy — using existing $DEV_BUNDLE_DEPLOY"
fi

# Build mt-cli (release) for confirm-browser-consent + wav-verdict.
if [ ! -x "$MTCLI" ]; then
    log "Building mt-cli"
    (cd "$MTCLI_PKG" && swift build -c release) || fail "mt-cli build failed"
fi

# --- settings -------------------------------------------------------------

# Record the behaviour toggles from both plists before flipping them (see
# dev_defaults_record in scripts/lib/e2e-helpers.sh).
DEFAULTS_RECORD="$(mktemp "${TMPDIR:-/tmp}/e2e-browser-defaults.XXXXXX")"
dev_defaults_record "$DEFAULTS_RECORD" "$BUNDLE_ID" watchBrowserMeetings recordOnly noMic \
    || fail "could not record the dev bundle's settings; nothing was changed"

# --- cleanup trap ---------------------------------------------------------

# Armed before the first write below, so a failure from here on (the launch
# included) restores the toggles.
_ON_EXIT_RAN=""
on_exit() {
    [ -n "$_ON_EXIT_RAN" ] && return 0
    _ON_EXIT_RAN=1
    [ -n "$KEEPER_PID" ] && kill "$KEEPER_PID" 2>/dev/null || true
    [ "$KEEP_CHROME" = false ] && quit_chrome
    [ "$KEEP_APP" = false ] && quit_running_app || true
    # Restore the behaviour toggles, each plist to its own prior value.
    [ -z "$DEFAULTS_RECORD" ] || defaults_restore_record "$DEFAULTS_RECORD" || true
    # Marker-bounded artifact cleanup, CI only: on a developer machine the dev
    # and installed apps share the recordings dir, so a local sweep could
    # delete a real recording (see sweep_run_artifacts).
    sweep_run_artifacts "$RECORDINGS_DIR" "$RUN_MARKER"
    rm -f "$RUN_MARKER"
    [ -z "$CHROME_PROFILE" ] || rm -rf "$CHROME_PROFILE"
}
trap on_exit EXIT
trap 'on_exit; exit 130' INT
trap 'on_exit; exit 143' TERM
CHROME_PROFILE="$(mktemp -d /tmp/e2e-browser-chrome.XXXXXX)"

# debugRPCEnabled + autoWatch are set-and-leave (like e2e-app.sh — harmless on).
_set_dev_bool debugRPCEnabled true
_set_dev_bool autoWatch true
_set_dev_bool watchBrowserMeetings true   # append the browser category to watchApps
_set_dev_bool recordOnly true             # sidecar + WAVs, skip transcription/protocol
_set_dev_bool noMic true                  # app-track only; no mic needed for the proof

mkdir -p "$RECORDINGS_DIR"
touch "$RUN_MARKER"
# Clear this browser's captured-track artifacts from any earlier run up front.
# The copy at the end runs only on success, and the self-hosted runner persists
# /tmp between runs, so a fork that fails before then would otherwise upload a
# previous run's WAV as this run's evidence.
rm -f "/tmp/e2e-browser-$BROWSER-app.wav" "/tmp/e2e-browser-$BROWSER-meta.json"

# --- launch ---------------------------------------------------------------

log "Launching $DEV_BUNDLE_DEPLOY"
open "$DEV_BUNDLE_DEPLOY"

log "Waiting up to ${RPC_READY_TIMEOUT_S}s for RPC /healthz"
poll_until "$RPC_READY_TIMEOUT_S" 1 rpc_ready || fail "RPC /healthz did not respond within ${RPC_READY_TIMEOUT_S}s"
log "RPC up"

# Same reasoning as in e2e-app.sh: a preference write that misses the domain the
# app resolves is silent, and this lane's whole proof rests on record-only being
# on. Assert the app's own resolved view instead of discovering it as a missing
# sidecar several minutes later.
# An answer without the field would read the setting as null, which would be
# reported as the wrong preference domain. Require the field itself before
# believing its value.
poll_state 20 1 state_is '.settings.recording | has("recordOnly")' \
    || fail "$(state_why $? "/healthz answered but no /state carrying settings.recording.recordOnly arrived within 20s. Either the app came up without serving a state snapshot, or something other than the dev app is holding 127.0.0.1:9876.")"
_RESOLVED_RECORD_ONLY="$(jq -r '.settings.recording.recordOnly' <<<"$STATE_BODY")"
[ "$_RESOLVED_RECORD_ONLY" = "true" ] \
    || fail "the app resolved settings.recording.recordOnly=$_RESOLVED_RECORD_ONLY, this lane needs true. Most likely the preference write did not reach the domain the app reads (see write_dev_default in scripts/lib/e2e-helpers.sh); the other possibility is that a different MeetingTranscriber instance is answering on 127.0.0.1:9876."
log "app resolved recordOnly=true (as configured)"

# The lane answers the consent prompt over RPC, which resolves the parked
# continuation whether or not a notification was ever posted, authorised or
# rendered. That is a real blind spot: with notifications denied, a USER sees no
# prompt, it times out as a decline, and browser meetings are never recorded,
# while this lane still passes end to end.
#
# So assert the runner is in a state where a real user WOULD see the prompt.
# The permission check runs asynchronously at launch, hence the short poll.
log "Checking notification authorization (the consent prompt is a notification)"
# `/healthz` answers before `/state` does — the latter builds the whole
# snapshot — so an empty reply here means "not ready yet", NOT "no permission".
# Treating empty as a known value made this abort in 17 ms and report a blank
# status; the poll has to keep waiting until a real one appears.
status=0
poll_state 30 1 state_is '(.permissionHealth.notifications // "") | . != "" and . != "unknown"' || status=$?
[ "$status" -ne 2 ] || fail "$(state_why 2 "which notification authorization the app has")"
NOTIFICATION_AUTH="$(jq -r '.permissionHealth.notifications // empty' <<<"$STATE_BODY")"
case "$NOTIFICATION_AUTH" in
    authorized)
        log "Notification authorization: $NOTIFICATION_AUTH"
        ;;
    "" | unknown)
        # Distinct from a real denial: the app never reported a status at all.
        fail "/state never reported a notification authorization within 30s.
       The app is up (/healthz answered), so this is an RPC or startup problem
       on the runner, not a permission problem. Check the app launched from the
       build this run deployed."
        ;;
    *)
        fail "notification authorization is '$NOTIFICATION_AUTH', so a real user would never
       see the browser-meeting consent prompt and nothing would be recorded.
       This lane would still pass, because it answers consent over RPC.
       Fix the runner: allow notifications for the dev app in
       System Settings > Notifications, then re-run."
        ;;
esac

# Authorised is not the same as visible. The reported field case was authorised
# throughout, with the alert style set to None: the prompt reached Notification
# Center, showed no banner and expired on its timer. Same silent death as a
# denial, and the check above cannot see it.
log "Checking the prompt would actually be shown (banner + Focus breakthrough)"
# Read from the answer the authorization poll ended on: the app reports the
# whole visibility together. A fresh unanswered read used to come out as
# "unknown", which passes both checks below.
read -r NOTIFICATION_ALERT_STYLE NOTIFICATION_TIME_SENSITIVE < <(
    jq -r '"\(.permissionHealth.notificationsAlertStyle // "unknown") \(.permissionHealth.notificationsTimeSensitive // "unknown")"' <<<"$STATE_BODY"
)
log "Alert style: $NOTIFICATION_ALERT_STYLE, time-sensitive: $NOTIFICATION_TIME_SENSITIVE"
if [ "$NOTIFICATION_ALERT_STYLE" = "none" ]; then
    fail "the dev app's alert style is None, so the consent prompt shows no banner and
       expires unanswered for a real user. This lane would still pass, because it
       answers consent over RPC. Fix the runner: System Settings > Notifications >
       MeetingTranscriber-Dev, set the alert style to Banners, then re-run."
fi
# `disabled` means the switch was turned off for this app; `notSupported` means
# the build carries no time-sensitive entitlement, which is a build property
# this lane already checks separately against the deployed bundle.
if [ "$NOTIFICATION_TIME_SENSITIVE" = "disabled" ]; then
    fail "Time Sensitive notifications are switched off for the dev app, so the consent
       prompt cannot break through Focus. Fix the runner: System Settings >
       Notifications > MeetingTranscriber-Dev > Allow Time Sensitive Notifications,
       then re-run."
fi

# --- drive the browser meeting --------------------------------------------

# Best-effort diagnostics when detection doesn't fire — the next CI run then
# shows whether the app was watching, whether Chrome was in the watched set,
# and whether the WebRTC assertion was actually present. Never fails the script.
_dump_detection_diag() {
    log "DIAG: watchState=$(watch_state)"
    log "DIAG: /state.settings.detection = $(state_query '.settings.detection // {}' -c 2>/dev/null || echo '<no answer>')"
    log "DIAG: effective watchBrowserMeetings std=$(snapshot_default "$_STANDARD_PLIST" watchBrowserMeetings) ctr=$([ -f "$_CONTAINER_PLIST" ] && snapshot_default "$_CONTAINER_PLIST" watchBrowserMeetings)"
    log "DIAG: effective autoWatch std=$(snapshot_default "$_STANDARD_PLIST" autoWatch)"
    log "DIAG: pmset WebRTC assertions:"
    pmset -g assertions 2>/dev/null | grep -iE "webrtc|peerconnection|$BROWSER_LABEL" || log "DIAG:   (none)"
}

# Keep Chrome off the macOS Keychain so its first launch never pops a blocking
# "Chrome wants to use the keychain" modal a headless runner can't dismiss.
# --use-mock-keychain is the macOS flag (Chrome uses a mock Keychain for its
# Safe Storage); --password-store=basic is its Linux counterpart, harmless here.
#
# --disable-features=WebRtcHideLocalIpsWithMdns is load-bearing for the forks:
# modern Chromium replaces host ICE candidates with mDNS ".local" names, and on
# a fresh runner profile with no mDNS responder to resolve them the in-page
# pc1<->pc2 loopback never reaches "connected", so the browser holds only a
# "Playing audio" assertion and never "WebRTC has active PeerConnections" —
# detection then correctly does not fire and the lane fails. Chrome happened to
# connect without it; Brave/Edge/Chromium did not (measured). Disabling the mDNS
# obfuscation lets the loopback use raw local IPs, which is fine here (the fixture
# is a same-page loopback, not a privacy-sensitive real call).
CHROME_FLAGS=(--user-data-dir="$CHROME_PROFILE" --no-first-run --no-default-browser-check
    --use-mock-keychain --password-store=basic --autoplay-policy=no-user-gesture-required
    --disable-features=WebRtcHideLocalIpsWithMdns)
if [ "$MODE" = fixture ]; then
    log "Launching $BROWSER_LABEL with the WebRTC-tone fixture"
    open -na "$BROWSER_APP" --args "${CHROME_FLAGS[@]}" "$FIXTURE_URL"
else
    # --jitsi: launch Chrome with a CDP port, then the keeper joins a real Jitsi
    # room with two tabs (real 2-participant WebRTC SFU meeting). A unique room
    # per run avoids colliding with anyone else on the public instance.
    JITSI_ROOM="MtE2e$(date +%s)$$"
    log "Launching Chrome (CDP) + joining real Jitsi room $JITSI_HOST/$JITSI_ROOM"
    open -na "$BROWSER_APP" --args "${CHROME_FLAGS[@]}" --remote-debugging-port="$CDP_PORT" "about:blank"
    sleep 5
    node "$KEEPER" --host "$JITSI_HOST" --room "$JITSI_ROOM" --keep 120 --port "$CDP_PORT" &
    KEEPER_PID=$!
fi

# The prompt parks while the watch loop keeps polling (issue #543), and
# `/state.pendingConsentApp` reports that from outside. Assert it before
# answering: it is the only signal that separates "detected, waiting for an
# answer" from "nothing detected at all" — the very pair a user with an
# invisible prompt cannot tell apart either. Polling is race-free against
# however long Chrome takes to hold the assertion.
log "Waiting up to ${DETECT_TIMEOUT_S}s for the consent prompt to park"
# pendingConsentApp is the CONCRETE browser, not a shared family identity: a
# meeting is carried under the process that held the assertion. That is what
# keeps a decline in one fork from silencing the others, so asserting the
# concrete name here is what would catch a regression back to shared keying.
poll_state --each assert_app_alive "$DETECT_TIMEOUT_S" 2 \
    state_is '.pendingConsentApp == $label' --arg label "$BROWSER_LABEL" || {
    status=$?
    _dump_detection_diag
    fail "$(state_why "$status" "no browser consent prompt parked within ${DETECT_TIMEOUT_S}s — $BROWSER_LABEL detection or the assertion never fired")"
}
log "Consent prompt parked (identity $BROWSER_LABEL)"

# confirm-browser-consent answers the parked prompt in place of a click.
log "Granting consent over RPC"
_grant_consent() {
    assert_app_alive
    "$MTCLI" confirm-browser-consent --granted 2>/dev/null | jq -e '.resolved == true' >/dev/null 2>&1
}
poll_until 30 2 _grant_consent || {
    _dump_detection_diag
    fail "a prompt was parked but confirm-browser-consent never resolved it"
}
log "Consent granted over RPC"

# The consent prompt only breaks through a Focus mode if the deployed bundle
# actually carries the time-sensitive entitlement (issue #543). That is a
# signing-time property no runtime assertion can see, and a build or re-sign
# change could drop it silently — after which the feature would keep passing
# every test while being invisible to any user with Do Not Disturb on.
# Only meaningful once a provisioning profile authorises the entitlement: a
# bundle signed with it but no profile does not launch at all, so the key is
# added conditionally (scripts/lib/signing.sh). Assert the PAIRING rather than
# the key: a profile present without the entitlement means the signing step
# silently stopped deriving it, which would leave the prompt suppressed under
# Focus while every other check stayed green.
if [ -f "$DEV_BUNDLE_DEPLOY/Contents/embedded.provisionprofile" ]; then
    log "Profile embedded — checking the time-sensitive entitlement came with it"
    bundle_has_time_sensitive "$DEV_BUNDLE_DEPLOY" \
        || fail "the deployed bundle embeds a provisioning profile but is missing the
       time-sensitive entitlement, so the consent prompt cannot break through
       Focus. Check prepare_signing in scripts/lib/signing.sh."
else
    log "No provisioning profile in the deployed bundle — skipping the time-sensitive check"
fi

# Answering over RPC resolves the parked continuation directly, so on its own it
# proves nothing about the notification a real user depends on. The pre-flight
# above proved the runner COULD show one; this proves the app actually posted
# one, and that it went out flagged deliverable rather than recorded-but-dropped.
# Without both, a regression that stopped posting the prompt entirely would keep
# this lane green.
# Cleared is a negative check: an unanswered read used to count as cleared.
poll_state 10 1 state_is '(.pendingConsentApp // "") == ""' \
    || fail "$(state_why $? "consent was answered but /state still reports a parked prompt for
       $(jq -r '.pendingConsentApp // "?"' <<<"$STATE_BODY") — the gate never took the answer")"

poll_state 10 1 state_is '[.notifications[]? | select(.title == "Record browser meeting?" and .posted == true)] | length > 0' \
    || fail "$(state_why $? "consent was answered over RPC, but the app never posted a deliverable
       consent notification — a real user would have seen nothing. Check
       NotificationManager.askToRecord and its ring-buffer record.")"
log "Consent notification was posted and flagged deliverable"

log "Waiting for recording to start (watchState == recording)"
poll_state "$DETECT_TIMEOUT_S" 2 state_is '.watchState == "recording"' \
    || fail "$(state_why $? "watchState never reached 'recording' after consent")"
log "Recording started; capturing ${RECORD_SECONDS}s of tone"
sleep "$RECORD_SECONDS"

log "Quitting Chrome to end the meeting"
quit_chrome

log "Waiting up to ${STOP_TIMEOUT_S}s for recording to stop"
# Not recording, and the app answered: an unanswered /state is not a stop.
status=0
poll_state "$STOP_TIMEOUT_S" 2 state_is '.watchState != "recording"' || status=$?
case "$status" in
    0) ;;
    1) fail "watchState stayed 'recording' after Chrome quit — meeting-end not detected" ;;
    *) fail "$(state_why "$status" "whether the meeting end was detected after Chrome quit (the app crashed or hung?)")" ;;
esac

# --- assert: a non-silent app track was captured --------------------------

log "Waiting up to ${SIDECAR_TIMEOUT_S}s for the record-only sidecar"
SIDECAR=""
_find_sidecar() {
    SIDECAR="$(find "$RECORDINGS_DIR" -name '*_meta.json' -newer "$RUN_MARKER" 2>/dev/null | head -1)"
    [ -n "$SIDECAR" ]
}
poll_until "$SIDECAR_TIMEOUT_S" 1 _find_sidecar || fail "no record-only sidecar written under $RECORDINGS_DIR"
log "Sidecar: $SIDECAR"

# A browser meeting is detector-initiated; the consent prompt only gates it and
# does not make the recording user-initiated. This is the one lane that runs
# that path for real, so pin the label here rather than leaving it to unit
# tests that never see the consent hop.
SIDECAR_TRIGGER="$(jq -r '.trigger // "absent"' "$SIDECAR")"
[ "$SIDECAR_TRIGGER" = "auto" ] \
    || fail "consented browser meeting must be labelled trigger=auto (got: $SIDECAR_TRIGGER)"

APP_WAV="${SIDECAR%_meta.json}_app.wav"
[ -f "$APP_WAV" ] || fail "no _app.wav next to the sidecar ($APP_WAV)"

# Preserve the captured track + sidecar OUTSIDE the recordings dir so the
# on-exit sweep (CI-gated) doesn't delete them before CI uploads them for
# post-mortem — the whole point of this lane is "was there audio?".
cp "$APP_WAV" "/tmp/e2e-browser-$BROWSER-app.wav" 2>/dev/null || true
cp "$SIDECAR" "/tmp/e2e-browser-$BROWSER-meta.json" 2>/dev/null || true

log "Verdict on the captured app track:"
# Gate on SECONDS of audio, not on the fraction of the file that is audible.
# The recording keeps running after Chrome quits (grace period, then
# finalisation) and that tail varies run to run, so a ratio floor is really a
# threshold on recording length: measured here, the captured tone was identical
# across runs (31 active windows every time) while the ratio swung across a 0.5
# floor purely because one recording came out a second longer.
#
# `=` form is required for the negative threshold: ArgumentParser reads a bare
# `-50` after `--threshold-dbfs` as another flag and errors out.
"$MTCLI" wav-verdict "$APP_WAV" --threshold-dbfs=-50 --min-active-seconds=5 \
    || fail "the CATap did not capture enough of Chrome's browser-meeting audio (reason above)"

log "PASS ($BROWSER_LABEL): browser detection → RPC consent → non-silent CATap capture of the app track"
