# Meeting Transcriber

A macOS menu-bar app that records meetings and turns them into transcripts and meeting notes. This file holds the rules every change needs, for any contributor and any coding assistant. `AGENTS.md` is a link to it, so edit `CLAUDE.md`. How to open a pull request that is easy to accept is in `CONTRIBUTING.md`: read it before your first commit of a session.

## Project Structure

- `app/MeetingTranscriber/`: the app, a Swift package. `Sources/` has one folder per layer: Core, Audio, SpeechProcessing, Detection, ProtocolGen, Pipeline, Automation, App. A file may use only the layers that the table in `docs/architecture-macos.md` allows its layer, and what another layer needs from a library layer is declared `package`, not `public`. The compiler and `scripts/ci/layering-check` enforce this. **Before you add or move a file, read `docs/architecture-macos.md`, Source layout**; the same document describes most source files, and the comment at the top of a file or of its main type says what it is for.
- `app/MeetingTranscriber/Tests/`: XCTest and ViewInspector, with test audio in `Fixtures/`. `Entitlements/`: one file per build variant.
- `tools/audiotap/` (AudioTapLib): app-audio and microphone capture. `tools/mt-cli/`: client for the debug RPC server (how to use it: its `skill.md`). `tools/meeting-simulator/`: a fake meeting for tests. Packages of their own.
- `scripts/`: build, lint, E2E drivers; `scripts/tests/` tests them. `Casks/`: Homebrew. `site/`: landing page.
- `bundled-hooks/`: a pinned copy from another repository, not edited here. `docs/architecture/hooks.md` says how to update it.
- `.github/workflows/`: CI (`ci.yml`), release, the E2E lanes, sanitizers and accuracy (`quality-and-safety.yml`), pages. **Before you change or explain a workflow, read its header comments, and for an E2E lane, `quality-and-safety.yml`, a label or the self-hosted runner first read `.claude/skills/e2e-architecture/SKILL.md`.** Then run `scripts/tests/test_*.sh`, which pin what must not change: actions pinned by SHA, required checks that fail closed, Dependabot kept off the self-hosted runner.
- `docs/architecture/`: rules and reasoning per area. `docs/plans/`: committed proposals.
- `protocols/`, `recordings/`, `speakers.json`, `.env`: runtime data, gitignored.

What happens to a meeting: AudioTapLib records app audio and microphone as separate tracks → each is transcribed (WhisperKit, Parakeet or Cohere) → each is diarized (FluidAudio, on device) → speakers are merged and named → Claude CLI or an OpenAI-compatible API writes the notes as Markdown. An imported file takes the same path as one track, or as two when it is an app and microphone pair.

## Key Commands

Run them from the repository root. The app builds only on macOS with the Xcode version `CONTRIBUTING.md` names. Where you cannot build, for example in a Linux sandbox, say in the pull request which checks you did not run.

```bash
# Build and run the app (blocks until the app quits; --build-only only builds).
# It uses the data folder of an installed release: quit that first
./scripts/run_app.sh

# The full test suite, the way CI runs it
cd app/MeetingTranscriber && swift build --build-tests && CFFIXED_USER_HOME="$HOME/Library/Caches/MeetingTranscriber-tests" ../../scripts/ci/test-shards.sh run --shards 3 --skip ModelPreloadTests

# One test class
cd app/MeetingTranscriber && CFFIXED_USER_HOME="$HOME/Library/Caches/MeetingTranscriber-tests" swift test --filter BadgeKindComputeTests

# Format and lint: check, or fix what can be fixed
./scripts/lint.sh
./scripts/lint.sh --fix

# Unused declarations. Slow (clean build); CI runs it only after the merge
./scripts/lint.sh --analyze

# Which layer may use which (under a second)
scripts/ci/layering-check --summary

# Tests of the shell scripts and workflows: run the ones for what you changed
bash scripts/tests/test_test_shards.sh

# Release build, which reports Sendable errors a debug build accepts; --with-appstore adds the other variant
./scripts/pre-push.sh

# Thread and address sanitizer, after concurrency or C-bridging changes (minutes each).
# For tools/audiotap: the same from that folder, without --skip
cd app/MeetingTranscriber && swift build --build-tests --sanitize=thread && CFFIXED_USER_HOME="$HOME/Library/Caches/MeetingTranscriber-tests" ../../scripts/ci/test-shards.sh run --shards 8 --sanitize thread --skip ModelPreloadTests
cd app/MeetingTranscriber && swift build --build-tests --sanitize=address && CFFIXED_USER_HOME="$HOME/Library/Caches/MeetingTranscriber-tests" ../../scripts/ci/test-shards.sh run --shards 8 --sanitize address --skip ModelPreloadTests

# Accuracy of transcription and diarization on the fixtures: after changing a model, threshold or parameter there.
# Loads the large models. CI runs the full comparison after the merge and nightly; the
# `run-quality` label starts it only for a branch of this repository, never for a fork
cd app/MeetingTranscriber && RUN_QUALITY_TESTS=1 CFFIXED_USER_HOME="$HOME/Library/Caches/MeetingTranscriber-tests" swift test --filter "WhisperKitQualityTests|FluidDiarizerQualityTests|ParakeetQualityTests"

# Run the app with the debug RPC server (127.0.0.1:9876), and talk to it
MEETINGTRANSCRIBER_DEBUG_RPC=1 ./scripts/run_app.sh
cd tools/mt-cli && swift build && .build/debug/mt-cli state

# Live check of the RPC server. Kills every process whose command line contains
# "MeetingTranscriber-Dev" (at start and at exit), needs the dev app bundle that run_app.sh
# builds, a code-signing certificate and the Screen Recording grant, and works on the real app
# data: it toggles record-only and back, adds and removes a speaker, and leaves one upload job
# in the queue
./scripts/test_rpc.sh

# Distributable .app and DMG, for Homebrew and for the App Store. Without --no-notarize the
# script needs a Developer ID and submits the build to Apple: maintainers only
./scripts/build_release.sh --no-notarize
./scripts/build_release.sh --appstore --no-notarize
```

