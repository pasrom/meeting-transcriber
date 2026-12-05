#!/usr/bin/env bash
# `check && pass || fail` is safe throughout: pass only prints and returns 0.
# shellcheck disable=SC2015
# Unattended scenario against the RUNNING dev app: every Apps to Watch switch
# in Settings > General, flipped through the window, is followed by
# /state.settings.detection (AppSettings+RPC.swift, rpcDetectionSettings), and
# an app added with "Add App…" and removed again shows up in and leaves
# watchCustomApps. Each switch is flipped and put back, so the next one starts
# from the defaults; the added app is removed at the end.
#
# The switches have no identifier but the Slack and Browser ones, and no title
# of their own, so they are found by the label before them
# (gui-drive.swift --after). Every check is on /state, never on the press.
#
# Counter-test: flipping one switch must leave every other field of
# settings.detection as it was, so a projection that reported one setting under
# another name, or one switch that moved others, fails.
#
# "Add App…" opens an NSOpenPanel for applications; the app added is
# Calculator (/System/Applications/Calculator.app, com.apple.calculator): no
# built-in pattern claims it and it is no browser, so the panel's refusal rules
# (GeneralSettingsView.watchRefusal) let it in. Its Go to Folder needs the app
# frontmost, as in scripts/e2e-gui-scenario.sh.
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
# label in Settings|field of settings.detection
SWITCHES="Microsoft Teams|watchTeams
Zoom|watchZoom
Webex|watchWebex
WeChat|watchWeChat
Tencent Meeting|watchTencentMeeting
FaceTime|watchFaceTime
WhatsApp|watchWhatsApp
Slack|watchSlack
Browser Web Meetings|watchBrowserMeetings"

# settings.detection without FIELD, compact, for the counter-test.
others() { state | jq -c --arg f "$1" "$D | del(.[\$f])"; }

preflight
step "open Settings > General"
gd pick --title 'Settings...' >/dev/null
gd wait-window settings --timeout 10 >/dev/null && pass "Settings open" || fail "Settings did not open"
gd select-row --title General --window settings >/dev/null
gd wait-element --after "Microsoft Teams" --role AXCheckBox --window settings --timeout 5 >/dev/null \
    && pass "General tab shown" || fail "no Microsoft Teams switch"
echo "  $D: $(state | jq -c "$D")"

while IFS='|' read -r label field; do
    step "$label -> $field"
    LOC=(--after "$label" --role AXCheckBox --window settings)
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
done <<<"$SWITCHES"

step "Add App…: $ADDED_APP"
await_state "$D.watchCustomApps | length" 0 5 && pass "no custom app yet" || fail "custom apps present before"
rest="$(others watchCustomApps)"
gd press --title 'Add App…' --role AXButton --window settings >/dev/null
if gd wait-window open-panel --timeout 10 >/dev/null; then
    gd key --key g --mods cmd,shift --front --global >/dev/null
    gd wait-element --id PathTextField --window open-panel --timeout 5 >/dev/null
    gd set-value --id PathTextField --window open-panel --value "$ADDED_APP" >/dev/null
    gd wait-value --id PathTextField --window open-panel --value "$ADDED_APP" --timeout 5 >/dev/null
    gd key --key return --front --global >/dev/null
    gd wait-element --id PathTextField --window open-panel --gone --timeout 5 >/dev/null
    gd wait-value --id OKButton --window open-panel --enabled true --timeout 5 >/dev/null \
        && gd press --id OKButton --window open-panel >/dev/null || fail "Open not enabled for $ADDED_APP"
    gd wait-window open-panel --gone --timeout 10 >/dev/null || fail "the panel stayed open"
else fail "no open panel"; fi
await_state "$D.watchCustomApps | join(\",\")" "$ADDED_ID" 5 \
    && pass "watchCustomApps = [$ADDED_ID]" || fail "watchCustomApps is $(state | jq -c "$D.watchCustomApps")"
[ "$(others watchCustomApps)" = "$rest" ] && pass "no other detection field moved" || fail "other fields moved"

step "Remove the added app"
gd wait-element --id watchCustomAppRemove.0 --window settings --timeout 5 >/dev/null
gd press --id watchCustomAppRemove.0 --window settings >/dev/null
await_state "$D.watchCustomApps | length" 0 5 && pass "watchCustomApps empty again" \
    || fail "watchCustomApps is $(state | jq -c "$D.watchCustomApps")"

summary
