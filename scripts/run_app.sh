#!/usr/bin/env bash
# Launch the Meeting Transcriber menu bar app.
# Builds an .app bundle so macOS APIs (notifications, etc.) work correctly.
#
# --build-only: Build the bundle but skip `open -W`. Used by the Pattern-C
#   E2E driver (scripts/e2e-app.sh) which deploys the bundle to a stable
#   path and launches it itself; opening the in-tree bundle there would
#   confuse macOS LaunchServices about which one to use for TCC.
#
# MT_SIGN_ADHOC=1: sign ad hoc (identity "-") with the same entitlements and no
#   provisioning profile, instead of a keychain certificate. For the VM lane
#   (.github/workflows/e2e-vm.yml), whose golden image grants by bundle
#   identifier, so any signature works, and whose job context cannot use the
#   runner's locked keychain. Grants made on a host to an ad hoc build do not
#   survive the next rebuild, so leave it unset everywhere else.

set -euo pipefail

BUILD_ONLY=false
for arg in "$@"; do
    case "$arg" in
        --build-only) BUILD_ONLY=true ;;
        *) echo "Unknown argument: $arg" >&2; exit 2 ;;
    esac
done

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TRANSCRIBER_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

SPM_DIR="$TRANSCRIBER_ROOT/app/MeetingTranscriber"
BUILD_BINARY="$SPM_DIR/.build/release/MeetingTranscriber"
APP_BUNDLE="$SPM_DIR/.build/MeetingTranscriber-Dev.app"
APP_MACOS="$APP_BUNDLE/Contents/MacOS"
APP_BINARY="$APP_MACOS/MeetingTranscriber"
INFO_PLIST="$SPM_DIR/Sources/Info.plist"
# shellcheck source=lib/bundle-ids.sh
source "$SCRIPT_DIR/lib/bundle-ids.sh"

# Always rebuild to pick up code changes
echo "Building Meeting Transcriber app..."
cd "$SPM_DIR"
SWIFT_BUILD_FLAGS=(-c release)
# Opt-in fault-injection build for the mic-device-change e2e lane only
# (scripts/e2e-app.sh --mic-device-change). Compiles the issue #379
# reproduction seam in MicCaptureHandler; never set for normal/release builds.
if [ -n "${MTT_FAULT_INJECTION:-}" ]; then
    SWIFT_BUILD_FLAGS+=(-Xswiftc -DE2E_FAULT_INJECTION)
    echo "  (fault-injection build: -DE2E_FAULT_INJECTION)"
fi
swift build "${SWIFT_BUILD_FLAGS[@]}"

# Which certificate to sign with, decided BEFORE the bundle is touched. Half of
# the answer is the certificate the previous build signed this bundle with,
# which lives in the main executable's embedded signature; the
# `cp "$BUILD_BINARY"` below replaces that executable with a freshly linked,
# ad-hoc signed one, after which there is no certificate left to read (measured,
# see choose_signing_identity). Reported further down, next to the codesign it
# feeds.
# shellcheck source=lib/signing.sh
source "$SCRIPT_DIR/lib/signing.sh"
if [ "${MT_SIGN_ADHOC:-0}" = 1 ]; then
    CHOSEN_IDENTITY="-"
    CHOSEN_IDENTITY_REASON="ad hoc, MT_SIGN_ADHOC=1"
    CHOSEN_IDENTITY_LISTING=""
    # No profile: its restricted entitlement on an ad hoc signature makes
    # macOS refuse to launch the app (lib/signing.sh).
    # shellcheck disable=SC2034  # read by profile_for in lib/signing.sh
    PROFILE_DIR=/var/empty
else
    choose_signing_identity "$APP_BUNDLE"
fi

# Assemble .app bundle
mkdir -p "$APP_MACOS"
# Use the dev bundle identifier to keep permissions separate from release.
cp "$INFO_PLIST" "$APP_BUNDLE/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $DEV_BUNDLE_ID" "$APP_BUNDLE/Contents/Info.plist"

# Inject version from VERSION file
APP_VERSION=$(cat "$TRANSCRIBER_ROOT/VERSION" | tr -d '[:space:]')
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $APP_VERSION" "$APP_BUNDLE/Contents/Info.plist"

# Inject git commit hash into Info.plist
GIT_HASH=$(git -C "$TRANSCRIBER_ROOT" rev-parse --short HEAD 2>/dev/null || echo "unknown")
/usr/libexec/PlistBuddy -c "Add :GitCommitHash string $GIT_HASH" "$APP_BUNDLE/Contents/Info.plist" 2>/dev/null || \
/usr/libexec/PlistBuddy -c "Set :GitCommitHash $GIT_HASH" "$APP_BUNDLE/Contents/Info.plist"

cp "$BUILD_BINARY" "$APP_BINARY"

# Licences for the app itself and the third-party code and weights this bundle
# redistributes. The dev app is not distributed, but scripts/e2e-app.sh deploys
# it, so keeping it identical to a release bundle is what makes an e2e run
# evidence about the thing users get. Fatal here, unlike the model below: a missing licence file in
# the repo is a repo bug, not an unreachable download.
# shellcheck source=lib/bundle-licenses.sh
source "$SCRIPT_DIR/lib/bundle-licenses.sh"
install_bundled_licenses "$APP_BUNDLE/Contents/Resources"

