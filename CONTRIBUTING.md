# Contributing

## Prerequisites

- macOS 14.2+ to run the app (the audio tap needs it)
- Xcode 26+ to build it. Every package manifest declares `swift-tools-version: 6.2`, which arrived with Swift 6.2 in Xcode 26; an older Xcode fails on the manifest before it compiles anything.
- [Claude Code CLI](https://docs.anthropic.com/en/docs/claude-code) (for protocol generation)

If you run `./scripts/lint.sh`, you also need SwiftLint and SwiftFormat 0.62.0 or
newer; the format config disables rules older versions do not recognise and will
reject outright. CI pins exact versions, listed in `scripts/tool-versions.sh`, and
`lint.sh` warns when your local ones differ. SwiftLint's analyzer rules, which
plain `lint.sh` does not run, run in CI only after the merge, not on pull
requests, because the pass takes about 20 minutes on the CI runner.
`./scripts/lint.sh --analyze` runs them the same way, a clean build included
(about 13 minutes on an M3 Max); running it before you open a pull request
spares a follow-up fix after the merge.

## Setup

```bash
git clone https://github.com/pasrom/meeting-transcriber
cd meeting-transcriber
./scripts/run_app.sh
```

`run_app.sh` builds and opens a dev copy with its own bundle identifier, so macOS
asks for its permissions separately. It keeps its recordings, queue and speaker
profiles in the same folder as an installed release
(`~/Library/Application Support/MeetingTranscriber`), so quit the installed app
first. Without a code-signing certificate in your keychain it still runs, but macOS
forgets the permissions at the next rebuild.

To check that everything works, run the tests as [Running the tests](#running-the-tests)
describes. A plain `swift test` is not safe on a Mac that has the app installed.

## Development workflow

### Branching

Create a feature branch from `main`:

```bash
git checkout -b feat/my-feature main
```

**Always rebase, never merge:**

```bash
git fetch origin
git rebase origin/main
```

### Commit conventions

Follow [Conventional Commits](https://www.conventionalcommits.org/). See [`CLAUDE.md`](CLAUDE.md) for the types, scopes, and rules used in this project.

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
  git commit --fixup=<sha>   # find the sha with: git log --oneline origin/main..
  ```

  (Single-commit PR? `git commit --amend` plus a force-push is fine too.)

- **Once review has settled** (or when a maintainer asks), fold the fixups into
  their target commits and update the branch:

  ```bash
  git fetch origin
  git rebase --autosquash origin/main
  git push --force-with-lease
  ```

Not comfortable rewriting history? Leave **"Allow edits by maintainers"** checked
(it is on by default) and a maintainer will fold the commits before merging. If we
do, resync your local branch with `git fetch origin && git reset --hard
origin/<your-branch>` instead of pushing again.

### AI-assisted development

The project includes a [`CLAUDE.md`](CLAUDE.md) with project rules and a router to the architecture docs. If you use [Claude Code](https://docs.anthropic.com/en/docs/claude-code), we recommend the [`/git-workflow` skill](https://github.com/pasrom/dotclaude/blob/main/skills/git-workflow/SKILL.md) for commit creation — install it via the [dotclaude](https://github.com/pasrom/dotclaude) collection.

Recommended, not required: before opening a PR, have the change reviewed by a
session that did not write it. A fresh session does not share the assumptions
the writing session made. If you can, run this pass on a different model from
the one that wrote the change, or on a stronger one: a different model tends to
miss different things. Ask it to look for:

- correctness bugs in the diff;
- tests that still pass when the line that wires the change into the app is
  replaced by a constant (see [Tests](#tests));
- docs that no longer match the changed behaviour.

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
are packages of their own.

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
(`--filter`, above); run the full suite once, with the line restored. Name that line and the test in the PR template. A change with no
behaviour to test (docs, CI, a pure refactor or move) writes "n/a" there.

- A test that proves a setting is honoured uses a value other than the default:
  with the default it passes even when the setting is ignored.
- New UI controls: see `docs/architecture/gui-testing.md`.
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
- Never log transcript, protocol or speaker text with `privacy: .public`.

### Build variants

Only if you touch package dependencies, `app/MeetingTranscriber/Entitlements/`
or code under `#if APPSTORE` or `#if !APPSTORE`:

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
3. Ensure all tests pass
4. Write a clear PR description: what changed and why
5. Link related issues if applicable
6. Before merge, fold any review-fix commits into the commit they belong to (see [Commit conventions](#commit-conventions))

## Reporting issues

Use [GitHub Issues](https://github.com/pasrom/meeting-transcriber/issues) to report bugs or request features.

## Code style

- All code and UI text in English
- Keep it simple — avoid over-engineering and premature abstractions
- See [`CLAUDE.md`](CLAUDE.md) and its router for architecture conventions

## License

By contributing, you agree that your contributions will be licensed under the [MIT License](LICENSE).
