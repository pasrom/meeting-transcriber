#!/usr/bin/env python3
"""Copies the meeting notes of every finished meeting to ~/Notes."""
import json
import os
import pathlib
import shutil
import sys

payload = json.loads(sys.stdin.buffer.read())
if payload["event"] != "notes.finished":
    sys.exit(0)

title = payload["meeting"]["title"] or "an untitled meeting"
capture = payload["capture"]  # None when the app recorded nothing for the job
started = capture["started_at"] if capture else "unknown"
print(f"copying the notes of {title}, recorded: {started}", file=sys.stderr)

notes = payload["notes"]
if notes["input_path"] is None:
    sys.exit("the app made no copy of the notes")

os.umask(0o077)
folder = pathlib.Path.home() / "Notes"
folder.mkdir(exist_ok=True)
# Not copy, which would make the new file read-only as the copy is.
shutil.copyfile(notes["input_path"], folder / pathlib.Path(notes["path"]).name)
