#!/bin/bash
# Runs the GUI e2e scenario against the dev app inside a throwaway clone of the
# golden image (golden-build.sh), on the Mac that hosts the VMs. Host side; no
# sudo, no admin. Clone, boot, install, allow notifications, launch, drive,
# collect, delete: nothing the run does survives it, and the host's own TCC,
# audio devices and dev app are never touched.
#
# Usage: run-gui-e2e.sh --app PATH_TO_SIGNED_BUNDLE --repo PATH_TO_CHECKOUT
#                       [--out DIR] [--keep] [-- SCENARIO_ARGS...]
#   --app    the dev app to test; it must satisfy the requirement the golden
#            image was seeded with (any signature by default, the same
#            identity with golden-build.sh --designated), or every TCC row is
#            ignored and the permission check reports it
#   --repo   a checkout with scripts/ and the test fixtures; copied into the VM
#   --out    where the run's evidence goes (default ./vm-e2e-out)
#   --keep   leave the clone stopped instead of deleting it (for debugging)
#   --lane   gui (default): scripts/e2e-gui-scenario.sh
#            live: scripts/e2e-app.sh --no-build (meeting simulator through
#            BlackHole); needs network in the VM for the speech models
#            unless the golden image was built with --models
#   --models-out DIR
#            after the lane, copy the app's model caches out of the VM into
#            DIR, as input for golden-build.sh --models
#
# Exit: the scenario's exit code; 1 when the VM or the app did not come up.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$HERE/lib.sh"

APP="" REPO="" OUT="$PWD/vm-e2e-out" KEEP=false LANE=gui MODELS_OUT=""
while [ $# -gt 0 ]; do
    case "$1" in
        --app) APP="$2"; shift 2 ;;
        --repo) REPO="$2"; shift 2 ;;
        --out) OUT="$2"; shift 2 ;;
        --keep) KEEP=true; shift ;;
        --lane) LANE="$2"; shift 2 ;;
        --models-out) MODELS_OUT="$2"; shift 2 ;;
        --) shift; break ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done
[ -d "$APP" ] && [ -d "$REPO/scripts" ] || { echo "usage: $0 --app BUNDLE --repo CHECKOUT" >&2; exit 2; }
mkdir -p "$OUT"

NAME="mt-e2e-run-$(date +%Y%m%d-%H%M%S)-$$"
mkdir -p "$MT_VM_ROOT/runs"
STAGE="$(mktemp -d "$MT_VM_ROOT/runs/$NAME.XXXX")"
# shellcheck disable=SC2329  # run by the EXIT trap
cleanup() {
    stop_vm "$NAME"
    if $KEEP; then log "kept $NAME"; else "$TART" delete "$NAME" >/dev/null 2>&1 || true; log "deleted $NAME"; fi
    rm -rf "$STAGE"
}

trap 'rm -rf "$STAGE"' EXIT

# Only what the run needs goes in: the bundle and the scripts plus fixtures.
ditto "$APP" "$STAGE/MeetingTranscriber-Dev.app"
cp "$HERE/guest-seed-notifications.sh" "$STAGE/"
APP_REQ="$(designated_requirement "$APP")"
BUNDLE_ID="$(bundle_id "$APP")"
rsync -a --copy-links --exclude .git --exclude .build --exclude node_modules "$REPO/" "$STAGE/repo/"

wait_for_idle_ci
refuse_if_vm_running
log "cloning $GOLDEN -> $NAME"
"$TART" clone "$GOLDEN" "$NAME"
trap cleanup EXIT
SHARES=(--dir "payload:$STAGE:ro")
if [ -n "$MODELS_OUT" ]; then
    mkdir -p "$MODELS_OUT"
    SHARES+=(--dir "models-out:$(cd "$MODELS_OUT" && pwd)")
fi
start_vm "$NAME" "${SHARES[@]}"
wait_for_guest "$NAME"

G() { gexec "$NAME" "$@"; }
SHARE="/Volumes/My Shared Files/payload"
G /bin/bash -c "mkdir -p ~/Applications && rm -rf ~/Applications/MeetingTranscriber-Dev.app ~/repo \
    && ditto '$SHARE/MeetingTranscriber-Dev.app' ~/Applications/MeetingTranscriber-Dev.app \
    && ditto '$SHARE/repo' ~/repo"
