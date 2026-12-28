# Live-recording lanes (`e2e-app.yml`, `scripts/e2e-app.sh`)

How each lane works, what it asserts and why. The overview, the trigger labels and the rule
that only one driver runs at a time are in [SKILL.md](../SKILL.md); the runner setup and its
numbered steps are in [runner-setup.md](runner-setup.md).

Search for the flag to find its lane: `--flac`, `--naming-escape`, `--naming-confirm`,
`--naming-switch`, `--record-only`, `--mic-only`, `--echo-bleed`, `--echo-cancel`, `--protocol`, `--mic-stall`,
`--upgrade`, `--quit-flush`, `--upload`. Between the last two: what a red lane does to the job, and the
diagnostics bundle.

- Builds the dev `.app`, deploys to `~/Applications/MeetingTranscriber-Dev.app`
  (stable path → TCC permissions persist), launches it, triggers a meeting
  via `meeting-simulator`, polls `DebugRPCServer`'s `/state` for
  `lastJob.state == .done`, asserts on the resulting transcript file.
- Triggered on `workflow_dispatch`, every `push` to main (no paths-filter
  — so the stable-tag ruleset always has a push-event check-run on the
  SHA), a nightly cron at 04:30 UTC, and label-gated PR runs (apply the
  `run-e2e` label; same-repo branches only — fork PRs never execute on
  the self-hosted Mac mini, and a fork run would fail anyway because fork
  runs get no signing secrets and thus no TCC mic grant; to E2E a fork
  contribution, push it to a same-repo branch and label that PR).
- Exercises the production code path end-to-end including TCC, audio
  routing, CATapDescription tap, and the dual-track recorder/diarizer
  handoff.
- Every lane that goes through `run_one_meeting` also asserts that the
  relocated `recordings/<stem>_mix.wav` is still there 5 s after `done` while
  recording retention is off (issue #723). In CI the app is launched with a
  retention period of 0 days (a launch argument), so the switch is all that
  keeps the recording and a pass that ignores it turns the lane red; outside
  CI the period stays the host's, since a broken switch would then delete the
  developer's own listed recordings, and the check only catches a delete that
  ignores the period too. A host with retention switched on skips the check
  and logs that it did. Not covered: the `--mic-stall` lane, and a pass that
  starts more than 5 s after `done`. The check takes the `.flac` twin of the
  mix as the same recording (`kept_file_exists`), and the lanes find kept
  tracks with `kept_track`, WAV first, since with "Store recordings as FLAC"
  on the app converts them right after `done`.
- With the default fixture the app is launched with `-whisperLanguage de`, also
  an argument: the fixture is German and its transcript is checked for German
  words, while a new account (a fresh VM clone, say) starts with the language
  of its Mac.
- The `--flac` lane is the default meeting with that setting on for its
  launch only (`-compressKeptRecordings YES`, a launch argument, nothing
  stored). It waits on `/state.recordingStorage` for the converter to go idle
  with nothing owed, fails when the launch probe found no FLAC, and asserts
  all three tracks are native FLAC (`fLaC`; FLAC inside a CAF decodes through
  the same Apple API, so only the marker tells) with no WAV of the stem left,
  no hidden partial copy, `retained_recordings.json` listing exactly the FLAC
  tracks and the sidecar, `mt-cli wav-verdict` passing on the FLAC app track,
  and the FLAC pair imported again through `POST /v1/jobs` as one job that
  finishes. It leaves FLAC recordings in the runner's output folder like any
  meeting lane leaves WAVs; the lanes after it run with the setting off.
- The `--naming-escape` lane is the only automated cover for "the user pressed
  Escape on the naming dialog" (issue #577, where Escape used to commit the
  auto-matched names). It parks a job at naming, fronts the app, posts a real
  Escape via System Events, then asserts *both* halves of the fix: the window is
  gone from `/state.windows`, and the job is still `speakerNamingPending` — a
  dismiss, not a Skip. It deliberately does not click into a name field first,
  because the unfocused path is the one the fix nearly shipped broken (the
  dialog binds dismiss twice: `onExitCommand` for the focused case, a
  `.cancelAction` carrier for the rest). Needs the two grants in [runner setup](runner-setup.md), step 6.
