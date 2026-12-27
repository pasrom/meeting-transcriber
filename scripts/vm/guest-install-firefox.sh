#!/bin/bash
# Runs INSIDE a disposable macOS test VM, as the logged-in user. Installs
# Firefox from a disk image into ~/Applications, checks that Mozilla signed
# it, turns its updater off and grants it the microphone in the VM's TCC
# databases (guest-seed-tcc.sh, through sudo), since no script can answer the
# microphone prompt macOS would show. Never run this on a real Mac.
#
# Usage: guest-install-firefox.sh DMG
#
# Exit: 0 installed, 1 a step failed, 2 usage.
set -euo pipefail

[ $# -eq 1 ] && [ -f "$1" ] || { echo "usage: $0 DMG" >&2; exit 2; }
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
app="$HOME/Applications/Firefox.app"
# Mozilla Corporation's Developer ID team.
mozilla='identifier "org.mozilla.firefox" and anchor apple generic and certificate leaf[subject.OU] = "43AQ936H96"'

mount="$(mktemp -d)"
hdiutil attach "$1" -nobrowse -readonly -quiet -mountpoint "$mount"
trap 'hdiutil detach "$mount" -quiet || true' EXIT
ditto "$mount/Firefox.app" "$app"
codesign --verify --deep --strict -R="$mozilla" "$app" \
    || { echo "$app is not signed by Mozilla" >&2; exit 1; }

# An enterprise policy from the user's defaults: no update in the middle of a run.
defaults write org.mozilla.firefox EnterprisePoliciesEnabled -bool true
defaults write org.mozilla.firefox DisableAppUpdate -bool true

sudo bash "$here/guest-seed-tcc.sh" --user "$(id -un)" --client org.mozilla.firefox --type bundle \
    --req "$mozilla" Microphone
echo "installed Firefox $(defaults read "$app/Contents/Info.plist" CFBundleShortVersionString)"