G /bin/bash -c 'codesign -dv ~/Applications/MeetingTranscriber-Dev.app 2>&1 | grep -E "^(Identifier|Authority|TeamIdentifier)="' | tee "$OUT/app-signature.txt"
# shellcheck disable=SC2016  # expanded by the guest's shell
G /bin/bash -c 'S=/opt/homebrew/bin/SwitchAudioSource; echo "input: $($S -t input -c)"; echo "output: $($S -t output -c)"' \
    | tee "$OUT/audio-devices.txt"

# Notifications are allowed per run rather than in the golden image: usernoted
# drops the entry of an app that is not installed yet (guest-seed-notifications.sh).
G /bin/bash "$SHARE/guest-seed-notifications.sh" --bundle-id "$BUNDLE_ID" \
    --path /Users/admin/Applications/MeetingTranscriber-Dev.app --req "$APP_REQ"

log "launching the dev app with the debug RPC server"
G /usr/bin/open -n "/Users/admin/Applications/MeetingTranscriber-Dev.app" --env MEETINGTRANSCRIBER_DEBUG_RPC=1
# Expanded by the guest's shell, not here.
# shellcheck disable=SC2016
RPC='TOKEN="$(cat ~/Library/Application\ Support/MeetingTranscriber/.rpc-token 2>/dev/null)"; curl -s -m 10 -H "Authorization: Bearer $TOKEN" http://127.0.0.1:9876'
up=false
for _ in $(seq 1 60); do
    if [ "$(G /bin/bash -c "$RPC/healthz" 2>/dev/null)" = ok ]; then up=true; break; fi
    sleep 2
done
$up || { log "RPC did not come up"; G /bin/bash -c 'pgrep -fl MeetingTranscriber' || true; exit 1; }
log "RPC healthy"
# The permission health check runs shortly after launch; until then every
# field reads "unknown".
for _ in $(seq 1 30); do
    G /bin/bash -c "$RPC/state" >"$OUT/state-after-launch.json"
    grep -q '"microphone" *: *"unknown"' "$OUT/state-after-launch.json" || break
    sleep 1
done
python3 -c 'import json,sys; s=json.load(open(sys.argv[1])); print(json.dumps(s.get("permissionHealth"), indent=2))' \
    "$OUT/state-after-launch.json" | tee "$OUT/permission-health.json"

# pipefail is on, so the pipeline's status is the lane's unless tee fails.
rc=0
case "$LANE" in
    gui)
        log "running scripts/e2e-gui-scenario.sh $*"
        G /bin/bash -lc "cd ~/repo && bash scripts/e2e-gui-scenario.sh $*" 2>&1 | tee "$OUT/scenario.log" || rc=$?
        ;;
    live)
        # e2e-app.sh launches the app itself; the instance started above for
        # the permission check is quit by it (--quit-foreign-app).
        log "running scripts/e2e-app.sh --no-build --quit-foreign-app $*"
        G /bin/bash -lc "cd ~/repo && bash scripts/e2e-app.sh --no-build --quit-foreign-app $*" 2>&1 | tee "$OUT/live.log" || rc=$?
        ;;
    *) echo "unknown lane: $LANE" >&2; rc=2 ;;
esac
G /bin/bash -c "$RPC/state" >"$OUT/state-after-run.json" || true
if [ -n "$MODELS_OUT" ]; then
    log "copying the model caches out to $MODELS_OUT"
    # shellcheck disable=SC2016  # expanded by the guest's shell
    G /bin/bash -c 'A="$HOME/Library/Application Support"; cd "$A" && for d in MeetingTranscriber/huggingface FluidAudio; do
        [ -d "$d" ] && mkdir -p "/Volumes/My Shared Files/models-out/$(dirname "$d")" \
            && rsync -a --delete "$d/" "/Volumes/My Shared Files/models-out/$d/"; done; du -sh "/Volumes/My Shared Files/models-out"/*'
fi
G /bin/bash -c 'screencapture -x /tmp/vm-screen.png && base64 -i /tmp/vm-screen.png' 2>/dev/null \
    | base64 -d >"$OUT/screen-after-run.png" 2>/dev/null || true
log "lane $LANE exit $rc; evidence in $OUT"
exit "$rc"