- The `--naming-confirm` lane additionally drives the speaker-naming CONFIRM
  path end-to-end (enqueue a 2-speaker fixture, park at naming instead of
  auto-skipping, `POST /v1/jobs/<id>/naming` an anonymous mapping, then assert
  the confirmed names replace the raw diarization labels in the transcript, the
  speaker DB learns the voices, and a second copy of the fixture, enqueued
  afterwards, is suggested exactly those names: a recognised job still parks at
  naming, so the suggestions are read off its naming choice and the job is then
  skipped); it snapshots + restores the runner's real
  `speakers.json`/`recognition_log.jsonl` (`$GITHUB_ACTIONS`-gated) so the
  confirm never pollutes the persistent speaker DB.
- The `--naming-switch` lane covers issue #700: the dialog switches to the next
  pending job of the same meeting title, a speaker label survives the switch at
  a lower row, and typing into it must reach that label's binding and no other
  (see issue #700 for the defect this guards). The lane imports two dual-source
  pairs under one stem (a
  paired import takes the stem as its title, and one title keeps one view alive
  across the switch), pins expected speakers to 1 so the app track yields exactly
  one remote (`R_`) cluster and the mic tracks (three speakers, then one voice cut
  from a ground-truth fixture) alone decide its row, and asserts that geometry
  before touching the dialog, so a diarizer that hears the fixtures differently
  fails the lane as "geometry not staged" rather than passing vacuously. It then
  switches the dialog's job picker to the second job **while both jobs
  are still pending** — resolving the first instead drops the picker, shifts the
  view's structural slot, and SwiftUI rebuilds it with fresh fields so the
  defect cannot show (measured on the unfixed build: resolve-first did not crash,
  picker-switch did) — posts real keystrokes into the surviving `R_` field from
  outside the process, and asserts the app survived, the text is in that row and
  nowhere else, and a Confirm enrolls that name into the speaker DB. The picker
  is driven by job identity, never by a fixed ordinal: the lane does not own the
  queue (the app recovers orphaned recordings a beat after launch, and with
  nothing in this lane auto-skipping naming such a job parks and takes an entry;
  in the lane's first CI run one landed *between* its two jobs as a lone `S1`),
  so a job's entry is its position in `/state.pendingNamingJobs`, the very
  array the picker iterates, re-read before each press, checked against the
  picker's entry count, and verified by the labels that appear. It reads the
  DB over RPC (`/state.speakerDB`), not the transcript file: the transcript lives
  under `~/Downloads`, which is TCC-protected and needs the fragile per-runner
  Downloads grant the naming-confirm lane already leans on, whereas `/state` is
  served by the app and needs no grant — which is also what lets this lane be
  hand-run over SSH. It does not record live (the recorder is covered elsewhere,
  and a live capture loses a variable opening stretch of the mic fixture, which
  is exactly what decides the cluster count). Keystrokes go through
  `scripts/drive-naming-field.swift` (AX focus by identifier + `CGEventPost` +
  `AXPress`), which needs the Accessibility grant only, where System Events would
  also need Automation; over SSH the shell has Accessibility but not Automation,
  so an AX driver is what makes the mini hand-run possible at all, and in CI node
  is the responsible process for both grants. Shares the Escape lane's
  Accessibility prerequisite and its loud-skip policy.
- The `--record-only` lane puts a hook of its own into the dev app's settings
  (`write_record_hook`) and compares what it got with the sidecar, which the app
  writes on another way, and the copies it could read with the recording. The hook is held until the app has quit and has to finish
  after that: the unit tests cannot show that a program outlives the app. The
  user's hook list goes to a record on disk first and is put back on every exit,
  or by the next run of the driver after a killed one. With `--keep-app` there is
  no hook. It does not test a quit during a recording.
- The `--mic-only` lane (issue #633) records the microphone with no app audio,
  driving `POST /v1/record` instead of a detected meeting, and asserts the
  record-only sidecar carries a mic track, `trigger` is `manual`, and there is
  **no** app track. That last one is the point: nothing else in the suite would
  notice a microphone-only recording quietly opening a process tap. It also
  holds the only live check of `POST /v1/watch`'s refusal (`409` during the
  manual recording); why it never starts watching is at
  `_mic_only_assert_watch_refused`. The start/stop success path has no live
  check. It is the
  only lane that mutates a machine-global setting, pointing the default audio
  output at the loopback for its own duration (see [runner setup](runner-setup.md), step 1, for why), so it
  is also the only one whose teardown can leave the host in a worse state than
  it found it. It restores the device only after re-reading it, keeps its marker
  when a restore fails, and every `e2e-app.sh` invocation heals a dead run's
  marker before any lane can record. A machine left on the loopback would record
  a mic track that is a bit-perfect copy of the app track on every later
  dual-source lane, which no lane asserts against.
- The `--echo-bleed` lane (issue #581) is the odd one out: it records nothing.
  A recording made on loudspeakers carries the remote voices on the microphone
  track too, so the same speech is transcribed twice; the pipeline measures that
  before transcription and reports the verdict on `GET /v1/jobs/<id>`. The Mini
  has no microphone, only a virtual input device, so there is no acoustic path
  to bleed through and the condition cannot be produced live. The driver
  synthesises the audio instead (`scripts/fixtures/make-echo-pair.py`, stdlib
  Python), enqueues each `_app`/`_mic` pair through `POST /v1/jobs` — where
  `PairedRecordingResolver` turns it into one real dual-source job, which the
  lane asserts by requiring exactly one job id back — and reads the verdict off
  the job. **Two pairs, differing by exactly one term:** without the clean
  control the lane would stay green against a detector that answers yes to
  everything, and a false positive here tells a user their recording is broken
  when it is not. The control additionally asserts `windowsScored`, because a
  verdict computed over too few windows says "not affected" for want of
  evidence rather than for want of bleed. Both fixture properties that are not
  obvious — the local side has to be gated into short bursts, and that gate's
  period has to stay under one analysis window — are measured, and the reasoning
  is in the generator's docstring. Touches no settings and needs no grants, but
  it is **not** residue-free: it resolves both jobs with
  `POST /v1/jobs/<id>/naming/skip` so nothing is left parked in the persisted
  job store, and that appends a row to the runner's real
  `recognition_log.jsonl` and leaves two terminal-job records. It does not
  enroll voices — skipping never writes an embedding — so unlike
  `--naming-confirm` there is nothing to snapshot around `speakers.json`.
- The `--echo-cancel` lane is that lane's other half, and the two cannot share a
  run: one needs echo cancellation off to measure the transcript dedup, the
  other needs it on, and under cancellation the dedup stands down by design. So
  the driver rejects the combination rather than resolving it by dispatch order,
  which would run one lane under the other's settings and still report a pass.
  It writes `echoCancellationEnabled` on **every** invocation, not just its own:
  left `true` by an earlier run it would take precedence over the dedup, and the
  `--echo-bleed` lane would fail with the dedup standing down correctly.
  Its pairs carry one term the other lane's do not — a far end that pauses
  (`--app-burst` / `--app-gap`). That is not cosmetic. The canceller's
  self-check is a *difference* between the windows where the far end was playing
  and the windows where it was not, so a fixture whose far end never stops
  offers no control group; the other lane's pair splits its windows 42 to 8
  against a floor of ten on each side, and the run comes back unjudgeable however
  well it went. Gated 2.5 s on / 2.5 s off the same sources split 25 to 25. The
  other lane's pair is left byte-identical, so its calibrated numbers still hold.
  What it asserts: the far end was removed from the microphone audio
  (`echo.removed == true`, read off the FINISHED job so a build that loses the
  flag on the way to the terminal store fails), nothing was *also* stripped from
  the transcript with both switches on, the clean control was never even
  attempted (`removed` absent, which is not `false`), and the local speaker
  survived — measured against the control's own transcript, because a canceller
  that emptied the microphone track passes every other assertion. It also
  asserts the bundled model is in the deployed bundle up front: without it the
  stage correctly reports a missing model and leaves the track as recorded,
  which would read as a broken canceller.
- The `--protocol` lane is the only one that asserts the protocol stage writes a
  protocol. Every other lane runs with the runner's provider, the Claude CLI,
  which is installed there but not logged in for the runner account, so they all
  log "Protocol generation failed — transcript saved" and pass on the transcript
  alone. This lane points the OpenAI-compatible provider at
  `scripts/fixtures/openai-chat-stub.py` (stdlib Python, `127.0.0.1`, a port the
  kernel picks, one JSON line per request with no header beyond the content
  type) and imports a 15 s fixture twice through `POST /v1/jobs`, which runs the
  same `PipelineQueue` protocol stage a recording does. With the stub answering
  it asserts the one request it got (model, `stream`, `max_tokens`, temperature
  set and `top_p` absent, the protocol language in the system prompt, the
  transcript file as the user message), the job `done` without a protocol
  warning, and a `protocolPath` in the output folder whose file is exactly the
  reply plus the transcript. With the stub answering HTTP 500 it asserts the job
  still `done` with the "transcript saved" warning, no `protocolPath` and no
  protocol file: the control that shows the first half can tell the outcomes
  apart. Diarization is off for the run so the job never parks at naming.
  - **It leaves the API key alone.** The app reads it from the Keychain, and a
    lane-owned item would mean editing the user keychain search list, which the
    second runner and an installed app on the host share. The request carries
    whatever key the host has, the stub never logs it, and where the key goes is
    covered by `OpenAIProtocolGeneratorTests`.
  - **It changes host settings** (provider, language, endpoint, model, sampling,
    diarize, three output options). Their old values go, as plist XML so a double
    round-trips bit for bit (`defaults write -float` is 32-bit), to a record
    under `~/Library/Caches/MeetingTranscriber-e2e` before the first write, with
    the job ids and output files beside it. On exit the stub is stopped and the
    settings are restored first, with INT/TERM ignored, and only then the app is
    quit (it holds the settings in memory), its unfinished lane jobs are dropped
    from the queue snapshot and the files removed. A setting changed after the
    lane wrote it is kept; a restore that does not read back turns the run red
    and keeps only the lines that failed.
  - **A killed run is finished** by the next `e2e-app.sh` run, whatever its lane,
    which fails hard when a setting will not come back, and in CI at once by an
    always-run `--protocol-repair` step, so drivers that launch the dev bundle on
    their own (e2e-browser and others) never see the stub endpoint.
  - **Nothing else may reach the stub**, since its reply would be saved as that
    meeting's protocol: the lane requires an idle app before its first job and,
    outside CI, refuses up front while the queue snapshot or the staging folder
    holds work.

  The helpers and the stub are tested by
  `scripts/tests/test_protocol_lane_helpers.sh`.
- The `--mic-stall` lane (issues #724, #706) covers the microphone progress
  watchdog in the shipped app, a fault no runner produces on its own (the
  loopback input always delivers; the field cases need a Bluetooth headset). It
  builds the fault-injection bundle and launches it with
  `MEETINGTRANSCRIBER_E2E_MIC_FAULT=stall`, so the real engine starts and runs
  while the handler drops every buffer; `--mic-stall-late` lets the first ten
  seconds through. It asserts, each from the layer that owns it: the capture
  log's rebuilds after 3, 6, 12 and 24 s and its release after the 60 s budget;
  `/state` reporting `micFault: "stalled"` with `micStallCount: 1` no earlier
  than the budget, with the recording and the app channel still running after
  it; one "Capture Channel Lost" notification with the stall wording; and a job
  that finishes `done` with a German transcript, which can only come from the
  app track. The microphone file is not empty in the `stall` variant, by design:
  a capture restarted before it ever delivered bridges each wait with silence,
  so the track runs to the last rebuild as exact zeros, and that is what is
  asserted. It is one of two lanes that run the app with an isolated home
  (`CFFIXED_USER_HOME` set to a temp dir through `open --env`; the other is
  `--upgrade`, below), so it neither
  reads nor writes the host's data dir or output folder; UserDefaults are not
  redirected by that variable, and protocol generation is switched off for the
  run and restored after it, from a record kept under
  `~/Library/Caches/MeetingTranscriber-e2e`: a killed run is repaired at the
  start of the next `e2e-app.sh` run, whatever its lane (not by
  `e2e-browser.sh`, `e2e-channel-fault.sh` or a hand launch, which run with
  what is left until then), and only while the setting still reads
  `none`, so a choice made since is kept. Its temporary home goes at exit
  unless the app it launched is still running; such a home is listed there
  and removed by a later run once that app is gone. The helpers behind this
  and the installed-app guard are tested by
  `scripts/tests/test_mic_stall_lane_helpers.sh`. The isolated home does not cover a MeetingTranscriber
  that is not the dev app: it would record the synthetic meeting into the
  host's real folders, so the lane refuses while one is running and never quits
  it. The provenance marker of the app it launched lives in that same cache
  directory, not in the throwaway home, so the next run of any lane recognises
  an app a failed run left behind. The variable name exists only in a
  `-DE2E_FAULT_INJECTION` build, and the lane checks the deployed binary for it
  before recording. With the variable unset that build injects nothing, so the
  fault bundle a lane leaves at the shared deploy path cannot inject into a
  later launch; `--mic-device-change` asks for its fault with
  `MEETINGTRANSCRIBER_E2E_MIC_FAULT=device-change`. It has no workflow yet: it is run by hand.
- The `--upgrade` lane is the only one that starts the app on data an older
  release left behind; every other lane runs on a clean or an empty home, and
  three changes of the release after v0.8.1 act only on such data. In its own
  temp home it seeds, in v0.8.1's on-disk formats (derived from the sources at
  that tag, in `scripts/lib/upgrade-seed.sh`): a WhisperKit model in
  `Documents/huggingface` with its Hub metadata and tokenizer, an incomplete
  variant and another tool's folder beside it, an undecodable `speakers.json`,
  a job interrupted while transcribing in the queue snapshot with its recording
  in staging, and a finished-job record. It asserts the model moved whole
  (inode-identical fingerprint) and loaded, the tokenizer was copied, nothing
  else in the shared folder changed, the new folder is excluded from backup; the
  speaker DB survives the launch byte for byte and is quarantined unchanged on
  the first write (a `deleteSpeaker` of nobody, answered `409`); the old record
  is still served; the interrupted job runs to `done`, its recording moves to
  `<output>/recordings` and into the ledger, and neither that launch nor a
  relaunch makes a second job of it; and the account's real model folders are
  unchanged. "Loaded without a download" is enforced, not inferred: the app is
  started directly under `sandbox-exec` with a profile that closes the network
  to everything but localhost, so a model not found locally ends in a failed
  load (measured with an incomplete variant: `HubClientError`, nothing moved).
  That is also why it cannot use `open` and why it never watches: a binary
  started directly is not the bundle the runner's grants were made for, so the
  lane touches nothing TCC guards. Its own settings go in as launch arguments
  (the argument domain), which override the bundle's stored preferences for that
  process without being written; the preference writes every e2e-app.sh run
  makes before launch still happen. The queue,
  and with it the snapshot restore, is built by an import of the fixture, which
  runs the same rebuild a watch start does. The model is cloned from
  `E2E_UPGRADE_MODEL_SOURCE`, in CI the runner's pre-warmed test home.
- The `--quit-flush` lane (issue #745) quits the app while a manual recording
  runs and asserts the recording survives as a job. What it proves, its host
  guards and its state backup/restore are written at `run_quit_flush` in
  `e2e-app.sh`. It is **not wired into CI and is run by hand as an admin**:
  the double-quit cycle reads AppKit's own log through `log show`, which the
  non-admin runner user cannot read on macOS 26. The persistent diagnostic
  file check does not read the unified log. The lane header gives the
  refusals and what wiring it would take. The lane checks the `log show`
  precondition first (`unified_log_unusable` in `scripts/lib/e2e-helpers.sh`)
  and stops with that reason. Measured in three trial runs on the runner
  while this lane was being considered for CI: the single-quit cycle passed,
  and the AppleScript quit reached the app without any extra grant.
- **A red lane does not stop the job.** `e2e-app.yml` builds, deploys and
  signs the bundle in a step of its own (`e2e-app.sh --redeploy-only`), and
  every lane after it runs `--no-build` when the run is not cancelled and that
  step succeeded, so one broken feature no longer hides the verdicts of the
  lanes behind it, while a failed build still skips them all (`--no-build`
  would otherwise test whatever bundle an earlier run left). The job still
  ends red. The re-import lane also needs the record-only step it reuses the
  WAV of, and the upgrade lane the step that prepares its model.
- **A failed `e2e-app.sh` lane leaves a diagnostics bundle** in CI, written by
  its exit handler before any cleanup: `$RUNNER_TEMP/e2e-diag/<lane>/` with the
  app's `/state`, queue snapshot and pipeline-log tail, the lane's own
  simulator log (`/tmp/e2e-app-sim-<lane>.log`) and the app's crash reports
  since the run started, uploaded once as the `e2e-diagnostics` artifact. The
  artifact is public, so the structured files are rebuilt from an allowlist of
  fields that leaves out names, titles, spoken text, paths and endpoints;
  `e2e_write_diagnostics` in `scripts/lib/e2e-helpers.sh` lists what is kept,
  and `scripts/tests/test_e2e_diagnostics.sh` feeds it samples full of names.
  A field added to `/state` stays out of the bundle until it is added there.
- The `--upload` lane (issue #718) drives the client without a shared
  filesystem: it sends a copy of the two-speaker fixture as the raw body of
  `POST /v1/upload`, transcribes it with `POST /v1/transcribe {"uploadID"}`
  and `?include=transcript` against the production model, and asserts the
  stored copy (byte count, mode 0600), a German inline transcript, and an
  uploads folder with nothing left once the job is done. It never records, so
  it is standalone like the other file-driven lanes; `scripts/test_rpc.sh`
  covers the same route on a developer machine with a silent clip.
- Limitations: needs one-time [runner setup](runner-setup.md); can't run on
  GitHub-hosted runners — only on a self-hosted Mac with an interactive
  GUI session and a stable code-signing identity.
