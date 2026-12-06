---
name: e2e-architecture
description: Reference for the E2E approaches (fixture-based xctest e2e.yml, live-recording e2e-app.yml/e2e-app.sh, browser-meeting e2e-browser.yml incl. the Jitsi variant), the VM lane e2e-vm.yml, the CI trigger labels (run-e2e/run-quality/run-e2e-vm), which to pick, why the live-recording variant exists, and the one-time self-hosted Mac mini runner setup. Read before changing e2e.yml, e2e-app.yml, e2e-browser.yml, scripts/e2e-app.sh, scripts/e2e-browser.sh, e2e-vm.yml, scripts/vm/, the naming-confirm lane, or the runner configuration.
---

# E2E Architecture

Two complementary E2E approaches, run by different workflows. Pick by what
you're validating:

**CI trigger labels:** the heavy self-hosted lanes stay off ordinary PRs (only
`ci.yml` runs there) and otherwise fire post-merge or nightly. Two opt-in PR
labels start them pre-merge, on same-repo branches only (fork PRs never run on
the Mac mini): `run-e2e` gates `e2e.yml`, `e2e-app.yml`, and
`e2e-crash-recovery.yml`; `run-quality` gates `quality-and-safety.yml` (TSan/ASan
plus WER/DER); `run-e2e-vm` gates `e2e-vm.yml`, and only its `labeled` event
triggers, so it runs once per label and a later push never re-runs it. Apply with
`gh pr edit <n> --add-label run-e2e`. Each lane's
job-level `if:` guard checks `head.repo.full_name == github.repository`, so fork
PRs are excluded from the self-hosted runner. Dependabot PRs are same-repo
branches, so they get a guard of their own: a label releases a Dependabot PR
only on a run a person started (`github.triggering_actor`), so its later
pushes to a labelled branch stay off the runners until a maintainer re-runs
or re-labels, and its sanitizer legs wait for `run-quality` even where
another PR would run them unlabelled.

**Fixture-based xctest E2E (`e2e.yml`)**
- Engine + pipeline tests in `app/MeetingTranscriber/Tests/*E2ETests.swift`
  (Parakeet, WhisperKit, WatchLoop) feed pre-recorded `two_speakers_de.wav`
  into the components and assert on transcripts.
- Triggered on `workflow_dispatch`, every push to `main`, and label-gated
  PR runs (apply the `run-e2e` label to a same-repo PR; fork PRs are
  excluded from the self-hosted lanes).
- No live recording — `DualSourceRecorder` is bypassed; tests substitute
  fixture WAVs at the same point the recorder would emit them.
- Strengths: fast, deterministic, isolates engine logic; runs in xctest's
  sandboxed harness without TCC concerns.
- Limitations: can't catch regressions in the recording stack, the audio
  routing path, TCC interactions, or detector → recorder handoff.

**Live-recording E2E (`e2e-app.yml`, `scripts/e2e-app.sh`)**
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
  `.cancelAction` carrier for the rest). Needs the two grants in step 6 below.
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
  output at the loopback for its own duration (see setup step 1 for why), so it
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
  `e2e-app.sh`. It is **not wired into CI and is run by hand as an admin**: two
  of its checks read the unified log, which the non-admin runner user cannot
  read on macOS 26. The lane header gives the two refusals and what wiring it
  would take. The lane checks the precondition first (`unified_log_unusable`
  in `scripts/lib/e2e-helpers.sh`) and stops with that reason. Measured in
  three trial runs on the runner while this lane was being considered for CI:
  the single-quit cycle passed, and the AppleScript quit reached the app
  without any extra grant.
- **One driver at a time.** `e2e-app.sh` refuses to start while another
  `e2e-app.sh` is live (they share the deployed bundle, the RPC port and the
  audio device, and each quits the other's app at launch, so neither result
  could be trusted; a hand-started run on the mini is invisible to the CI-worker
  check, which is how this was found). It also looks at a dev app that is
  already running: a launch marker the driver owns
  (`~/Library/Application Support/MeetingTranscriber/.e2e-app-launched`,
  `<pid> launched|kept|abandoned`) says whether a previous driver run left it
  (`--keep-app`, or a failed exit), in which case it is quit and relaunched as
  always, with a line saying so. An app no driver marked is treated as possibly
  someone's session: outside CI the driver refuses (pass `--quit-foreign-app`
  when you know it is yours), in CI it warns and quits it, because the sibling
  `e2e-*.sh` drivers in the workflow open the same app without the marker and
  one of them is `continue-on-error`, so a refusal there would cascade a
  sibling's leftover into every later step. Hand-run rule on the mini, all three
  before touching it: no `Runner.Worker`, no `e2e-app.sh`, no
  `MeetingTranscriber-Dev` process.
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
- Limitations: needs one-time runner setup (see below); can't run on
  GitHub-hosted runners — only on a self-hosted Mac with an interactive
  GUI session and a stable code-signing identity.