What to know about the tests:

- **Always set `CFFIXED_USER_HOME` to a scratch folder, in front of the command.** The tests find the app's data through the home folder, so without it they write into the real data of an installed app. `test-shards.sh` refuses to run without it; `swift test` does not. The first full run needs the model download in `CONTRIBUTING.md`, Running the tests.
- **Never pipe a test run into `tail`, `head` or `grep`.** The shell then reports the status of the last command, so a red suite exits 0, and the cut hides which test failed. Write to a file and read it (`> /tmp/run.log 2>&1`), or set `pipefail`.
- **Tests of one shard share a process.** A test must not assert on state only a fresh process has (`NSApp == nil`, say); inject it, as `MouseInjectionTests` does. Why shards and not `swift test --parallel`: the header of `scripts/ci/test-shards.sh`.
- Open a `UserDefaults` suite in a test with `DefaultsSuite.open(_:)`; SwiftLint rejects the plain form.

## Git Workflow

- **Conventional Commits:** `<type>(<scope>): <description>`. Types: feat, fix, docs, style, refactor, perf, test, chore, build, ci, revert. CI enforces this on the PR title (`conventional-title`); the type list there and here must stay in step. Scopes: app, test, build, ci, docs.
- **Atomic commits:** one logical change each; if the message needs "and", split it. Commit after every logical unit of work on your feature branch, without waiting to be asked. Verify first: run its tests before each commit. If you have the `git-workflow` skill, use it.
- **Body:** say why, for every change that is not trivial, including what you rejected.
- **No trailers or attribution lines from AI tools** in commit messages, also when your tool adds them by default: no `Co-Authored-By:` for an assistant, no session links. The models go into the PR description.
- **Stage by name:** `git add <file1> <file2>`, never `git add -A` or `git add .`, which pick up logs and local files.
- **Never push to `main` directly.** Always work on a branch and open a pull request; it is merged by rebase only. Squash and merge commits are disabled, so every commit of your branch lands on `main` as it is. Maintainers merge with `gh pr merge --rebase --delete-branch`; their one direct commit to `main` is a bump of `VERSION`.

## Conventions

- All code and UI text in English. Before you reword a UI text, search `Tests/`, `scripts/` and `docs/` for the old one, since some tests and GUI drivers find a control by its title. The language of the generated notes is a setting (`AppSettings.protocolLanguage`).
- **No user content in logs.** Transcript, notes, speaker names, meeting titles and file names are `privacy: .private`, never `.public`, since users attach exported logs to public issues. Log counts, durations and the short job id instead; where a speaker has to be told apart, use `String.pseudonymized`.
- **Fixtures, tests, commits and PR text carry no real names and no paths from your machine.** Use Speaker A, B, C.
- **Point only at what a reader of this public repository can open.** Plans worth sharing go to `docs/plans/`. Scratch notes go to `docs/plans/.local/` (gitignored); never mention that folder, its files, private task numbers or internal nicknames for PRs and findings in commits, PRs, issues, code comments or UI text, nor in drafts of these. Write the reasoning down instead.

## Architecture Docs

Read the matching doc before changing or debugging that area. Each holds the area's rules, the reasoning behind them and what has been measured; much of the behaviour there looks accidental and is deliberate. When you propose or explain a change, name the doc or guide you followed, so the reader can check it against the reasoning there.

