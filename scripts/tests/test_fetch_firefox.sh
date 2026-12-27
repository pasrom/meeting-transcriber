#!/bin/bash
# Regression test: scripts/vm/fetch-firefox.sh never hands out a file without
# the pinned checksum, and needs no network once it has a verified copy. The
# script runs next to a made-up pin, with a `curl` that serves a local file.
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
mkdir "$TMP/bin" "$TMP/vm"
cp "$ROOT/scripts/vm/fetch-firefox.sh" "$TMP/vm/"
echo "the pinned release" >"$TMP/good"
echo "something else" >"$TMP/wrong"
cat >"$TMP/vm/firefox-release.sh" <<EOF
FIREFOX_VERSION=1.0
FIREFOX_SHA256=$(shasum -a 256 "$TMP/good" | cut -d' ' -f1)
FIREFOX_URL=https://example.invalid/Firefox.dmg
EOF
# Serves $SERVE to the file after -o, or fails like a host without network.
cat >"$TMP/bin/curl" <<'EOF'
#!/bin/bash
echo called >>"$CALLS"
[ -n "$SERVE" ] || exit 6
while [ "$1" != -o ]; do shift; done
cp "$SERVE" "$2"
EOF
chmod +x "$TMP/bin/curl"

# check NAME SERVED CACHED EXPECTED_EXIT EXPECTED_CALLS: CACHED is the content
# already under the pinned name, "" for none.
check() {
    local name="$1" served="$2" cached="$3" want_rc="$4" want_calls="$5"
    local dir="$TMP/cache-$PASSED-$RANDOM" rc=0 out calls
    mkdir "$dir"
    [ -z "$cached" ] || cp "$cached" "$dir/Firefox-1.0.dmg"
    echo old >"$dir/Firefox-0.9.dmg"
    : >"$TMP/calls"
    out="$(PATH="$TMP/bin:$PATH" SERVE="$served" CALLS="$TMP/calls" \
        bash "$TMP/vm/fetch-firefox.sh" "$dir" 2>"$TMP/err")" || rc=$?
    calls="$(wc -l <"$TMP/calls" | tr -d ' ')"
    if [ "$rc" != "$want_rc" ] || [ "$calls" != "$want_calls" ]; then
        bad "$name" "exit $rc after $calls download(s), expected $want_rc after $want_calls: $(cat "$TMP/err")"
    elif [ "$rc" = 0 ] && ! { [ "$out" = "$dir/Firefox-1.0.dmg" ] && cmp -s "$out" "$TMP/good"; }; then
        bad "$name" "printed '$out', which is not the pinned file"
    elif [ "$rc" = 0 ] && [ -e "$dir/Firefox-0.9.dmg" ]; then
        bad "$name" "the copy of another version is still there"
    elif [ "$rc" != 0 ] && { [ -n "$out" ] || [ -e "$dir/Firefox-1.0.dmg" ] || [ -e "$dir/Firefox-1.0.dmg.partial" ]; }; then
        bad "$name" "a refused file was printed or left behind"
    else
        ok "$name"
    fi
}

check "fetched and verified"                    "$TMP/good"  ""           0 1
check "a verified copy needs no network"        ""           "$TMP/good"  0 0
check "a wrong download is refused"             "$TMP/wrong" ""           1 1
check "a wrong copy is replaced"                "$TMP/good"  "$TMP/wrong" 0 1
check "a wrong copy without network is refused" ""           "$TMP/wrong" 1 1
check "no copy and no network"                  ""           ""           1 1

rm -rf "$TMP"
echo
if [ "$FAILED" -eq 0 ]; then echo "$PASSED checks passed"; else echo "Some checks FAILED."; fi
exit "$FAILED"