**VM E2E (`e2e-vm.yml`, `scripts/vm/run-gui-e2e.sh`)**
- Runs the unattended GUI scenario (`scripts/e2e-gui-scenario.sh`, menus,
  dialogs, sheets and the file picker through `scripts/gui-drive.swift`) and
  the live-recording lane in a throwaway macOS VM on the Mac mini. The VM
  carries its own BlackHole and TCC grants, so a missing host grant, a
  leftover prompt or the host's audio routing cannot fail it.
- Pick it for GUI flows the host lane cannot drive (anything modal) and to
  tell a product failure from host drift. It does not replace `e2e-app.yml`:
  that one exercises the real host signing identity and grants a user has.
- Triggered by `workflow_dispatch` and the `run-e2e-vm` label (same-repo
  PRs only). Needs the golden image built once by hand; setup, mechanics
  and the macOS 27 findings it rests on are in
  `docs/architecture/gui-testing.md` (Out-of-process GUI driver and the VM
  lane).
- The other VM lanes (`permissions`, `device-change`, `crash-recovery`,
  `settings-persist`, `import-formats`, `watch-switches`) have no workflow
  step: run them by hand with `scripts/vm/run-gui-e2e.sh --lane <name>` on
  the Mac mini.

**Browser-meeting E2E (`e2e-browser.yml`, `scripts/e2e-browser.sh`)**
- Proves the issue #503 chain end-to-end without a real meeting service:
  deploys the dev `.app` (`watchBrowserMeetings` + `recordOnly` + `noMic` +
  RPC, reusing `e2e-app.sh --redeploy-only` for build/sign), opens Chrome with
  the self-contained `scripts/fixtures/webrtc-tone.html` (an in-page pc1↔pc2
  WebRTC loopback carrying a 440 Hz WebAudio tone), then answers the parked
  consent prompt over RPC (`mt-cli confirm-browser-consent`) instead of a
  click, records ~15 s, quits Chrome to end the meeting, and asserts the
  record-only `_app.wav` is non-silent (`mt-cli wav-verdict`).
- The consent prompt normally requires a click; the debug-RPC
  `POST /action/confirmBrowserConsent` resolves the parked
  `ConsentPromptCoordinator` continuation so the whole flow runs headless.
  `askToRecord` parks and blocks the watch loop regardless of notification
  permission, so the RPC resolve works even when notifications are denied.
- Detection uses the sandbox-safe power-assertion path (no Screen Recording),
  so it needs no extra TCC beyond e2e-app's; the only new runner prerequisite
  is Google Chrome installed. No mic (`noMic`).
- The signal the driver polls is `confirm-browser-consent` returning
  `{"resolved":true}` (a prompt has parked) — detection alone can't be read
  from `watchState` (it stays `"watching"` both before detection and while
  deferring for consent). After granting, it polls `watchState == "recording"`.