- `docs/architecture/recording.md`: capture start order (microphone before app tap on purpose: opening the input can switch a Bluetooth headset's profile, and a tap opened first then stayed silent for the whole recording, issue #693), tap or microphone behaviour, restarts, device changes, silent channels
- `docs/architecture/detection.md`: meeting detectors, watched apps, browser meetings, the consent prompt, how to add an app (measure first, opt-in, and mind the browser detection)
- `docs/architecture/transcription.md`: read before adding any WhisperKit call, which must pass `downloadBase`, or the model lands in `~/Documents`, which iCloud can sync (issue #640); ASR engines, WhisperKit model storage and custom models, vocabulary, live captions, VAD
- `docs/architecture/diarization.md`: diarizer modes, dual-track merging, speaker matching and voice profiles
- `docs/architecture/echo.md`: echo bleed detection, transcript dedup, embedding quarantine, LocalVQE cancellation
- `docs/architecture/pipeline.md`: `PipelineQueue` and concurrency, keeping the Mac awake, audio import and relocation, job restore, protocol generation, record-only mode, output folders
- `docs/architecture/hooks.md`: the programs a user can have started when a recording is finished or notes are saved: before changing `HookPayload` or a sample in `docs/hooks/`, both a public contract, or how and when such a program is started
- `docs/architecture/permissions-lifecycle.md`: permission health checks and probes, unclean-exit detection, telling a new install from an existing one and what a new one starts with
- `docs/architecture/build-variants.md`: before touching code under `#if APPSTORE` or `#if !APPSTORE`, entitlements, a private symbol or a `Process()` call
- `docs/architecture/debug-rpc.md`: `DebugRPCServer`, its debug endpoints and auth (the `/v1` contract is in `docs/automation-api.md`)
- `docs/architecture/gui-testing.md`: any UI change, new setting or GUI test, `A11yID`, `/ui/*` drivers, snapshots, Escape and typing injection
- `docs/architecture/diagnostics.md`: reading or adding log lines, triaging a silent-track report
- `docs/architecture/e2e-bt-headset.md`: the Bluetooth headset E2E rig, what runs where and over which link, before changing `e2e-bt-headset.yml`, `scripts/e2e-bt-headset.sh` or `scripts/lib/bt-headset.sh`
- `docs/architecture-macos.md`: overview of source files, layers, state machine, data flow and settings UI
- `docs/automation-api.md`: the `/v1` API reference; `docs/stream-deck.md`: Stream Deck and hotkey control; `docs/live-transcript.md`: the live transcript file format, a versioned contract for readers; `docs/hooks.md`: what a hook gets, for its authors

Two more guides are kept as skills. Claude Code loads them by name; with any other assistant, open the file:

- `.claude/skills/e2e-architecture/SKILL.md`: before touching an E2E workflow or `quality-and-safety.yml`, `scripts/e2e-*.sh`, `scripts/vm/`, the speaker-naming lanes or the self-hosted runner, and to choose which lane should cover a change. It lists the lanes and the labels that start them (`run-e2e`, `run-quality`, `run-e2e-vm`, `run-e2e-bt`), and what you can run yourself: pull requests from forks never run on that runner, on purpose.
- `.claude/skills/distribution/SKILL.md`: before touching `release.yml`, `Casks/`, a `v*` tag or the stable-tag ruleset.

## Cross-Cutting Rules

- Test each behaviour at the cheapest layer that can falsify it: pure logic first, then one ViewInspector wiring test per control, then live `/state`. For a GUI bug, write the failing test first at the lowest layer that reproduces it.
- A test must fail without the change; for something new, check that at the line that wires it into production, not by a full revert. See `CONTRIBUTING.md`, Tests.
- Before you change a condition, a default or a shared helper, search for its other callers and for copies of it, and say in the PR which ones you checked.
- State a number or a mechanism in a comment, doc or PR only if you measured it or can point to the source; otherwise say that you did not.
- Do not swallow an error on a path the user depends on: show it, or at least log it.
- Keep file, audio, model and subprocess work off the main actor.

## Critical Notes

- The app needs macOS 14.2 or later, because of the app-audio tap (`CATapDescription`). `LSMinimumSystemVersion` in `Info.plist` states it; `scripts/tests/test_minimum_macos.sh` keeps the package manifests, the Casks and the release notes in step, not the README and `site/`.
- **Meeting detection needs no Screen Recording.** The watch loop uses `CompositeMeetingDetector` over `PowerAssertionDetector` (IOKit power assertions) and `MicInputDetector` (Core Audio process objects), and neither reads window titles. The grant only gives the real meeting *title* (`CGWindowListCopyWindowInfo`) instead of a placeholder, and it is a fallback for the audio tap (next item). The window-title `MeetingDetector`, which would need it, is not the production detector (issue #562).
- **The app-audio tap fails silently without permission.** It needs the "Audio Recording" grant (`NSAudioCaptureUsageDescription`) or, as a fallback, Screen Recording. With neither, the tap returns `noErr` and captures silence, with no error and nothing logged (issue #524, measured on macOS 26). So a silent app track on a fresh build is first a question of permissions.
- FluidAudio diarization models are downloaded on first use (about 50 MB); the Nemotron 3 mode adds about 200 MB.
- **Two build variants**, Homebrew and App Store, split by the flag `APPSTORE`. The App Store build is sandboxed: no `Process`, so no Claude CLI, no debug RPC server, no private symbols. CI builds and tests both.

## Maintaining This File

- **Placement:** a line belongs here only if an agent working in any area needs it without being told to look. Everything else goes in that area's doc. A new area gets a doc and one router line above, naming the tasks that should trigger reading it.
- **Content:** state the current rule and why it holds, with the issue number and any measurement that backs it. Incident stories and earlier behaviour go in the issue and the commit message. No counts or lists that the code already shows; they go stale.
- **Upkeep:** a change that alters documented behaviour updates the doc in the same commit, rewriting or removing the old text in place. Keep each fact in one place and point to it from anywhere else.
