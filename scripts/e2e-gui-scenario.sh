#!/usr/bin/env bash
# `check && pass || fail` is safe throughout: pass only prints and returns 0.
# shellcheck disable=SC2015
# Spike: an unattended GUI scenario against the RUNNING dev app, driven the way
# a person would drive it (menu bar extra, Settings, a sheet, a confirmation
# dialog, the file picker, the Record App window) and checked through the
# debug RPC /state wherever the app reports the effect.
#
# Two channels, each for what it is good at:
#   - scripts/gui-drive.swift, out of process, through the Accessibility API:
#     every window, the status item's menu, sheets, alerts and the NSOpenPanel.
#     Needs only the Accessibility grant ("Device Control and Data Access" on
#     macOS 27) for the responsible process, nothing else.
#   - DebugRPCServer /state: the assertion side. A press is never trusted on
#     its return value; the step waits for the state it should cause.
#
# Every step works with the app in the background except the file picker's
# Go to Folder, which needs real (HID) key events and therefore the app
# frontmost: the open panel is drawn by a separate view-service process, so a
# key event posted to the app's pid does not reach it.
#
# It changes nothing it does not put back: the one setting it flips
# (autoWatch, plus --extra-toggle if given, and the notes provider where it is
# None, since the templates need one) is restored by the EXIT trap, the
# sheet and dialogs are cancelled, and the picker is cancelled, so nothing is
# enqueued. It opens no microphone and records nothing.
#
# Usage: bash scripts/e2e-gui-scenario.sh [--bundle-id ID] [--extra-toggle AXID] [--visual]
#   --extra-toggle AXID  also flip and restore this Settings > Meetings switch,
#                        checked through its AX value (for a toggle /state does
#                        not report yet)
#   --visual             also open the status item's menu on screen, then close it
#
# Exit: 0 all steps passed, 1 a step failed, 3 the host lacks the
# Accessibility grant (a host condition, not a product failure).

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/bundle-ids.sh
source "$ROOT/scripts/lib/bundle-ids.sh"
BUNDLE_ID="$DEV_BUNDLE_ID"
EXTRA_TOGGLE=""
VISUAL=false
while [ $# -gt 0 ]; do
    case "$1" in
        --bundle-id) BUNDLE_ID="$2"; shift ;;
        --extra-toggle) EXTRA_TOGGLE="$2"; shift ;;
        --visual) VISUAL=true ;;
        -h | --help) sed -n '4,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown arg: $1" >&2; exit 2 ;;
    esac
    shift
done

FIXTURE="$ROOT/app/MeetingTranscriber/Tests/Fixtures/two_speakers_de.wav"
# shellcheck source=lib/gui-scenario.sh
source "$ROOT/scripts/lib/gui-scenario.sh"

template_rows() { gd tree --window settings | grep -c 'id=protocolTemplateEdit\.' || true; }

# ---- preflight ------------------------------------------------------------

preflight

AUTO0="$(jstate .settings.detection.autoWatch)"
JOBS='.pipeline.activeJobCount + .pipeline.waitingJobCount'
PROVIDER='.settings.protocolGeneration.provider'
PROVIDER0="$(jstate "$PROVIDER")"
SETTINGS0="$(jstate "$SETTINGS_VISIBLE")"
EXTRA0=""
JOBS0="$(jstate "$JOBS")"
echo "  initial: autoWatch=$AUTO0 settingsVisible=$SETTINGS0 jobs=$JOBS0 provider=$PROVIDER0"

# pick_provider LABEL VALUE: chooses LABEL in the picker and waits for VALUE in /state.
pick_provider() {
    # shellcheck disable=SC2034  # read by choose_in_menu
    LOC=(--id notesProviderPicker --role AXPopUpButton --window settings)
    gd select-row --id settings-tab-meetingNotes --window settings >/dev/null \
        && gd wait-element "${LOC[@]}" --timeout 5 >/dev/null \
        && choose_in_menu "$1" && await_state "$PROVIDER" "$2" 5
}

