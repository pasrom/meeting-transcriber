#!/usr/bin/env bash
# Checks on the finished DMG, the file users download, before it is published.
# Used by .github/workflows/release.yml.
#
# Usage: ./scripts/shipped-app-check.sh <dmg> <version> published|unpublished
#
# The other release checks read the signature of the bundle the DMG was made
# from. This one mounts the DMG read-only and takes the app out of it:
#
#   Gatekeeper      `spctl` accepts the app and the DMG, both as "Notarized
#                   Developer ID". Its answer is printed on every build and
#                   judged only for `published`: other builds are not notarized
#                   by the time this runs, or are signed ad hoc.
#   architecture    the program holds arm64, the only one the app supports.
#   minimum macOS   Info.plist and the program both state the version of the
#                   committed Info.plist. macOS reads the first to decide
#                   whether the app may open, the loader the second.
#   version         Info.plist states <version>.
#   hooks           the ready-made hooks are in it, unchanged and executable.
#   start           the app is alive after a fixed time and has recorded its
#                   start: the liveness marker (AppPaths.livenessMarker), the
#                   first thing it writes, names its process. Then that
#                   process is ended, by its id.
#
# Every check runs even when an earlier one failed, so one run names all that
# is wrong; only the start is left out of a DMG without an app.
#
# The started app is the real one and uses the real data folder of the account,
# so outside CI the script refuses to run.
#
# What it cannot see: the first-open dialog and App Translocation, which macOS
# applies to a quarantined download only, any permission, and a macOS older
# than the runner's.
#
# The functions are sourced by scripts/tests/test_shipped_app_check.sh; main
# runs only when the file is executed.

set -euo pipefail

SHIPPED_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/launch-app.sh
source "$SHIPPED_SCRIPT_DIR/lib/launch-app.sh"
# shellcheck source=lib/bundled-hooks.sh
source "$SHIPPED_SCRIPT_DIR/lib/bundled-hooks.sh"

COMMITTED_PLIST="$SHIPPED_SCRIPT_DIR/../app/MeetingTranscriber/Sources/Info.plist"
ALIVE_SECONDS=20

wrong() { echo "::error::$*"; return 1; }

# check_gatekeeper <what> <published|unpublished> <spctl arguments>...
check_gatekeeper() {
    local what="$1" build="$2" said status off=false; shift 2
    status="$(spctl --status 2>&1)" || true
    said="$(spctl -a -vv "$@" 2>&1)" || true
    printf '%s\n' "$status" "$said" | sed 's/^/    /'
    [ "$build" = published ] || return 0
    # Switched off, spctl accepts everything and says so with an override. The
    # source is what it found, so that line decides; a warning says on what
    # the verdict rests.
    if ! grep -q 'assessments enabled' <<<"$status" || grep -q '^override=' <<<"$said"; then off=true; fi
    if grep -q ': accepted$' <<<"$said" && grep -qx 'source=Notarized Developer ID' <<<"$said"; then
        [ "$off" = false ] || echo "::warning::Gatekeeper is switched off on this machine; that $what is notarized is taken from the source it names."
    elif [ "$off" = true ]; then
        wrong "Gatekeeper is switched off on this machine and does not name $what as notarized. That is no verdict on the release: check it on a Mac with Gatekeeper on."
    else
        wrong "Gatekeeper does not take $what for notarized Developer ID software."
    fi
}

check_architecture() {
    local archs
    archs="$(lipo -archs "$1")" || { wrong "the architecture of $1 cannot be read."; return 1; }
    case " $archs " in
        *" arm64 "*) echo "    $archs" ;;
        *) wrong "the program is built for '$archs', not for arm64." ;;
    esac
}

