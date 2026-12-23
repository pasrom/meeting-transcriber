#!/bin/sh
# Copies the meeting notes of every finished meeting to ~/Notes.
set -eu
umask 077
input=$(mktemp)
trap 'rm -f "$input"' EXIT
cat >"$input"

# A field that is null gives an empty string.
field() { plutil -extract "$1" raw -o - "$input" 2>/dev/null || true; }

[ "$(field event)" = notes.finished ] || exit 0
copy=$(field notes.input_path)
path=$(field notes.path)
title=$(field meeting.title)
[ -n "$copy" ] || { echo "the app made no copy of the notes" >&2; exit 1; }
printf 'copying the notes of %s\n' "${title:-an untitled meeting}" >&2
mkdir -p "$HOME/Notes"
# Not cp, which would make the new file read-only as the copy is.
cat "$copy" >"$HOME/Notes/${path##*/}"
