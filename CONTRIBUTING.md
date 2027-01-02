# Contributing

Contributions are welcome, written by hand or with an AI assistant. This page is for you and for your assistant: how to set up, what a pull request needs, and what is checked. The rules for the code itself are in [`CLAUDE.md`](CLAUDE.md), which also names the document to read for each area.

## Prerequisites

- macOS 14.2+ to run the app (the audio tap needs it)
- Xcode 26+ to build it. Every package manifest declares `swift-tools-version: 6.2`, which arrived with Swift 6.2 in Xcode 26; an older Xcode fails on the manifest before it compiles anything.
- [Claude Code CLI](https://docs.anthropic.com/en/docs/claude-code), only if you want meeting notes from it; an OpenAI-compatible API works too, and everything up to the transcript needs neither
- SwiftLint and SwiftFormat for `./scripts/lint.sh` (`brew install swiftlint swiftformat`). SwiftFormat has to be 0.64.0 or newer; the format config disables `repeatedGuard`, a rule older versions do not recognise and will reject outright. CI pins exact versions, listed in `scripts/tool-versions.sh`, and `lint.sh` warns when your local ones differ.

## Setup

```bash
git clone https://github.com/pasrom/meeting-transcriber
cd meeting-transcriber
./scripts/run_app.sh
```

`run_app.sh` builds and opens a dev copy with its own bundle identifier, so macOS asks for its permissions separately. It keeps its queue, recordings in progress and speaker profiles in the same folder as an installed release (`~/Library/Application Support/MeetingTranscriber`), so quit the installed app first. Without a code-signing certificate in your keychain it still runs, but macOS forgets the permissions at the next rebuild.

To check that everything works, run the tests as [Running the tests](#running-the-tests) describes. A plain `swift test` is not safe on a Mac that has the app installed.

## Before you start

- For anything larger than a fix, an issue that describes the use case first helps: it can save you from building something that does not fit.
- Read the document for the area you will touch; [`CLAUDE.md`](CLAUDE.md), Architecture Docs, lists them. Much of the capture and detection code looks odd and is deliberate, with the measurement written down there.
- Before adding a setting, ask whether the app can get it right by itself or with a better default. A setting is for something people really want to differ on, special cases of a single service belong in a hook script (#1171), and there is no Simple/Expert switch: it would hide settings without saying why.

## Development workflow

### Branching

Create a feature branch from the current `main` of this repository, and keep it up to date by rebasing. **Always rebase, never merge.** The URL is spelled out because in a fork clone `origin` is your fork:

```bash
git fetch https://github.com/pasrom/meeting-transcriber main
git checkout -b feat/my-feature FETCH_HEAD

# later, to catch up
git fetch https://github.com/pasrom/meeting-transcriber main && git rebase FETCH_HEAD
```

### Commit conventions

Follow [Conventional Commits](https://www.conventionalcommits.org/). See [`CLAUDE.md`](CLAUDE.md), Git Workflow, for the types, scopes, and rules used in this project.

Examples:

```
feat(app): add Webex meeting detection
fix(app): prevent duplicate recording on reconnect
test(app): add WhisperKitEngine concurrency tests
```

**Fold review changes into the commit they belong to.** This project
rebase-merges only (squash is disabled), so every commit on your branch lands on
`main` verbatim; nothing is collapsed at merge time. The merged history must stay
atomic: one logical change per commit, with no separate "address review" commits.

- **While review is ongoing**, push review responses as `fixup!` commits so
  reviewers can see what changed since their last pass:

  ```bash
  git commit --fixup=<sha>   # find the sha, after the fetch above, with: git log --oneline FETCH_HEAD..
  ```

  (Single-commit PR? `git commit --amend` plus a force-push is fine too.)

- **Once review has settled** (or when a maintainer asks), fold the fixups into
  their target commits and update the branch:

  ```bash
  git fetch https://github.com/pasrom/meeting-transcriber main
  git rebase --autosquash FETCH_HEAD
  git push --force-with-lease
  ```

Not comfortable rewriting history? Leave **"Allow edits by maintainers"** checked
(it is on by default) and a maintainer will fold the commits before merging. If we
do, resync your local branch with `git fetch origin && git reset --hard
origin/<your-branch>` instead of pushing again. That discards local changes you have
not pushed.

### AI-assisted development

All assistants work from the same file: [`CLAUDE.md`](CLAUDE.md), with `AGENTS.md` as a link to it. If yours reads neither by itself, tell it to read `CLAUDE.md` and this page first. The two guides under `.claude/skills/` are plain Markdown that any assistant can open. With [Claude Code](https://docs.anthropic.com/en/docs/claude-code) we recommend the [`git-workflow` skill](https://github.com/pasrom/dotclaude/blob/main/skills/git-workflow/SKILL.md) for creating commits, from the [dotclaude](https://github.com/pasrom/dotclaude) collection; it is optional.

You answer for the pull request, whoever typed it. Read the diff before you open it, and be ready to explain why each part is there.

Recommended, not required: before opening a PR, have the change reviewed by a
session that did not write it. A fresh session does not share the assumptions
the writing session made. If you can, run this pass on a different model from
the one that wrote the change, or on a stronger one: a different model tends to
miss different things. Ask it to look for:

- correctness bugs in the diff;
- a second caller, a copy of the changed code or a special case that was missed;
- tests that still pass when the line that wires the change into the app is
  replaced by a constant (see [Tests](#tests));
- comments, docs and PR text that no longer match the changed behaviour, or that claim
  something nobody measured.

If you run such a pass, check each finding against the code before you act on
it: a reviewing model sometimes reports problems that are not there. Apply the
findings that hold, or say in the PR why you left one of them out; a finding
that does not hold needs no mention. List the reviewing model in the PR as
[Hygiene](#hygiene) asks.

### Tests

#### Running the tests

The tests find the app's data folder and the speech models through your home folder.
Always give them a scratch home with `CFFIXED_USER_HOME`; without it they write into the
real data of an installed app. Put the variable in front of each command as shown, and do
not `export` it: the dev app started from the same shell would inherit it.

Once, to download the speech models the suite loads (about 1.2 GB) before several
processes ask for the same files:

```bash
mkdir -p "$HOME/Library/Caches/MeetingTranscriber-tests"
cd app/MeetingTranscriber
CFFIXED_USER_HOME="$HOME/Library/Caches/MeetingTranscriber-tests" \
  ../../scripts/ci/prewarm-models.sh --skip 'ModelPreloadTests/testPreloadWhisperKitDefault'
```

The tests of one class, while you work (from `app/MeetingTranscriber`; `BadgeKindComputeTests` is an example):

```bash
CFFIXED_USER_HOME="$HOME/Library/Caches/MeetingTranscriber-tests" swift test --filter BadgeKindComputeTests
```

The full suite, the way CI runs it, before you open a pull request:

```bash
swift build --build-tests
CFFIXED_USER_HOME="$HOME/Library/Caches/MeetingTranscriber-tests" \
  ../../scripts/ci/test-shards.sh run --shards 3 --skip ModelPreloadTests
```

`test-shards.sh` refuses to run on your real home folder; `swift test` cannot, so there
the variable is all that protects your data. Two groups of tests skip, rather than fail,
when something is missing: the echo-cancellation tests without
`MEETINGTRANSCRIBER_LOCALVQE_MODEL` (set it to the path `./scripts/fetch-localvqe-model.sh`
prints), and some import tests without `ffmpeg`. CI has both.

If you change `tools/audiotap` or `tools/mt-cli`, run `swift test --parallel` in that folder too; they
are packages of their own. If you change a shell script or a workflow, run the matching
`scripts/tests/test_*.sh`.

#### What a test has to show

All new features and bug fixes must include tests.

A test counts when it fails without your change. For a fix to existing code,
revert the fix and confirm a test goes red. When the change adds something new
(a type, a setting, a code path), a full revert is not that check: it also
removes the new type, so its own tests fail even when nothing calls it. Find the
one line that carries the change into the running app (the argument that passes
a new setting on, the allowlist entry, the condition that gates the new path),
replace it with a constant that still compiles, and confirm a test goes red; a
build error does not count. Running only the tests that cover it is enough
(`--filter`, above); run the full suite once, with the line restored. Name that line and
the test in the PR template. A change with no behaviour to test (docs, CI, a pure
refactor or move) writes "n/a" there.

- A test that proves a setting is honoured uses a value other than the default:
  with the default it passes even when the setting is ignored.
- A unit test does not ask macOS about the microphone; `LiveMicrophoneGuard` fails one that
  does. Give an `AppState` that starts watching or a recording `PermissionHooks.standIn()`,
  as the shared helpers do.
- A test that writes a `UserDefaults` key twice, or removes it, and reads it back uses
  `InMemoryDefaults`: a real suite can still return the earlier value. One from
  `DefaultsSuite.open` fails such a test.
- New UI controls and settings: see `docs/architecture/gui-testing.md`.
- Fill in the template's "Not checked" line, for example "not tried on a
  multi-channel mic".
- In code comments and the PR text, state a mechanism or a number only when you
  measured it; otherwise say that you did not.

### Hygiene

- No trailers written by AI tools in commit messages: no session links (for
  example `Claude-Session:`) and no `Co-Authored-By:` lines for an assistant.
  Older commits on `main` still carry some; new ones should not. A human
  co-author is fine.
- If you used AI tools, say so in the PR description instead: which model
  wrote the change, and which ones you used to review or simplify it. That
  tells a reviewer what was already checked, and by what.
- No paths from your machine in code, tests or the PR text.
- No real names in fixtures, tests, commits or the PR text; use Speaker A, B, C.
- Never log content of a meeting or the names in it with `privacy: .public`. What counts
  and how to write a useful line without it: `docs/architecture/diagnostics.md`, Adding a
  log line.

### Build variants

Only if you touch package dependencies, `app/MeetingTranscriber/Entitlements/`
or code under `#if APPSTORE` or `#if !APPSTORE` (what differs between the two, and how to
test the App Store one: [`docs/architecture/build-variants.md`](docs/architecture/build-variants.md)):

- CI builds both variants; `./scripts/pre-push.sh --with-appstore` finds an App
  Store build failure sooner.
- An entitlement goes into both `Homebrew.entitlements` and
  `AppStore.entitlements` unless only one variant needs it, and the PR says why.
- When you rely on new behaviour of a dependency, raise its minimum version in
  `Package.swift` to the release that has that behaviour, not only
  `Package.resolved`.

## Submitting a PR

1. One PR per feature, bug fix, or refactor, kept focused: no hunks the change does not need, and a move or rename goes in its own commit
2. Rebase your branch onto `main` before opening the PR
3. Ensure all tests pass, and `./scripts/lint.sh` is clean
4. Write a clear PR description: what changed and why. Fill in every section of the template; an honest "not checked" helps more than silence
5. Update the docs that describe the behaviour you changed, in the same commit
6. Link related issues if applicable
7. Before merge, fold any review-fix commits into the commit they belong to (see [Commit conventions](#commit-conventions))

### What makes a PR quick to review

These are what reviews of outside pull requests find most often, so checking them first saves a round:

- **The test stays green when the feature is disconnected.** See [What a test has to show](#what-a-test-has-to-show).
- **A second caller or a special case was missed.** Search for every caller of what you changed and for copies of the same condition: the other engine, the other channel, single-source against dual-source, manual against detected recordings, a restored job, the App Store build.
- **A comment or the PR text claims more than was measured.** Words like "only", "always" and "never" need the full search behind them.
- **An error disappears** in a `try?`, an empty `catch` or a default value, and the user is left with a result that is silently wrong.
- **Work on the main actor.** File, audio and model work belongs off it; state that views read belongs on it.
- **Content of a meeting ends up in a log**, a fixture or an error message.
- **The branch carries merge commits**, unrelated hunks or formatting of lines the change does not touch.

### What CI checks

The runs on a pull request from a fork start only after a maintainer approves them, so a check that waits is normal. A pull request that changes only Markdown, `docs/` or `site/` skips lint, the script tests, build and test; the title and branch checks still run.

| On a pull request from a fork | Not on a pull request from a fork: after the merge, nightly, or on a branch of this repository |
|---|---|
| SwiftFormat, SwiftLint `--strict`, the layering check and the script tests (`lint`) | SwiftLint's analyzer rules (unused declarations) |
| The app's tests in both build variants, and those of `tools/audiotap` and `tools/mt-cli` | The thread and address sanitizers |
| A release build and DMG of both variants, and an `xcodebuild` build | The end-to-end tests with real models and live recording, on the project's own Mac |
| The PR title; merge commits and AI trailers are reported but do not block | The accuracy measurements of transcription and speaker separation |

So a green pull request does not mean that recording works. If you touched capture, detection or permissions, record a real call, and write in the PR what you tried and on which macOS version and audio devices.

The analyzer pass takes 30 minutes or more on the CI runner, so it runs only after the merge. `./scripts/lint.sh --analyze` runs it the same way, a clean build included (about 13 minutes on an M3 Max); running it before you open a pull request spares a follow-up fix.

## Reporting issues

Use [GitHub Issues](https://github.com/pasrom/meeting-transcriber/issues) to report bugs or request features.

## Code style

- All code and UI text in English
- Keep it simple: avoid over-engineering and premature abstractions
- See [`CLAUDE.md`](CLAUDE.md) and its router for architecture conventions

## License

By contributing, you agree that your contributions will be licensed under the [MIT License](LICENSE).
