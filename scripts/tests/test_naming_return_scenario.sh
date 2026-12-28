#!/bin/bash
# Regression test for scripts/e2e-naming-return-scenario.sh, which otherwise
# runs only in a VM: the script passes against an app with the rule for plain
# Return, and fails, in the step meant for it, against one with a defect.
#
# The app, TextEdit and the driver are a stand-in made of files; everything
# else is the real script and the real scripts/lib/gui-scenario.sh. What the
# stand-in cannot say is whether real events reach the real window, which is
# what the VM run is for.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
TMP="$(mktemp -d)"
# Set at the very end; see test_kill_and_verify_gone.sh for why a `set -u`
# abort would otherwise read as a pass.
COMPLETED=0
cleanup() {
    local rc=$?
    rm -rf "$TMP"
    if [ "$COMPLETED" -ne 1 ]; then
        echo "FAIL: the test aborted before reaching its end" >&2
        exit 1
    fi
    exit "$rc"
}
trap cleanup EXIT
PASSED=0
ok()  { echo "$1 ... PASS"; PASSED=$(( PASSED + 1 )); }
bad() { echo "$1 ... FAIL: $2"; exit 1; }

# --- the stand-in ------------------------------------------------------------
#
# State, one file each in $SIM: front (app or note), job, field, note, hint,
# clicked, selected (the field's text). DEFECT names what the app does wrong.
cat >"$TMP/sim.sh" <<'SIM'
#!/bin/bash
set -u
get() { cat "$SIM/$1" 2>/dev/null; }
put() { printf '%s' "$2" >"$SIM/$1"; }
option() { local want="$1"; shift; while [ $# -gt 0 ]; do [ "$1" = "$want" ] && { printf '%s' "$2"; return; }; shift; done; return 1; }
has() { local want="$1" a; shift; for a in "$@"; do [ "$a" = "$want" ] && return 0; done; return 1; }

confirm() {
    put job "done"
    [ "$DEFECT" != confirms-other-name ] || put field Someone
    printf '%s: Guten Tag\n' "$(get field)" >"$SIM/transcript.txt"
}
dialog_open() { [ "$(get job)" = speakerNamingPending ]; }
insert() { # a character into the field, over its selected text
    if [ "$(get selected)" = 1 ]; then put field "$1"; put selected 0; else put field "$(get field)$1"; fi
}
dialog_key() {
    dialog_open || return 0
    if [ "$1" != return ]; then insert "$1"; return; fi
    case "$DEFECT" in
        before-the-rule) put selected 1; return ;;
        no-click-needed) confirm; return ;;
        field-gets-return) put selected 1 ;;
    esac
    if [ "$(get clicked)" = 1 ] && [ "$DEFECT" != click-ignored ]; then confirm
    elif [ "$DEFECT" != no-hint ]; then put hint 1; fi
}
key() {
    if [ "$(get front)" = app ]; then dialog_key "$1"
    elif [ "$1" = return ]; then printf '\n' >>"$SIM/note"
    else printf '%s' "$1" >>"$SIM/note"; fi
}
text_of() { case "$1" in speaker-name-*) { [ "$DEFECT" = unreadable-after-switch ] && [ -e "$SIM/note" ]; } || get field ;; note) get note ;; confirm-button) echo ;; esac; }
present() {
    case "$1" in
        naming-return-hint) dialog_open && [ "$(get hint)" = 1 ] ;;
        speaker-name-*) dialog_open ;;
        note) [ -e "$SIM/note" ] ;;
    esac
}

command="$1"; shift
id="$(option --id "$@")"
[ "$(option --role "$@")" != AXTextArea ] || id=note
case "$command" in
    trusted) ;;
    windows)
        echo statusItem=true
        case "$(option --bundle-id "$@")" in com.apple.TextEdit) me=note ;; *) me=app ;; esac
        [ "$(get front)" = "$me" ] && echo frontmost=true || echo frontmost=false
        ;;
    front) [ "$DEFECT" = app-stays-behind ] || put front app ;;
    wait-window) if has --gone "$@"; then ! dialog_open; else dialog_open; fi || exit 6 ;;
    wait-element) if has --gone "$@"; then ! present "$id"; else present "$id"; fi || exit 6 ;;
    wait-value)
        has --enabled "$@" && exit 0
        if has --not "$@"; then [ "$(text_of "$id")" != "$(option --value "$@")" ]
        else [ "$(text_of "$id")" = "$(option --value "$@")" ]; fi || exit 6
        ;;
    value) echo "value=$(text_of "$id")"; echo enabled=true ;;
    type) put field "$(option --text "$@")" ;;
    key) key "$(option --key "$@")" ;;
    click)
        dialog_open || exit 5
        [ "$DEFECT" = before-the-rule ] || { put hint 0; put clicked 1; }
        ;;
    *) echo "the stand-in does not know $command" >&2; exit 2 ;;