restore() {
    # Put back whatever this run changed, whatever step it died in.
    gd answer --button Cancel >/dev/null 2>&1 || true
    if [ -n "$AUTO0" ] && [ "$(jstate .settings.detection.autoWatch 2>/dev/null)" != "$AUTO0" ]; then
        gd select-row --id settings-tab-general --window settings >/dev/null 2>&1 || true
        gd wait-element --id autoWatchToggle --window settings --timeout 5 >/dev/null 2>&1 || true
        gd press --id autoWatchToggle --window settings >/dev/null 2>&1 || true
        await_state .settings.detection.autoWatch "$AUTO0" 5 || echo "WARN autoWatch NOT restored (was $AUTO0)"
    fi
    if [ -n "$EXTRA0" ]; then
        gd select-row --id settings-tab-meetings --window settings >/dev/null 2>&1 || true
        gd wait-element --id "$EXTRA_TOGGLE" --window settings --timeout 5 >/dev/null 2>&1 || true
    fi
    if [ -n "$EXTRA0" ] && [ "$(ax_value --id "$EXTRA_TOGGLE" --window settings 2>/dev/null)" != "$EXTRA0" ]; then
        gd press --id "$EXTRA_TOGGLE" --window settings >/dev/null 2>&1 || true
    fi
    local left=0
    if [ "$PROVIDER0" = none ] && [ "$(jstate "$PROVIDER" 2>/dev/null)" != none ]; then
        # Left on, the app would send its next transcripts to the Claude CLI. The
        # step this run died in may have closed Settings.
        pick_provider "None (Transcript Only)" none >/dev/null 2>&1 \
            || { open_settings >/dev/null 2>&1; pick_provider "None (Transcript Only)" none >/dev/null 2>&1; } \
            || { echo "FAIL notes provider NOT restored (was none)"; left=1; }
    fi
    if [ "$SETTINGS0" != "true" ]; then rpc POST /action/closeSettings >/dev/null || true; fi
    [ "$left" = 0 ] || exit 1
}
trap restore EXIT

# From here on a failed driver call is a failed step, reported by the check
# that follows it, not the end of the run: under -e it would exit with
# gui-drive's own code (3 reads as "no Accessibility grant") and skip the
# remaining steps and the summary.
set +e

# ---- 1. Settings from the status item's menu --------------------------------

step "open Settings through the menu bar extra"
rpc POST /action/closeSettings >/dev/null
await_pred "($SETTINGS_VISIBLE) | not" 5 || true
# The MenuBarExtra's menu items stay in the AX tree while the menu is closed,
# so the item is pressed directly; --visual below shows the menu itself.
gd pick --title 'Settings...' >/dev/null
if await_pred "$SETTINGS_VISIBLE" 5; then
    pass "Settings... menu item opened the Settings window (/state.windows)"
else fail "Settings window did not open"; fi

# ---- 2. a watch toggle, verified through /state ----------------------------

step "flip 'Start watching when the app opens' and restore it"
# select-row returns once the row is selected; the tab's content follows.
gd select-row --id settings-tab-general --window settings >/dev/null
gd wait-element --id autoWatchToggle --window settings --timeout 5 >/dev/null
AXV="$(ax_value --id autoWatchToggle --window settings)"
[ "$AXV" = "$([ "$AUTO0" = true ] && echo 1 || echo 0)" ] \
    && pass "AX value ($AXV) agrees with /state ($AUTO0)" || fail "AX value $AXV vs /state $AUTO0"
WANT="$([ "$AUTO0" = true ] && echo false || echo true)"
gd press --id autoWatchToggle --window settings >/dev/null
await_state .settings.detection.autoWatch "$WANT" 5 && pass "autoWatch -> $WANT" || fail "autoWatch did not flip"
gd press --id autoWatchToggle --window settings >/dev/null
await_state .settings.detection.autoWatch "$AUTO0" 5 && pass "autoWatch restored -> $AUTO0" || fail "autoWatch not restored"

if [ -n "$EXTRA_TOGGLE" ]; then
    step "flip $EXTRA_TOGGLE and restore it (AX value)"
    gd select-row --id settings-tab-meetings --window settings >/dev/null
    gd wait-element --id "$EXTRA_TOGGLE" --window settings --timeout 5 >/dev/null
    EXTRA0="$(ax_value --id "$EXTRA_TOGGLE" --window settings)"
    gd press --id "$EXTRA_TOGGLE" --window settings >/dev/null
    gd wait-value --id "$EXTRA_TOGGLE" --window settings --value "$EXTRA0" --not --timeout 5 \
        && pass "$EXTRA_TOGGLE $EXTRA0 -> $(ax_value --id "$EXTRA_TOGGLE" --window settings)" \
        || fail "$EXTRA_TOGGLE did not flip"
    gd press --id "$EXTRA_TOGGLE" --window settings >/dev/null
    gd wait-value --id "$EXTRA_TOGGLE" --window settings --value "$EXTRA0" --timeout 5 \
        && pass "$EXTRA_TOGGLE restored" || fail "$EXTRA_TOGGLE not restored"
