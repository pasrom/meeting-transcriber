#!/usr/bin/env bash
# Live smoketest for the debug RPC server. Builds the dev app, launches it
# with MEETINGTRANSCRIBER_DEBUG_RPC=1, drives every endpoint via mt-cli, and
# asserts UI side-effects via window-size heuristics on the captured PNG.
#
# Useful before pushing RPC-related changes — catches things the in-process
# integration tests can't (real SwiftUI rendering, window routing, codesign).
#
# Usage: ./scripts/test_rpc.sh
#
# Exit 0 on success, non-zero on first failure.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SPM_DIR="$REPO_ROOT/app/MeetingTranscriber"
APP_BUNDLE="$SPM_DIR/.build/MeetingTranscriber-Dev.app"
APP_BINARY="$APP_BUNDLE/Contents/MacOS/MeetingTranscriber"
MT_CLI_DIR="$REPO_ROOT/tools/mt-cli"
MT_CLI_BIN="$MT_CLI_DIR/.build/debug/mt-cli"
TOKEN_FILE="$HOME/Library/Application Support/MeetingTranscriber/.rpc-token"

step() { printf "\n\033[1;34m==> %s\033[0m\n" "$1"; }
ok()   { printf "    \033[0;32m✓\033[0m %s\n" "$1"; }
fail() { printf "    \033[0;31m✗\033[0m %s\n" "$1"; exit 1; }

# --- Cleanup any prior dev instance so the rebuild picks up our binary. ---
step "Stopping any running dev app"
if pgrep -f MeetingTranscriber-Dev >/dev/null; then
    pkill -f MeetingTranscriber-Dev || true
    sleep 2
fi

# --- Build app + mt-cli. ---
step "Building app (release) + mt-cli (debug)"
(cd "$SPM_DIR" && swift build -c release >/dev/null)
ok "app built"
(cd "$MT_CLI_DIR" && swift build >/dev/null)
ok "mt-cli built"

# --- Assemble + sign bundle. ---
# Which certificate keeps this bundle's TCC grants (Screen Recording, which
# /screenshot below stands or falls with), decided BEFORE the cp: the copy
# replaces the executable whose signature carries half of the answer. Taking
# whatever the keychain listed first used to pick an Apple Development
# certificate on a machine that also holds the Developer ID the grants were
# made against, and the run died at /screenshot with "no window".
# shellcheck source=lib/signing.sh
source "$REPO_ROOT/scripts/lib/signing.sh"
choose_signing_identity "$APP_BUNDLE"
[ -n "$CHOSEN_IDENTITY" ] || fail "no codesigning identity in the keychain"
ok "signing identity: $CHOSEN_IDENTITY_REASON"
printf '%s\n' "$CHOSEN_IDENTITY_LISTING" | sed 's/^/      /'
cp "$SPM_DIR/.build/release/MeetingTranscriber" "$APP_BINARY"
# Through the shared helper: signing bare would strip the entitlements the
# bundle was built with, and this lane launches the bundle it signs (issue #609).
resign_deployed_bundle "$APP_BUNDLE" "$CHOSEN_IDENTITY" \
    || fail "codesign failed for $APP_BUNDLE (identity $CHOSEN_IDENTITY)"
ok "signed"

# Cleanup on exit. Armed before the launch, so an app that never binds the
# port is stopped too. The upload step's temp folder goes with it, however
# the run ends.
upload_tmp=""
trap 'pkill -f MeetingTranscriber-Dev 2>/dev/null || true; [ -z "$upload_tmp" ] || rm -rf "$upload_tmp"' EXIT

# --- Launch with env var. ---
step "Launching with MEETINGTRANSCRIBER_DEBUG_RPC=1"
MEETINGTRANSCRIBER_DEBUG_RPC=1 open -gj "$APP_BUNDLE"
# Poll for the listener instead of a fixed sleep.
for _ in $(seq 1 30); do
    if lsof -i :9876 >/dev/null 2>&1; then break; fi
    sleep 0.2
