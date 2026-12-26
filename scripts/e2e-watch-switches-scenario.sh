#!/usr/bin/env bash
# `check && pass || fail` is safe throughout: pass only prints and returns 0.
# shellcheck disable=SC2015
# Unattended scenario against the RUNNING dev app: the choice of every app under
# Settings > Meetings > Apps to Watch (Off, Ask first, Record automatically) and
# the browser switch, made through the window, are followed by
# /state.settings.detection (AppSettings+RPC.swift, rpcDetectionSettings): the
# app's watch field and its entry in askBeforeRecordingApps. An app added with
# "Add App…" is set to ask and to Off, and removed again. Each control is put
# back, so the next one starts from the defaults.
#
# The controls are found by their identifiers (A11yID.swift). Every check is on
# /state, never on the press.
#
# Counter-test: one control must leave every other field of settings.detection
# as it was, so a projection that reported one setting under another name, or
# one control that moved others, fails.
#
# "Add App…" opens an NSOpenPanel for applications; the app added is
# Calculator (/System/Applications/Calculator.app, com.apple.calculator): no
# built-in pattern claims it and it is no browser, so the panel's refusal rules
# (MeetingsSettingsView.watchRefusal) let it in. Its Go to Folder needs the app
# frontmost (panel_choose).
#
# Usage: bash scripts/e2e-watch-switches-scenario.sh [--bundle-id ID]
#
# Exit: 0 all checks passed, 1 a check failed, 2 usage, 3 the host lacks the
# Accessibility grant.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=lib/bundle-ids.sh
source "$ROOT/scripts/lib/bundle-ids.sh"
BUNDLE_ID="$DEV_BUNDLE_ID"
while [ $# -gt 0 ]; do
    case "$1" in
        --bundle-id) BUNDLE_ID="$2"; shift ;;
        -h | --help) sed -n '4,/^$/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown arg: $1" >&2; exit 2 ;;
    esac
    shift
done

# shellcheck source=lib/gui-scenario.sh
source "$ROOT/scripts/lib/gui-scenario.sh"
trap 'gd answer --button Cancel --window open-panel >/dev/null 2>&1 || true' EXIT
set +e

D=.settings.detection
ADDED_APP=/System/Applications/Calculator.app
ADDED_ID=com.apple.calculator
# identifier of the picker|field of settings.detection|entry in askBeforeRecordingApps
PICKERS="watchTeamsToggle|watchTeams|Microsoft Teams
watchZoomToggle|watchZoom|Zoom
watchWebexToggle|watchWebex|Webex
watchWeChatToggle|watchWeChat|WeChat
watchTencentMeetingToggle|watchTencentMeeting|Tencent Meeting
watchFaceTimeToggle|watchFaceTime|FaceTime
watchWhatsAppToggle|watchWhatsApp|WhatsApp
watchSlackToggle|watchSlack|Slack
watchDiscordToggle|watchDiscord|Discord"

# settings.detection without FIELD..., compact, for the counter-test.
others() { state | jq -c "$D | del($(printf '.%s,' "$@" | sed 's/,$//'))"; }
# choose CHOICE WATCHED ASKING: picks CHOICE in the picker at LOC, then checks
# the expression WATCHED_AT for WATCHED and askBeforeRecordingApps for ASKING.
choose() {
    choose_in_menu "$1" || fail "the picker does not show '$1'"
    await_state "$WATCHED_AT" "$2" 5 && await_state "$D.askBeforeRecordingApps | join(\",\")" "$3" 5 \
        && pass "$1: watched $2, asking [$3]" || fail "$1 did not reach /state"
}

preflight
step "open Settings > Meetings"
open_settings && pass "Settings open" || fail "Settings did not open"
gd select-row --id settings-tab-meetings --window settings >/dev/null
gd wait-element --id watchTeamsToggle --role AXPopUpButton --window settings --timeout 5 >/dev/null \
    && pass "Meetings tab shown" || fail "no Microsoft Teams picker"
echo "  $D: $(state | jq -c "$D")"

while IFS='|' read -r id field entry; do
    step "$id -> $field"
    LOC=(--id "$id" --role AXPopUpButton --window settings)
    WATCHED_AT="$D.$field"
    was="$(jstate "$WATCHED_AT")"
    rest="$(others "$field" askBeforeRecordingApps)"
    shown="$([ "$was" = true ] && echo "Record automatically" || echo Off)"
    ax="$(ax_value "${LOC[@]}")"
    [ "$ax" = "$shown" ] && pass "the picker ('$ax') agrees with /state ($was)" || fail "picker '$ax' vs /state $was"
    choose "Ask first" true "$entry"
    choose "Record automatically" true ""
    choose Off false ""
    [ "$(others "$field" askBeforeRecordingApps)" = "$rest" ] && pass "no other detection field moved" \
        || fail "other fields moved: $rest -> $(others "$field" askBeforeRecordingApps)"
    [ "$was" = false ] || choose "$shown" true ""
done <<<"$PICKERS"

id=watchBrowserToggle field=watchBrowserMeetings
step "$id -> $field"
LOC=(--id "$id" --role AXCheckBox --window settings)
was="$(jstate "$D.$field")"
rest="$(others "$field")"
want="$([ "$was" = true ] && echo false || echo true)"
ax="$(ax_value "${LOC[@]}")"
[ "$ax" = "$([ "$was" = true ] && echo 1 || echo 0)" ] \
    && pass "the switch ($ax) agrees with /state ($was)" || fail "switch $ax vs /state $was"
gd press "${LOC[@]}" >/dev/null
await_state "$D.$field" "$want" 5 && pass "$field: $was -> $want" || fail "$field did not follow the switch"
[ "$(others "$field")" = "$rest" ] && pass "no other detection field moved" \
    || fail "other fields moved: $rest -> $(others "$field")"
gd press "${LOC[@]}" >/dev/null
await_state "$D.$field" "$was" 5 && pass "$field back to $was" || fail "$field not restored"

step "Add App…: $ADDED_APP"
await_state "$D.watchCustomApps | length" 0 5 && pass "no custom app yet" || fail "custom apps present before"
rest="$(others watchCustomApps)"
gd press --id watchCustomAppAddButton --window settings >/dev/null
if gd wait-window open-panel --timeout 10 >/dev/null; then
    panel_choose "$ADDED_APP" || fail "the panel did not choose $ADDED_APP"
else fail "no open panel"; fi
await_state "$D.watchCustomApps | join(\",\")" "$ADDED_ID" 5 \
    && pass "watchCustomApps = [$ADDED_ID]" || fail "watchCustomApps is $(state | jq -c "$D.watchCustomApps")"
[ "$(others watchCustomApps)" = "$rest" ] && pass "no other detection field moved" || fail "other fields moved"

step "the added app: ask first, then Off"
LOC=(--id watchCustomAppChoice.0 --role AXPopUpButton --window settings)
WATCHED_AT="$D.watchCustomApps | join(\",\")"
choose "Ask first" "$ADDED_ID" "$ADDED_ID"
choose Off "" "$ADDED_ID"
await_state "$D.watchCustomAppsOff | join(\",\")" "$ADDED_ID" 5 && pass "it stays listed as off" || fail "watchCustomAppsOff lacks it"

step "Remove the added app"
gd wait-element --id watchCustomAppRemove.0 --window settings --timeout 5 >/dev/null
gd press --id watchCustomAppRemove.0 --window settings >/dev/null
await_state "$D | [.watchCustomApps, .watchCustomAppsOff, .askBeforeRecordingApps] | map(length) | add" 0 5 \
    && pass "it is gone from every list" || fail "left behind: $(state | jq -c "$D")"

summary
