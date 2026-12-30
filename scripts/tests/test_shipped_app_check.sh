#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2329  # patterns hold $ literally; finish runs as a trap
# Regression test for scripts/shipped-app-check.sh, the last look at the DMG
# before a release publishes it, and for its place in release.yml.
#
# Each case is one way the shipped app can be broken while the build is green.
# The release workflow only shows that the checks pass on a good build; these
# show that each one fails on a bad one, and for its own reason. The tools that
# need a real release (hdiutil, spctl, lipo, vtool, open) are stand-ins that
# answer in the form the real ones print; the started "app" is a real process.

set -uo pipefail   # NOT -e: harness keeps running on test failure

REPO_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CHECK="$REPO_ROOT/scripts/shipped-app-check.sh"
RELEASE="$REPO_ROOT/.github/workflows/release.yml"
FLOOR="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' \
    "$REPO_ROOT/app/MeetingTranscriber/Sources/Info.plist")"

WORK="$(cd "$(mktemp -d)" && pwd -P)"
# Set at the very end: on the system bash 3.2 a `set -u` abort under an EXIT
# trap exits 0, so without this a half-run file would read as a pass.
COMPLETED=0
finish() {
    local rc=$?
    end_app
    rm -rf "$WORK"
    if [ "$COMPLETED" -ne 1 ]; then
        echo "FAIL: the test aborted before reaching its end" >&2
        exit 1
    fi
    exit "$rc"
}
trap finish EXIT
# The started process, should a case leave it.
end_app() { [ ! -s "$WORK/pid" ] || kill "$(<"$WORK/pid")" 2>/dev/null; true; }

mkdir -p "$WORK/bin" "$WORK/home" "$WORK/tmp"
stub() { cat >"$WORK/bin/$1"; chmod +x "$WORK/bin/$1"; }
# "Mounting" puts the app into the mount point; the DMG is a folder's name.
stub hdiutil <<'EOF'
#!/bin/bash
echo "$*" >>"$WORK/hdiutil"
[ "$1" = attach ] || exit 0
[ "$MOUNTS" = yes ] || exit 1
while [ "$1" != -mountpoint ]; do shift; done
cp -R "$WORK/dmg/." "$2/"
EOF
stub spctl <<'EOF'
#!/bin/bash
[ "$1" != --status ] || { echo "assessments $ASSESSMENTS"; exit 0; }
case "$*" in *"-t open --context context:primary-signature "*) VERDICT="$DMG_VERDICT" SOURCE="$DMG_SOURCE" ;; esac
echo "${!#}: $VERDICT"; echo "source=$SOURCE"; echo "origin=Developer ID Application: Example"
[ "$ASSESSMENTS" = enabled ] || echo "override=security disabled"
[ "$VERDICT" = accepted ]
EOF
stub lipo <<'EOF'
#!/bin/bash
echo "$ARCHS"
EOF
stub vtool <<'EOF'
#!/bin/bash
printf 'Load command 11\n      cmd LC_BUILD_VERSION\n platform MACOS\n    minos %s\n      sdk 14.0\n' "$MINOS"
EOF
# The waits, shortened: a stand-in needs none. The real one is pinned below.
stub sleep <<'EOF'
#!/bin/bash
exec /bin/sleep 0.1
EOF
# Starts a process whose command line begins with the program's path, as the
# app's does, and leaves the marker the real app writes.
stub open <<'EOF'
#!/bin/bash
[ "$STARTS" != no ] || exit 0
app="${!#}"
bash -c 'exec -a "$0" /bin/sleep 60' "$app/Contents/MacOS/Example" >/dev/null 2>&1 &
echo $! >"$WORK/pid"
# Until it carries the app's name, which a loaded machine can take a while for.
for _ in $(seq 1 200); do
    ps -p "$!" -o command= | grep -qF "$app/Contents/MacOS/Example" && break
    /bin/sleep 0.05
done
[ "$STARTS" = yes ] || exit 0
dir="$HOME/Library/Application Support/MeetingTranscriber"
mkdir -p "$dir"; printf '%s' "$!" >"$dir/com.example.app.running"
EOF

