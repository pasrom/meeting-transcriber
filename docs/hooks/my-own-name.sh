#!/bin/sh
# Suggests your own name for the microphone, when one voice was found there.
set -eu
umask 077
# In a folder of its own, so that it touches nothing of yours when you try it. Inside
# the working folder, which the app removes: the input holds what was said.
work=$(mktemp -d ./answer.XXXXXX)
trap 'rm -rf "$work"' EXIT
input=$work/request.json answer=$work/answer.plist
cat >"$input"
field() { plutil -extract "$1" raw -o - "$input" 2>/dev/null || true; }
[ "$(field event)" = names.requested ] || exit 0

count=$(field naming.speakers) mine= i=0
while [ "$i" -lt "${count:-0}" ]; do
    if [ "$(field "naming.speakers.$i.track")" = mic ]; then
        [ -z "$mine" ] || exit 0
        mine=$(field "naming.speakers.$i.label")
    fi
    i=$((i + 1))
done
[ -n "$mine" ] || exit 0

plutil -create xml1 "$answer"
plutil -insert hook_api_version -string 0.1.2 "$answer"
plutil -insert event_id -string "$(field event_id)" "$answer"
plutil -insert names -json '[{}]' "$answer"
plutil -insert names.0.label -string "$mine" "$answer"
plutil -insert names.0.name -string "$(id -F)" "$answer"
plutil -convert json -o - "$answer"