check_minimum_macos() {
    local app="$1" binary="$2" floor stated built rc=0
    floor="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$COMMITTED_PLIST")"
    [ -n "$floor" ] || { wrong "the committed Info.plist states no minimum macOS."; return 1; }
    stated="$(plist_value "$app" LSMinimumSystemVersion)" || true
    built="$(vtool -show-build "$binary" | awk '$1 == "minos" { print $2 }' | sort -u)" || true
    [ "$stated" = "$floor" ] || wrong "Info.plist states macOS '$stated' as the minimum, not $floor." || rc=1
    [ "$built" = "$floor" ] || wrong "the program is built for macOS '$built' and later, not $floor." || rc=1
    [ "$rc" -ne 0 ] || echo "    $floor"
    return "$rc"
}

check_version() {
    local stated
    stated="$(plist_value "$1" CFBundleShortVersionString)" || true
    [ "$stated" = "$2" ] || { wrong "the app states version '$stated', not $2."; return 1; }
    echo "    $stated"
}

check_hooks() {
    check_bundled_hooks "$1/$BUNDLED_HOOKS_IN_APP" || { wrong "the ready-made hooks in the app are not those of bundled-hooks/."; return 1; }
    echo "    as pinned"
}

check_start() {
    local app="$1" bundle_id marker named="" rc=0
    bundle_id="$(plist_value "$app" CFBundleIdentifier)"
    marker="$HOME/Library/Application Support/MeetingTranscriber/$bundle_id.running"
    launch_app "$app" "$ALIVE_SECONDS" || { wrong "the app did not start, or did not stay alive."; return 1; }
    echo "    PID $LAUNCHED_PID is alive after $ALIVE_SECONDS s"
    [ ! -f "$marker" ] || named="$(<"$marker")"
    if [ "$named" = "$LAUNCHED_PID" ]; then
        echo "    and has recorded its start"
    else
        wrong "the app runs but has not recorded its start: $marker names '${named:-nothing}'. (If AppPaths.livenessMarker was renamed, update this script.)" || rc=1
    fi
    stop_launched "$LAUNCHED_PID" "$marker" || { wrong "the started app could not be ended."; rc=1; }
    return "$rc"
}

# check_app <app> <version> <published|unpublished>
check_app() {
    local app="$1" version="$2" build="$3" binary failed=0
    binary="$app/Contents/MacOS/$(plist_value "$app" CFBundleExecutable)" \
        || { wrong "the DMG holds no app at $(basename "$app")."; return 1; }
    echo "Gatekeeper on the app ($build):"; check_gatekeeper "the app" "$build" -t exec "$app" || failed=1
    echo "Architecture:"; check_architecture "$binary" || failed=1
    echo "Minimum macOS:"; check_minimum_macos "$app" "$binary" || failed=1
    echo "Version:"; check_version "$app" "$version" || failed=1
    echo "Hooks:"; check_hooks "$app" || failed=1
    echo "Start:"; check_start "$app" || failed=1
    return "$failed"
}

main() {
    if [ $# -ne 3 ] || { [ "$3" != published ] && [ "$3" != unpublished ]; }; then
        echo "usage: $0 <dmg> <version> published|unpublished" >&2
        exit 2
    fi
    if [ "${GITHUB_ACTIONS:-}" != true ]; then
        echo "This starts the app on the real data folder of this account, so it runs in CI only." >&2
        exit 2
    fi
    [ -f "$1" ] || { wrong "no DMG at $1"; exit 1; }

    local mount status=0
    mount="$(mktemp -d)"
    hdiutil attach -readonly -nobrowse -noautoopen -mountpoint "$mount" "$1" >/dev/null \
        || { wrong "the DMG cannot be mounted."; exit 1; }
    check_app "$mount/MeetingTranscriber.app" "$2" "$3" || status=1
    echo "Gatekeeper on the DMG ($3):"
    check_gatekeeper "the DMG" "$3" -t open --context context:primary-signature "$1" || status=1
    # The verdict is about the app; a mount left on a runner that is thrown
    # away harms nothing.
    hdiutil detach "$mount" >/dev/null || echo "::warning::the DMG could not be ejected"
    [ "$status" -ne 0 ] || echo "$(basename "$1") passes."
    exit "$status"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