esac
SIM

mkdir -p "$TMP/bin"
# "Compiles" the driver into a call of the stand-in.
cat >"$TMP/bin/swiftc" <<'FAKE'
#!/bin/bash
printf '#!/bin/bash\nexec bash "%s" "$@"\n' "$SIM_SCRIPT" >"$2"
chmod +x "$2"
FAKE
# The debug RPC server.
cat >"$TMP/bin/curl" <<'FAKE'
#!/bin/bash
url="${*: -1}"
case "$url" in
    */healthz) printf ok ;;
    */state) echo '{"pipeline":{"activeJobCount":0,"waitingJobCount":0,"pendingNamingJobCount":0}}' ;;
    */v1/jobs) printf speakerNamingPending >"$SIM/job"; echo '{"jobIDs":["J"]}' ;;
    */v1/jobs/J) printf '{"state":"%s","transcriptPath":"%s"}\n' "$(cat "$SIM/job")" "$SIM/transcript.txt" ;;
    */v1/jobs/J/naming) echo '{"speakers":[{"label":"SPEAKER_1"},{"label":"SPEAKER_0"}]}' ;;
    *) exit 22 ;;
esac
FAKE
# Whether this is a VM.
cat >"$TMP/bin/sysctl" <<'FAKE'
#!/bin/bash
[ "$DEFECT" = not-in-a-vm ] && echo 0 || echo 1
FAKE
# TextEdit coming to the front, which takes the focus from the dialog.
cat >"$TMP/bin/open" <<'FAKE'
#!/bin/bash
: >"$SIM/note"
printf note >"$SIM/front"
[ "$DEFECT" = click-outlives-focus ] || { printf 0 >"$SIM/clicked"; printf 0 >"$SIM/hint"; }
FAKE
chmod +x "$TMP/bin/"*

# run DEFECT: the scenario against an app with it; output and exit code into
# $TMP/DEFECT.
run() {
    local dir="$TMP/$1" rc=0
    mkdir -p "$dir/home" "$dir/sim" "$dir/tmp"
    printf app >"$dir/sim/front"
    env PATH="$TMP/bin:$PATH" HOME="$dir/home" TMPDIR="$dir/tmp" SIM="$dir/sim" SIM_SCRIPT="$TMP/sim.sh" DEFECT="$1" NAMING_RETURN_WAIT=0 \
        bash "$ROOT/scripts/e2e-naming-return-scenario.sh" >"$dir/out" 2>&1 || rc=$?
    echo "$rc" >"$dir/rc"
}
# The steps with a failed check, as "1 3 ".
failed_steps() { awk '/^== /{ s = $2; sub(/\.$/, "", s) } /^FAIL /{ if (!(s in seen)) { seen[s] = 1; printf "%s ", s } }' "$TMP/$1/out"; }

# defect | the steps that must fail
CASES="none|
before-the-rule|1 2 3
no-click-needed|1 2 3
click-outlives-focus|2 3
click-ignored|3
field-gets-return|1
no-hint|1 2
confirms-other-name|3
app-stays-behind|2
unreadable-after-switch|2"

# Side by side: a failing run waits out its polls.
while IFS='|' read -r defect _; do run "$defect" & done <<<"$CASES"
wait

while IFS='|' read -r defect want; do
    got="$(failed_steps "$defect")"
    rc="$(cat "$TMP/$defect/rc")"
    if [ "${got% }" = "$want" ] && [ "$rc" -eq "$([ -z "$want" ] && echo 0 || echo 1)" ]; then
        ok "$defect: exit $rc, failed steps '${got% }'"
    else
        cat "$TMP/$defect/out"
        bad "$defect" "exit $rc, failed steps '${got% }', expected '$want'"
    fi
done <<<"$CASES"
grep -q '^ALL PASSED' "$TMP/none/out" && ok "the run without a defect reached its end" || bad "the run without a defect" "no ALL PASSED"
[ "$(cat "$TMP/app-stays-behind/sim/note")" = $'1\n2' ] && ok "no key goes out while the app is not in front" \
    || bad "the app stayed behind" "TextEdit got more keys: '$(cat "$TMP/app-stays-behind/sim/note")'"
run not-in-a-vm
[ "$(cat "$TMP/not-in-a-vm/rc")" -eq 2 ] && [ ! -e "$TMP/not-in-a-vm/sim/job" ] && ok "outside a VM it refuses and starts nothing" \
    || bad "outside a VM" "exit $(cat "$TMP/not-in-a-vm/rc")"

echo
echo "$PASSED checks passed"
COMPLETED=1
