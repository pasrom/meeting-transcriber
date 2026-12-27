#!/bin/bash
# Regression test: the weekly pin check (scripts/ci/check-lint-tool-updates.sh)
# opens one issue per outdated pin, none while one with that title is open, and
# never fails on a network error. `gh` and `curl` are stand-ins.
#
# No EXIT trap: without one an abort of this file exits non-zero, so it needs
# no completion sentinel.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PASSED=0
FAILED=0
ok()  { echo "$1 ... PASS"; PASSED=$(( PASSED + 1 )); }
bad() { echo "$1 ... FAIL: $2"; FAILED=1; }

TMP="$(mktemp -d)"
mkdir "$TMP/bin"
# shellcheck source=../tool-versions.sh
source "$ROOT/scripts/tool-versions.sh"
# shellcheck source=../vm/firefox-release.sh
source "$ROOT/scripts/vm/firefox-release.sh"

# The lint tools are current; $OPEN is the title of the one open issue. The
# real jq runs the --jq filter, so the dedup itself is what is tested.
cat >"$TMP/bin/gh" <<'EOF'
#!/bin/bash
[ "$GH_FAILS" != "$1 $2" ] || exit 1
case "$1 $2" in
    "api repos/$SWIFTFORMAT_REPO/releases/latest") echo "$SWIFTFORMAT_VERSION" ;;
    "api repos/$SWIFTLINT_REPO/releases/latest") echo "$SWIFTLINT_VERSION" ;;
    "issue list")
        while [ "$1" != --jq ]; do shift; done
        jq -n --arg t "$OPEN" '[{number: 7, title: $t}]' | jq -r "$2" ;;
    "issue create")
        printf 'created\n' >>"$CREATED"
        printf '%s\n' "$@" >>"$CREATED" ;;
    *) exit 1 ;;
esac
EOF
cat >"$TMP/bin/curl" <<'EOF'
#!/bin/bash
[ -n "$MOZILLA" ] || exit 6
printf '%s\n' "$MOZILLA"
EOF
chmod +x "$TMP/bin/gh" "$TMP/bin/curl"

# check NAME MOZILLA OPEN_TITLE FAILING_GH_CALL ISSUES OUTPUT: exit 0, that many
# issues opened, OUTPUT in what it printed or wrote into the issue.
check() {
    local name="$1" rc=0 out count
    : >"$TMP/created"
    out="$(PATH="$TMP/bin:$PATH" MOZILLA="$2" OPEN="$3" GH_FAILS="$4" CREATED="$TMP/created" \
        SWIFTFORMAT_REPO="$SWIFTFORMAT_REPO" SWIFTFORMAT_VERSION="$SWIFTFORMAT_VERSION" \
        SWIFTLINT_REPO="$SWIFTLINT_REPO" SWIFTLINT_VERSION="$SWIFTLINT_VERSION" \
        GITHUB_REPOSITORY=owner/repo bash "$ROOT/scripts/ci/check-lint-tool-updates.sh" 2>&1)" || rc=$?
    count="$(grep -cx created "$TMP/created" || true)"
    if [ "$rc" != 0 ]; then bad "$name" "exit $rc: $out"
    elif [ "$count" != "$5" ]; then bad "$name" "$count issue(s) opened, expected $5: $out"
    elif ! grep -qF -- "$6" <<<"$out$(cat "$TMP/created")"; then bad "$name" "no '$6' in: $out"
    else ok "$name"; fi
}

title="Firefox pin behind upstream"
newer='{"LATEST_FIREFOX_VERSION": "999.0.1"}'
lint_api="api repos/$SWIFTFORMAT_REPO/releases/latest"
check "a newer Firefox opens an issue"            "$newer" "" "" 1 "$title"
check "the issue names the new version"           "$newer" "" "" 1 "releases/999.0.1/SHA256SUMS"
check "an open issue is not doubled"              "$newer" "$title" "" 0 "issue #7 is already open"
check "another open issue does not count"         "$newer" "$title, old" "" 1 "$title"
check "the pinned Firefox is current"             "{\"LATEST_FIREFOX_VERSION\": \"$FIREFOX_VERSION\"}" "" "" 0 "is current"
check "no network is a warning"                   "" "" "" 0 "::warning::Firefox"
check "an answer that is no version is a warning" '{"LATEST_FIREFOX_VERSION": "1.0 @someone"}' "" "" 0 "::warning::Firefox"
check "an answer that is no JSON is a warning"    "<html>" "" "" 0 "::warning::Firefox"
check "an unread issue list opens nothing"        "$newer" "" "issue list" 0 "::warning::Firefox"
check "a failed create is a warning"              "$newer" "" "issue create" 0 "::warning::Firefox"
check "a failed lint tool lookup is a warning"    "$newer" "" "$lint_api" 1 "::warning::SwiftFormat"

rm -rf "$TMP"
echo
if [ "$FAILED" -eq 0 ]; then echo "$PASSED checks passed"; else echo "Some checks FAILED."; fi
exit "$FAILED"