done
lsof -i :9876 >/dev/null 2>&1 || fail "server did not bind to :9876 within 6s"
ok "listening on :9876"

# curl with the app's bearer token. The header comes from a pipe, so the token is
# not in curl's arguments, which the process list shows.
rpc_curl() { curl -H @<(printf 'Authorization: Bearer %s\n' "$TOKEN") "$@"; }

# The app writes a new token at every start, once its listener is ready, so
# the port can be open a moment before the file holds this run's token (and
# the file left by an earlier run is still there). Re-read it until the
# server accepts it.
TOKEN=""
for _ in $(seq 1 30); do
    TOKEN=$(cat "$TOKEN_FILE" 2>/dev/null || true)
    [ -n "$TOKEN" ] && rpc_curl -sf --max-time 2 "http://127.0.0.1:9876/healthz" >/dev/null && break
    TOKEN=""
    sleep 0.2
done
[ -n "$TOKEN" ] || fail "the server never accepted the token in $TOKEN_FILE"
ok "token file accepted (chmod $(stat -f '%Lp' "$TOKEN_FILE"))"

# --- Endpoint roundtrips. ---
step "Auth gate"
code=$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:9876/healthz")
[ "$code" = "401" ] || fail "no-auth: expected 401 got $code"
ok "no-auth → 401"

code=$(curl -s -o /dev/null -w "%{http_code}" -H "Authorization: Bearer wrong" "http://127.0.0.1:9876/healthz")
[ "$code" = "401" ] || fail "wrong-token: expected 401 got $code"
ok "wrong-token → 401"

code=$(rpc_curl -s -o /dev/null -w "%{http_code}" -H "Origin: http://evil.example" "http://127.0.0.1:9876/healthz")
[ "$code" = "403" ] || fail "browser-origin: expected 403 got $code"
ok "browser-origin → 403"

step "mt-cli roundtrips"
"$MT_CLI_BIN" healthz | grep -q "^ok$" || fail "healthz output unexpected"
ok "healthz"

"$MT_CLI_BIN" state | python3 -c "
import json, sys
d = json.load(sys.stdin)
assert 'pipeline' in d and 'speakerDB' in d
e = d['engines']
assert e['active'] in ('whisperKit', 'parakeet'), f'bad active: {e[\"active\"]!r}'
assert 'modelVariant' in e['whisperKit']
assert 'customVocabularyPath' in e['parakeet']
" || fail "state JSON malformed"
ok "state JSON parses (incl. engines block)"

step "Action + screenshot loop"
"$MT_CLI_BIN" close-settings >/dev/null  # ensure clean idle
sleep 1

# Idle should be 503 (no large window).
out=$("$MT_CLI_BIN" screenshot /tmp/rpc-smoke-idle.png 2>&1 || true)
echo "$out" | grep -q "503" || fail "idle screenshot: expected 503, got: $out"
ok "idle → 503"

# Open Settings → screenshot should be a real PNG.
"$MT_CLI_BIN" open-settings >/dev/null
sleep 2
"$MT_CLI_BIN" screenshot /tmp/rpc-smoke-settings.png >/dev/null
size=$(stat -f '%z' /tmp/rpc-smoke-settings.png)
[ "$size" -gt 5000 ] || fail "settings screenshot too small ($size bytes)"
dim=$(file /tmp/rpc-smoke-settings.png | grep -oE '[0-9]+ x [0-9]+' | head -1)
ok "settings → PNG $dim, $size bytes"

# Close Settings → back to 503.
"$MT_CLI_BIN" close-settings >/dev/null
sleep 1
out=$("$MT_CLI_BIN" screenshot /tmp/rpc-smoke-after-close.png 2>&1 || true)
echo "$out" | grep -q "503" || fail "after-close: expected 503, got: $out"
ok "close → 503 again"