# check <published|unpublished> [NAME=value...]: runs the script on a good DMG
# with the named answers changed. Output in $WORK/out, exit status returned.
check() {
    local build="$1" plist="$WORK/dmg/MeetingTranscriber.app/Contents/Info.plist" pair; shift
    local STATED_FLOOR="$FLOOR" STATED_VERSION=1.2.3 EMPTY=no HOOKS=yes
    local env=(MOUNTS=yes ASSESSMENTS=enabled VERDICT=accepted "SOURCE=Notarized Developer ID"
        DMG_VERDICT=accepted "DMG_SOURCE=Notarized Developer ID" ARCHS=arm64 "MINOS=$FLOOR" STARTS=yes GITHUB_ACTIONS=true)
    for pair in "$@"; do
        case "$pair" in
            STATED_FLOOR=* | STATED_VERSION=* | EMPTY=* | HOOKS=*) eval "${pair%%=*}=\${pair#*=}" ;;
            *) env+=("$pair") ;;
        esac
    done
    end_app
    rm -rf "$WORK/dmg" "$WORK/home/Library" "$WORK/pid" "$WORK/hdiutil"
    mkdir -p "$WORK/dmg"
    if [ "$EMPTY" = no ]; then
        mkdir -p "$(dirname "$plist")/MacOS"
        mkdir -p "$(dirname "$plist")/Resources"
        [ "$HOOKS" = no ] || cp -Rp "$REPO_ROOT/bundled-hooks" "$(dirname "$plist")/Resources/hooks"
        [ "$HOOKS" != changed ] || echo "# edited" >>"$(dirname "$plist")/Resources/hooks/webhook/webhook.sh"
        /usr/bin/plutil -create xml1 "$plist"
        /usr/bin/plutil -insert CFBundleIdentifier -string com.example.app "$plist"
        /usr/bin/plutil -insert CFBundleExecutable -string Example "$plist"
        /usr/bin/plutil -insert CFBundleShortVersionString -string "$STATED_VERSION" "$plist"
        /usr/bin/plutil -insert LSMinimumSystemVersion -string "$STATED_FLOOR" "$plist"
    fi
    : >"$WORK/app.dmg"
    env "${env[@]}" WORK="$WORK" HOME="$WORK/home" TMPDIR="$WORK/tmp" PATH="$WORK/bin:$PATH" \
        bash "$CHECK" "$WORK/app.dmg" 1.2.3 "$build" >"$WORK/out" 2>&1
}

FAILED=0
pass() { echo "$1 ... PASS"; }
fail() { echo "$1 ... FAIL: $2"; sed 's/^/    /' "$WORK/out"; FAILED=1; }

# Every rejection has to be the only one, or a case could pass for the reason
# of another.
rejects() {
    local name="$1" reason="$2"; shift 2
    if check "$@"; then fail "$name" "it was accepted"
    elif ! grep -qF -- "$reason" "$WORK/out"; then fail "$name" "rejected without '$reason'"
    elif [ "$(grep -c '^::error::' "$WORK/out")" -ne 1 ]; then fail "$name" "not rejected for one reason"
    else pass "$name"; fi
}

if check published && grep -q "passes" "$WORK/out"; then pass "a good release passes"
else fail "a good release passes" "it was rejected"; fi
if ! kill -0 "$(<"$WORK/pid")" 2>/dev/null; then pass "the started app is ended"
else fail "the started app is ended" "it still runs"; fi
if grep -q '^attach -readonly ' "$WORK/hdiutil" && grep -q '^detach ' "$WORK/hdiutil"; then pass "the DMG is mounted read-only and ejected"
else fail "the DMG is mounted read-only and ejected" "$(cat "$WORK/hdiutil")"; fi

rejects "an app Gatekeeper rejects" "does not take the app" published VERDICT=rejected
rejects "a signed app that is not notarized" "does not take the app" published VERDICT=rejected "SOURCE=Unnotarized Developer ID"
rejects "an accepted app that is not notarized" "does not take the app" published "SOURCE=no usable signature"
rejects "a DMG that is not signed" "does not take the DMG" published DMG_VERDICT=rejected "DMG_SOURCE=no usable signature"
rejects "with Gatekeeper off, an app it does not name as notarized" "no verdict on the release" \
    published ASSESSMENTS=disabled "SOURCE=no usable signature"