fi

# ---- 3. a sheet: open, type, cancel ----------------------------------------

step "New Template sheet: open, type, cancel"
gd select-row --id settings-tab-meetingNotes --window settings >/dev/null
# Without a provider there are no templates, and a new install has none.
if [ "$PROVIDER0" = none ]; then
    pick_provider "Claude CLI" claudeCLI && pass "notes provider chosen" || fail "the notes provider did not change"
fi
# Counted only once the tab is on screen, or a race reads 0 rows and skips step 4.
gd wait-element --id protocolTemplateNewButton --window settings --timeout 5 >/dev/null
ROWS0="$(template_rows)"
gd press --id protocolTemplateNewButton --window settings >/dev/null
if gd wait-element --id protocolTemplateNewNameField --timeout 5 >/dev/null; then
    pass "sheet open"
    gd type --id protocolTemplateNewNameField --text "gui-e2e-probe" >/dev/null
    [ "$(ax_value --id protocolTemplateNewNameField)" = "gui-e2e-probe" ] \
        && pass "typed into the sheet's field" || fail "typed text not in the field"
    gd press --id protocolTemplateNewCancelButton >/dev/null
    gd wait-element --id protocolTemplateNewNameField --gone --timeout 5 >/dev/null \
        && pass "sheet cancelled" || fail "sheet still open"
else fail "sheet did not open"; fi
[ "$(template_rows)" = "$ROWS0" ] && pass "no template created ($ROWS0 rows)" || fail "template rows changed"

# ---- 4. a confirmation dialog: open, read, cancel ---------------------------

step "Delete confirmation: open, read, cancel"
if [ "$ROWS0" -gt 0 ]; then
    gd press --id protocolTemplateDelete.0 --window settings >/dev/null
    if gd wait-element --title 'Move to Trash' --role AXButton --timeout 5 >/dev/null; then
        pass "confirmation shows 'Move to Trash' / 'Cancel'"
        gd answer --button Cancel >/dev/null
        gd wait-element --title 'Move to Trash' --role AXButton --gone --timeout 5 >/dev/null \
            && pass "dialog cancelled" || fail "dialog still open"
    else fail "confirmation did not appear"; gd key --key escape >/dev/null; fi
    [ "$(template_rows)" = "$ROWS0" ] && pass "template kept" || fail "template rows changed"
else echo "  skipped: no template row to open the confirmation from"; fi

# ---- 5. the file picker: navigate to a fixture, cancel ----------------------

step "Process Audio/Video Files... picker: select the fixture, cancel"
gd pick --title 'Process Audio/Video Files...' >/dev/null
if gd wait-window open-panel --timeout 5 >/dev/null; then
    pass "open panel shown (modal AXDialog)"
    [ "$(rpc GET /healthz)" = "ok" ] && pass "RPC still answers during runModal" || fail "RPC blocked during runModal"
    panel_go_to "$FIXTURE" && pass "fixture selected, Open enabled" || fail "Go to Folder did not select the fixture"
    gd answer --button Cancel --window open-panel >/dev/null
    gd wait-window open-panel --gone --timeout 5 >/dev/null && pass "picker cancelled" || fail "picker still open"
else fail "open panel did not appear"; fi
await_state "$JOBS" "$JOBS0" 3 \
    && pass "nothing enqueued" || fail "job count changed"

# ---- 6. the Record App window ----------------------------------------------

step "Record App... window: open, cancel"
gd pick --title 'Record App...' >/dev/null
if gd wait-window record-app --timeout 5 >/dev/null; then
    pass "Record App window open"
    gd answer --window record-app --button Cancel >/dev/null
    gd wait-window record-app --gone --timeout 5 >/dev/null && pass "closed" || fail "still open"
else fail "Record App window did not open"; fi
await_state .isManualRecording false 3 && pass "no manual recording started" || fail "manual recording state changed"

# ---- 7. optional: the menu on screen ----------------------------------------

if $VISUAL; then
    step "status item menu on screen"
    gd menubar
    # For a person or a screenshot to see the menu. No state to wait for: the
    # items are in the AX tree whether the menu is open or not.
    sleep 1
    gd cancel-menu >/dev/null
    pass "opened and closed (look, do not assert: the items stay in the AX tree either way)"
fi

summary
