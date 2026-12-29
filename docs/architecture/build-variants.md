# Build variants

What differs between the Homebrew and the App Store build, and how to build and test both.

Both come from the same sources, split by the compile-time flag `APPSTORE` (`-Xswiftc -DAPPSTORE`). The App Store build runs in the sandbox.

| | Homebrew | App Store |
|---|---|---|
| **Claude CLI** | Yes (`Process` subprocess) | No (the sandbox forbids `Process`) |
| **OpenAI-compatible API** | Yes | Yes (the only LLM option) |
| **Debug RPC server and `/v1` API** | Yes (off by default; Settings toggle or environment variable) | No (`#if !APPSTORE`) |
| **Hooks** | Yes, started without the app's permissions through the private `responsibility_spawnattrs_setdisclaim` (`dlsym`) | No (`#if !APPSTORE`): the sandbox can start a script of the user, but gives no way to stop it or to set its environment and folder |
| **Ready-made hooks** | In `Contents/Resources/hooks/`, started by the app like the user's own. No window offers them yet | No (`#if !APPSTORE`), and none in the bundle, checked by `appstore-bundle-check.sh hooks` |
| **Update check** | Yes (`UpdateChecker` asks GitHub for releases) | No: `AppState.updateChecker` is nil and the settings are compiled out. GitHub has the Homebrew variant only |
| **Safari call audio** | Yes (`ProcessResponsibility` via `dlsym`) | No (private symbol unavailable; bundle-derived PIDs only) |
| **Safari meeting detection** | Yes (WebKit GPU process attributed to Safari via `ProcessResponsibility`) | No (Safari patterns compiled out of `MicInputDetector.patterns(watching:)`; same private symbol) |
| **Sound of the test recording** | Yes (`/usr/bin/afplay` as a `Process`) | Not tried: `afplay` would run in the app's sandbox. If it does not, the test says that the app side was not tested, and tests the microphone alone |
| **Accessibility (Teams names)** | Optional, prompted at watch start, or when Teams is turned on while watching runs | Not applicable: never prompted or reported, no Settings row, no roster read (`PermissionHealthCheck.accessibilityApplies`) |
| **Chromium helper selection** | Yes (`ChromiumHelperFilter` reads argv via `KERN_PROCARGS2`) | Not measured: if the sandbox refuses the sysctl for other processes, every argv reads empty and the tap keeps all helpers (the issue #791 stall); the refusal is logged with its errno |
| **Entitlements** | `Homebrew.entitlements`: microphone only | `AppStore.entitlements`: sandbox, microphone, network client, user-selected files, Downloads, app-scoped bookmarks |
| **Build** | `./scripts/build_release.sh --no-notarize` | `./scripts/build_release.sh --appstore --no-notarize` |
| **Tests** | All | All but the CLI and RPC tests, which are `#if !APPSTORE` |

**Where the flag goes:**
- Code for one variant sits in files that are wrapped whole: `ClaudeCLIProtocolGenerator*.swift` and the `Automation` layer are `#if !APPSTORE`. Prefer that, or a value with a production default that tests can pass both ways (`PermissionHealthCheck.accessibilityApplies`), over new `#if` blocks inside shared code.
- The `ProtocolProvider` enum is `CaseIterable`: the `.claudeCLI` case is excluded at compile time and the picker adapts by itself.
- `ProtocolError` has `#if !APPSTORE` around its CLI cases, because enum cases cannot be added in an extension.
- `FFmpegHelper` also uses `Process()` but falls back to `nil`, so it needs no `#if`.

**Checking a change to either branch of the flag:** CI builds and tests both variants, and code or a test that names a type or an enum case compiled out by the flag fails only in the App Store leg. From `app/MeetingTranscriber`, with a build folder of its own so that the two variants do not rebuild each other:

```bash
CFFIXED_USER_HOME="$HOME/Library/Caches/MeetingTranscriber-tests" \
  swift test -Xswiftc -DAPPSTORE --scratch-path .build-appstore --filter <TestClass>
```

`./scripts/pre-push.sh --with-appstore` makes a release build of both without the tests. The rules for entitlements and dependency versions are in `CONTRIBUTING.md`, Build variants.