- NON-GATING canary: reports red but is not a required check and not in
  `tag-ruleset.json`. The assertion-hold (does a loopback PeerConnection hold
  "WebRTC has active PeerConnections") and tap-capture (does the CATap record
  Chrome's shared-audio-service output) are verified live on the mini when the
  lane is first brought up.
- Limitation: like `e2e-app`, self-hosted mini only; the fixture's Chrome
  assertion wording is Chrome-version-dependent (the likeliest flake vector).
- **Real-meeting variant (`--jitsi`, `scripts/fixtures/jitsi-keeper.mjs`):** the
  synthetic fixture is an in-page `pc1↔pc2` loopback, not a real remote meeting.
  `e2e-browser.sh --jitsi` instead drives Chrome via CDP (puppeteer-core) so two
  tabs join a REAL public Jitsi room (`meet.ffmuc.net`, no login — `meet.jit.si`
  requires a moderator login since 2023) — a genuine 2-participant WebRTC SFU
  meeting; each tab's `getUserMedia` is overridden to a 440 Hz WebAudio tone, so
  no real mic is touched (the macOS Chrome **mic-TCC** gate otherwise *hangs*
  `getUserMedia` on a headless runner, and `--use-file-for-fake-audio-capture`
  is buggy on macOS). Verified live on the mini: Chrome holds the assertion
  (detection fires) and the tone flows tab-A → real server → tab-B (`recvPeak`
  ≈ the tone), so the CATap captures real server-transported meeting audio.
  Runs **nightly/dispatch only, never on labeled PRs**, and `continue-on-error`
  (best-effort, depends on a third-party public instance being up — an outage is
  not our regression). Chrome must be installed; `~/Applications` works for a
  runner user without `/Applications` write access, and `node`/`npm` are needed
  (puppeteer-core is installed on demand into `scripts/fixtures` with `npm ci` from the committed lockfile).

**Why the live-recording variant exists** (history that's easy to lose):
- An earlier attempt at xctest-framed live recording (PR #100,
  `E2EFullPipelineTests`) crashed reproducibly with
  `freed pointer was not the last allocation` on the self-hosted Mac mini.
  Root cause: ad-hoc-signed xctest binaries get a fresh cdhash on every
  build, never inherit stable TCC permissions, and AVAudioEngine on a
  no-input host hits a libmalloc abort.
- The production `.app` doesn't have any of those problems because it has
  a stable bundle ID + (with `setup-self-hosted-runner.sh`) a stable
  signing identity whose cert leaf SHA-1 TCC keys its permission grants on,
  so the grants survive rebuilds.

**One-time self-hosted runner setup**:
1. `brew install blackhole-2ch switchaudio-osx` then reboot (or
   `sudo killall coreaudiod`), set BlackHole 2ch as the default Input in
   System Settings → Sound. Mac mini hosts have no built-in mic; without a
   virtual input device the dual-source recorder hits the libmalloc abort path.

   **BlackHole as the input carries no signal on its own**, and that is worth
   knowing before reading a silent mic track as a bug. It is a loopback: its
   input carries exactly what something plays into its *output*, and the default
   output is the speakers, which nothing routes back. Measured 2026-08-18: four
   mic tracks sampled from earlier runs each read -120 dBFS, while the analyzer
   reports -22 dBFS for the shipped fixture. Every lane except `--mic-only` is
   unaffected, because the app track comes from the CATap, which reads process
   output and touches no device at all.

   `switchaudio-osx` is what `--mic-only` uses to point the default output at
   the loopback for its own duration (and to put it back). Only that lane needs
   it, and it preflights for it with this hint, so a runner without it fails
   loudly rather than recording silence.
2. Configure auto-login for the runner user so loginwindow brings up an
   Aqua session at boot. CATapDescription captures silence in non-GUI
   contexts even when API calls return `noErr`.
3. Run `scripts/setup-self-hosted-runner.sh` once. It creates a self-signed
   code-signing cert in a dedicated dev keychain, builds the dev `.app`, signs
   it with that cert, and deploys to `~/Applications/`. It does NOT install a
   configuration profile: macOS ignores a non-MDM-delivered PPPC payload, and
   the MDM/`add-trusted-cert -d` path needs an actual MDM server (unavailable
   here). TCC permissions are instead granted manually, once, and macOS keys
   the grant on the cert leaf SHA-1.
4. In the GUI session, launch the deployed `.app`
   (`open ~/Applications/MeetingTranscriber-Dev.app`). Click "Allow" on the
   Microphone prompt, and toggle the dev `.app` on under System Settings →
   Privacy & Security → Screen & System Audio Recording (used for window-title
   meeting detection — the e2e also has a sandbox-safe power-assertion detector,
   so this one is belt-and-suspenders).
5. Verify Microphone + Screen & System Audio Recording show the dev `.app`
   with the toggle on.
6. Grant **Accessibility** and **Automation** for the `--naming-escape` lane.
   Nothing else needs them, and they are of a different shape than the grants
   above: they key on a *binary path* and a *user account*, not on the app's
   signing cert, so they survive app rebuilds but not a reinstall that moves the
   binary.

   The lane needs them because posting a real key event through the WindowServer
   is the only way to reach SwiftUI's exit command — a synthetic `NSEvent` with
   keycode 53 never gets there, since the translation to `cancelOperation:`
   happens inside `interpretKeyEvents:`, which no responder in that window calls
   unless a name field holds focus.

   **Grant as the runner's own account.** The agent runs as its own user
   (`runner`, `~/runners/<runner-name>/`), which on this host is also the console
   user, and TCC is per-user: granting from the account a person normally uses
   leaves the runner's database untouched, so a hand-run passes while CI keeps
   skipping.

   **The two do not attribute the same way** — the detail that cost the most
   time here. Measured on the mini:

   - **Automation** carried over from a hand-run to CI on its own.
   - **Accessibility** did not. Granting Terminal did not help, nor did granting
     `/usr/bin/osascript`. TCC attributes it to the *responsible* process, which
     for a CI job is the service's top-level binary, so the entry that works is
     the agent's own Node: `~/runners/<runner-name>/externals/node20/bin/node`.
     The listener binary itself cannot be picked — the Accessibility chooser
     greys out bare executables — and launchd starts `runsvc.sh` → node → the
     listener anyway, so node is both the selectable and the correct answer.

   Only the runner carrying the `audio` label serves this workflow, so only that
   one needs the grant. A second runner given that label would need its own node
   binary added, since the grant is per path.

   **macOS 27 renamed Accessibility** to **Device Control and Data Access**
   (System Settings → Privacy & Security). Same grant, same chooser; every
   "Accessibility" in this file means that pane on macOS 27.

   **A runner update can move node, and then every grant goes at once.**
   `runsvc.sh` picks the node directory (`externals/node20` → `externals/node24`
   after a macOS update and runner restart, measured on the mini), and the
   grants are per binary path, so the new node holds none of them: not Device
   Control, not **Files & Folders → Downloads** (the lanes read and write the
   app's output folder under `~/Downloads`), not **Automation → System Events**,
   and not **Automation → MeetingTranscriber-Dev** (`quit_running_app` asks the
   dev app to quit through an Apple Event at the start of nearly every lane,
   which is what runs the app's quit hold: stopping a recording, flushing the
   pipeline snapshots. The call is bounded at twice that hold plus a margin.
   Refused (-1743), it reports `TCC Automation → MeetingTranscriber-Dev not
   usable`, ends the app by signal so the next lane does not inherit it, and
   fails the calling lane, since a signal skips the hold. Unanswered, which a
   pending prompt causes but so do a modal run loop or a slow teardown, it
   waits for the app as after an answer and, if the app stays, warns `dev app
   did not quit` with all of those causes and ends it by signal without failing
   the lane).
   Each first access then raises a NEW consent prompt on the mini's screen, and
   while a prompt is open the call that raised it **blocks** rather than fails.
   Seen that way: a `wc -c` on a transcript hung until the step timeout and the
   orphaned driver then blocked the rerun ("another e2e-app.sh is already
   running"); the silent-recording lane printed an empty "Final state:" and
   blamed the detector; `osascript` timed out with -1712.

   How to recognise it now: the **Preflight TCC grants** step
   (`scripts/ci/tcc-preflight.sh`), the first step of each self-hosted e2e
   workflow that touches these resources, probes each one under a short bound
   (`E2E_TCC_PROMPT_TIMEOUT`, 10 s) and reports `TCC <grant> not usable` with
   the binary to allow, resolved from the running service rather than assumed,
   and, for a probe that got no answer, that a prompt is probably waiting on the
   screen. A missing Downloads grant fails the job there, since nearly every
   lane would hang or misreport behind it (and a green job that ran nothing
   would also satisfy the stable-tag check); Device Control only warns, because
   the two naming lanes that need it host-skip on their own (below). Automation
   is not probed at job start: on an ungranted host the probe would leave a
   prompt on screen over every later lane, so the `--naming-escape` lane's own
   probe (now under a hard bound as well) raises it last and host-skips. Inside
   the lanes, the first transcript read and the silent lane's `/state` reads
   are bounded too and say "blocked" rather than give a verdict. The fix:
   answer the open prompts at the mini's screen, or allow the named node under
   each of those panes (both Automation entries), then re-run. By hand:
   `bash scripts/ci/tcc-preflight.sh --downloads --automation --accessibility`.

   A driver that a step timeout leaves behind is ended by the pid and start
   time each self-hosted `e2e-*.sh` driver records in `$RUNNER_TEMP` right after it sources the
   helpers (`e2e_reap_registered_drivers` in `scripts/lib/e2e-helpers.sh`),
   never by name: at the start of every later driver in the job, for the steps
   that still run after a timeout (`always()`, `!cancelled()`, after a
   `continue-on-error` lane), and in an `if: always()` step at the end of each
   job, so the next run does not find it still holding the host.

   To raise the prompts by hand, run the lane once in the runner's GUI session:
   `E2E_TCC_PROMPT_TIMEOUT=300 bash scripts/e2e-app.sh --no-build --naming-escape`.
   The env var widens the preflight's probe window from its 10 s CI default so
   the prompt stays up long enough to answer; without it the probe gives up
   first and the prompt goes with it. `tccutil` can only reset, and the MDM/PPPC
   route is unavailable here (see step 3), so a click is unavoidable.

   Until both are in place the lane (and `--naming-switch`, which needs the
   Accessibility half) **skips and passes**, via `host_skip` in
   `scripts/lib/e2e-helpers.sh`: cause and fix go to the log and the step
   summary, a `::warning::` annotation goes on the run page, and the lane is
   listed in `$RUNNER_TEMP/e2e-host-skips`. Passing is deliberate: an ungranted
   host would otherwise turn every PR (and every main push, which carries the
   stable-tag check) red for a prerequisite unrelated to the change under test.
   A skip nobody sees would be worse still, since it would read as coverage, and
   that is what happened: both lanes skipped on every main run for a stretch
   with the step reading green. So the last step of `e2e-app.yml` fails a
   **scheduled or dispatched** run when that list is not empty: the nightly
   belongs to no change, and a dispatch is how someone checks a restored grant.
   Failing at the end rather than in the step keeps every later lane running;
   the step calls `fail_on_host_skips` from the helper lib. The tolerance is
   narrow: a lane may skip only on a cause that is certainly the host's. The
   naming preflights skip only on the driver's explicit `trusted=false` or the
   specific refusal (a System Events timeout is retried once with a longer
   window first); anything else fails the lane.

   A **screen-locked console session** is the other host condition these lanes
   tolerate, and the `--screenshot` arm of `e2e-channel-health.sh` with them:
   locked, no keystroke from outside the app lands, none of its AX windows is
   found and no screenshot is written, while every grant still reads as given. After their grant
   checks (and again after a long pipeline wait) they ask
   `host_skip_if_screen_locked`, which reads `CGSSessionScreenIsLocked` of this
   user's on-console session from `ioreg -n Root -d1 -a` and skips the same way.
   An unreadable answer runs the assertion. To keep it from recurring, set
   System Settings → Lock Screen → "Require password after screen saver begins
   or display is turned off" to Never for the runner account.

**Launch the app with `open`, never by executing the binary.** TCC answers for
the process launchd knows, so a bundle started as `"$APP/Contents/MacOS/..." &`
is asked about an identity the grants were never made against. Measured on the
granted runner, same bundle and the same CDHash, three reads each so it is not a
startup race: executed directly it reports `microphone=notDetermined
screenRecording=denied`, opened it reports both `healthy`. That is what kept
`e2e-permission-health.sh` red while every recording lane on the same host
recorded happily, and it is the shape to suspect first when a permission reading
contradicts what the lanes actually do. `open --env NAME=VALUE` carries the debug
environment variables through; a leading `env` does not.

After setup, every CI run rebuilds + re-signs the `.app`; the cdhash differs
per build but the cert leaf SHA-1 doesn't, so TCC keeps the manual grant across
rebuilds. The grant keys on the cert of whatever bundle you Allowed — CI
re-signs with the Developer ID cert each run, so make the grant against a
Developer-ID-signed bundle (the state CI leaves at `~/Applications/`).

NOTE: the dev `.app` is **unnotarized** Developer ID (`spctl` reports
"rejected"), and macOS occasionally revokes TCC grants for such apps — observed
2026-06-05: e2e-app went green→red overnight with no reboot, no OS/XProtect
update, and no rebuild, because the Microphone grant was silently dropped and
the headless run then blocked on the consent prompt (first lane fails with
`no new pipeline job within 240s, active=0`). Remedy: re-click "Allow" in the
GUI session. Notarizing the dev build or a real MDM-delivered PPPC profile
would make the grant fully durable; neither is set up.
