#!/bin/bash
# Puts the pinned Firefox disk image (firefox-release.sh) on the VM host and
# prints its path, the one line on stdout, for run-gui-e2e.sh --firefox-dmg.
# A copy from an earlier run is used again, so a night without network does not
# fail the lane. Its checksum is compared every time, a download's before it
# gets its final name; a copy that does not match is deleted and fetched anew.
# Copies of other versions are deleted once the pinned one is there.
#
# Usage: fetch-firefox.sh [DIR]    default DIR: $MT_VM_ROOT/downloads
#
# Exit: 0 verified, 1 no file with the pinned checksum could be had.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=firefox-release.sh
source "$HERE/firefox-release.sh"
DIR="${1:-${MT_VM_ROOT:-/Users/Shared/mt-e2e-tart}/downloads}"
DMG="$DIR/Firefox-$FIREFOX_VERSION.dmg"
PARTIAL="$DMG.partial"

is_pinned() { echo "$FIREFOX_SHA256  $1" | shasum -a 256 -c - >/dev/null 2>&1; }

mkdir -p "$DIR"
if [ -f "$DMG" ] && ! is_pinned "$DMG"; then
    echo "$DMG does not have the pinned checksum; fetching it again" >&2
    rm -f "$DMG"
fi
if [ ! -f "$DMG" ]; then
    echo "fetching Firefox $FIREFOX_VERSION from $FIREFOX_URL" >&2
    curl -fsSL --proto '=https' --retry 3 --max-time 600 -o "$PARTIAL" "$FIREFOX_URL" \
        || { rm -f "$PARTIAL"; echo "the download failed and there is no verified copy in $DIR" >&2; exit 1; }
    is_pinned "$PARTIAL" \
        || { rm -f "$PARTIAL"; echo "the download is not the pinned Firefox $FIREFOX_VERSION (checksum differs)" >&2; exit 1; }
    mv -f "$PARTIAL" "$DMG"
fi
for other in "$DIR"/Firefox-*.dmg; do
    [ "$other" = "$DMG" ] || rm -f "$other"
done
echo "$DMG"
