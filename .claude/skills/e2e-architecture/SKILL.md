---
name: e2e-architecture
description: Reference for the E2E approaches (fixture-based xctest e2e.yml, live-recording e2e-app.yml/e2e-app.sh, browser-meeting e2e-browser.yml incl. the Jitsi variant), the VM lane e2e-vm.yml, the Bluetooth headset lane e2e-bt-headset.yml, the CI trigger labels (run-e2e/run-quality/run-e2e-vm/run-e2e-bt), which to pick, why the live-recording variant exists, and the one-time self-hosted Mac mini runner setup. Read before changing e2e.yml, e2e-app.yml, e2e-browser.yml, scripts/e2e-app.sh, scripts/e2e-browser.sh, e2e-vm.yml, scripts/vm/, e2e-bt-headset.yml, scripts/e2e-bt-headset.sh, the naming-confirm lane, or the runner configuration.
---

# E2E Architecture

Two complementary E2E approaches, run by different workflows. Pick by what
you're validating:

## CI trigger labels

The heavy self-hosted lanes stay off ordinary PRs (only
`ci.yml` runs there) and otherwise fire post-merge or nightly. Two opt-in PR
labels start them pre-merge, on same-repo branches only (fork PRs never run on
the Mac mini): `run-e2e` gates `e2e.yml`, `e2e-app.yml`, and
`e2e-crash-recovery.yml`; `run-quality` gates `quality-and-safety.yml` (TSan/ASan
plus WER/DER); `run-e2e-vm` gates `e2e-vm.yml`, and only its `labeled` event
triggers, so it runs once per label and a later push never re-runs it; `run-e2e-bt`
gates `e2e-bt-headset.yml` the same way (`labeled` only). Apply with
`gh pr edit <n> --add-label run-e2e`. Each lane's
job-level `if:` guard checks `head.repo.full_name == github.repository`, so fork
PRs are excluded from the self-hosted runner. Dependabot PRs are same-repo
branches, so they get a guard of their own: a label releases a Dependabot PR
only on a run a person started (`github.triggering_actor`), so its later
pushes to a labelled branch stay off the runners until a maintainer re-runs
or re-labels, and its sanitizer legs wait for `run-quality` even where
another PR would run them unlabelled.

## Fixture-based xctest E2E (`e2e.yml`)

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

## VM E2E (`e2e-vm.yml`, `scripts/vm/run-gui-e2e.sh`)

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

## Why the live-recording variant exists

History that is easy to lose:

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

## Running a driver by hand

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
