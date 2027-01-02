#!/bin/sh
# Offers people to choose from: one name per line in meeting-people.txt.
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
people="$HOME/meeting-people.txt"
[ -r "$people" ] || exit 0

plutil -create xml1 "$answer"
plutil -insert hook_api_version -string 0.1.2 "$answer"
plutil -insert event_id -string "$(field event_id)" "$answer"
plutil -insert participants -json '[]' "$answer"
i=0
while IFS= read -r name || [ -n "$name" ]; do
    plutil -insert "participants.$i" -string "$name" "$answer"
    i=$((i + 1))
done <"$people"
plutil -convert json -o - "$answer"
