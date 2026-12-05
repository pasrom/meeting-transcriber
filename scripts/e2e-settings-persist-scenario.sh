#!/usr/bin/env bash
# `check && pass || fail` is safe throughout: pass only prints and returns 0.
# shellcheck disable=SC2015
# Unattended scenario against the RUNNING dev app: settings changed through the
# Settings window survive a restart. One to three controls per tab, of each
# kind Settings has (switch, menu picker, text field), are changed the way a
# person changes them, the app is quit from its menu and started again, and
# every value is read back twice: on /state (the setting the app acts on) and
# on the control itself (what Settings shows after the relaunch).
#
# Made for a throwaway VM (scripts/vm/run-gui-e2e.sh --lane settings-persist):
# it changes settings and does not put them back.
#
# The changes, each from its default (AppSettings init) to another value:
#   General        Microsoft Teams switch        /state detection.watchTeams
#   Audio          Microphone picker             recording.micDeviceUID (BlackHole 2ch)
#                  Detect Silent Capture Channel recording.perChannelIndicatorEnabled
#   Transcription  Language picker (WhisperKit)  transcription.whisperLanguage
#   Speakers       Mic Speaker Name text field   recording.micName
#                  Keep unnamed meetings for     no /state field: the picker's value
#   Output         Notes Language picker         protocolGeneration.language
#                  Include full transcript       output.includeFullTranscriptInProtocol
#                  AI meeting title switch       output.useAITitleForFilenames
#   Advanced       Verbose Diagnostic Logging    diagnostics.verboseDiagnostics
# Persistence: every AppSettings property writes UserDefaults in its didSet
# (AppSettings.swift), and AppKit's termination path flushes the domain, so a
# menu Quit must keep them.
#
# Counter-test: "Save raw transcript separately" is left alone; after the
# restart it must still read the value it had before the changes.
#
# Controls SwiftUI exposes without a title of their own are found by the label
# before them (gui-drive.swift --after): an identifier set on a Section is
# reported on every control inside it, so several of these share one. The two
# switches drawn by HelpfulToggle (the ones with a Help badge) are found by
# their own title instead (--title); docs/architecture/gui-testing.md says why.
#
# Usage: bash scripts/e2e-settings-persist-scenario.sh --app PATH [--bundle-id ID]
#   --app  the installed dev app, relaunched after the quit;
#   APP_PATH in the environment does the same
#
# Exit: 0 all checks passed, 1 a check failed, 2 usage, 3 the host lacks the
# Accessibility grant.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/bundle-ids.sh
source "$ROOT/scripts/lib/bundle-ids.sh"
BUNDLE_ID="$DEV_BUNDLE_ID"
APP_PATH="${APP_PATH:-}"
while [ $# -gt 0 ]; do
    case "$1" in
        --app) APP_PATH="$2"; shift ;;
        --bundle-id) BUNDLE_ID="$2"; shift ;;
        -h | --help) sed -n '4,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown arg: $1" >&2; exit 2 ;;
    esac
    shift
done
[ -d "$APP_PATH" ] || { echo "--app PATH or APP_PATH (the installed dev app) is required" >&2; exit 2; }

# shellcheck source=lib/gui-scenario.sh
source "$ROOT/scripts/lib/gui-scenario.sh"
trap '[ -n "$(app_pids)" ] || launch_app >/dev/null 2>&1 || true' EXIT
set +e

S=.settings
# name;tab;locator kind;locator;control kind;/state jq path;new value;what the control shows
# kind: switch (AXCheckBox, value 0/1), popup (AXPopUpButton, menu item title),
# text (AXTextField, typed).
CHANGES="teams;General;--after;Microsoft Teams;switch;$S.detection.watchTeams;false;0
microphone;Audio;--after;Microphone;popup;$S.recording.micDeviceUID | startswith(\"BlackHole\");true;BlackHole 2ch
silentchannel;Audio;--title;Detect Silent Capture Channel;switch;$S.recording.perChannelIndicatorEnabled;false;0
language;Transcription;--after;Language;popup;$S.transcription.whisperLanguage;en;English
micname;Speakers;--id;micNameField;text;$S.recording.micName;Speaker B;Speaker B
stale;Speakers;--id;staleNamingTimeoutPicker;popup;;7 days;7 days
notes;Output;--after;Notes Language;popup;$S.protocolGeneration.language;English;English
fulltext;Output;--after;Include full transcript;switch;$S.output.includeFullTranscriptInProtocol;false;0
aititle;Output;--title;Name files with AI meeting title;switch;$S.output.useAITitleForFilenames;true;1
verbose;Advanced;--after;Verbose Diagnostic Logging;switch;$S.diagnostics.verboseDiagnostics;true;1"
UNCHANGED="$S.output.saveRawTranscriptSeparately"

# The locator arguments of one control: --id X, --title T --role R, or
# --after L --role R; --window settings always.
locate() {
    local by="$1" what="$2" kind="$3" r
    case "$kind" in switch) r=AXCheckBox ;; popup) r=AXPopUpButton ;; text) r=AXTextField ;; esac
    case "$by" in
        --id) LOC=(--id "$what" --window settings) ;;
        *) LOC=("$by" "$what" --role "$r" --window settings) ;;
    esac
}
open_tab() {
    gd select-row --title "$1" --window settings >/dev/null
    gd wait-element "${LOC[@]}" --timeout 5 >/dev/null
}
# changed_from BEFORE WANT PATH: /state at PATH reads WANT and WANT is not BEFORE.
changed_from() { [ "$2" != "$1" ] && [ "$(jstate "$3")" = "$2" ]; }
# Opens a picker's menu and waits for ITEM in it. A press that lands while the
# tab is still being laid out can open nothing (seen once on the Output tab),
# so the press is repeated, up to three times, until the item is there.
open_menu_for() {
    local item="$1" try
    for try in 1 2 3; do
        gd press "${LOC[@]}" >/dev/null
        gd wait-element --title "$item" --role AXMenuItem --window settings --timeout 3 >/dev/null && return 0
        echo "  no menu item '$item' after press $try"
    done
    return 1
}

