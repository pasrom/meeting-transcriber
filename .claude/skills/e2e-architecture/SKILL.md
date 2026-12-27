---
name: e2e-architecture
description: The end-to-end test lanes and their runner. Read before changing any .github/workflows/e2e*.yml or quality-and-safety.yml, scripts/e2e-*.sh, scripts/vm/, scripts/lib/e2e-helpers.sh, scripts/lib/bt-headset.sh, the speaker-naming lanes or the self-hosted runner, before choosing which lane should cover a change, and when an E2E lane is red. Covers what each lane validates, the PR labels that start one (run-e2e, run-quality, run-e2e-vm, run-e2e-bt), why the live-recording lanes exist, and in references/ the details per lane and the Mac mini setup.
---

# E2E Architecture

Several complementary E2E approaches, run by different workflows. Pick by what you are
validating, then read the reference for that lane before you change it.

Without access to the project's Mac mini you can run the fixture tests (they are part of the
local test suite, see `CONTRIBUTING.md`, Running the tests) and read the drivers; on a pull
request from a fork the self-hosted lanes never run, with or without a label; the table
says when each one runs. `e2e-app.sh` and its
siblings can be started on your own Mac, but they deploy a dev build to `~/Applications`, may
quit a running dev app, and use the real app data unless a lane says it has a home of its own.

| Workflow | Validates | Starts on | Read first |
|---|---|---|---|
| `e2e.yml` | engines and pipeline on recorded fixtures, no recording | push to `main`, `run-e2e` | below |
| `e2e-app.yml` | the deployed app: record, transcribe, naming, echo, protocol, upgrade | push to `main`, nightly, `run-e2e` | [live-app-lanes.md](references/live-app-lanes.md) |
| `e2e-crash-recovery.yml` | the crash-recovery lane of `e2e-app.yml` alone, on a fresh build | `run-e2e` | workflow header |
| `e2e-channel-fault.yml` | a microphone track of exact zeros is reported, a quiet one is not | nightly, `run-e2e` | workflow header |
| `e2e-browser.yml` | browser meeting detection, consent and capture | nightly, `run-e2e` | [browser.md](references/browser.md) |
| `e2e-firefox.yml` | a call in a real Firefox on a real input device, in a throwaway VM | nightly, `run-e2e` | VM E2E, below |
| `e2e-vm.yml` | menus, dialogs, sheets and recording in a throwaway VM | `run-e2e-vm` | below |
| `e2e-bt-headset.yml` | recording from a real Bluetooth microphone | `run-e2e-bt` | [bt-headset.md](references/bt-headset.md) |
| `e2e-mic-device-change.yml` | the app survives a bad tap format on a device change (fault build) | nightly | workflow header |
| `e2e-cpu-load.yml`, `e2e-soak.yml` | CPU per phase; memory over a one-hour recording whose two tracks must hold sound throughout | nightly; weekly | workflow header |
| `e2e-ui-smoke.yml` | the in-process `/ui/*` harness, on a GitHub-hosted runner | nightly, PRs and pushes to `main` that touch the harness | `docs/architecture/gui-testing.md` |

Every one of them also has `workflow_dispatch`. For the Mac mini itself, its grants and what breaks
them, read [runner-setup.md](references/runner-setup.md).

## CI trigger labels

The self-hosted E2E lanes stay off ordinary PRs and otherwise fire post-merge or
nightly. Four opt-in PR labels, which only a maintainer can set, start them
pre-merge, on same-repo branches only (fork PRs never run on the Mac mini):
`run-e2e` gates `e2e.yml`, `e2e-app.yml`, `e2e-crash-recovery.yml`,
`e2e-browser.yml`, `e2e-firefox.yml` and `e2e-channel-fault.yml`; `run-quality` makes
`quality-and-safety.yml` run its full set (TSan, ASan and WER/DER), of which a
same-repo PR otherwise gets ASan, and TSan when it touches concurrency primitives, a manifest of the
sanitized packages, that workflow or the shard runner; `run-e2e-vm` gates `e2e-vm.yml`, and only its `labeled` event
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

Without a label, a maintainer can run only the sanitizers on a branch with
`gh workflow run quality-and-safety.yml --ref <branch> -f run-sanitizer=true -f run-quality=false`.
The full set also runs nightly and on every push to `main`. Both sanitizer legs run the tests in
shards; how a report is caught there is in the header of `scripts/ci/test-shards.sh`, and the
commands for a local run are in `CLAUDE.md`, Key Commands.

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
  `settings-persist`, `import-formats`, `watch-switches`, `menu-icon`,
  `naming-return`, `ask-first`, `first-start`) have no workflow step: run them by
  hand with `scripts/vm/run-gui-e2e.sh --lane <name>` on the Mac mini.

- The `firefox` lane has a workflow of its own, `e2e-firefox.yml`: nightly and
  on `run-e2e`, non-gating like `e2e-browser.yml`. Its header says how the
  pinned Firefox is raised and why it does not share `e2e-vm.yml`'s
  concurrency group.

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
  a failed lane does not stop the job, so a refusal there would cascade a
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
environment variables through (a variable set for the `open` command itself is inherited too,
measured on macOS 27.3).