if check published ASSESSMENTS=disabled && grep -q "^::warning::Gatekeeper is switched off" "$WORK/out"; then pass "with Gatekeeper off, a notarized app passes with a warning"
else fail "with Gatekeeper off, a notarized app passes with a warning" "it failed, or no warning"; fi
rejects "a program without arm64" "not for arm64" published ARCHS=x86_64
rejects "arm64e alone is not arm64" "not for arm64" published ARCHS=arm64e
rejects "a wrong minimum in Info.plist" "Info.plist states macOS '13.0'" published STATED_FLOOR=13.0
rejects "a wrong minimum in the program" "built for macOS '26.0'" published MINOS=26.0
rejects "another version" "states version '1.2.2'" published STATED_VERSION=1.2.2
rejects "an app without the hooks" "the ready-made hooks" published HOOKS=no
rejects "an app with a changed hook" "the ready-made hooks" published HOOKS=changed
rejects "an app that does not stay alive" "did not stay alive" published STARTS=no
rejects "an app that records no start" "has not recorded its start" published STARTS=silent
rejects "a DMG without the app" "holds no app" published EMPTY=yes
rejects "a DMG that cannot be mounted" "cannot be mounted" published MOUNTS=no
rejects "an unpublished build that does not start" "did not stay alive" unpublished STARTS=no

if check published ARCHS=x86_64 STARTS=no; [ "$(grep -c '^::error::' "$WORK/out")" -eq 2 ]; then pass "one run names every fault"
else fail "one run names every fault" "two were expected"; fi
if check unpublished VERDICT=rejected DMG_VERDICT=rejected && [ "$(grep -c ': rejected$' "$WORK/out")" -eq 2 ]; then
    pass "Gatekeeper's answer on an unpublished build is printed, not judged"
else fail "Gatekeeper's answer on an unpublished build is printed, not judged" "judged, or missing"; fi
if ! check published GITHUB_ACTIONS= && [ ! -e "$WORK/pid" ]; then pass "it starts nothing outside CI"
else fail "it starts nothing outside CI" "it ran"; fi
: >"$WORK/out"
seconds="$(sed -n 's/^ALIVE_SECONDS=//p' "$CHECK")"
if [ "${seconds:-0}" -ge 10 ]; then pass "the app has to live for a while"
else fail "the app has to live for a while" "only '${seconds}' s"; fi

# --- its place in the release workflow ---------------------------------------

STEP="Check and start the app in the finished DMG"
# line <text>: the line number of that step header in release.yml.
line() { grep -nxF -- "      - name: $1" "$RELEASE" | cut -d: -f1; }
step="$(awk -v want="      - name: $STEP" '$0 == want { f = 1; next } f && (/^      - / || /^      #/) { exit } f' "$RELEASE")"
want="        if: matrix.variant == 'homebrew'
        timeout-minutes: 5
        run: >
          ./scripts/shipped-app-check.sh
          \".build/release/\${{ matrix.dmg-prefix }}-\${{ steps.version.outputs.version }}.dmg\"
          \"\${{ steps.version.outputs.version }}\"
          \${{ startsWith(github.ref, 'refs/tags/v') && 'published' || 'unpublished' }}"
# Word for word: every way to disarm the step is a change to it.
if [ "$(sed '/^$/d' <<<"$step")" = "$want" ]; then pass "the release runs the check as written here"
else fail "the release runs the check as written here" "the step reads:
$step"; fi

built="$(line 'Build .app and DMG')" cleaned="$(line 'Cleanup keychain')" checked="$(line "$STEP")"
released="$(line 'Create GitHub Release')" tapped="$(line 'Update Homebrew tap with new version and SHA256')"
if [ -n "$built" ] && [ -n "$checked" ] && [ -n "$cleaned" ] && [ -n "$released" ] && [ -n "$tapped" ] \
    && [ "$built" -lt "$cleaned" ] && [ "$cleaned" -lt "$checked" ] \
    && [ "$checked" -lt "$released" ] && [ "$checked" -lt "$tapped" ]; then
    pass "after the keychain is gone and before anything is published"
else fail "after the keychain is gone and before anything is published" "lines $built $cleaned $checked $released $tapped"; fi

for name in "Create GitHub Release" "Update Homebrew tap with new version and SHA256"; do
    cond="$(awk -v want="      - name: $name" '$0 == want { f = 1; next } f && /^        if:/ { print; exit }' "$RELEASE")"
    case "$cond" in
        "" | *always* | *cancelled* | *failure*) fail "a failed check stops: $name" "its condition is '$cond'" ;;
        *) pass "a failed check stops: $name" ;;
    esac
done

COMPLETED=1
echo
if [ "$FAILED" -eq 0 ]; then echo "All tests passed."; else echo "Some tests FAILED."; fi
exit "$FAILED"