step "UI tree (accessibility) inspection"
"$MT_CLI_BIN" open-settings >/dev/null
sleep 2

# Settings window → a real, non-empty accessibility tree. The identifier
# count is informational (reveals whether SwiftUI surfaces our
# .accessibilityIdentifier calls in-process) and never fails the run.
"$MT_CLI_BIN" ui-tree --window settings | python3 -c "
import json, sys
t = json.load(sys.stdin)
assert isinstance(t, dict), 'tree root must be a JSON object'
assert 'role' in t and 'children' in t, f'missing keys: {sorted(t)}'
assert isinstance(t['children'], list) and t['children'], 'settings window tree has no children'
ids = []
def walk(n):
    if n.get('identifier'):
        ids.append(n['identifier'])
    for c in n.get('children', []):
        walk(c)
walk(t)
print(f'    ui-tree carries {len(ids)} identifier(s): {sorted(set(ids))[:8]}', file=sys.stderr)
" || fail "ui-tree settings JSON malformed or empty"
ok "ui-tree settings → non-empty accessibility tree"

# A PII window stays off the surface (mirrors the /screenshot allowlist).
out=$("$MT_CLI_BIN" ui-tree --window speaker-naming 2>&1 || true)
echo "$out" | grep -q "403" || fail "ui-tree disallowed window: expected 403, got: $out"
ok "ui-tree speaker-naming → 403"

step "UI press (accessibility action) — the PoC verification"

# Read record-only, press the toggle, assert /state flips. This is the whole
# point of the slice: does an in-process accessibilityPerformPress() actually
# fire the SwiftUI action behind the AppKit-bridged toggle? The assertion is the
# effect in /state, not the returned `dispatched` flag.
read_record_only() {
    "$MT_CLI_BIN" state \
        | python3 -c "import json,sys; print(json.load(sys.stdin)['settings']['recording']['recordOnly'])"
}
# The window opens on the pane it was left on, and only General has the toggle.
"$MT_CLI_BIN" ui-press settings-tab-general --window settings --via click >/dev/null \
    || fail "ui-press settings-tab-general failed"
for _ in $(seq 1 8); do
    # Read first: grep -q leaving early would fail the pipe.
    tree=$("$MT_CLI_BIN" ui-tree --window settings)
    grep -q recordOnlyToggle <<<"$tree" && break
    sleep 1
done
before=$(read_record_only)
[ -n "$before" ] || fail "could not read settings.recording.recordOnly from /state"
"$MT_CLI_BIN" ui-press recordOnlyToggle --window settings >/dev/null \
    || fail "ui-press recordOnlyToggle failed"
sleep 1
after=$(read_record_only)
[ "$before" != "$after" ] \
    || fail "ui-press did not flip recordOnly (before=$before after=$after) — in-process press did not fire the SwiftUI action"
ok "ui-press recordOnlyToggle → recordOnly $before → $after (in-process press fires the SwiftUI action)"

# Press again to restore the original state — leave no persistent side effect.
"$MT_CLI_BIN" ui-press recordOnlyToggle --window settings >/dev/null \
    || fail "ui-press restore failed"
sleep 1
restored=$(read_record_only)
[ "$restored" = "$before" ] \
    || fail "ui-press restore did not return recordOnly to $before (got $restored)"
ok "ui-press restore → recordOnly back to $before"

# An identifier off the press allowlist → 403 (the pressable surface is a
# reviewed allowlist, not "any control in the window").
out=$("$MT_CLI_BIN" ui-press someOtherControl --window settings 2>&1 || true)
echo "$out" | grep -q "403" || fail "ui-press disallowed id: expected 403, got: $out"
ok "ui-press disallowed id → 403"

# A PII window stays off the surface (mirrors the /ui/tree allowlist).
out=$("$MT_CLI_BIN" ui-press recordOnlyToggle --window speaker-naming 2>&1 || true)
echo "$out" | grep -q "403" || fail "ui-press disallowed window: expected 403, got: $out"
ok "ui-press speaker-naming → 403"

