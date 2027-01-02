# Hooks

A hook is a program or script that Meeting Transcriber starts when something is
finished: a recording, a transcript, or the meeting notes. It gets one JSON object
on its standard input, which says what is finished and where the files are, and
copies of the files in the folder it starts in. What it does with that is up to you: copy the notes, start a sync, file the recording,
tell another program.

One hook can also be asked who spoke in a recording, and the app offers its answer
where you name the speakers: see [Suggesting speaker names](#suggesting-speaker-names).

Hooks are part of the Homebrew build and the DMG, not of the App Store build.

Three hooks come with the app: one copies the notes into a folder, one puts them
into an Obsidian vault, one sends details of a meeting, such as its title, to a web
address. They act on finished notes, the web address also on a finished recording,
and none of them on a finished transcript. Their source is in
[meeting-transcriber-hooks](https://github.com/pasrom/meeting-transcriber-hooks).
This page says how to add a hook and how to write your own.

Nothing is sent anywhere unless you add a hook that does it, or press **Send a
Test** in the form of a webhook.

## Adding a ready-made one

1. **Settings → Integrations → Hooks → Add Hook**, and choose **Copy Notes to a
   Folder**, **Obsidian** or **Webhook**.
2. Fill in the form. It says what the hook writes or sends with these settings.
   Read that: to add the hook is to agree to it.
3. Try it before you add it. **Write a Test File** puts a small file into the
   folder. For a webhook, **Send a Test** sends a made-up meeting, marked as a
   test, with your secret if you entered one.

The address and the secret of a webhook are kept in the Keychain. If you change
the address, the secret is cleared. When a change makes the hook send more, or
somewhere else, the form asks you to agree again.

While a ready-made hook runs, it keeps copies of what it handles in the temporary
folder of your account on this Mac. It removes them when it ends; if it is killed,
they can stay until macOS clears that folder.

On a network volume macOS did not let a hook create files when we tried it. A
folder in iCloud Drive has not been tried: write a test file.

## Adding your own

1. Make the file executable (`chmod 755 my-hook`). A script needs a first line
   such as `#!/bin/sh`.
2. **Settings → Integrations → Hooks → Add Hook → Your Own Program…**, select the file, and read what the
   app says about it before you agree.
3. Turn on the events it should get. A new hook gets none. The box for speaker names
   asks you once more, since with it the hook gets everything that was said.

The app offers no other way: neither the automation API nor a debug route can add
or change a hook. Software that runs as your user can: it can edit the list the
app has stored, as it can replace the program itself.

The file you select is started as it is. If it is a link, the link is kept, so a
program installed by a package manager still runs after an upgrade. The app does
not start a file that is not executable, that belongs to a user other than you or
root, or that your group or others may write to.

> **A hook runs with the rights of your user account.** It can read and change
> what you can. The app checks who may change the file, not what is in it, and not
> who may change the folder it is in: add only programs you trust. Titles and file
> names can contain names of people, and the files hold what was said: a transcript
> holds every word, and who said it.

A hook does not get the permissions you gave Meeting Transcriber, such as the
microphone or the screen recording. For what macOS protects, which can include
files in Documents, Desktop or Downloads, macOS may ask you in the hook's own
name, or refuse. A shell script can be refused without a question. That is why
there are copies, see [Files](#files).

Try a hook without a meeting by sending it one of the samples, in a folder with
the copy it names:

```sh
mkdir input
echo '# Notes' > input/notes.md
./my-hook < docs/hooks/notes.finished.json
```

There is a sample for each case in [`docs/hooks/`](hooks/), exactly as the app
sends it.

## Two examples

Both copy the notes of every meeting to `~/Notes`.
[`copy-notes.sh`](hooks/copy-notes.sh) uses only what macOS has:

```sh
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
```

[`copy-notes.py`](hooks/copy-notes.py) needs Python, which is not part of macOS
and comes with the developer tools or a package manager:

```python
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
```

## What a hook gets

One JSON object on one line, in UTF-8, with a newline at its end. Every field
listed here is always there; "or null" means that its value can be `null`. The
order of the fields means nothing. Times are UTC with milliseconds
(`2026-01-15T10:46:12.345Z`). A `path` is absolute, an `input_path` is relative to
the folder the hook starts in.

| Field | Type | Meaning |
|---|---|---|
| `hook_api_version` | string | The version of what this page describes, `"0.1.2"` |
| `event` | string | `"recording.finished"`, `"transcript.finished"` (since 0.1.1), `"notes.finished"` or `"names.requested"` (since 0.1.2) |
| `event_id` | string | Identifies one result, see [Duplicates](#duplicates-and-missed-events) |
| `occurred_at` | time | When the app produced the event |
| `job_id` | string or null | The job, as in the [automation API](automation-api.md). Null for a record-only recording, which has no job |
| `meeting.title` | string or null | The title of the meeting. Null when the app only has a name it made up, such as "Teams Call" or a file name |
| `capture` | object or null | When the app recorded. Null when it recorded nothing for this job: an imported file, notes from a transcript, a recording recovered after a crash |
| `capture.started_at` | time | |
| `capture.ended_at` | time | Never before `started_at` |

`capture` says when the app recorded, which is not always when the meeting took
place. From a Teams title the app cuts the organisation and the account at its
end, as far as it can tell them apart. Everything else in a title is as somebody
typed it, with quotes and line breaks.

### `recording.finished`

| Field | Type | Meaning |
|---|---|---|
| `recording.app_name` | string | The recorded app or microphone |
| `recording.mode` | string | `"processed"`: a job transcribes it now. `"record_only"`: the files are the result |
| `recording.files` | object or null | The files, when they are at their final place |
| `recording.files.mix.path` | path | The combined recording |
| `recording.files.mix.input_path` | string or null | The copy of it. Null when there is none, see [Files](#files) |
| `recording.files.app.path` | path or null | The track of the app. Null when there is none |
| `recording.files.app.input_path` | string or null | The copy of it |
| `recording.files.mic.path` | path or null | The track of the microphone. Null when there is none |
| `recording.files.mic.input_path` | string or null | The copy of it |
| `recording.files.sidecar.path` | path | The JSON file with participants, trigger, microphone offset and mute times |
| `recording.files.sidecar.input_path` | string or null | The copy of it |

`recording.files` is null for a processed recording, because the app is about to
move its files. Test `recording.files` itself and not `recording.mode`: a later
version can fill it.

It is sent for every recording the app itself ended and saved, whatever ended it:
the meeting was over, you stopped it, the app was quit. It is not sent for a
recording that failed, for one recovered after a crash, or for an import.

### `transcript.finished`

| Field | Type | Meaning |
|---|---|---|
| `transcript.path` | path or null | The transcript, a text file. Null when "Save raw transcript separately" is off, or the file is gone |
| `transcript.input_path` | string or null | The copy of it. Null when there is none, see [Files](#files) |

It is sent once, when a job is done that has made a transcript: of a recording or
of an import, with meeting notes or without, also when the notes failed. What the
hook gets is the final text. The names of the speakers were confirmed, skipped, or
accepted when the wait for them ran out, and voices you left out are not in it.
When the job also has notes, `notes.finished` follows.

The copy holds the text as it was when the names were settled, also if the file
has changed since, and *Run Again* gives the hook the same text. If the app ended
before the job was done, it takes the file as it is after the restart. With "Save raw
transcript separately" off, the hook still gets its copy, and `path` is null,
because the app can delete the file. At least one of the two is never null.

With a notes provider it comes after the notes, which can take minutes, because
the app can rename the transcript after their title. Nothing is sent earlier when
that is off: the order is the same for everybody.

It is not sent

- for a recording that is only recorded, and for a job that failed or was
  cancelled, also while the notes were being made;
- for notes made from a transcript or made again;
- when the speakers could not be named, because the data for that was gone, or
  because the names you gave could not be written into the file;
- when there is nothing to give: the app keeps no file and may not copy it (see
  [Files](#files)), or could not read it;
- when the app had to read the file for it, and that took longer than ten seconds.
  This can only be when the names were not confirmed and there is no notes
  provider, after a restart, or when you retry a meeting you left voices out of
  and its notes were made already;
- when no hook had the event turned on at the moment the names were settled.

### `notes.finished`

| Field | Type | Meaning |
|---|---|---|
| `notes.path` | path | The notes, a Markdown file |
| `notes.input_path` | string or null | The copy of them. Null when there is none, see [Files](#files) |
| `transcript.path` | path or null | The transcript. Null when you keep none |
| `transcript.input_path` | string or null | The copy of it |

It is sent when a job has saved its notes: after a recording, an import, or notes
made from a transcript, and also when notes that had failed are made again. The
names in the notes are settled by then. It does not wait for the export to Notion.

**Without notes there is no such event.** With the provider set to "None (Transcript
Only)", use `transcript.finished`.

### `names.requested`

Not an event like the others, but a question, which goes to one hook only and is
answered on standard output. See [Suggesting speaker names](#suggesting-speaker-names)
for when it is asked and how to answer.

| Field | Type | Meaning |
|---|---|---|
| `naming.app_name` | string | The recorded app or microphone, as `recording.app_name` in `recording.finished` |
| `naming.speakers` | array | The voices the app wants names for, by label. Never empty |
| `naming.speakers[].label` | string | Stands for the voice in this question and in the answer, and nowhere else: when the speakers are detected again, the same label can be another voice. Do not read anything into it |
| `naming.speakers[].track` | string or null | `"app"`: heard from the recorded app, so from the others. `"mic"`: from your microphone. Null when the app cannot tell |
| `naming.speakers[].turns` | array | When this voice spoke, in order. Can be empty |
| `naming.speakers[].turns[].started_at` | time | |
| `naming.speakers[].turns[].ended_at` | time | |
| `naming.segments` | array or null | What was said, in order. Null when the app has no transcript to give, empty when nothing was said |
| `naming.segments[].label` | string or null | The voice that said it. Null when the app gave it to none |
| `naming.segments[].started_at` | time | |
| `naming.segments[].ended_at` | time | |
| `naming.segments[].time_estimated` | boolean | True when the app does not know the times of all the words, and spread them over the time somebody spoke |
| `naming.segments[].text` | string | The words |

`job_id` and `capture` are never null in a question. The names the app has recognised
by itself are not in it, nor are the participants. The times in `naming` can become
null in a later version, for recordings whose time of day is not known.

The times are made to be compared with what another program saw at the time, such as
who was marked as speaking in a call. They come from the start of the recording's first
sound, so a turn can begin slightly before `capture.started_at`. We have not
measured how exact they are; allow for a second or more, and expect that the
recognition itself draws the line between two people a little early or late.

### Files

`path` says where a file is. macOS may keep the hook from opening it there: the
default output folder is in Downloads, where a shell script is refused without a
question. **Read `input_path` instead**, a copy the app makes for this run:
`input/notes.md`, for example. It is relative, so read it before you change the
folder. The name says what the file is; the name of the original is in `path`.
When the output folder is reached through a link, the paths of a recording name the
folder the link leads to.

- A copy can be read and not written, and a change to it does not reach the
  original. It is gone when the hook's own process ends, so a child that goes on
  has to take what it needs before. Until then, other programs that run as your
  user can read it.
- `input_path` is null when `path` is null, except in `transcript.finished`, and
  when the app made no copy. The app
  copies only files it made itself or you picked in the app, since it may read
  more than the hook. A transcript named over the automation API is not copied,
  nor are the notes made from it, and neither is a link.
- After a restart, the app knows its own notes and transcripts only by their
  folder and name. These are then not copied: a transcript you had picked before
  it and the notes made from that, files in an output folder that was changed
  meanwhile, files that had been renamed to the AI meeting title, and files with
  a second name (a hard link).
- A recording named in the job list the app has saved is still processed after a
  restart, and what the app makes from it counts as its own file.
- A recording of more than 32 MiB is only copied when it is on the same volume as
  the temporary folder, normally the one macOS is on, where a copy takes no space.
  With an output folder on another disk its `input_path` is null.
- When a copy that is named cannot be made, the hook is not started and the run
  counts as failed.

Every path in a payload names a file that is there when the event is produced, and
the app does not move or delete it afterwards as part of the same job. With
Notion's "Skip local Markdown file on success", the notes file therefore stays
once a hook was told about it. A hook can delete it. When notes that failed are made
again, a transcript a hook was told about keeps its name, even if files are
named after the AI meeting title.

You or a sync program can still change or remove a file before the hook looks, so
a hook checks first.

### What is never in it

No text of the notes or the transcript, no audio, no participants or speaker
names, no account names, keys, warnings or error messages. A payload names files
and does not quote them; what was said, and who took
part, is in the copies.

`names.requested` is the exception: it holds everything that was said, and no file.

## Suggesting speaker names

After a recording the app asks you who the voices are. A hook of your own can help
with that, in one of two ways or both: it says who a voice is, when it knows who
spoke, such as a program that read along in the call; or it only lists who was there,
from a calendar for example, and you choose. It is a box of its own on the hook,
**When speaker names are needed**, and only one hook that is on can have it: when you
turn a hook on again while another has the box, its own is cleared. The ready-made
hooks do not have it.

- The naming window opens as always and does not wait for the hook. What it suggests
  appears there as a button next to the voice, with the name of the hook. **No field is
  filled by itself**: you click a name, or **Use Suggested Names** for all of them,
  and then confirm.
- **Use Suggested Names** leaves out the fields that have a name, those where you
  deleted one, and every name the app knows a voice of: confirming one of those can add
  this voice to that person for good, so it takes a click of its own. Such a name is marked
  "known speaker". One that differs in upper and lower case only is another name to the
  app; it is marked as similar, and left out too.
- **People it lists** are buttons at every voice, next to the participants the app has
  read itself. Of a long list the first eight are shown, and the rest when you type or
  click **More**. **Use Suggested Names** takes none of them, since the list does not
  say whose voice it is.
- The question is asked when a recording starts to wait for names, and again after
  **Re-run**, when the voices have new labels: also for an older recording, whose
  text the hook then gets again.
- It is not asked for an import, for a recording recovered after a crash, for one in
  which the time of day and the time the Mac was awake came to differ by more than a
  second, as they do when it sleeps or its clock is set, or when nobody will be asked for
  names. Nor again after a restart: the suggestions are only in memory and are gone then.

**To answer**, write one JSON object to standard output and exit with code 0, within 60
seconds:

```json
{
  "hook_api_version": "0.1.2",
  "event_id": "0F0E3B52-5C0B-4C55-9F0C-0E7A4B7B1E11",
  "names": [{ "label": "R_S1", "name": "Alex" }],
  "participants": ["Alex", "Kim"]
}
```

- `event_id` is the one of the question. A `label` is one of `naming.speakers`. Leave out
  the voices you do not know. Two voices can have the same name. Other fields are
  ignored.
- `participants` are the people who were there, as far as you know. At most 100 count,
  and a name that is there twice counts once.
- Either list can be missing or empty. To suggest nothing, write nothing.
- **The run counts as failed**, and nothing of it is used, when the exit code is not 0,
  when it is more than 64 KB, when it is not such an object, when a field has another
  type or one other than the two lists is missing, when the `event_id` is another one,
  or when `hook_api_version` is not three numbers of which the first two are those of
  the app.
- **A single name is left out**, and the others count, when its label is unknown or is
  there twice in `names`, or when the name, without white space at its ends, is longer
  than 100 characters (or 400 bytes), has no letter and no digit, is one of the labels,
  holds a line break, a tab, any space but the ordinary one (U+0020), such as a no-break
  or an ideographic space, or another invisible character, or one of `: < > [ ]` and the
  backtick. So "Jan Kowalski" is fine, and "Alex [External]" is left out: remove such
  additions. These characters mean something in a transcript.

The program is stopped after the 60 seconds, when you confirm or skip before it is done,
when you turn the box or the hook off, and when the app quits. It can run while another
run of the same hook is still at work on a finished recording. At most two questions are
asked at the same time, the newest question first, so that of a recording you ran the
speaker detection for again comes before older ones. Nothing of this is repeated, and
the last failure stays in Settings under **Show Details** until you clear it, another
question fails, you turn the box off or the app quits.

What the app does with the answer is no more than the buttons. What the program
does besides is up to it: it runs with your rights, can keep what was said, and could
name speakers itself through the automation API.

The simplest useful one lists the people you usually meet, one name per line in the file
`meeting-people.txt` in your home folder, and looks at nothing that was said
([`people.sh`](hooks/people.sh)):

```sh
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
```

This one suggests your own name for the microphone, when exactly one voice was found there
([`my-own-name.sh`](hooks/my-own-name.sh)). That one voice can also be somebody else
next to you, or the others out of your loudspeaker:

```sh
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
```

Try yours without a meeting, and without the app:

```sh
./my-hook < docs/hooks/names.requested.json
```

The two scripts above put what they read into a folder `answer.` and six letters, and
remove it at their end. If you kill one that you tried by hand, it can stay behind; the
app removes it with the working folder.

## How it is started

| | |
|---|---|
| Program | Started directly, without a shell and without arguments |
| Standard input | The JSON object. Read it to its end |
| Standard output | Thrown away, except for the answer to `names.requested`. Write messages to standard error |
| Standard error | About the last 4 KB are shown when the run fails |
| Working folder | A new folder of its own with the copies in `input` and nothing else, removed after the run. When the app quit before the hook's end, the next run of a hook or the next launch removes it |
| Environment | `HOME`, `USER`, `LOGNAME`, `SHELL`, `TMPDIR`, `LANG=en_US.UTF-8`, `PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin`, and nothing from your shell's setup. Rely only on `HOME`, `TMPDIR` and the system folders in `PATH` |
| Time | Ten minutes, not counting sleep, and 60 seconds for `names.requested`. Copying the files before that has the same limit, and a hook whose files are not there by then does not start. After its ten minutes its process group gets SIGTERM, and SIGKILL one second later if the program itself still runs. A child that ignores SIGTERM, or has a process group of its own, is left alone |

The app does not wait for a hook, and a hook that fails changes nothing about the
recording or the notes.

- **Exit code 0** means it worked. Every other exit code, an end by a signal and
  the end of the ten minutes count as failed.
- Each hook runs one program at a time, in the order the events came. Several
  hooks do not wait for each other. A question for speaker names does not wait in that
  order, so it can run next to one of them.
- **Nothing is repeated by itself.** Failed runs are listed in Settings, where
  *Run Again* starts them again and *Show Details* shows what they wrote. A question
  for speaker names cannot be run again. The list
  is gone when the app quits. A hook that talks to an unreliable service tries
  again itself, within its ten minutes.
- A notification tells you when a hook starts to fail, once and not for every run. For
  speaker names the naming window says it instead.
- Quitting the app does not end a running program of your own, unless it is asked for
  speaker names. Logging out or
  shutting down does. A ready-made hook gets a few seconds and is then stopped.
- For work that takes longer, start a process of its own and exit.

## Duplicates and missed events

**The same event can arrive twice**, with the same `event_id`: after a crash at the
wrong moment, or because you ran it again. Remember the `event_id` if doing the
work twice does harm. Do not skip by `job_id`: the same job can have another
result later.

**An event can be missed.** The app keeps nothing on disk:

- Quitting drops the events that wait behind a running hook. A recording that is
  still running at that moment is finished first, and its hook is started if there
  is time.
- A crash loses what was not started yet. A recording recovered afterwards sends no
  `recording.finished`.
- A hook holds at most 100 events, waiting and failed together. When it is full, a
  new event replaces the oldest failed one; when all are waiting, the new one is
  not delivered and Settings says so.

A program that must not miss anything looks into the output folder from time to
time: a `.md` file is the notes of a job, and a `*_meta.json` completes a
record-only recording. For a job it knows, it can ask
[`GET /v1/jobs/<id>`](automation-api.md).

## Loops

A hook that gives the app new work gets events for that work too. Sending
`transcript.path` or a recording back through the automation API or a watched
script starts a job, that job sends `notes.finished`, and the hook runs again,
without end. With a recording, that job sends `transcript.finished` too; notes made
from a transcript do not. `POST /v1/jobs/notes/generate` stops at a transcript that has a
notes file next to it (notes that are only in Notion do not count), but not with
`"again": true`, where every round leaves another file. Keep a list of what the
hook has sent, or check `capture`: it is null for everything the app did not
record itself.

## Versions

`hook_api_version` is a [semantic version](https://semver.org) of its own, apart
from the version of the app. Fields and events can be added at any time, so ignore
what you do not know. That goes for values too: `event` and `recording.mode` can
get new ones. Treat a value you do not know as unknown, and not as one of those
listed here. A field that is there is not renamed, removed or given
another meaning without a new major version, or, while the version starts with 0,
without a new second number.
