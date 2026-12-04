#!/bin/bash
# Runs INSIDE the disposable test VM while its golden image is being built
# (scripts/vm/golden-build.sh runs it once from a read-only shared folder). Never run it on a
# real Mac: it installs an audio driver, changes the default input device and
# writes the TCC databases.
#
# It turns a stock Cirrus Labs macOS base image (SIP already disabled there,
# user admin with passwordless sudo, auto-login) into a host the dev app and the
# out-of-process test driver can run on without a single prompt:
#   1. BlackHole 2ch as the default input, so the app has a microphone to bind
#      to. The default output stays on the VM's virtual sound device, which
#      leads nowhere (the VM runs with --no-audio, so no host audio goes in or
#      out): the microphone hears silence, as on the self-hosted runner, and
#      the app track comes from the process tap alone. With the output on
#      BlackHole too, every simulator word reached the microphone and the app
#      flagged 100 % speaker bleed (measured); the --mic-only lane routes the
#      output into BlackHole itself when it wants that.
#   2. TCC rows for the dev app (keyed on its bundle id, with the code
#      requirement golden-build.sh passes) and for the processes the driver
#      runs under.
#   3. Speech models (with --models): the app's WhisperKit and FluidAudio
#      caches, so a live-lane run loads them from disk instead of downloading.
#   4. Screen lock and screen saver off, so a locked session never hides the
#      app's windows from the Accessibility API.
#
# Usage: guest-provision.sh --bundle-id ID --app-req 'code requirement'
#                           [--models DIR]
# The requirement comes from the host: `identifier "<bundle id>"` by default,
# or the bundle's designated requirement (golden-build.sh --designated), so no
# signing material enters the VM.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_REQ=""
BUNDLE_ID=""
MODELS=""
while [ $# -gt 0 ]; do
    case "$1" in
        --app-req) APP_REQ="$2"; shift 2 ;;
        --bundle-id) BUNDLE_ID="$2"; shift 2 ;;
        --models) MODELS="$2"; shift 2 ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done
[ -n "$APP_REQ" ] && [ -n "$BUNDLE_ID" ] || { echo "--bundle-id and --app-req are required" >&2; exit 2; }
USER_NAME="$(stat -f %Su /dev/console)"
[ "$USER_NAME" != root ] || { echo "nobody is logged in at the console" >&2; exit 1; }
export PATH="/opt/homebrew/bin:$PATH" HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_CLEANUP=1

echo "== guest"
sw_vers
csrutil status
echo "console user: $USER_NAME"

echo "== 1. BlackHole as default input"
if ! system_profiler SPAudioDataType 2>/dev/null | grep -q 'BlackHole 2ch'; then
    brew install --cask blackhole-2ch
    sudo killall coreaudiod || true
    sleep 5
fi
command -v SwitchAudioSource >/dev/null || brew install switchaudio-osx
SwitchAudioSource -t input -s "BlackHole 2ch"
echo "input:  $(SwitchAudioSource -t input -c)"
echo "output: $(SwitchAudioSource -t output -c)"

echo "== 2. TCC rows"
seed() { sudo bash "$HERE/guest-seed-tcc.sh" --user "$USER_NAME" "$@"; }
# The dev app: everything the permission health check reports, plus the
# Downloads folder its default output goes to.
seed --client "$BUNDLE_ID" --type bundle --req "$APP_REQ" \
    Microphone AudioCapture ScreenCapture Accessibility SystemPolicyDownloadsFolder
# The driver. TCC charges a process to its responsible process: a command
# over SSH to sshd-keygen-wrapper, a command through `tart exec` to the guest
# agent. Both get what gui-drive.swift and the e2e scripts need: Accessibility
# (AX and posting key events), Input Monitoring, Screen Recording (evidence
# screenshots) and file access for reading the app's output under ~/Downloads.
# TCC matches a path client on the resolved binary, so the Homebrew symlink is
# resolved to its Cellar path (which the base image's own rows use too). No
# requirement, like those rows: the agent is replaced with every Homebrew
# upgrade, and this is a throwaway VM.
for agent in /usr/libexec/sshd-keygen-wrapper /opt/homebrew/bin/tart-guest-agent; do
    [ -e "$agent" ] || continue
    seed --client "$(realpath "$agent")" --type path --req '' \
        Accessibility PostEvent ListenEvent ScreenCapture SystemPolicyAllFiles SystemPolicyDownloadsFolder
done

echo "== 3. speech models"
if [ -n "$MODELS" ]; then
    mkdir -p "$HOME/Library/Application Support"
    rsync -a "$MODELS/" "$HOME/Library/Application Support/"
    du -sh "$HOME/Library/Application Support/MeetingTranscriber/huggingface" \
        "$HOME/Library/Application Support/FluidAudio" 2>/dev/null || true
else
    echo "none (--models not given); live-lane runs download them"
fi

echo "== 4. screen lock and screen saver off"
defaults -currentHost write com.apple.screensaver idleTime -int 0
sudo sysadminctl -screenLock off -password admin 2>&1 || true
sudo pmset -a displaysleep 0 sleep 0 2>&1 || true

echo "== done"