# Press the About tab and confirm its detail pane actually opened. "GitHub" is
# the marker (not "About") because the sidebar row's own label is always in
# the tree regardless of which pane is selected — "GitHub" only exists inside
# the About detail content, so it only appears once that pane is showing.
# --via click: a sidebar row is a List(selection:) row, which accepts a plain
# ax press and reports it ran without actually selecting itself (see
# DebugRPCServer+UIPress.swift's uiPressAllowedIdentifiers comment).
"$MT_CLI_BIN" ui-press settings-tab-about --window settings --via click >/dev/null \
    || fail "ui-press settings-tab-about failed"
about_visible=false
for _ in $(seq 1 8); do
    tree=$("$MT_CLI_BIN" ui-tree --window settings)
    if echo "$tree" | grep -q "GitHub"; then
        about_visible=true
        break
    fi
    sleep 1
done
[ "$about_visible" = true ] || fail "About pane not shown after pressing settings-tab-about"
ok "ui-press settings-tab-about → About pane shown"

"$MT_CLI_BIN" close-settings >/dev/null
sleep 1

step "Speaker DB mutation routes"

probe_name="rpc-smoketest-$$"
followup_name="rpc-smoketest-$$-renamed"

# rename of a non-existent speaker → 404 (mt-cli exits non-zero).
out=$("$MT_CLI_BIN" rename-speaker "$probe_name" "$followup_name" 2>&1 || true)
echo "$out" | grep -q "404" || fail "rename of missing speaker: expected 404, got: $out"
ok "rename missing → 404"

# delete of a non-existent speaker → 404.
out=$("$MT_CLI_BIN" delete-speaker "$probe_name" 2>&1 || true)
echo "$out" | grep -q "404" || fail "delete of missing speaker: expected 404, got: $out"
ok "delete missing → 404"

# merge with non-existent source → 404.
out=$("$MT_CLI_BIN" merge-speakers "$probe_name" "$followup_name" 2>&1 || true)
echo "$out" | grep -q "404" || fail "merge missing → expected 404, got: $out"
ok "merge missing → 404"

# Malformed payload → 400.
code=$(rpc_curl -s -o /dev/null -w "%{http_code}" \
    -X POST -H "Content-Type: application/json" \
    -d 'not-json' "http://127.0.0.1:9876/action/renameSpeaker")
[ "$code" = "400" ] || fail "bad JSON: expected 400 got $code"
ok "bad JSON → 400"

step "Cache invalidation roundtrip (seed → rename → delete via knownSpeakerNames)"

seed_name="rpc-smoketest-$$-seed"
rename_target="rpc-smoketest-$$-renamed"

"$MT_CLI_BIN" seed-speaker "$seed_name" >/dev/null
"$MT_CLI_BIN" state | python3 -c "
import json, sys
d = json.load(sys.stdin)
names = d['speakerDB']['knownSpeakerNames']
assert '$seed_name' in names, f'seed missing from cache: {names}'
" || fail "seed not reflected in knownSpeakerNames"
ok "seed → cache updated"

"$MT_CLI_BIN" rename-speaker "$seed_name" "$rename_target" >/dev/null
"$MT_CLI_BIN" state | python3 -c "
import json, sys
d = json.load(sys.stdin)
names = d['speakerDB']['knownSpeakerNames']
assert '$rename_target' in names and '$seed_name' not in names, f'rename not in cache: {names}'
" || fail "rename not reflected in knownSpeakerNames"
ok "rename → cache updated"

"$MT_CLI_BIN" delete-speaker "$rename_target" >/dev/null
"$MT_CLI_BIN" state | python3 -c "
import json, sys
d = json.load(sys.stdin)
names = d['speakerDB']['knownSpeakerNames']
assert '$rename_target' not in names, f'delete not reflected: {names}'
" || fail "delete not reflected in knownSpeakerNames"
ok "delete → cache updated"

