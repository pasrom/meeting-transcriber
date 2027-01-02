# Local Automation API

A versioned, localhost-only HTTP API for driving the transcription pipeline
headlessly: feed an audio file in, get a diarized transcript (and optionally an
LLM protocol) back, all without touching the menu-bar UI. It is intended for
fleet / agent-orchestration use cases (a Mac mini that records and a separate
machine that drives processing over the loopback interface, or an AI agent that
submits files and reads results).

The API is served by the embedded `DebugRPCServer` and lives under the `/v1`
prefix. The `/v1` surface carries a stability contract; the unversioned debug
endpoints (`/state`, `/metrics`, `/screenshot`, `/action/*`) are inspection-only
and may change without notice.

The inspection-only `/state` response's `lastJob` also exposes the optional
`export` object described under [JobStatusDTO](#jobstatusdto), and its
`channelHealth.events` the capture event log described under
[Capture events in /state](#capture-events-in-state).

## Availability

- **Homebrew / direct build only.** The whole server is compiled out of the App
  Store variant (`#if !APPSTORE`), because the sandbox forbids the
  `network.server` entitlement the listener needs.
- **Off by default.** Enable it one of two ways:
  - **Settings → Integrations → "Local Automation API"** (persistent toggle, backed
    by the `debugRPCEnabled` user default).
  - **`MEETINGTRANSCRIBER_DEBUG_RPC=1`** environment variable, which force-starts
    the server at launch (used by `./scripts/run_app.sh` and the E2E drivers).
- **Bind address:** `127.0.0.1:9876`. The listener is pinned to the IPv4
  loopback and accepts local connections only; it is never reachable off the
  machine.

If the port is taken or the server cannot start, the app tries again four times
within about a minute and then stops trying. Settings says so below the switch;
turning it off and on starts over.

## Authentication

Two layers of defense, both enforced on every request:

1. **Bearer token.** Send `Authorization: Bearer <token>`. The token is a
   64-character hex string (32 bytes of entropy) stored at
   `~/Library/Application Support/MeetingTranscriber/.rpc-token` (mode `0600`).
   A new token is written every time the server starts: at each app launch
   with the API on, and each time the toggle is switched off and back on. The
   file is replaced just after the server starts listening, and the old value
   stops working with the server it belonged to, so read the file when you make
   the request (or again after a `401`) rather than keeping a copy. A missing or
   wrong token returns `401`. Comparison is constant-time.
2. **Origin / Host guard.** Any request carrying a non-empty browser `Origin`
   header, the literal `null` included, is rejected with `403`, which blocks
   CSRF and DNS-rebinding from a page running locally. The `Host` header, when
   present, must be `127.0.0.1` or `localhost` (with or without the port), else
   `403`. The match is exact and case-sensitive (`Host: LOCALHOST:9876` is
   refused). `curl` and native CLIs send no `Origin` and a `Host` naming the
   loopback address they connect to, so they pass; a browser page sends an
   `Origin`, so it is kept out.

The examples below use these two lines. `auth` reads the token for each
request and curl takes the header from stdin (`-H @-`). Written into the
command as `-H "Authorization: ..."`, the token would show in the process list
while curl runs. [`mt-cli`](../tools/mt-cli/) reads the token by itself.

```bash
auth() { printf 'Authorization: Bearer %s\n' "$(cat ~/Library/Application\ Support/MeetingTranscriber/.rpc-token)"; }
BASE=http://127.0.0.1:9876
```

## Request size

A request (request line, headers, and body together) may be up to 64 KiB,
except `POST /v1/upload`, whose body may be up to 1 GiB and is written to a
file as it arrives instead of being held in memory (see
[POST /v1/upload](#post-v1upload)). One request is served per connection, and
the server closes the connection after the response.

- A head (request line and headers) that does not end within 64 KiB closes the
  connection without a response. Answering it with `431` is a possible later
  change.
- A request that fails the Origin, Host or token check is answered `403` or
  `401` from its head, whatever its size and before any other check, so a caller
  without the token learns nothing about the limits.
- A request that passes them is still answered without being routed, in this
  order, when it has one of these problems: `411` for a `Transfer-Encoding`
  (chunked) body, which the server does not decode; `400` for a `Content-Length`
  that is not a non-negative decimal integer; `413` when head and body exceed
  64 KiB. The `411` and `400` apply at any size: a chunked request was routed
  with an empty body before, and a non-numeric `Content-Length` was read as 0.
  `POST /v1/upload` also gets `411` without a `Content-Length`, and `413` when
  its body exceeds 1 GiB.
- A refused request is still read, so the client can finish writing and then
  read the status instead of a connection reset: up to 64 KiB of declared body
  are read before the status is sent; a larger body is discarded after the
  status until its declared end or the client's close. A refused body is read
  up to 64 MiB; past that the connection is closed with the rest unread, and
  the client may see a reset instead of the status. An upload refused at
  admission (`400`, `415`, `429`, `507`, `500`) or after a failed write is
  read up to 1 GiB instead, so its client can read the status.
- A connection that makes no progress for 30 seconds is closed: while the
  request is being sent or a refused body drained, and while the response is
  being read. The wait of a running request does not count, so a blocking
  `POST /v1/transcribe` may take its full `maxWaitSeconds`.
- At most 32 connections are served at once. A blocking `POST /v1/transcribe`
  holds its connection for its whole wait and counts toward that. A connection
  over the limit is answered `503` (`too many connections`), after the Origin,
  Host and token check, so a caller without the token still gets `401`; with 64
  connections open, refused ones included, a new one is closed without a
  response. The limit is shared by every local client: a local process without
  the token that keeps opening connections can occupy it, and token holders
  then see `503`. That is accepted for now. A client that disconnects while its
  request runs keeps its connection counted until the request returns, which
  for `POST /v1/transcribe` can be its full `maxWaitSeconds`.
- The request line and headers must arrive within 10 seconds of connecting,
  and a refused request must be fully sent within that time too, else the
  connection is closed without a response or after the status. A client that
  sends its request at once is not affected. An upload refused at admission
  (`400`, `415`, `429`, `507`, `500`) or after a failed write is not under this
  deadline: its body may take as long as it needs to arrive, as long as it
  keeps arriving. Every other refusal, `411` and `413` included, keeps the
  64 MiB bound and this deadline.

## Endpoints

| Method | Path | Purpose |
|--------|------|---------|
| `POST` | `/v1/upload` | Store one audio or video file sent as the request body; returns an upload ID. |
| `POST` | `/v1/transcribe` | Enqueue one file and block until it finishes (or the wait elapses). |
| `POST` | `/v1/jobs` | Enqueue one or more files, return immediately with the created job IDs. |
| `GET`  | `/v1/jobs` | Discover recently finished jobs, including watch-loop recordings and finished jobs still in the queue. |
| `GET`  | `/v1/jobs/<id>` | Read a job's status and result paths (live or finished). |
| `GET`  | `/v1/jobs/<id>/naming` | Read the pending speaker-naming choice for a job. |
| `POST` | `/v1/jobs/<id>/naming` | Confirm speaker names for a job. |
| `POST` | `/v1/jobs/<id>/naming/skip` | Skip naming for a job (accept auto-assigned names). |
| `POST` | `/v1/jobs/<id>/notes/retry` | Generate a job's failed meeting notes again from its transcript. |
| `POST` | `/v1/jobs/notes/retry` | The same for every job whose meeting notes failed. |
| `POST` | `/v1/jobs/notes/generate` | Generate meeting notes for saved transcripts (`.txt`), one job per file. |
| `GET`  | `/v1/watch` | Read whether the app is watching for meetings. |
| `POST` | `/v1/watch` | Start, stop or toggle meeting watching. |
| `GET`  | `/v1/record` | Read whether a microphone-only recording is running. |
| `POST` | `/v1/record` | Start, stop or toggle a microphone-only recording. |
| `GET`  | `/v1/mic-mute` | Read the current recording's microphone mute state. |
| `POST` | `/v1/mic-mute` | Set the current recording's microphone mute state. |
| `GET`  | `/v1/captions` | Read whether live captions run without a recording. |
| `POST` | `/v1/captions` | Start, stop or toggle live captions without a recording. |

A query string is stripped before routing, so `/v1/jobs/<id>?foo=bar` still
resolves the id. Two query parameters have meaning: `filename` on
`POST /v1/upload`, and `include=transcript` on `POST /v1/transcribe` and
`GET /v1/jobs/<id>` (see [Inline transcript](#inline-transcript)).

### POST /v1/upload

Store one audio or video file in the app's own uploads folder, for a client on
another host or in a container that cannot hand the app a path. The request
body is the raw file, not multipart:

```bash
auth | curl -sS -X POST "$BASE/v1/upload?filename=standup.m4a" \
  -H @- \
  -H "Content-Type: application/octet-stream" \
  --data-binary @standup.m4a
# {"uploadID":"3f0c...e9","bytes":5242880}
```

- `filename` (required): the file's name. Its extension decides how the file is
  decoded, and its stem becomes the job title. Percent-encode the value; `+` is
  not read as a space. The extension is the text after the last `.` of the
  decoded value, 1 to 5 letters or digits, case-insensitive, and must be one
  the import panel accepts: `wav`, `mp3`, `m4a`, `aif`/`aiff`, `flac`, `amr`,
  `opus`, `ogg`, `oga`, `3gp`, `3g2`, `mp4`, `m4v`, `mov`, plus `mkv` and `webm`
  only when ffmpeg is installed. That is narrower than a `path` import, which
  takes any existing file.
- `Content-Length` (required): the body's size, at most 1 GiB. A chunked body
  is refused with `411`.
- `Content-Type` is not read.
- `Expect: 100-continue` is answered with `100 Continue` once the upload is
  admitted, so a client that sends it learns about a refusal before it sends
  a body over 64 KiB. A refused body of 64 KiB or less is read before the
  status is sent, so such a client waits out its own expect timeout first.
- Response `200 OK`, `application/json`: `{"uploadID":"<32 hex>","bytes":<n>}`.
  The ID is opaque. Pass it as `uploadID` to
  [POST /v1/transcribe](#post-v1transcribe) or in `uploadIDs` to
  [POST /v1/jobs](#post-v1jobs), in place of a path. `Idempotency-Key` is not
  read here: a repeated upload is a second stored file.

The upload is checked from its head, after the token, before any body byte is
stored, in this order: `400` for a missing or undecodable `filename`, one
without an extension, or an empty body; `415` for an extension not on the list;
`429` while two uploads are already being received (retry shortly), or when the
uploads folder holds 16 files and none of them is an unused upload (every one
belongs to a job that still reads it; retry when jobs have finished); `507`
when the body is larger than the volume's free space minus a 1 GiB reserve;
`500` when the file cannot be created. A write that fails while the body
arrives is answered `500` too, after the rest of the body is read, and the
partial file is deleted. A client that stops sending before the declared
length gets no response, and its partial file is deleted.

Storage and lifetime:

- Files are stored as `<id>.<ext>` in `~/Library/Application
  Support/MeetingTranscriber/uploads` (folder mode 0700, file mode 0600). No
  client text becomes part of a path.
- At most 8 uploads are kept unused. When a 9th is stored completely, the
  oldest unused one and its ID are dropped, so a client that uploads many
  files before using them can find an ID gone (`404` later).
- The folder holds at most 16 files at rest, unused uploads and files jobs
  still read alike; when a new upload completes over that, the oldest unused
  upload is dropped. If none is left to drop (a job took it while the new one
  arrived, or another upload finished at the same moment and took it), the new upload is deleted and answered `429`, never stored behind a
  `200`. At most 16 GiB at rest, 18 GiB while two uploads arrive.
- Unused uploads do not survive the server: the uploads folder is swept when
  the server starts, keeping only files an unfinished job still reads. An
  upload ID is as short-lived as the token: after the app or the API restarts
  it answers `404`, even while a job made from it still runs; follow the job
  ID you were given instead.
- A job made from an upload deletes the file once it no longer reads it: when
  it finishes, fails, waits for speaker names, or is removed. A failed upload
  job offers no Retry, unless the user left voices out of it in the naming
  window, which needs no audio; upload the file again. One loss is known and accepted:
  any upload job without such an answer whose speaker names were confirmed (in the dialog, over the
  API, or by accepting the auto-names) and that a quit interrupts while its
  meeting notes are generated, and likewise one re-diarized from the naming
  dialog, may have to run again from its audio on the next launch; its upload
  is already gone, so it ends as failed with that reason instead. Only a job
  made from an upload ID owns the file: a job imported by path never deletes
  one.

From another host, forward the same port number (the `Host` header must name
`127.0.0.1` or `localhost` with the server's port, see
[Authentication](#authentication)), for example `ssh -L 9876:127.0.0.1:9876
mac`, and read the token file again after the app or the API restarts.

### POST /v1/transcribe

The one-call path: enqueue a single file and wait for a terminal result. The job
runs with headless auto-skip, so a multi-speaker recording completes on its own
(accepting the auto-assigned speaker names) instead of parking on the
interactive naming dialog.

Request body:

```json
{ "path": "/absolute/path/to/audio.wav", "maxWaitSeconds": 600 }
{ "uploadID": "3f0c...e9", "maxWaitSeconds": 600 }
```

- `path` or `uploadID`, exactly one (`400` otherwise). `path`: absolute path to
  an audio/video file readable by the app. `uploadID`: the ID
  [POST /v1/upload](#post-v1upload) answered; the job is titled after the
  upload's `filename`.
- `maxWaitSeconds` (optional): how long to block. Default `600`, clamped to
  `[0, 1800]`. Use `0` to enqueue and return the current status without waiting.
- An upload becomes a job once. A repeat with the same `uploadID` starts
  nothing and answers that job's current status (`200` or `202`), the same as
  an `Idempotency-Key` repeat, so a client whose HTTP timeout fired can send
  the request again. A repeat while the first request still waits gets the
  same job.

Responses:

- `200 OK` with a [JobStatusDTO](#jobstatusdto) once the job reaches a terminal
  state (`done` or `error`).
- `202 Accepted` with a JobStatusDTO if the wait elapsed while the job was still
  running. The job keeps running; poll `GET /v1/jobs/<id>` until it is terminal.
- `400 Bad Request` if neither or both of `path` and `uploadID` are given,
  `path` is empty, the body is undecodable, the file does not exist on disk, or
  `uploadID` is not 32 lowercase hex characters, or `path` lies in the
  app's uploads folder (that folder belongs to `POST /v1/upload`; pass the
  `uploadID` instead).
- `404 Not Found` for a well-formed `uploadID` the server does not know (never
  issued, dropped as the oldest unused upload, or from before a restart), or
  whose job can no longer be read (cancelled, or aged out of the finished-job
  records). A `path` that does not exist stays `400`.

```bash
auth | curl -sS -X POST "$BASE/v1/transcribe" \
  -H @- \
  -H "Content-Type: application/json" \
  -d '{"path":"/Users/me/Recordings/standup.wav","maxWaitSeconds":900}'
```

#### Inline transcript

By default the response carries only metadata and a `transcriptPath` — fine when
the client shares a filesystem with the app, useless for a remote agent that
cannot read that path. Add `?include=transcript` to fold the transcript text into
the response as a `transcript` field:

```bash
auth | curl -sS -X POST "$BASE/v1/transcribe?include=transcript" \
  -H @- -H "Content-Type: application/json" \
  -d '{"path":"/Users/me/Recordings/standup.wav"}'
```

- Opt-in only. Without the parameter the wire shape is unchanged (no `transcript`
  key), so existing clients are unaffected.
- Populated on the terminal `200` response (and on `GET /v1/jobs/<id>?include=transcript`).
  A `202` (still running) has no transcript yet, so the field is absent.
- Best-effort: if the transcript file is missing or unreadable the field is
  omitted and `transcriptPath` is still returned — opting in never turns a
  finished job into an error.

### POST /v1/jobs

Enqueue one or more files without blocking. Returns the created job IDs so a
client can poll each one.

Files of one recording are grouped into one dual-source job, so they return one
job ID: `<stem>_app` with `<stem>_mic`, or `<stem>_mix`, in the same folder, as
`.wav` or as `.flac` (the container the app can keep a finished recording's
tracks in), in any mix of the two. Where both spellings of one track are
given, the `.wav` is used. A lone `_app` or `_mic` is a job of its own, like
any other file.

Request body, `paths` or `uploadIDs`, exactly one, non-empty:

```json
{ "paths": ["/abs/one.wav", "/abs/two.wav"] }
{ "uploadIDs": ["3f0c...e9", "a1b2...77"] }
```

Each upload is one single-source job titled after its `filename`; uploads are
never grouped into a dual-source job. All IDs are checked before anything is
enqueued. An ID given twice counts once, and an ID that already has a job
returns that job and starts nothing, so `jobIDs` lists one job per distinct ID
in first-occurrence order, existing jobs beside new ones.

Responses:

- `200 OK` with `{ "jobIDs": ["<uuid>", ...] }`.
- `400 Bad Request` if neither or both of `paths` and `uploadIDs` are given,
  either is empty, the body is undecodable, an ID is malformed, or a path
  lies in the app's uploads folder.
- `404 Not Found` if any upload ID is unknown, or names a job that can no
  longer be read; nothing is enqueued then.

```bash
auth | curl -sS -X POST "$BASE/v1/jobs" \
  -H @- \
  -H "Content-Type: application/json" \
  -d '{"paths":["/Users/me/Recordings/standup.wav"]}'
```

### GET /v1/jobs

Returns `200 OK` with `{"jobs": [...]}`. Each entry is a
[JobStatusDTO](#jobstatusdto) in a terminal state (`done` or `error`), including
jobs from watch-loop recordings. The list combines the persisted store of up
to 200 finished jobs with finished jobs still in the queue. A finished job in
the queue remains discoverable after its store record is evicted. If a job is
running again, it returns to the list when it finishes.

Entries are sorted newest first by `finishedAt`. Older store records that
predate the timestamp are listed after dated entries, in their stored order.
Finished jobs still in the queue with neither a `finishedAt` timestamp nor a
store record are listed last, after the undated store records.
An empty list is `{"jobs":[]}`. To retrieve inline transcript text, use the
individual job's `GET /v1/jobs/<id>?include=transcript`.

```bash
auth | curl -sS "$BASE/v1/jobs" -H @-
```

### GET /v1/jobs/&lt;id&gt;

Read a job's current status. Answers for both live (in-flight) jobs and finished
jobs that have already been reaped from the in-memory queue: terminal records
are persisted to a small file-backed store (cap 200, owner-only) that survives
both the queue's 60-second cleanup of finished jobs (deferred while a native
menu is open) and an app restart. A job whose Notion export failed stays in the
queue and terminal store for retry even when its original audio is gone. After
a successful export retry, the normal 60-second cleanup starts. Until then the
job is held until **Discard Notion Retry** in the menu; its audio sidecars are
released as soon as it finishes, because the retry only reads the Markdown. A slow poller
therefore never loses the transcript/protocol paths.

Responses:

- `200 OK` with a [JobStatusDTO](#jobstatusdto).
- `404 Not Found` if the id is unknown (never enqueued, or aged out of the
  terminal store), and for a job cancelled before it finished, which leaves no
  terminal record.

A job in `error` is not necessarily final: the user can retry it from the menu
bar, which moves it back to `waiting` (or straight to `generatingProtocol`, when
an answer that leaves voices out was not finished) under the **same id**, and the stale
`error` record is dropped from the terminal store at that moment. A poller that
sees `error` and keeps polling may therefore see the job run again and end in
`done`. If a retried job is then cancelled, the id answers `404`, not the
earlier error.

```bash
auth | curl -sS "$BASE/v1/jobs/<id>" -H @-
```

### GET /v1/jobs/&lt;id&gt;/naming

Read the speaker-naming choice awaiting resolution for a job. Only meaningful
when the job is in the `speakerNamingPending` state (which the headless
`/v1/transcribe` path skips; this is for interactive automation that wants to
assign names itself).

Responses:

- `200 OK` with a [NamingStatusDTO](#namingstatusdto).
- `404 Not Found` if the id is unknown, the job is not awaiting naming, or its
  speaker data cannot be read (see below).

A job whose speaker data cannot be read stays `speakerNamingPending` with a
warning that names the drive, and confirm and skip answer `409`. It can be named
again once the data can be read. That never happens when the output folder was
deleted or the file itself cannot be read, and no endpoint ends the wait: the
user finishes the meeting in the menu, with Finish Without Names (the job ends
`done` with its transcript, and `POST /v1/jobs/<id>/notes/retry` can make the
notes if a provider is set) or gives it up with Dismiss.

### POST /v1/jobs/&lt;id&gt;/naming

Confirm speaker names for a job that is awaiting naming.

Request body:

```json
{ "mapping": { "Speaker 1": "Alice", "Speaker 2": "Bob" } }
```

Confirming also stores the voices in the speaker DB, as Confirm in the app's
naming window does, so later recordings recognize them: a new name adds a voice,
a known name refines the stored one. Which voices are stored:

- Every label that ends up with a name other than the label itself. A label left
  out of `mapping`, or mapped to an empty string, keeps its `suggested` name, and
  that counts as confirmed, whether the name came from a voice match or from the
  participant list. To store nothing for a speaker, map the label to
  itself; the transcript then shows the label.
- Not the microphone track's voices when the app found the far end's sound in the
  microphone (loudspeaker echo), except speakers who talked mostly while the
  app track was silent. If only one of the two tracks could be diarized on such a
  recording, no voice is stored. The transcript gets the names either way.

A job awaits naming only after diarization found voices; without diarization
there is nothing to confirm (`409`) or store.

Responses:

- `200 OK` on success.
- `409 Conflict` if the job exists but is not awaiting naming (wrong state), or
  its speaker data cannot be read (see the `GET` above).
- `404 Not Found` if the id is unknown.
- `400 Bad Request` if the body is undecodable.

### POST /v1/jobs/&lt;id&gt;/naming/skip

Skip naming for a job (accept the auto-assigned names and let it finish).

Responses:

- `200 OK` on success.
- `409 Conflict` if the job exists but is not awaiting naming, or its speaker
  data cannot be read (see `GET /v1/jobs/<id>/naming`).
- `404 Not Found` if the id is unknown.

### POST /v1/jobs/&lt;id&gt;/notes/retry

Generate the meeting notes of a finished job again, when the first attempt
failed (the job is `done` with the warning "Protocol generation failed —
transcript saved"). Runs from the saved transcript only: no transcription, no
diarization. The job goes back to `waiting` under the **same id** and runs in
turn with the rest of the queue, so poll `GET /v1/jobs/<id>` until it is `done`
again; `protocolPath` is set once the notes are saved. The job keeps the
"Protocol generation failed" warning until then, so a second failure leaves it
retryable, warning included. A retry still waiting when the app quits is still
a notes-only retry after the relaunch. Nothing retries by itself.

Such a job stays in the queue, past the 60-second cleanup and across a restart,
until it is retried or dismissed in the menu.

The same holds for a notes-only job (a retry, or one from
`POST /v1/jobs/notes/generate`) that ended `done` without notes for one of two
reasons, each named by a warning on the job: the meeting notes provider was
switched to None while the job waited ("Choose a meeting notes provider in
Settings → Meeting Notes to make the meeting notes"), or the transcript could not be
read when the job ran ("The saved transcript could not be read, so no meeting
notes were made"). Both stay in the queue and can be retried through this
route. The retry is refused with `409` while no provider is chosen, the chosen
one is not in this version, its selected connection cannot be read, or the
transcript file is missing. A transcript that is there but cannot be read
(blank, not UTF-8, or too large) is accepted with `200` and ends `done` with
the same warning again, so a client should read the job's warnings rather
than retry until the answer changes.

Responses:

- `200 OK` with the job's [JobStatusDTO](#jobstatusdto) (`state: waiting`).
- `409 Conflict` if the job exists but has no failed notes to retry, or the
  retry was refused. A refusal adds a warning to the job: the meeting notes
  provider is None or one this version does not have, or its selected connection
  cannot be read (Settings → Meeting Notes), notes already exist next to the
  transcript (they are never overwritten, and the job stops offering the
  retry), or the transcript is gone (the job keeps offering it).
- `404 Not Found` if the id is unknown.

```bash
auth | curl -sS -X POST "$BASE/v1/jobs/<id>/notes/retry" -H @-
```

### POST /v1/jobs/notes/retry

The same for every job whose meeting notes failed, in queue order. They run one
after another.

Responses:

- `200 OK` with `{"jobIDs":[...]}`, the jobs whose retry started; empty when
  there were none.

```bash
auth | curl -sS -X POST "$BASE/v1/jobs/notes/retry" -H @-
```

### POST /v1/jobs/notes/generate

Generate meeting notes for transcripts already on disk, such as meetings from
before the notes were set up, or whose notes failed and whose job is gone. The
counterpart of the menu's **Generate Meeting Notes from Transcript…**. One job
per file, run in turn with the rest of the queue: notes only, no transcription.
The notes are saved next to each transcript as `<name>.md`, or, for another set
(`again`), as `<name>_notes_2.md` with the next free number. The transcript
itself is never moved, renamed or removed. The
meeting's date and time come from the app's own recording when the
metadata file is still there: `<name>_recording.json` in the `recordings`
folder beside the `protocols` folder the transcript is in. Otherwise a `yyyyMMdd_HHmm`
stamp at the start of the name is given to the model as a date from the file
name, which for an imported recording is the day of the import; the notes'
frontmatter and the Notion page then get no date.

Request body:

```json
{ "paths": ["/abs/20261030_0900_standup.txt", "/abs/20261031_1400_review.txt"], "again": false }
```

`again` is optional. Without it, or with `false`, a transcript that has notes is
left out. With `true` it gets another set in a file of its own, made from the
transcript as it is on disk now; the notes that exist are not touched. That is a
new job, so it runs hooks and creates a Notion page of its own when those are set
up. A further request makes one more file once that job is finished; while it
waits or runs, the transcript is answered as `alreadyQueued`.

Responses:

- `200 OK` with `{ "jobIDs": [...], "notesExist": [...], "unreadable": [...], "alreadyQueued": [...], "inUse": [...] }`:
  the jobs created, in the order given, and the paths left out. `notesExist`
  are transcripts with a `.md` of the same name next to them (never
  overwritten), and always empty with `again`; `unreadable` are paths that are not a `.txt`, missing, empty or
  larger than 16 MiB; `alreadyQueued` are paths given twice, or already waiting
  in a notes-only job; `inUse` are transcripts of a meeting in the queue that is
  not finished: queued or running, waiting for speaker names, or failed and
  still retryable. Such a meeting rewrites its transcript and writes its own
  notes when it finishes, so confirm its speaker names
  (`POST /v1/jobs/<id>/naming`) or skip them
  (`POST /v1/jobs/<id>/naming/skip`), or retry or dismiss a failed one in the
  menu, instead of picking its transcript. Poll each job with
  `GET /v1/jobs/<id>`. A job whose transcript gains notes, or cannot be read
  when it runs, or whose provider was switched to None while it waited, ends
  `done` without notes and with a warning that says why; notes are never
  overwritten. `protocolPath` is what tells a job that saved notes from one
  that did not: it is set only then.
  A job that ended for the provider or the unreadable transcript, or whose
  model call failed, stays in the queue and can be retried with
  `POST /v1/jobs/<id>/notes/retry` (see above); one whose
  transcript gained notes leaves the queue like any finished job.
  The request posts no user notification; the response is the answer.
- `400 Bad Request` if `paths` is missing/empty or the body is undecodable.
- `409 Conflict` if the meeting notes provider is None or one this version does
  not have, or its selected connection cannot be read (Settings → Meeting Notes):
  nothing is queued.

```bash
auth | curl -sS -X POST "$BASE/v1/jobs/notes/generate" \
  -H @- \
  -H "Content-Type: application/json" \
  -d '{"paths":["/Users/me/Documents/MeetingTranscriber/protocols/20261030_0900_standup.txt"]}'
```

### GET /v1/watch

Read whether the app is currently watching for meetings. Returns a
[`WatchStatusDTO`](#watchstatusdto).

```bash
auth | curl -sS "$BASE/v1/watch" -H @-
```

Always `200 OK`. Before the app has finished starting up it reports a steady
"not watching, nothing wrong" state rather than failing, so a client polling on
an interval never has to special-case launch.

### POST /v1/watch

Start, stop or toggle meeting watching — the same thing the menu bar's *Start
Watching* item does.

```bash
auth | curl -sS -X POST "$BASE/v1/watch" \
  -H @- \
  -H "Content-Type: application/json" \
  -d '{"action":"toggle"}'
```

`action` is `start`, `stop`, or `toggle`.

Prefer `start`/`stop` over `toggle` for anything that fires from a button, key
or schedule. A toggle applies a *delta* to a state the caller cannot see
reliably: if a meeting ended (or you started watching from the menu bar) since
the caller last looked, a blind toggle does the opposite of what was intended
and stays inverted until someone notices. `start` and `stop` express the desired
end state and converge no matter what happened in between.

The response body is a [`WatchStatusDTO`](#watchstatusdto) describing the state
**after** the action, so a controller can redraw from the response instead of
racing a follow-up `GET`.

Responses:

- `200 OK` — the request was satisfied. This covers *both* "the state changed"
  and "it was already like that": asking an already-watching app to `start` is a
  satisfied request, not an error. A `stop` while a manual recording owns the
  loop is also `200`: the app is not watching, which is what was asked for.
  It also keeps watching from coming back when that recording ends.
  Read `manualRecording` in the body if you need to distinguish that case.
- `409 Conflict` — refused because a manual (app-picker) recording owns the
  watch loop, and starting would clobber it. Stop that recording first. The body
  is still a `WatchStatusDTO`, with `manualRecording: true`, so a client can
  explain the refusal. Only `start` and a `toggle` that resolves to a start can
  return this.
- `503 Service Unavailable` — the action was attempted but the state did not
  settle within 20 seconds. In practice this means one of two things. An
  unanswered microphone permission dialog: the first watch start on a fresh
  install blocks on it, and on a menu-bar-only app that dialog can sit unnoticed
  behind other windows. Answer it and retry. Or a start right after a stop that
  ended a recording: the start waits until that recording is mixed and queued,
  which for a long recording can take longer than 20 seconds, and every watch
  action sent meanwhile, a stop too, waits for that start. Once the mix is done
  watching starts by itself, unless a manual recording began in the meantime;
  retry after that and you find it on. Note that a *denied* microphone does not produce a `503`
  — watching starts regardless, because app audio records without it, so you get
  `200` with `watching: true`. Check the badge or `permissionsHealthy` for that.
- `400 Bad Request` — the body is not JSON, or `action` is not one of the three
  verbs.

### GET /v1/record

Read whether a microphone-only recording is running. Returns a
[`RecordStatusDTO`](#recordstatusdto).

```bash
auth | curl -sS "$BASE/v1/record" -H @-
```

Always `200 OK`, on the same terms as `GET /v1/watch`: before the app has
finished starting up it reports a steady "not recording, nothing in the way"
state rather than failing.

### POST /v1/record

Record the system microphone with no app audio, for a meeting happening in the
room rather than in an app. The same thing the menu bar's *Record Microphone*
item does.

```bash
auth | curl -sS -X POST "$BASE/v1/record" \
  -H @- \
  -H "Content-Type: application/json" \
  -d '{"action":"start"}'
```

`action` is `start`, `stop`, or `toggle`. Prefer `start`/`stop` for anything
that fires from a button, key or schedule, for the reason spelled out under
`POST /v1/watch`.

The response body is a [`RecordStatusDTO`](#recordstatusdto) describing the state
**after** the action.

Responses:

- `200 OK` — the request was satisfied, covering both "the state changed" and
  "it was already like that". A `stop` while something *else* is being recorded
  is also `200`: no microphone recording is running, which is what was asked
  for, and that other recording is deliberately left alone. This endpoint only
  ever stops the recording it could have started.
- `409 Conflict` — refused because another recording owns the watch loop: an
  auto-detected meeting, or an app-picker recording. Starting would clobber it.
  Stop that recording first, or use `POST /v1/watch` if it is a detected
  meeting. `otherRecordingActive` is normally `true` in the body; it can read
  `false` when the conflict is a start that registered moments earlier and has
  not reached `recording` yet, in which case `startPending` is the one that is
  set. Only `start` and a `toggle` that resolves to a start can return this.
- `412 Precondition Failed` — refused because nothing would be captured. Either
  "No microphone (app audio only)" is set in Settings, or the microphone
  permission is denied or broken, which includes a user who refuses it at the
  prompt this very request opened, or no microphone is connected. Read `noMic`
  and `microphoneHealthy` in the body to tell the setting from the microphone.
  **Retrying does not help**: unlike `503` this answer is stable until someone
  changes something, so a retry loop should stop on it.
- `400 Bad Request` — the body is undecodable or `action` is not one of the
  three verbs. Unlike the codes above this one carries an **empty** body, not a
  `RecordStatusDTO`, because nothing was applied and there is no resulting state
  to report.
- `503 Service Unavailable` — the start was attempted and did not produce a
  recording. Two causes: it did not settle within 20 seconds (in practice an
  unanswered microphone permission dialog), counting the wait for a start that
  was already under way, or the recorder itself refused to
  start, which a device that is absent or held by another process looks like. A
  `stop` answers `503` when the recording could not be handed to the pipeline,
  i.e. the audio is gone; the job you would poll for does not exist.

Retrying is right for `503` and pointless for `412`. That is the whole reason
they are separate codes.

**How long to wait.** A `start` is answered within 28 seconds: up to 8 for a
microphone check that has not run yet, then the 20 above. A `stop` is answered
once the recording has been mixed and handed over, which has no limit and takes
longer the longer the recording is. A client that gives up earlier changes
nothing: the recording is still stopped and processed. A `503` after the 20
seconds does not cancel the start either: it goes on, and a recording can begin
once the dialog is answered. In both cases read `GET /v1/record`, or send the
same `start` or `stop` again, instead of assuming that nothing happened.

**Why a denied microphone is `412` here and `200` on `/v1/watch`.** Watching
starts fine without the microphone, because app audio still records, so a `200`
with `watching: true` is the truth there. A microphone-only recording has no
second channel to fall back on, so the same machine state means nothing at all
would be captured, and reporting success would be a lie a client could not
detect until it went looking for the file.

### GET /v1/mic-mute

Read the same mute shown in the menu bar. This works for any active recording
with a microphone track, including a detected meeting. It affects only the
recorded microphone audio. The call, app audio and system microphone settings
are unchanged.

```sh
auth | curl -sS "$BASE/v1/mic-mute" -H @-
```

Returns `200` with `{"canMute":true,"muted":false}` for an unmuted track.
With **Start recordings with the microphone muted** on, an app recording starts with
`muted:true`. A recording that ends muted can also pass its mute to the next
recording of the same app at a call split or the recording length limit.
Browser meetings ask for consent again and do not carry the mute over.

When idle or recording without a microphone, the response is
`{"canMute":false,"muted":false}`. Check `canMute` before using `muted`.
This response can also be temporary while an automatic recording starts or
between recordings. The old recorder stops accepting changes before it
finishes writing files. At the length limit the app also has to detect
the call again.

### POST /v1/mic-mute

Send a JSON boolean for `muted`. Use `true` to mute and `false` to unmute.
Repeating a request leaves the same state in place. Each request applies to
the recording active when it arrives.

```sh
auth | curl -sS -X POST "$BASE/v1/mic-mute" -H @- -H "Content-Type: application/json" -d '{"muted":true}'
```

A successful write returns `200` with the resulting state in the GET format.
A missing or invalid boolean returns `400`. If no microphone track can be
muted, the server returns `409` without starting a recording or queuing a
change. If the recorder does not apply the requested state, it returns `503`.
Both control failures include the actual state.

If you sync mute from a call, keep the latest desired state for that call
while GET reports `canMute:false` or POST returns `409`. Poll GET until
`canMute:true`, then POST the latest state again, even if it is an unmute.
For example, an unmute refused during a split leaves the next recording
muted until you retry. Stop retrying when the call ends or you can no
longer tell which call you are controlling. The API does not identify it.

### GET /v1/captions

Read whether live captions run while nothing is recording: the *Always* choice
of Settings → Captions → Show captions, also on the menu as *Start Live
Captions*. While a recording shows captions, the menu item stops and resumes
that recording's captions instead, which these routes do not do. Returns a [`CaptionsStatusDTO`](#captionsstatusdto). Always `200 OK`.

```bash
auth | curl -sS "$BASE/v1/captions" -H @-
```

### POST /v1/captions

Turn them on or off. They capture the app chosen under Settings → Captions →
Live Captions Source, and use the engine and language set under Settings →
Transcription. They are runtime state: a relaunch turns them off again.

```bash
auth | curl -sS -X POST "$BASE/v1/captions" \
  -H @- \
  -H "Content-Type: application/json" \
  -d '{"action":"start"}'
```

`action` is `start`, `stop`, or `toggle`; prefer `start`/`stop` for the reason
under `POST /v1/watch`. The body is a [`CaptionsStatusDTO`](#captionsstatusdto)
describing the state **after** the action, on every status except `400`.

- `200 OK` — changed, or already as asked; either way only once a change still
  in progress, such as an earlier `start` or `stop`, has been applied. A `stop`
  waits no longer than 20 seconds for that and then answers `200` as well, once
  nothing is captured: an earlier `start` still waiting for the microphone
  permission dialog opens nothing after it, though the last captions may still be
  decoding. While a recording runs, a `start` answers `200` with
  `waitingForRecording: true`. The recording is captioned if it started with
  captions (During recordings on, or these captions already on); otherwise no
  captions show until it ends. Either way they resume on their own capture when it
  ends. A `stop` while a recording runs keeps them from resuming; a recording that
  already has captions keeps them until it ends or they are stopped from the menu.
- `412 Precondition Failed` — they cannot run until something changes, and
  `failure` says what: no live captions for the chosen engine and language, no
  app chosen under Settings → Captions → Live Captions Source (even with
  "Include microphone" on), the first-use caption model download not yet agreed
  to in Settings, the microphone permission denied with "Include microphone" on,
  the chosen app not running, or the app quitting. Retrying does not help.
- `503 Service Unavailable` — the capture or the caption model did not start, or
  the capture stopped responding; `failure` says which. Also when a `start` did
  not apply within 20 seconds, in practice an unanswered microphone permission
  dialog; `failure` is absent then. The `start` is not cancelled and applies once
  the dialog is answered, unless a `stop` takes it back. Retryable.
- `409 Conflict` — a later `start` or `stop` reversed this one before it
  applied; the body shows the state that later action left. A quit that stops
  a `start` still applying answers `412` instead.
- `400 Bad Request` — the body is undecodable or `action` is not one of the
  three verbs. Empty body.

## Idempotency

`POST /v1/jobs` and `POST /v1/transcribe` honour an `Idempotency-Key` request
header. A repeat request carrying a key already seen returns the original job(s)
instead of enqueuing duplicates: `/v1/jobs` returns the original `jobIDs`, and
`/v1/transcribe` returns the existing job's current status.

An upload ID is an implicit key of its own: it becomes a job once, and a later
request naming it gets that job back (see the two routes). Claiming the ID and
enqueueing its job happen in one step on the server, so two requests with the
same ID cannot both start a run, unlike two same-key requests below. An explicit
`Idempotency-Key` is still checked first.

```bash
auth | curl -sS -X POST "$BASE/v1/transcribe" \
  -H @- \
  -H "Idempotency-Key: standup-2026-06-18" \
  -H "Content-Type: application/json" \
  -d '{"path":"/Users/me/Recordings/standup.wav"}'
```

Scope and limits:

- The key map is in-memory per server instance (a bounded FIFO, cap 1024).
  Toggling the server off then on clears it; the dedup window is one session,
  which is all retry-dedup needs.
- The key is recorded as soon as the job is created. For `/v1/transcribe` that
  is before the blocking wait, so a client that gives up on its own HTTP timeout
  and re-sends while the first request is still waiting gets that job's current
  status (`202` while it runs) rather than a second job. This dedupes
  **sequential** retries (a client re-sending after a response or a timeout, the
  common case). Two same-key requests arriving before either has created its job
  can both enqueue. Reserve-before-work hardening is a planned follow-up.

## Data shapes

### JobStatusDTO

```json
{
  "jobID": "1B4E28BA-2FA1-11D2-883F-0016D3CCA427",
  "state": "done",
  "finishedAt": "2026-11-25T17:01:22.125Z",
  "meetingTitle": "Daily Standup",
  "transcriptPath": "/Users/me/.../standup.md",
  "protocolPath": "/Users/me/.../standup-protocol.md",
  "export": {
    "destination": "notion",
    "status": "completed",
    "id": "7f4d3a2b1c0e4f5a8b9c6d7e8f0a1b2c",
    "url": "https://app.notion.com/p/7f4d3a2b1c0e4f5a8b9c6d7e8f0a1b2c"
  },
  "warnings": [],
  "echo": {
    "detected": true,
    "affectedWindowShare": 0.62,
    "windowsScored": 34,
    "windowsAffected": 21,
    "suppressedSegments": 12,
    "removed": false,
    "cancellationSeconds": 41.2,
    "micDelaySeconds": 0.02
  }
}
```

- `state`: one of `waiting`, `transcribing`, `diarizing`, `generatingProtocol`,
  `speakerNamingPending`, `done`, `error`. The terminal states are `done` and
  `error`; a user retry can move an `error` job back to `waiting` under the same
  id (see `GET /v1/jobs/<id>` above).
- `finishedAt`: UTC ISO 8601 string set when the job first reaches a terminal
  state for that run. A notes-only retry or an export update keeps the original
  time. A full retry of a job in `error` clears it and records a new time when
  that run finishes. The field is absent before a finish time has been recorded,
  including for older persisted records. A job that finished before the app
  recorded finish times gets one when it next finishes, so a notes-only retry
  dates it to the retry.
  Use `state`, not this field, to tell whether a job has finished: while a
  notes-only retry runs, the job already carries its original time.
- `transcriptPath` / `protocolPath`: absolute paths, present once produced
  (`protocolPath` stays absent when protocol generation is disabled or skipped).
  `transcriptPath` is also absent, and `?include=transcript` adds no text, until
  the voices the user left out in the naming window are known to be out of the
  file, also when that ended in an error.
- `export`: absent when no export was attempted, including export switched on but
  not configured, which `warnings` explains. `destination` is `notion`. `status` is
  `in_progress`, `failed` or `completed`. `id` appears as soon as the page exists, so
  a failed or interrupted export can be retried against it. `url` appears only after the export
  completes, which can be after `state` is `done`: the export runs in the background,
  so poll while `status` is `in_progress`. `POST /v1/transcribe` does not wait for
  it: it returns once `state` is terminal, with the export still `in_progress` if
  Notion has not finished. One export is stopped after ten minutes and ends as
  `failed`, which the menu can retry. A successful Notion-only export has no `protocolPath`; use
  `url` to open the page.
- A done job with `export.status: "failed"` can be retried from its local
  Markdown backup using the menu's **Retry Notion Export** action. This reads
  the saved protocol and reuses the page ID when the same database is selected;
  it does not rerun transcription or protocol generation. The action is enabled
  only while Notion export is enabled and the backup file exists. If the file is
  unreadable or empty, the retry stays failed and the job gains a warning. A
  completed job restored with `in_progress` status is changed to `failed`, with a
  warning saying the app quit during the export. The status and warning in this
  response are updated when retry succeeds. With **Skip local Markdown** on, a
  successful retry removes the backup and `protocolPath` is then absent, unless
  a [hook](hooks.md) was told where the file is.
- `error`: a message string when `state == "error"`, else absent. Like every
  optional job field, a field without a value is omitted rather than sent as `null`.
- `warnings`: zero or more non-fatal warning strings (for example a partial
  diarization failure on one track). A job whose meeting notes were made from
  the built-in template because its own template was missing or blank carries
  `Meeting notes template "<name>" was not found or is empty, so the built-in
  template was used`. It is added when those notes are saved locally or a
  Notion export of them is queued, never for a run that made none, and it is
  no notes failure. The name is the user's, so match the text around it. A
  later notes run (a retry, a late name correction) whose notes from the
  template are saved locally removes it; one that fails, or whose notes cannot
  be saved locally, keeps it. Notes that reach only Notion after a failed local
  save do not remove it, and it stays when that Notion export then fails, next to
  the export failure.
- `echo`: the echo-bleed verdict, see below. Absent for a single-source job and
  for a dual-source job no verdict could be reached on.
- `transcript`: the transcript text, present **only** when the request opted in
  via `?include=transcript` (see [Inline transcript](#inline-transcript)). Absent
  otherwise, so the default shape is unchanged.

#### Echo verdict

A dual-source recording made on loudspeakers carries the remote voices on the
microphone track as well, so the same speech is transcribed twice and appears
twice in the transcript. The pipeline measures this before transcription and
reports it here.

- `detected`: whether the recording is judged affected. This is the same verdict
  that produces the human-readable entry in `warnings`; assert on this field and
  not on the sentence, which is free to be reworded.
- `affectedWindowShare`: `0…1`, the share of analysed windows whose two tracks
  carry the same audio.
- `windowsScored` / `windowsAffected`: the counts the share is computed from. A
  verdict needs a minimum of both before it claims anything, so a share alone is
  not the whole decision. Nor is it the only route to one: a recording is also
  judged affected when the share is high over just the windows the far end was
  talking in, or when most windows peak at one stable lag even though few of them
  correlate strongly. So `"detected": true` can come with a share under 15 %.
- `micDelaySeconds`: the offset, in seconds, between the two tracks' starts that
  the measurement was aligned to (positive means the microphone started later),
  as the recorder measured it.
  Absent on a verdict recorded before this field existed, which is not the same
  as `0`.
- `suppressedSegments`: how many microphone segments were left out of the written
  transcript because the app track already carries them. `0` when nothing was
  removed, which includes every recording that was never analysed.
- `removed`: whether the far end was taken out of the microphone **audio** before
  transcription. Three states, and the absent one carries weight: absent means the
  cancellation stage was never reached (the feature is off, or the recording was
  not judged affected), `false` means it was reached and the far end is still in
  the microphone track, `true` means the track was rewritten without it. Nothing
  else in this shape distinguishes the three — a cancelled recording and one that
  never had an echo both end up with the far end written once, and
  `suppressedSegments` reads `0` for a run that cancelled, a run with the
  transcript dedup switched off, and a run that did nothing at all.

  `false` does not say why, and there are four whys: no model could be resolved,
  the run failed, its self-check would not confirm it, or the confirmed output
  could not be put in place. The job's `warnings` carry which one in prose. A
  caller counting how often the feature fails to deliver wants the field; a
  caller diagnosing one recording wants the warning.
- `cancellationSeconds`: wall-clock seconds the canceller spent on the
  microphone track, for a confirmed run and for a declined one alike. Absent
  means the canceller never processed the track, and absent is not `0`: a zero
  would read as a run that cost nothing. That population is narrower than
  `removed`'s: a missing model and a run that failed write `"removed": false`
  and leave this key out, so `false` without it is a run that never got going,
  and `false` with it is a run the self-check or the file swap turned down.
  The same number is logged locally as the `echoCancelling` stage event behind
  the Settings processing averages; this field is its per-job home, the one a
  caller tallying `removed` reads in the same object. Together they are the two
  numbers a decision to default the feature on rests on: how often it delivers,
  and what it costs against the length of a recording.

**The two remedies do not compose, and cancellation wins.** Cancellation removes
the far end from the microphone audio; the dedup drops microphone transcript
lines that duplicate it. Run together, the dedup would be judging audio the far
end has already been taken out of, where its own measure no longer means what it
was calibrated to mean. So `"removed": true` implies `"suppressedSegments": 0`
even with both switches on, and that zero is the dedup standing down rather than
an absence of duplicates. When cancellation is not confirmed the microphone track
is exactly as recorded and the dedup applies again, so `"removed": false` can be
accompanied by a non-zero count.

**Deduplication only runs on a recording reported as affected**, and it removes
lines rather than audio: the segments stay in the job's stored data, so the words
remain recoverable, and only the rendered transcript leaves them out. A caller
that counts lines and expects the far end twice will now see it once, and
`suppressedSegments` is how that difference is announced. A recording too short
for a verdict keeps its duplicates and reports `0`. A suppressed line is not
guaranteed to be remote speech: a quiet local remark made while the far end was
talking can be classified as echo and left out of the rendered transcript. The
words stay in the job's stored data either way, which is what makes that
recoverable.

**An absent `echo` is not a clean verdict.** It means no measurement was made:
the job was single-source, one track was silent, or the tracks overlapped for
less than one analysis window. A driver that treats missing as clean will report
a recording as unaffected that was never looked at. Only `"detected": false`
means analysed and clean.

The analysis covers the opening minutes of a recording rather than all of it, so
`windowsScored` is the honest denominator: for a long meeting it describes a
prefix, and bleed that starts later is not seen.

### NamingStatusDTO

```json
{
  "jobID": "1B4E28BA-2FA1-11D2-883F-0016D3CCA427",
  "meetingTitle": "Daily Standup",
  "speakers": [
    { "label": "Speaker 1", "suggested": "Alice", "speakingSeconds": 412.5 },
    { "label": "Speaker 2", "suggested": "Speaker 2", "speakingSeconds": 88.0 }
  ],
  "participants": ["Alice", "Bob", "Carol"]
}
```

`suggested` is the auto-name match, falling back to the label itself when no
known voice matched. It can also carry the one meeting participant left over:
when exactly one unnamed speaker with at least 3 s of speech remains, exactly
one participant is not yet assigned, and a participant name is already on a
voice-matched speaker with at least 3 s of speech. In the example two
participants are left, so Speaker 2 keeps its label. `participants` are the
meeting attendees read via accessibility, when available. Embeddings and audio
are deliberately excluded (they are large and carry PII).

### WatchStatusDTO

```json
{
  "watching": true,
  "state": "recording",
  "badge": "recording",
  "manualRecording": false,
  "pendingConsentApp": "Google Chrome",
  "permissionsHealthy": true
}
```

`watching`, `badge`, `manualRecording` and `permissionsHealthy` are always
present — everything a controller needs to render a button is guaranteed to be
in every response. `state` and `pendingConsentApp` are nullable and, following
the same convention as the job DTOs, their keys are **omitted** rather than sent
as `null` when they have no value. Read them as "absent means none".

- `watching`: whether the watch loop is running and not owned by a manual
  recording. This is an explicit field rather than something you infer from
  `state`, so the meaning cannot drift.
- `state`: `idle`, `watching`, `recording`, or `error`. Absent when no watch loop
  exists at all (the app is not watching).
- `badge`: what the menu bar icon is showing: `inactive`, `recording`,
  `captioning`, `transcribing`, `diarizing`, `processing`, `userAction`, `done`,
  `error`, or `updateAvailable`. This is the single richest field for a physical
  button or status display, since it folds the whole pipeline into one glanceable
  value.
- `manualRecording`: an app-picker recording owns the loop. Watch control is
  refused (`409`) while this is true.
- `pendingConsentApp`: the app name awaiting a recording-consent answer: a
  browser meeting, or a native app set to ask before recording. Absent when no
  prompt is parked. Resolve it with
  `POST /action/confirmBrowserConsent`.
- `permissionsHealthy`: false only when a permission probe has actually failed,
  for a permission the settings make use of. Accessibility does not count while
  Teams is not watched, nor the microphone with "No microphone" on. A Mac
  without any input device counts as a problem of the microphone; the debug route
  `/state` names it `noInputDevice`.
  `false` does not say that nothing is recorded: a missing Screen Recording
  grant counts, and without it calls lose their title and may lose the other
  side. A check that has not run yet reports `true`.

### RecordStatusDTO

```json
{
  "recording": true,
  "startPending": false,
  "state": "recording",
  "badge": "recording",
  "otherRecordingActive": false,
  "noMic": false,
  "microphoneHealthy": true
}
```

`recording`, `startPending`, `badge`, `otherRecordingActive`, `noMic` and
`microphoneHealthy` are always present. `state` is nullable and its key is **omitted** rather than sent
as `null`, following the same convention as the other DTOs.

- `recording`: whether a **microphone-only** recording is in progress.
  Deliberately narrower than "something is recording": an app-picker recording
  and an auto-detected meeting are reported by `otherRecordingActive` instead,
  so a client is never invited to `stop` a recording it did not start.
- `startPending`: a start has been accepted but is not recording yet. It waits
  on the microphone permission gate, which on a first run means an OS dialog
  somebody has to answer, so this window is not always short. Without this field
  a poller would read it as plain idle and press again.
- `state`: `idle`, `watching`, `recording`, or `error`. Absent when no watch loop
  exists at all.
- `badge`: what the menu bar icon is showing. Same values as in
  [`WatchStatusDTO`](#watchstatusdto).
- `otherRecordingActive`: some other capture owns the watch loop. A `start` is
  refused with `409` while this is true.
- `noMic`: the "No microphone (app audio only)" setting is on. A `start` is
  refused with `412` while this is true.
- `microphoneHealthy`: false only when a microphone probe has actually failed
  (denied, allowed but not working, or no input device). A check that has not
  run yet reports `true`. Scoped to the one permission this endpoint needs: a denied Screen
  Recording grant does not appear here, because a microphone recording opens no
  process tap for it to gate.

### Capture events in /state

`GET /state` carries what the audio capture did during the recording last
watched, as a typed list rather than log text, in `channelHealth.events`, with
`channelHealth.eventsDropped` beside it. Like the rest of `/state` it is an
inspection surface without the `/v1` stability promise, but its keys and values
are listed here so a driver can assert sequences on it.

```json
"events": [
  {"channel": "mic", "kind": "engineStart", "wallSeconds": 0.412, "trackSeconds": 0, "sampleRateAfter": 48000},
  {"channel": "mic", "kind": "defaultInputChange", "wallSeconds": 61.07, "trackSeconds": 60.6,
   "deviceBefore": "dev-1f0c9a2e", "deviceAfter": "dev-7b42d901"},
  {"channel": "mic", "kind": "restart", "wallSeconds": 61.07, "trackSeconds": 60.6, "reason": "defaultInputChange"},
  {"channel": "mic", "kind": "pinnedDeviceUnavailable", "wallSeconds": 61.071, "trackSeconds": 60.6, "pinFailure": "absent"},
  {"channel": "mic", "kind": "silencePadding", "wallSeconds": 61.9, "trackSeconds": 60.6, "paddingSeconds": 0.83},
  {"channel": "mic", "kind": "engineStart", "wallSeconds": 61.9, "trackSeconds": 61.43, "sampleRateAfter": 24000}
],
"eventsDropped": 0
```

Each entry has `channel` (`mic` or `app`), `kind` and `wallSeconds`, and only
the other keys its kind has; a key that does not apply is omitted, never
`null`.

- `wallSeconds`: seconds since the recording's capture session started, on a
  clock that keeps counting while the Mac sleeps, rounded to milliseconds.
- `trackSeconds` (microphone events): seconds of audio written to the
  microphone track at the event, the clock mute times and padding are measured
  on. It falls behind `wallSeconds` while a gap is not yet bridged.
- Microphone kinds: `engineStart` (an engine was adopted, the first one or a
  restart's; `sampleRateAfter` is its hardware rate), `configurationChange`
  (the device in use changed its rate or format, went away or stopped) and
  `defaultInputChange` (both received, before the capture decided whether to
  restart), `restart` (`reason`), `stall` (released for lack of audio),
  `giveUp` (abandoned for good), `pinnedDeviceUnavailable` (the configured
  microphone is not the one recording, which runs on the system default;
  `pinFailure` is `absent`, `refused` or `notAdopted`; recorded once per
  outage and reason, and again only after the configured device took in
  between), `silencePadding`
  (silence written to keep the track aligned, `paddingSeconds`, at least
  0.05 s; `trackSeconds` is where it starts), `muteToggled` (`muted`),
  `deliveryUnrecovered` (the delivery watch reached its bound and keeps an
  engine whose buffers still show it delivering wrong; at most once per
  recording, and other restarts, a later delivery rebuild included, may
  follow it).
- App kinds: `outputDeviceChange` (received, recorded also when nothing is
  capturing), `restart` (`reason`), `giveUp`, `resamplerRebuilt`
  (`sampleRateBefore`, `sampleRateAfter`).
- Kinds of both channels: `writeFailed` (the track could not be written to its
  file; once per outage, however many buffers it costs; `errorCode` is the
  first failure's, 0 when none was named: on the app channel the `errno`, 28
  for a full disk, on the microphone the code of `AVAudioFile`, -40 whatever
  the cause), `writeResumed` (10 s of audio were written without a failure
  again; `lostSeconds` of the track are silence instead). An outage still
  open when the recording stops leaves no `writeResumed`. Silence that
  makes up for audio lost to an outage leaves no `silencePadding`; a gap of
  the input during one does, even if its silence reaches the file only later.
- `reason`: `defaultInputChange`, `configurationChange`,
  `progressDeadlineRebuild` (no buffer within the watchdog's deadline),
  `revival` (a stalled microphone started again by an input change), `retry`
  (an attempt that failed is tried again; the restart before it says why the
  first one ran), `outputDeviceChange` (also for a change found right after a
  tap was built, whose own event may lie before that build), `silentTrackWatchdogRebuild`,
  `callAudioProcessAppeared` (the system process that carries Phone's or
  FaceTime's calls connected to Core Audio after the tap was built, issue
  #1148), and
  the microphone's delivery watch (issue #1107): `deliveryRateChange`
  (buffers arrive at a rate the engine was not started for),
  `deliveryMovedEngine` (a run of exact zeros, or signal back after one, on a
  pinned engine that no longer stands as it started), `deliveryFallback`
  (its last rebuild before the bound, brought up on the system default for
  this once; a `retry` after it, if the default does not come up, goes back
  to the configured microphone). A delivery rebuild is recorded only when
  its restart was actually launched. `firstStartRecovery` is the microphone's
  new attempt after a first start that missed its deadline and then came back
  (issue #1092); no `engineStart` comes before it. `configuredDeviceReturned`:
  the configured microphone can be opened again after an outage in which the
  recording ran on the system default; the next `engineStart` follows once an
  input is open again. A change of the default input at the same moment may
  be recorded as the reason instead.
- `deviceBefore`, `deviceAfter`: tokens, not device identifiers. Equal tokens
  within one recording mean the same device; across recordings they mean
  nothing, and a token cannot be turned back into a device (an HMAC under a key
  that is random per recording and never leaves the app). Core Audio UIDs never
  appear in these events, since a Bluetooth one carries the device's MAC address.
  That holds for the events only: `settings.recording.micDeviceUID` elsewhere in
  `/state` is the raw UID of the configured microphone. The diagnostic log names
  a recording's devices by the same tokens. `before` is
  the device seen last, at the recording's start or at the previous change;
  either is absent when it could not be read.

The list holds at most the last 200 events; `eventsDropped` counts the older
ones it let go. Both are absent before the recording's first health poll, kept
after the recording stops (final once `POST /v1/record` `stop` has answered)
and cleared when the next recording attempt starts, the same lifecycle as
`micGiveUpCount`, see [debug-rpc.md](architecture/debug-rpc.md).

### CaptionsStatusDTO

```json
{
  "on": true,
  "capturing": true,
  "waitingForRecording": false,
  "paused": false,
  "source": "com.google.Chrome",
  "includeMic": false
}
```

`source`, `failure` and `silenceHint` are nullable and omitted when absent.

- `on`: they are switched on (*Always*), also while a recording holds the audio.
- `capturing`: their own capture runs now.
- `waitingForRecording`: on, while a recording supplies the audio.
- `paused`: on, but the caption bar is hidden and "Save captions to a file" is
  off, so nothing would show or save them and no audio is captured. Showing the
  bar or turning the file on starts the capture, or once a running recording
  ends. It reads true only after a running capture has stopped.
- `source`: bundle ID of the app they hear; absent when no app is chosen.
- `includeMic`: the microphone is captioned too (off under No microphone).
- `failure`: why they turned off or a start was refused.
- `silenceHint`: the capture has heard only digital silence for a while, which a
  missing audio-capture permission also produces. A hint, not a failure: a quiet
  app looks the same.

While `capturing`, `source` and `includeMic` describe the capture that runs: a
source change shows once the capture has restarted with it. Otherwise they are
the settings the next start uses.

The same object is `/state`'s `liveCaptions.standalone`.

## Status codes

| Code | Meaning |
|------|---------|
| `200` | Success. Body is the relevant DTO, `{"jobIDs":[...]}` for `POST /v1/jobs`, or `{"jobs":[...]}` for `GET /v1/jobs`. |
| `202` | `POST /v1/transcribe` only: job still running after the wait. Poll `GET /v1/jobs/<id>`. |
| `400` | Missing/empty required field, undecodable JSON body, or a `path` that does not exist or lies in the uploads folder. `POST /v1/upload`: no usable `filename` or an empty body. |
| `401` | Missing or wrong bearer token. |
| `403` | Rejected by the Origin or Host guard. |
| `404` | Unknown job id, or an unknown `uploadID` (never issued, dropped, or from before a restart) or one whose job can no longer be read, on `POST /v1/transcribe` and `POST /v1/jobs`; a `path` that does not exist is `400` instead. Also `GET /v1/jobs/<id>/naming` when the job is not awaiting naming or its speaker data cannot be read (the GET folds wrong-state into `404`; the POST naming routes use `409` instead). |
| `409` | Confirm/skip naming on a job that exists but is not awaiting naming, or whose speaker data cannot be read. Also `POST /v1/jobs/<id>/notes/retry` on a job with no failed notes to retry, or whose retry was refused, and `POST /v1/jobs/notes/generate` while the notes provider is None or one this version does not have, or its selected connection cannot be read. Also `POST /v1/watch` while a manual recording owns the watch loop, and `POST /v1/record` while any other recording owns it. Also `POST /v1/mic-mute` with no mutable microphone track, and `POST /v1/captions` when a later `start` or `stop` reversed it before it applied. |
| `411` | The request has a `Transfer-Encoding` (chunked) body; send a `Content-Length` instead. Also `POST /v1/upload` without a `Content-Length`. See [Request size](#request-size). |
| `412` | `POST /v1/record`: nothing would be captured ("No microphone" is set, the mic permission is denied/broken, or no microphone is connected). `POST /v1/captions`: captions cannot run until a setting or permission changes or the chosen app runs; `failure` says which. Stable, so do not retry. |
| `413` | Head and body together exceed 64 KiB; for `POST /v1/upload`, a body over 1 GiB. See [Request size](#request-size). |
| `415` | `POST /v1/upload` only: the `filename` extension is not a type the import panel accepts. |
| `429` | `POST /v1/upload` only: two uploads are already being received (retry shortly), or the uploads folder is full of files jobs still read (retry when jobs have finished). |
| `500` | A server-side fault: `POST /v1/upload` could not create or write its file. |
| `503` | Any route: more than 32 connections are open (see [Request size](#request-size)); retry once one has finished. Also `POST /v1/watch`, `POST /v1/record` and `POST /v1/mic-mute`: the action was attempted and did not take. On `/v1/watch` that means the state did not settle within 20 seconds; on `/v1/record` also a recorder that would not start, or a stop whose audio could not be handed to the pipeline. Retryable, unlike `412`. On `/v1/watch` a *denied* microphone gives `200`, not this; on `/v1/record` it gives `412`. On `/v1/captions`: the capture or the caption model did not start, the capture stopped responding, or a `start` did not apply within 20 seconds. |
| `507` | `POST /v1/upload` only: the body is larger than the free space on the app's volume minus a 1 GiB reserve. |

## Typical flows

**Blocking, one call (simplest):**

```bash
auth | curl -sS -X POST "$BASE/v1/transcribe" \
  -H @- -H "Content-Type: application/json" \
  -d '{"path":"/abs/audio.wav"}'
# 200 with the finished JobStatusDTO, or 202 if it ran past maxWaitSeconds.
```

**Non-blocking, then poll:**

```bash
ID=$(auth | curl -sS -X POST "$BASE/v1/jobs" \
  -H @- -H "Content-Type: application/json" \
  -d '{"paths":["/abs/audio.wav"]}' | python3 -c 'import sys,json;print(json.load(sys.stdin)["jobIDs"][0])')

while :; do
  STATE=$(auth | curl -sS "$BASE/v1/jobs/$ID" -H @- \
    | python3 -c 'import sys,json;print(json.load(sys.stdin)["state"])')
  case "$STATE" in done|error) break;; esac
  sleep 2
done
```

**From another host, without a shared filesystem:**

```bash
ID=$(auth | curl -sS -X POST "$BASE/v1/upload?filename=standup.m4a" \
  -H @- --data-binary @standup.m4a \
  | python3 -c 'import sys,json;print(json.load(sys.stdin)["uploadID"])')

auth | curl -sS -X POST "$BASE/v1/transcribe?include=transcript" \
  -H @- -H "Content-Type: application/json" \
  -d "{\"uploadID\":\"$ID\"}"
# The upload is deleted once the job no longer reads it.
```

**Control watching from a script, hotkey or button:**

```bash
# Read it (safe to poll on an interval — the payload is small and stable).
auth | curl -sS "$BASE/v1/watch" -H @-

# Ask for a state, don't flip one. See POST /v1/watch for why.
auth | curl -sS -X POST "$BASE/v1/watch" \
  -H @- -H "Content-Type: application/json" \
  -d '{"action":"start"}'
```

Or via the bundled CLI, which handles the token and base URL for you:

```bash
mt-cli watch          # status
mt-cli watch start
mt-cli watch stop
mt-cli watch toggle
```

**Record an in-person meeting:**

```bash
mt-cli record start
# ... the meeting happens in the room ...
mt-cli record stop
```

The recording then goes through the normal pipeline and shows up as a job, so
`GET /v1/jobs/<id>` and the naming endpoints apply to it exactly as they do to
an imported file. Stop on a `412`: it means nothing is being captured, and the
answer will not change on a retry.

For wiring this to a physical button — a Stream Deck key, a Shortcut, a global
hotkey — see [`docs/stream-deck.md`](stream-deck.md), which covers the launcher
side.

## Notes and limitations

- **Starting watching can trigger a system permission prompt.** The first
  `POST /v1/watch` with `start` on a fresh install asks for microphone (and
  possibly Screen Recording) access, which surfaces as a macOS dialog. Triggered
  from a button press or a schedule that dialog arrives unannounced, so grant
  the permissions once interactively before relying on remote control. Check
  `permissionsHealthy` in the response: `false` means that a permission is
  missing, and a recording may lack a side or its title.
- **Only a confirm stores voices.** `POST /v1/transcribe` and
  `POST /v1/jobs/<id>/naming/skip` recognize voices already in the speaker DB
  but add none and change none, so a fleet that uses only those does not improve
  its own speaker DB. `POST /v1/jobs/<id>/naming` stores the confirmed voices;
  [its section](#post-v1jobsidnaming) says which. All three write recognition
  stats. An opt-in auto-enroll mode for the blocking path is a possible
  follow-up.
- **Polling only.** There is no push/webhook/SSE callback in v1; clients poll
  `GET /v1/jobs` for discovery, `GET /v1/jobs/<id>` for a known job, or
  `GET /v1/watch` for the watching state. Push delivery
  is a known deferred item; a [hook](hooks.md), set up in Settings and not over
  the API, starts a program when a recording or its notes are finished. Names a
  hook suggests for the speakers are only in the naming window, not in this API. On loopback a 3–5 s poll costs effectively nothing.
- **Upload, then transcribe: two requests.** A client without a shared
  filesystem sends the file with `POST /v1/upload` and passes the answered
  `uploadID` on; there is no multipart and no OpenAI-style transcription route.
  An upload job waits its turn behind whatever the queue is running, like any
  import, so a short clip can wait for a long meeting.
- **Finished-job records are shared.** `GET /v1/jobs/<id>` answers a finished
  job after the queue drops it from the list because its record is kept in a
  store of the last 200 finished jobs, shared by every job. A client submitting
  a clip every ten seconds leaves other jobs about half an hour of readback.
- **A microphone recording has no end signal of its own.** An app recording ends
  when the app quits and a detected meeting ends when the meeting does, but a
  room has no process to watch, so `POST /v1/record` with `stop` is the only way
  it ends short of the duration cap of 4 hours. A caller that starts one owns
  stopping it. Shortly before the cap a notification and the menu offer to keep
  the recording going; the API has no call for that.
- **A recording pauses meeting watching, and its end puts it back.** A manual
  recording takes over the watch loop, so while it runs `GET /v1/watch` answers
  `watching: false` with `manualRecording: true`, and a meeting that starts
  meanwhile is not detected. If the app was watching when the recording started,
  watching comes back once it has ended, whether by `stop`, by itself or by a
  failure, and at once when the start is refused (`412`) or fails (`503`). The
  answer to a `stop` waits for that, up to 20 seconds, so a client sees the
  state it ends in; a `POST /v1/watch {"action":"start"}` after it is not needed
  and does no harm. A `POST /v1/watch {"action":"stop"}` during the recording
  keeps watching off, a `start` is refused (`409`). In the menu the user can
  ask for watching to start after the recording, so it can be on afterwards
  although it was off before. A call still running at the `stop` is not
  recorded again; the next one is. All of this holds for a recording started from the menu bar
  too.
- **`mt-cli` covers inspection plus watch and record control.** The bundled
  `tools/mt-cli` client wraps debug endpoints (`state`, `healthz`,
  `screenshot`, `ui-tree`, `ui-press`, `open-settings`, `close-settings`,
  `confirm-browser-consent`, and the speaker actions `seed-speaker`,
  `rename-speaker`, `delete-speaker`, `merge-speakers`), an offline
  `wav-verdict` check, plus `mt-cli watch` and `mt-cli record`; an `mt-cli transcribe` front for the job endpoints is a
  planned follow-up. For now drive the rest of `/v1` with `curl` or any HTTP
  client.

## See also

- `app/MeetingTranscriber/Sources/Automation/DebugRPCServer.swift` for the server, auth, and
  threat model, and `DebugRPCServer+V1.swift` for the `/v1` routing.
- `tools/mt-cli/skill.md` for the inspection CLI.
- `scripts/test_rpc.sh` for a live end-to-end smoketest.
