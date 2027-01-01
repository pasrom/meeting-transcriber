---
name: distribution
description: How the app ships — self-contained .app via Homebrew Cask (stable vs @beta), the v* tag release workflow (release.yml), and the stable-tag ruleset gate. Read before cutting a release, pushing a v* tag, editing Casks/*.rb or release.yml, or configuring the tag ruleset.
---

# Distribution

The app can be distributed as a self-contained `.app` via Homebrew Cask:

```bash
# Build DMG locally
./scripts/build_release.sh

# Install stable via Homebrew (official homebrew/cask repository)
brew install --cask meetingtranscriber

# Install pre-release (RC) via Homebrew (our own tap)
brew install --cask pasrom/meeting-transcriber/meeting-transcriber@beta
```

> Note: All casks install the same app, so only one can be installed at a time. Uninstall one before installing another.

**Two stable casks:** `meetingtranscriber` lives in `homebrew/cask`. Homebrew raises its version
after a release, and our workflow does not touch it. `meeting-transcriber` in our own tap stays for
those who installed it before, and the release workflow keeps updating it. A change to `uninstall`,
`zap` or the requirements has to go into all of them, the official one through a pull request to
`Homebrew/homebrew-cask`.

**Minimum macOS:** the app needs 14.2 (`LSMinimumSystemVersion`), but `depends_on macos:`
in a cask only names a major version (`:sonoma`), so Homebrew still installs it on 14.0 and
14.1, where macOS refuses to open it. The release notes template in `release.yml` states the
minimum. The app cannot warn, because a version that would show the warning does not start
there.

**Release workflow:** Push a `v*` tag to trigger `.github/workflows/release.yml` which
builds the DMG on a macOS runner and creates a GitHub Release. Pre-release tags
(containing `-`) update `meeting-transcriber@beta`. Stable tags update
`meeting-transcriber` and *also* carry `@beta` forward when the stable version is newer
than what that cask holds.

That second half exists because the beta channel would otherwise freeze at the last RC:
a cycle that ships without one leaves beta users on older software than stable users,
with `brew upgrade` reporting them up to date and the beta cask's `conflicts_with`
standing in the way of the obvious escape. The guard is a SemVer comparison, not `sort -V` — mid-cycle the beta channel
legitimately runs ahead (0.8.0-rc1 must survive a 0.7.1 hotfix), and `sort -V` alone
orders `0.8.0-rc1` *after* `0.8.0`, which would strand users at exactly the RC-to-stable
step the rule is for.

**The finished DMG is checked before anything is published:** `scripts/shipped-app-check.sh`
mounts it, checks the architecture, the minimum macOS and the version, starts the app and expects
it to be alive after 20 s with its start recorded; on a tag also that Gatekeeper calls the app and
the DMG notarized Developer ID software. A failure stops the job before the GitHub Release and the cask. It
runs on every pull request and push that builds the Homebrew DMG, where Gatekeeper's answer is
only printed.
It records nothing and runs on the runner's macOS only.

The build takes its version from the tag, so `VERSION` on main is not touched by a release
and is bumped by hand once the release is confirmed shipped (`chore: bump VERSION to X.Y.Z`,
the one commit allowed straight onto main). After a stable tag, the `version-bump-reminder`
job checks that the release carries its DMG and the stable cask reads the new version, and
then opens a "Bump VERSION to X.Y.Z" issue when `VERSION` on main is older.

**Stable tag gate:** A GitHub Tag Ruleset (`Stable tag protection`) rejects any
`git push` of a tag matching `v*` *without* a `-` suffix unless the tagged SHA
has green status checks for every context listed in
`.github/tag-ruleset.json` (`required_status_checks`). Apply or update the
ruleset via `./scripts/configure-tag-ruleset.sh` (idempotent, needs repo-admin
`gh` auth). Editing the file changes nothing on GitHub until that script runs.
The sanitizer contexts are `test (tsan)`, `test (asan)` and `sanitizer-gate`:
a skipped job reports success, so the two legs alone would pass a commit whose
`changes` job failed and skipped them, and the gate is what fails in that case
(see the `sanitizer-gate` job in `quality-and-safety.yml`). RC tags (`v*-rc*`)
stay unrestricted. `e2e.yml` and `e2e-app.yml`
both fire on every main push (no paths-filter) so every SHA a stable tag might
point at already has the required check-runs — no manual `gh workflow run`
ceremony before tagging.