step "Upload, transcribe by upload ID, upload deleted"

# With real curl, the client this route is for. A one-second silent WAV keeps
# the job small and leaves no meeting worth keeping in the output folder; it
# may end in error (nothing to transcribe), and the upload must be gone either
# way. A failed upload job offers no Retry and stays listed in the dev app,
# across relaunches, until it is dismissed by hand; each run adds one. The
# transcript itself is asserted by `e2e-app.sh --upload`, against the
# production model.
UPLOADS_DIR="$HOME/Library/Application Support/MeetingTranscriber/uploads"
upload_tmp=$(mktemp -d /tmp/rpc-smoke-upload.XXXXXX)
python3 - "$upload_tmp/silence.wav" <<'PY'
import sys, wave
with wave.open(sys.argv[1], "wb") as w:
    w.setnchannels(1)
    w.setsampwidth(2)
    w.setframerate(16000)
    w.writeframes(b"\0\0" * 16000)
PY
head -c $((2 * 1024 * 1024)) /dev/zero >"$upload_tmp/big.wav"

code=$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "Authorization: Bearer wrong" \
    --data-binary @"$upload_tmp/big.wav" "http://127.0.0.1:9876/v1/upload?filename=big.wav")
[ "$code" = "401" ] || fail "2 MiB upload with a wrong token: expected 401 got $code"
ok "2 MiB upload, wrong token → 401 (the body was drained, not reset)"

answer=$(rpc_curl -s -X POST -H "Content-Type: application/octet-stream" \
    --data-binary @"$upload_tmp/silence.wav" "http://127.0.0.1:9876/v1/upload?filename=rpc-smoke.wav")
upload_id=$(printf '%s' "$answer" | python3 -c "import json,sys; print(json.load(sys.stdin)['uploadID'])") \
    || fail "upload: no uploadID in $answer"
stored="$UPLOADS_DIR/$upload_id.wav"
[ -f "$stored" ] || fail "upload: no stored file at $stored"
[ "$(stat -f '%Lp' "$stored")" = "600" ] || fail "upload: stored file mode $(stat -f '%Lp' "$stored"), expected 600"
[ "$(stat -f '%z' "$stored")" = "$(stat -f '%z' "$upload_tmp/silence.wav")" ] || fail "upload: stored size differs from the sent file"
ok "upload → 200, stored as $upload_id.wav, mode 600"

status=$(rpc_curl -s -X POST -H "Content-Type: application/json" \
    -d "{\"uploadID\":\"$upload_id\",\"maxWaitSeconds\":0}" "http://127.0.0.1:9876/v1/transcribe")
job_id=$(printf '%s' "$status" | python3 -c "import json,sys; print(json.load(sys.stdin)['jobID'])") \
    || fail "transcribe by upload ID: no job in $status"
ok "transcribe by upload ID → job $job_id"

state=""
for _ in $(seq 1 300); do
    state=$(rpc_curl -s "http://127.0.0.1:9876/v1/jobs/$job_id" \
        | python3 -c "import json,sys; print(json.load(sys.stdin)['state'])" 2>/dev/null || true)
    case "$state" in done|error) break ;; esac
    sleep 1
done
case "$state" in done|error) ;; *) fail "upload job $job_id did not finish within 300s (state: $state)" ;; esac
[ ! -e "$stored" ] || fail "upload still stored after its job ended in $state: $stored"
ok "job ended in $state, upload deleted"

code=$(rpc_curl -s -o /dev/null -w "%{http_code}" -X POST -H "Content-Type: application/json" \
    -d "{\"uploadIDs\":[\"$(printf '%032d' 0)\"]}" "http://127.0.0.1:9876/v1/jobs")
[ "$code" = "404" ] || fail "unknown upload ID: expected 404 got $code"
ok "unknown upload ID → 404"

step "All checks passed"
