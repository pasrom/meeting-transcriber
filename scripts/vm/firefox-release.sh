# shellcheck shell=bash
# The Firefox the VM's firefox lane runs: the official Mozilla release for
# macOS, pinned by version and by the checksum Mozilla publishes in the
# release's SHA256SUMS. Sourced by run-gui-e2e.sh, which refuses any other
# file, and by fetch-firefox.sh, which gets it. To move to a newer release
# change version and checksum together (.github/workflows/e2e-firefox.yml says
# where the checksum is).
# shellcheck disable=SC2034  # read by the scripts that source this
FIREFOX_VERSION=162.0.2
FIREFOX_SHA256=ee89a010cdb8febbc9883fa48b690f5c301971a0ea40050920242a50bacb62e6
FIREFOX_URL="https://archive.mozilla.org/pub/firefox/releases/$FIREFOX_VERSION/mac/en-US/Firefox%20$FIREFOX_VERSION.dmg"
