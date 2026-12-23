#!/bin/bash
# Regression test: the build, the casks and the release notes state one minimum macOS.
#
# macOS reads LSMinimumSystemVersion to decide whether the app may open. It said
# 14.0 while the app-audio tap needs 14.2, so the app opened on 14.0 and 14.1 and
# could not record. The value in Info.plist is the reference here; the tap's need
# is checked separately, so lowering all places together fails too.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/../.."

FAILED=0
# check <file> <extended regex that must match one of its lines>
check() {
    if grep -qE -- "$2" "$1"; then
        echo "$1 ... PASS"
    else
        echo "$1 ... FAIL: no line matches: $2"
        FAILED=1
    fi
}

plist=app/MeetingTranscriber/Sources/Info.plist
floor="$(sed -n '/<key>LSMinimumSystemVersion<\/key>/{n;s/.*<string>\(.*\)<\/string>.*/\1/p;}' "$plist")"
[ -n "$floor" ] || { echo "$plist ... FAIL: no LSMinimumSystemVersion"; exit 1; }
v="${floor//./\\.}"

# The availability the compiler enforces on the class that opens the tap.
check tools/audiotap/Sources/AppAudioCapture.swift "^@available\(macOS $v, \*\)$"

for manifest in app/MeetingTranscriber/Package.swift tools/*/Package.swift; do
    check "$manifest" "^ *platforms: \[\.macOS\(\"$v\"\)\],$"
done

# A cask names the major version only.
case "${floor%%.*}" in
    14) release=sonoma ;;
    15) release=sequoia ;;
    26) release=tahoe ;;
    27) release=golden_gate ;;
    *) echo "macOS ${floor%%.*} ... FAIL: add its Homebrew name here"; exit 1 ;;
esac
for cask in Casks/*.rb; do
    check "$cask" "^ *depends_on macos: :$release$"
done

check scripts/build_release.sh "macOS $v\+"
check .github/workflows/release.yml "^ *Requires macOS $v or later"

# The pages that state it (README, CONTRIBUTING, CLAUDE.md, site/) are not
# checked: a change to only those skips the job that runs this test, so it would
# go red on main instead of on the pull request.
echo "macOS $floor is also stated in: README.md CONTRIBUTING.md CLAUDE.md site/"

exit "$FAILED"
