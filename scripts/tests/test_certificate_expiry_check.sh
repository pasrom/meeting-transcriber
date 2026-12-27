#!/bin/bash
# Regression test: scripts/ci/check-certificate-expiry.sh opens an issue in the
# last 60 days of the certificate in the published DMG, not before, and is red
# when it cannot read a date. The certificates are real ones, made here; `gh`,
# `hdiutil` and `codesign` are stand-ins.
#
# No EXIT trap: without one an abort of this file exits non-zero, so it needs
# no completion sentinel.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
FAILED=0
TMP="$(mktemp -d)"
mkdir "$TMP/bin"

# certificate <days>: one that ends then, a little later than the full day so
# that the seconds this file takes do not cost one.
certificate() {
    openssl req -x509 -newkey rsa:2048 -nodes -keyout /dev/null -subj "/CN=Example" -days "$1" -outform DER -out "$TMP/$1.cer" 2>/dev/null
}
certificate 59
certificate 61
echo "no certificate" >"$TMP/broken.cer"
: >"$TMP/none.cer"

cat >"$TMP/bin/gh" <<'EOF'
#!/bin/bash
[ "$GH_FAILS" != "$1 $2" ] || exit 1
case "$1 $2" in
    "release download") while [ "$1" != --output ]; do shift; done; echo dmg >"$2" ;;
    "issue list")
        # The wanted issue is the oldest of 151, and --limit cuts as gh does.
        while [ "$1" != --limit ]; do shift; done; limit="$2"
        while [ "$1" != --jq ]; do shift; done
        jq -n --arg t "$OPEN" --argjson n "$limit" \
            '([range(150) | {number: (. + 8), title: "another"}] + [{number: 7, title: $t}])[:$n]' | jq -r "$2" ;;
    "issue create") printf '%s\n' created "$@" >>"$CREATED" ;;
    *) exit 1 ;;
esac
EOF
cat >"$TMP/bin/hdiutil" <<'EOF'
#!/bin/bash
exit 0
EOF
cat >"$TMP/bin/codesign" <<'EOF'
#!/bin/bash
for arg; do case "$arg" in --extract-certificates=*) cp "$CERT" "${arg#*=}0" ;; esac; done
EOF
# A clock that can be set forward, for a certificate that has ended.
cat >"$TMP/bin/date" <<'EOF'
#!/bin/bash
if [ "$*" = +%s ]; then echo $(($(/bin/date +%s) + SHIFT)); else exec /bin/date "$@"; fi
EOF
chmod +x "$TMP/bin/"*

# check NAME CERTIFICATE EXIT ISSUES OUTPUT [NAME=value...]
check() {
    local name="$1" cert="$2" want="$3" issues="$4" text="$5" rc=0 out count; shift 5
    : >"$TMP/created"
    out="$(env OPEN="" GH_FAILS="" SHIFT=0 "$@" PATH="$TMP/bin:$PATH" CERT="$TMP/$cert.cer" CREATED="$TMP/created" \
        GITHUB_REPOSITORY=owner/repo bash "$ROOT/scripts/ci/check-certificate-expiry.sh" 2>&1)" || rc=$?
    count="$(grep -cx created "$TMP/created" || true)"
    if [ "$rc" != "$want" ]; then echo "$name ... FAIL: exit $rc: $out"; FAILED=1
    elif [ "$count" != "$issues" ]; then echo "$name ... FAIL: $count issue(s), expected $issues: $out"; FAILED=1
    elif ! grep -qF -- "$text" <<<"$out$(cat "$TMP/created")"; then echo "$name ... FAIL: no '$text' in: $out"; FAILED=1
    else echo "$name ... PASS"; fi
}

title="Renew the signing certificate"
last_day="$(openssl x509 -inform DER -in "$TMP/59.cer" -noout -enddate | sed 's/^notAfter=//')"
last_day="$(LC_ALL=C /bin/date -j -u -f '%b %e %T %Y %Z' "$last_day" +%Y-%m-%d)"
check "59 days before the end an issue is opened"   59 0 1 "$title"
check "the issue names the day"                     59 0 1 "**$last_day**"
check "61 days before the end nothing is opened"    61 0 0 "days from now"
check "a certificate that has ended is reported"    59 0 1 "$title" SHIFT=8640000
check "and the issue says that it has ended"        59 0 1 "that ended on **" SHIFT=8640000
check "an issue that cannot be opened is red"       59 1 0 "no issue says so" GH_FAILS="issue create"
check "an unread issue list is red"                 59 1 0 "no issue says so" GH_FAILS="issue list"
check "an open issue is not doubled"                59 0 0 "issue #7 is already open" OPEN="$title"
check "a DMG that cannot be downloaded is red"      59 1 0 "could not be downloaded" GH_FAILS="release download"
check "an unsigned app is red"                      none 1 0 "names no certificate"
check "a certificate that cannot be read is red"    broken 1 0 "end date of the certificate could not be read"

wf="$ROOT/.github/workflows/lint-tool-updates.yml"
if grep -qxF '        run: bash scripts/ci/check-certificate-expiry.sh' "$wf"; then echo "the weekly workflow runs the check ... PASS"
else echo "the weekly workflow runs the check ... FAIL: $wf does not call it"; FAILED=1; fi

rm -rf "$TMP"
exit "$FAILED"
