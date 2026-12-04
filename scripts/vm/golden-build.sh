#!/bin/bash
# Builds the golden image for GUI and live-recording e2e runs in a disposable
# macOS VM (Tart), on the Mac that hosts the VMs. Host side; no sudo, no admin.
#
#   1. clones the Cirrus Labs base image (macOS 27 "golden-gate", SIP already
#      disabled, Homebrew, guest agent for `tart exec`) into a work VM
#   2. boots it headless with no host audio and this folder shared read-only
#   3. runs guest-provision.sh inside: BlackHole 2ch as default input, TCC
#      rows for the dev app and the driver, the speech models (--models),
#      screen lock off
#   4. shuts it down and renames it to the golden image
#
# Every job then clones the golden image (APFS copy on write, a second or
# two), runs, and deletes the clone (run-gui-e2e.sh).
#
# Usage: golden-build.sh --app PATH_TO_BUNDLE [--base IMAGE] [--models DIR]
#                        [--designated]
#   --app   a build of the dev app; only its bundle id (and with --designated
#           its designated requirement) is read, the bundle is not copied in.
#   --designated
#           seed the TCC rows with the app's designated requirement, so only
#           builds signed by the same identity get the grants. By default the
#           rows require only the bundle identifier, which any signature
#           satisfies: measured, a Developer ID build and an ad hoc build of
#           the same app were both healthy against such rows, while the ad hoc
#           build against designated-requirement rows was denied. One image
#           then serves a Developer ID build, a self-hosted CI identity and an
#           ad hoc build alike; acceptable because the VM is thrown away and
#           runs nothing but the build under test.
#   --base  an OCI reference (default; about 32 GB to download the first time)
#           or the name of a local, never-booted clone of it
#   --models a folder with the app's speech model caches, laid out as under
#           ~/Library/Application Support (MeetingTranscriber/huggingface,
#           FluidAudio); copied into the image so a live-lane run downloads
#           nothing. run-gui-e2e.sh --lane live --models-out DIR produces it.
#
# Run it as the user that will start the VMs, in that user's logged-in GUI
# session context (see lib.sh for why).
#
# Environment: MT_VM_ROOT (default /Users/Shared/mt-e2e-tart), TART (path to
# the tart binary), TART_HOME, MT_VM_GOLDEN (image name, default
# mt-e2e-golden), MT_VM_CPU / MT_VM_MEMORY_MB, MT_VM_IGNORE_CI (see lib.sh).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$HERE/lib.sh"

BASE="ghcr.io/cirruslabs/macos-golden-gate-base:latest"
APP="" MODELS="" DESIGNATED=false
while [ $# -gt 0 ]; do
    case "$1" in
        --app) APP="$2"; shift 2 ;;
        --base) BASE="$2"; shift 2 ;;
        --models) MODELS="$2"; shift 2 ;;
        --designated) DESIGNATED=true; shift ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done
[ -d "$APP" ] || { echo "--app must name an .app bundle" >&2; exit 2; }
BUNDLE_ID="$(bundle_id "$APP")"
if $DESIGNATED; then
    APP_REQ="$(designated_requirement "$APP")"
    [ -n "$APP_REQ" ] || { echo "no designated requirement in $APP (unsigned?)" >&2; exit 1; }
else
    APP_REQ="identifier \"$BUNDLE_ID\""
fi
log "app requirement: $APP_REQ"

WIP="$GOLDEN-wip"
wait_for_idle_ci
refuse_if_vm_running

"$TART" delete "$WIP" >/dev/null 2>&1 || true
log "cloning $BASE -> $WIP"
"$TART" clone "$BASE" "$WIP"
"$TART" set "$WIP" --cpu "$VM_CPU" --memory "$VM_MEMORY_MB"

trap 'stop_vm "$WIP"' EXIT
SHARES=(--dir "vm:$HERE:ro")
PROVISION_ARGS=(--bundle-id "$BUNDLE_ID" --app-req "$APP_REQ")
if [ -n "$MODELS" ]; then
    [ -d "$MODELS" ] || { echo "--models must name a folder" >&2; exit 2; }
    SHARES+=(--dir "models:$(cd "$MODELS" && pwd):ro")
    PROVISION_ARGS+=(--models "$GUEST_SHARES/models")
fi
start_vm "$WIP" "${SHARES[@]}"
wait_for_guest "$WIP"

SHARE="$GUEST_SHARES/vm"
gexec "$WIP" /bin/bash "$SHARE/guest-provision.sh" "${PROVISION_ARGS[@]}"

log "verifying TCC rows"
gexec "$WIP" /bin/bash -c "sudo sqlite3 '/Library/Application Support/com.apple.TCC/TCC.db' \"SELECT service, client, auth_value FROM access WHERE client = '$BUNDLE_ID' OR client LIKE '%sshd-keygen%' OR client LIKE '%guest-agent%'\""

log "shutting down"
gexec "$WIP" /usr/bin/sudo /sbin/shutdown -h now >/dev/null 2>&1 || true
# Let the guest finish its own shutdown (it flushes the provisioned files);
# force it off only after two minutes, so a guest that never powers off cannot
# hold the host's VM slot.
for _ in $(seq 1 120); do kill -0 "$VM_PID" 2>/dev/null || break; sleep 1; done
stop_vm "$WIP" 0
trap - EXIT

"$TART" delete "$GOLDEN" >/dev/null 2>&1 || true
"$TART" rename "$WIP" "$GOLDEN"
log "golden image ready: $GOLDEN"
"$TART" list
