#!/bin/bash
# Builds the golden image for GUI and live-recording e2e runs in a disposable
# macOS VM (Tart), on the Mac that hosts the VMs. Host side; no sudo, no admin.
#
#   1. clones the Cirrus Labs base image (macOS 27 "golden-gate", SIP already
#      disabled, Homebrew, guest agent for `tart exec`) into a work VM
#   2. boots it headless with no host audio and this folder shared read-only
#   3. runs guest-provision.sh inside: BlackHole 2ch as default input and
#      output, TCC rows for the dev app and the driver, screen lock off
#   4. shuts it down and renames it to the golden image
#
# Every job then clones the golden image (APFS copy on write, a second or
# two), runs, and deletes the clone (run-gui-e2e.sh).
#
# Usage: golden-build.sh --app PATH_TO_SIGNED_BUNDLE [--base IMAGE]
#   --app   any build signed with the identity the jobs will use; only its
#           designated requirement is read, the bundle itself is not copied in.
#   --base  an OCI reference (default; about 32 GB to download the first time)
#           or the name of a local, never-booted clone of it
#
# Run it as the user that will start the VMs, in that user's logged-in GUI
# session context (see lib.sh for why).
#
# Environment: TART (path to the tart binary), MT_VM_GOLDEN (image name,
# default mt-e2e-golden), MT_VM_CPU / MT_VM_MEMORY_MB.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=lib.sh
source "$HERE/lib.sh"

BASE="ghcr.io/cirruslabs/macos-golden-gate-base:latest"
APP=""
while [ $# -gt 0 ]; do
    case "$1" in
        --app) APP="$2"; shift 2 ;;
        --base) BASE="$2"; shift 2 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done
[ -d "$APP" ] || { echo "--app must name a signed .app bundle" >&2; exit 2; }
APP_REQ="$(designated_requirement "$APP")"
[ -n "$APP_REQ" ] || { echo "no designated requirement in $APP (unsigned?)" >&2; exit 1; }
log "app requirement: $APP_REQ"

WIP="$GOLDEN-wip"
wait_for_idle_ci
refuse_if_vm_running

"$TART" delete "$WIP" >/dev/null 2>&1 || true
log "cloning $BASE -> $WIP"
"$TART" clone "$BASE" "$WIP"
"$TART" set "$WIP" --cpu "$VM_CPU" --memory "$VM_MEMORY_MB"

trap 'stop_vm "$WIP"' EXIT
start_vm "$WIP" --dir "vm:$HERE:ro"
wait_for_guest "$WIP"

SHARE="/Volumes/My Shared Files/vm"
gexec "$WIP" /bin/bash "$SHARE/guest-provision.sh" --app-req "$APP_REQ"

log "verifying TCC rows"
gexec "$WIP" /bin/bash -c "sudo sqlite3 '/Library/Application Support/com.apple.TCC/TCC.db' \"SELECT service, client, auth_value FROM access WHERE client LIKE 'app.meetingtranscriber%' OR client LIKE '%sshd-keygen%' OR client LIKE '%guest-agent%'\""

log "shutting down"
gexec "$WIP" /usr/bin/sudo /sbin/shutdown -h now >/dev/null 2>&1 || true
wait "$VM_PID" 2>/dev/null || true
trap - EXIT

"$TART" delete "$GOLDEN" >/dev/null 2>&1 || true
"$TART" rename "$WIP" "$GOLDEN"
log "golden image ready: $GOLDEN"
"$TART" list