# LocalVQE echo-cancellation model, the same resources build_release.sh bundles,
# so the dev app (which scripts/e2e-app.sh deploys) can exercise the feature.
# Non-fatal here and fatal there: an unreachable download must not stop someone
# running the dev app for unrelated work. Stderr is deliberately not silenced —
# that is where a checksum mismatch reports itself, and "model unavailable"
# alone would hide a poisoned cache.
# shellcheck source=lib/localvqe-resources.sh
source "$SCRIPT_DIR/lib/localvqe-resources.sh"
if ! install_localvqe_resources "$APP_BUNDLE/Contents/Resources"; then
    echo "  WARNING: LocalVQE model unavailable; echo cancellation will find no model."
fi

# The ready-made hooks, as in a release. They are in the repository, so a failure
# here is a fault of the checkout and stops the build.
# shellcheck source=lib/bundled-hooks.sh
source "$SCRIPT_DIR/lib/bundled-hooks.sh"
install_bundled_hooks "$APP_BUNDLE"

# Code-sign so macOS keeps its permission grants across rebuilds.
# Uses SHA-1 hash to avoid "ambiguous identity" errors with duplicate names.
#
# Signing happens WITH the Homebrew entitlements, the same set build_release.sh
# uses: without them the dev build carries no entitlements at all, so anything
# gated on one behaves differently here than in a release build, notably the
# time-sensitive consent prompt (issue #543).
#
# Which certificate, and why, is choose_signing_identity's call: the one this
# bundle already carries, else the Developer ID, else the first the keychain
# lists, with a note that grants made against another certificate will not
# apply. TCC binds a grant to the certificate's leaf SHA-1, so say which rule
# chose and which certificate it is. Without this the build log shows only a
# hash, and the whole reason that choice exists is that the wrong certificate
# is invisible until the app silently records nothing.
if [ -n "$CHOSEN_IDENTITY" ]; then
    echo "  Signing identity: $CHOSEN_IDENTITY_REASON"
    printf '%s\n' "$CHOSEN_IDENTITY_LISTING" | sed 's/^/    /'
fi
# $DEV_ENTITLEMENTS is that same path, named once in the library so this build
# and any later re-sign of the deployed bundle cannot drift apart (issue #609).
prepare_signing "$APP_BUNDLE" "$DEV_ENTITLEMENTS" "$DEV_BUNDLE_ID" "$CHOSEN_IDENTITY"
if [ -n "$SIGNING_IDENTITY" ]; then
    # Failure is fatal and its stderr is kept. This used to be `2>/dev/null && echo`,
    # which hid both: a bad entitlements path left the bundle completely UNSIGNED
    # with no diagnostic, and every lane that rsyncs it then loses its TCC grants.
    codesign --force --sign "$SIGNING_IDENTITY" --entitlements "$SIGNING_ENTITLEMENTS" "$APP_BUNDLE" \
        || { echo "codesign failed for $APP_BUNDLE (identity $SIGNING_IDENTITY, entitlements $SIGNING_ENTITLEMENTS)" >&2; exit 1; }
    echo "  Signed with: $SIGNING_IDENTITY (+ entitlements)"
else
    # Not fatal: a contributor without any certificate can still run the app.
    # But not silent either. This used to die inside codesign by accident (the
    # keychain's `0 valid identities found` trailer handed the word `valid`
    # over as the identity), and an honest empty answer would otherwise pass
    # without a word, leaving a bundle that loses every TCC grant at the next
    # rebuild.
    echo "  WARNING: no codesigning identity in the keychain; this bundle is not signed"
    echo "  with a certificate. TCC binds its grants to that certificate, so without one"
    echo "  no grant made to this build survives the next rebuild."
fi
verify_signing "$APP_BUNDLE"

if [ "$BUILD_ONLY" = true ]; then
    echo "Bundle ready: $APP_BUNDLE"
    exit 0
fi

# One copy runs per data folder and bundle identifier, whichever worktree it was
# built in: a second one says that the app is already running and ends. That would look
# like this build while the old one runs, so stop here. It is left running, since
# it may be in the middle of a recording.
RUNNING_DEV_PIDS="$(pgrep -f "MeetingTranscriber-Dev.app/Contents/MacOS/MeetingTranscriber" || true)"
if [ -n "$RUNNING_DEV_PIDS" ]; then
    echo "ERROR: a dev app is already running, so this build was not started. Quit it from its menu, then run this again:" >&2
    for pid in $RUNNING_DEV_PIDS; do ps -o pid=,command= -p "$pid" >&2 || true; done
    exit 1
fi

echo "Starting Meeting Transcriber..."

# Launch via `open` so macOS LaunchServices properly registers the app
# (required for notification permissions, etc.).
# The app discovers the project root by walking up from the executable.
open -W "$APP_BUNDLE"