preflight
step "open Settings"
open_settings && pass "Settings window open" || fail "Settings did not open"
declare -a BEFORE=()
i=0
while IFS=';' read -r _ tab by what kind path want shown; do
    BEFORE[i]="$( [ -n "$path" ] && jstate "$path" )"
    i=$((i + 1))
done <<<"$CHANGES"
UNCHANGED0="$(jstate "$UNCHANGED")"
echo "  before: ${BEFORE[*]} | $UNCHANGED=$UNCHANGED0"

# ---- change ---------------------------------------------------------------

i=0
while IFS=';' read -r _ tab by what kind path want shown; do
    step "$tab: $what -> $want"
    locate "$by" "$what" "$kind"
    open_tab "$tab" || { fail "$what not on the $tab tab"; i=$((i + 1)); continue; }
    # A failed AX read fails the assignment (pipefail), so it is no "differs".
    ax0="$(ax_value "${LOC[@]}")" && [ "$ax0" != "$shown" ] \
        && pass "the control shows '$ax0' before" || fail "the control already shows '$shown', or it did not read"
    case "$kind" in
        switch) gd press "${LOC[@]}" >/dev/null ;;
        text) gd type "${LOC[@]}" --text "$want" --clear >/dev/null ;;
        popup)
            open_menu_for "$shown" && gd press --title "$shown" --role AXMenuItem --window settings >/dev/null \
                || fail "no menu item '$shown'"
            ;;
    esac
    gd wait-value "${LOC[@]}" --value "$shown" --timeout 5 >/dev/null \
        && pass "the control shows '$shown'" || fail "the control shows '$(ax_value "${LOC[@]}")'"
    if [ -n "$path" ]; then
        await_state "$path" "$want" 5 && changed_from "${BEFORE[i]}" "$want" "$path" \
            && pass "/state $path: ${BEFORE[i]} -> $want" || fail "/state $path did not change to $want"
    fi
    i=$((i + 1))
done <<<"$CHANGES"

# ---- quit and relaunch ------------------------------------------------------

step "quit from the menu and relaunch"
quit_app_from_menu && pass "quit" || fail "the app did not quit"
launch_app && pass "relaunched" || fail "the app does not answer"
open_settings && pass "Settings window open again" || fail "Settings did not open after the relaunch"

# ---- read back --------------------------------------------------------------

i=0
while IFS=';' read -r _ tab by what kind path want shown; do
    step "after the relaunch: $tab: $what"
    locate "$by" "$what" "$kind"
    open_tab "$tab" || { fail "$what not on the $tab tab"; i=$((i + 1)); continue; }
    got="$(ax_value "${LOC[@]}")"
    [ "$got" = "$shown" ] && pass "the control shows '$got'" || fail "the control shows '$got', expected '$shown'"
    if [ -n "$path" ]; then
        changed_from "${BEFORE[i]}" "$want" "$path" && pass "/state $path = $want (was ${BEFORE[i]})" \
            || fail "/state $path = '$(jstate "$path")', expected '$want'"
    fi
    i=$((i + 1))
done <<<"$CHANGES"

step "counter-test: a setting that was not changed"
NOW="$(jstate "$UNCHANGED")"
{ [ "$NOW" = true ] || [ "$NOW" = false ]; } && [ "$NOW" = "$UNCHANGED0" ] && pass "$UNCHANGED kept '$NOW'" || fail "$UNCHANGED moved: $UNCHANGED0 -> $NOW"

summary
