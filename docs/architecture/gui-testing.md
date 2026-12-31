# UI and GUI testing

View architecture, UI notes and how to test GUI behaviour at each layer.

**View architecture:**
- `SettingsView` receives its dependencies as stored properties (not `@State`): the engine instances, `updateChecker`, `recognitionStatsLog`, an `enrollmentDiarizerFactory`, the `namingDialogActive`/`pipelineBusy` state flags, and an `onSpeakerMutate` callback.

**UI:**
- `MenuBarIcon` renders animated waveform reflecting pipeline state (idle, recording, transcribing, diarizing, protocol).
- `AppPickerView` enables manual recording of any app via app picker.
- `UpdateChecker` checks GitHub releases for newer versions, shows badge on menu bar icon.
- **`SpeakerNamingView` keys the name fields and the expanded known-names rows by speaker label, never by row position (issue #700).** The name field is a plain SwiftUI `TextField`, which takes a fresh binding on every update. A binding captured by position goes stale when a surviving label moves to another sorted position: it writes the user's typing into another row and traps once `names` has fewer entries than that index (issue #702). **Which switch reproduces it was measured, and only one does:** switching between two still-pending jobs with the job picker (`NamingJobPicker`, a menu) keeps the fields, while *completing* the first job does not, because `speakerNamingPicker` is gated on `pendingSpeakerNamingJobs.count > 1` and dropping it changes the enclosing `VStack`'s structure, so SwiftUI rebuilds the form with fresh fields. A Re-run keeps the slot too. `SpeakerNamingFieldIdentityTests` hosts the view in a real `NSWindow` (ViewInspector cannot instantiate a reused field), locates each row by the seed value it shows, and proves the typed name reaches that row's binding by committing the edit (resigning first responder re-reads each field from its binding). `scripts/e2e-app.sh --naming-switch` drives the same switch in the shipped app. Both row-keyed values live in `SpeakerNamingRowState`, one `@Observable` object rather than two `@State` values, which is what lets `SpeakerNamingRowWritesTests` assert *which* row a chip tap or a "More…" press wrote to instead of only that the action ran.

**Adding a setting.** A setting can be stored and shown correctly and still never be read, with every test green, so follow the value all the way:
1. `AppSettings` (Core): the property, whose `didSet` writes the key, and its line in `init`. Read a flag with `defaults.bool(forKey:default:)`, never `object(forKey:) as? Bool` (issue #814: `UserDefaults+Bool.swift` says why).
2. The code that obeys it, and the line that passes the value there. Decide what a change means while a recording or a job is running, and what an existing user gets on upgrade, and say both in the PR.
3. An entry in the settings catalog (Core): a `SettingID` case, its line in `SettingID+Entries.swift` (`A11yID` constant, name, section, what must hold for the row to be shown and to be enabled) and its search words. The search of the window goes by this entry alone. The compiler asks for both. Then the control in `Sources/App/Settings/`, built from the entry: `SettingToggle(.x, isOn:)`, `SettingPicker`, `SettingButton`, or `Text(.x)` beside a field with `.settingRow(.x)` on the row. `SettingsCatalogTests` draws every pane in several situations, in both build variants, and is red when a control has no entry, or a row has no mark for the search to lead to, or an entry has no control, another section or another condition than its row. A new condition (`SettingRequirement`) needs a situation that meets it and one where only it fails (`SettingsCatalogSituation`).
4. If a driver or the live tests should see it: `AppSettings+RPC.swift` and `RPCStateSnapshot.swift`, plus `docs/architecture/debug-rpc.md`.
   A setting few people need goes into a group (`fold:` in its entry, `SettingsFoldRows` around its row). A driver opens the group first (`A11yID.settingsFold`); a pane drawn by a test without a `SettingsNavigator` shows every group open.
5. Tests: the control writes the setting back (ViewInspector), the value survives a new `AppSettings` on the same defaults, and the behaviour follows a value **other than the default**. Then set the line from step 2 to a constant and see a test go red.
6. The Settings table in `docs/architecture-macos.md`, the area's doc, and `README.md` when users should know.

`WatchDiscordTests` covers one toggle this way from the control to the detector.

## GUI Testing

Rule: test each behavior at the cheapest layer that can falsify it.

1. **Pure logic first.** Extract decision logic into a value type
   (`BadgeKind.compute`, `LiveCaptionsGate`, `WatchLoopEndPolicy` pattern) and put
   the bulk of assertions there.
2. **ViewInspector** (`swift test`, every PR): exactly one wiring test per control —
   find by its `A11yID` constant (see Identifiers), drive
   (`.tap()`/`.select()`/`.increment()`),
   assert the `AppSettings` write-back. Don't enumerate logic states through the view;
   that's layer 1's job. (ViewInspector is reflection over undocumented SwiftUI
   internals — keep to the boring primitives; breakage is loud since it runs on
   every PR.)
   **A tap that writes state the view keeps is assertable only when that state
   is a reference type** (a tap that calls a callback is assertable either way,
   and most are). The tap runs the action regardless, but a `@State` mutation
   lands in the copy SwiftUI made for that body evaluation, so the next
   `inspect()` still reads the old value. Hosting does not change that: measured with
   `ViewHosting.host` and with a real `NSHostingView` in a real window, both of
   which host a copy, and ViewInspector's own way around it wants an `Inspection`
   hook inside the view's body, which is a test-only affordance in shipping code.
   Where a form's mutable state is worth asserting, hold it in one `@Observable`
   object (`SpeakerNamingRowState` is the worked example) and the object the test
   holds is the object the action writes to. Without that, a chip or toggle test
   can only say the action ran, never where the write landed.
3. **`/state` (live RPC):** first choice for live assertions, including window/scene
   behavior via `/state.windows` (`isVisible` after deactivate, `floating`,
   `canJoinAllSpaces` — how #509/#511 guard the naming-window pin).
4. **`/ui/tree` + `/ui/press` + `/ui/type`** (live, Settings window only): only for behavior that
   exists solely in the real AppKit/AX layer. A live test earns its keep only when
   ViewInspector cannot instantiate the failing layer (real NSWindow/NSPanel,
   focus/activation, scene routing, the NSHostingView boundary, actual AX exposure).
5. **Snapshots** (`MenuBarIconSnapshotTests`, the menu bar icons only): pixel truth, compared
   in CI too. An image can be compared on another machine only if nothing in it comes from
   the process or the display, so draw it with `NSImage.rendered(in:)`, which fixes the
   appearance, scale and colour space. After an intended change, delete the reference, run the
   test once to record it, and look at the new image. When CI is red, the image it drew is in
   the `test-shard-logs-*` artifact under `snapshots/`.

**Identifiers:** add `.accessibilityIdentifier` on demand via the shared `A11yID`
namespace (`Sources/Core/A11yID.swift`) — the view modifier, the ViewInspector `find`, and
the `/ui/press` allowlist all reference the constant so the compiler catches drift.
Interaction tests locate by the `A11yID` constant, `Picker` and `Stepper`
included. Both are findable by an identifier attached to the control itself, in
two steps, because the lookup returns the modified view rather than the typed
control and the second `find` is what makes `select`/`increment` reachable:

```swift
let picker = try view.inspect()
    .find(viewWithAccessibilityIdentifier: A11yID.liveCaptionsSizePicker)
    .find(ViewType.Picker.self)
try picker.select(value: LiveCaptionsSize.small)
```

Measured under the pinned ViewInspector 0.10.5, and pinned by
`ViewInspectorIdentifierTests`: a `Picker` and a `Stepper` each carrying an
identifier are found and driven, and an unknown identifier throws, so the lookup
is not matching whatever it is handed. The label and document-order locators still in `SettingsInteractionTests` work, and they are not the shape to copy. `find(text:)` for a bare
label only when the label itself is the behavior under test. An identifier makes a control
tree-visible;
press-drivable *additionally* requires a `/ui/press` allowlist entry — never allowlist
a control whose action opens a menu/popover/sheet/panel (a nested runloop wedges the
app, see `DebugRPCServer+UIPress.swift`). Never widen the window allowlist to PII
windows or expose control values (`DebugRPCServer+UITree.swift`). The launch-at-login
toggle stays off the allowlist too, for a different reason: a live press (or any test
that reaches `SMAppService`) registers a real login item for whatever binary hosts it,
so its tests go through the `LoginItemRegistering` fake.

**Names for VoiceOver:** a text field outside a `Form` needs an `.accessibilityLabel`, and
so does every `TextEditor`. Read in-process from the hosted views on macOS 27.3: in a
grouped `Form` the title of a `TextField` or `SecureField` names it, also inside a stack
and with a prompt of its own, but not with `""` as the title. Outside a `Form` the title
is only the placeholder, or nothing at all when there is a `prompt`, and the field has no
name, with or without `labelsHidden`. A `TextEditor` has no title. Where a view repeats, as
the rows of the naming window do, the label says which one it is.
`testEveryFieldAndStepperHasALabelForVoiceOver` checks the Settings panes; a field in a
window or sheet of its own needs a test there. The test of the panes accepts a title as a
name, so it does not notice a pane that is no `Form`. Still open: the "Name" fields of three
alerts (rename a speaker, add or rename a connection) have no `.accessibilityLabel`, and
whether they have a name in the tree has not been measured.

**Live assertions:** assert the `/state` effect, never the returned `dispatched` flag or
tree structure (depth/frames/child counts). Assert the env-stable, load-bearing pin
subset (`isVisible`, `floating`, `canJoinAllSpaces`) — `fullScreenAuxiliary` proved
env-unstable on the CI mini (#511). `e2e-ui-smoke` is a harness-liveness canary only —
feature-level live assertions go in `test_rpc.sh` or the `e2e-app` lanes.

**GUI bug found:** failing test first, at the lowest layer that reproduces it. If only
the live scene reproduces, drive the real scene window (a minimal probe window does not
reproduce, #504). Acceptance: the test goes red without the fix, checked as `CONTRIBUTING.md`, Tests,
describes.

**Don't:** chase snapshot coverage; use `/ui/press` to arrange state (it's for testing
the pressed control); test SwiftUI framework behavior (e.g. that `.keyboardShortcut`
fires); build an `NSOpenPanel` or `NSSavePanel` in a test: when `CFFIXED_USER_HOME` holds a
`//` (`$TMPDIR/home` does, as `$TMPDIR` ends in `/`), the panel service it starts grows
past 1.5 GB within seconds in `_CFURLIsProtectedDirectory` (issue #1024, macOS 27.3; measured
for `NSOpenPanel`, inferred for `NSSavePanel` from `-[NSRemoteSavePanel _initContentView]` in the
sampled stack). Set a panel's options through a protocol the test fakes, as
`VoiceEnrollmentView.makeFilePanel` does. **Manual-QA-only, accepted:** TCC prompts, drag/focus order, visual appearance beyond the
menu bar icon snapshots. Menu-bar menus, alerts, sheets and the open panel are out of xctest's reach but
drivable from outside the process (Out-of-process GUI driver, below).

**A self-pid accessibility tree is not a unit-test locator: it is empty behind
the lock screen.** Measured on macOS 26: with the screen locked, HIServices
answers every window query on the app's own `AXUIElement` with the application
element itself and serves no SwiftUI element, so a SwiftUI
`.accessibilityIdentifier` is unreachable there even though it is present when
unlocked; `NSApplication.finishLaunching()` does not change this, and neither the
backing `NSTextField` nor its cell ever carries the identifier. A unit test that
finds controls through the AX tree is green at an unlocked desk and red on an
unattended or locked runner. Locate hosted controls by their `NSView` state
instead (`SpeakerNamingFieldIdentityTests` finds a name field by the seed value
it shows). The AX identifier stays the contract for the out-of-process drivers
(`/ui/*`, `scripts/drive-naming-field.swift`), which run against a live, unlocked
app rather than xctest.

**Escape resists injection, and the reason shapes how Escape must be bound.** A
hand-built `NSEvent` with keycode 53 does not reach SwiftUI's `onExitCommand`:
tried via `NSWindow.sendEvent` in xctest, and in the live app via both
`NSWindow.sendEvent` and `NSApplication.sendEvent` with the window made key and
the app activated — all report a clean dispatch and change nothing. The
mechanism: keycode 53 becomes `cancelOperation:` only inside
`interpretKeyEvents:`, which only text-input responders call, so with no field
focused AppKit's fallback emits `cancel:` instead, which `onExitCommand` ignores.
Text injection works precisely because insertion *is* interpreted down there.
Consequence for product code, not just tests: `onExitCommand` alone gives you a
focus-dependent Escape, so a dialog that must always dismiss on Escape also needs
a `.keyboardShortcut(.cancelAction)` carrier, which rides the focus-independent
key-equivalent pass (`SpeakerNamingView.escapeDismissShortcut`). A physical Escape is
drivable only from outside the process, via a WindowServer keystroke: that is what
`scripts/e2e-app.sh --naming-escape` does, and it is why that lane (alone) needs an
Accessibility grant on the runner ("Device Control and Data Access" on macOS 27;
see the e2e-architecture skill, runner setup step 6). Below that layer, ViewInspector pins the handler
wiring and `/state` pins the resulting window/job state.

**Typing** is automatable via `POST /ui/type` (allowlisted plain text fields only —
never a `SecureField`). It posts real key events, because an AX set-value does *not*
fire the SwiftUI binding; that asymmetry is why there is no `/ui/setValue`. Pass
`clear: true` to replace rather than append, or the assertion depends on the field's
prior contents. Plain text only: characters a key event turns into a command are
refused (the list is in `docs/architecture/debug-rpc.md`). The Settings window opens
on the pane it was left on (`AppSettings.settingsPane`), so reaching a control needs
a switch to its tab first, and only `POST /ui/press` with
`"via": "click"` performs one — the AX press reports success on a sidebar row
without selecting it.

## Out-of-process GUI driver and the VM lane

**What the in-process `/ui/*` routes cannot reach, `scripts/gui-drive.swift` drives from outside.** It is a separate process speaking the Accessibility API to the running dev app: any window, the menu bar extra's menu, SwiftUI alerts, confirmation dialogs, sheets and the `NSOpenPanel`. The `/ui/*` routes stay limited to the Settings window and their allowlist on purpose (a press there runs on the app's main actor, so a modal it opens would wedge the server); out of process, a modal only blocks the driver's own AX call, bounded by a messaging timeout. It needs only the Accessibility grant for the responsible process, no Automation or Screen Recording; exit code 3 means that grant is missing. Its commands are listed in the script header. **An identifier must not go on a `Section`.** SwiftUI reports it on every control inside, in place of the control's own (measured on macOS 27.2: `unloadModelsWhenIdleToggle` read as `transcriptionSection`), so a section has none and tests find it by its `SettingsSection`. A `Toggle` or `Picker` in a `Form` row is an AXCheckBox or AXPopUpButton with no title of its own. The controls of every setting therefore have an identifier (help badges have none), and the scenarios find tabs (`select-row --id settings-tab-meetingNotes`) and controls by it, never by title or position; `scripts/tests/test_gui_scenario_identifiers.sh` checks that the identifiers they name exist. Give `--role` with `--id` where a label may report the same identifier. For a control elsewhere without one, `--after LABEL --role ROLE` finds the first control of that role after the static text of its label, in document order. A picker's menu opens as an AXMenu inside the window, so its item is pressed by title with `--role AXMenuItem`. The switches `HelpfulToggle` draws (the ones with a Help badge) carry the identifier on the switch alone, not on the row, where the badge would come first. Their Toggle is labels-hidden, which SwiftUI exposes without any accessibility action, so `HelpfulToggle` supplies a default one; without it an AXPress returns success and the value stays (measured on macOS 27.2, also for a bare labels-hidden Toggle with no badge).

**`scripts/e2e-gui-scenario.sh` is the unattended scenario on top of it**: it drives the app the way a person would (menu bar extra, Settings, a sheet, a confirmation dialog, the file picker, the Record App window) and asserts every effect through `/state`, never through a press's return value. It never sleeps a fixed time to let the app catch up: each step polls, with a timeout, for the state it causes, either on `/state` (`await_state`, `await_pred` with a jq predicate) or in the AX tree (`gui-drive.swift wait-window`, `wait-element`, `wait-value`), and a timeout names what it waited for and what it saw last (exit 6 from the driver). Where the notes provider is None, as on a new install, it chooses the Claude CLI before the template steps, which need a provider. It restores what it flips, records nothing and opens no microphone. Every step works with the app in the background except the file picker's Go to Folder, which needs the app frontmost: the open panel is drawn by a separate view-service process that key events posted to the app's pid do not reach.

**The VM lane runs that scenario, and the live-recording lane, in a throwaway macOS VM** (Tart) on the self-hosted Mac mini, so no TCC prompt, host audio device or screen state can disturb it: `.github/workflows/e2e-vm.yml`, label `run-e2e-vm` (when to pick it: the e2e-architecture skill). Per job: clone the golden image (APFS copy on write), boot it headless, install the build under test, allow its notifications, launch, drive, collect evidence, delete the clone (`scripts/vm/run-gui-e2e.sh`). Measured on macOS 27.2: GUI scenario 17 of 17 in about 70 to 80 s per job, of which the scenario itself takes about 35 s, about 28 s of that compiling `gui-drive.swift` in the fresh guest; live lane in about 223 s. That workflow runs only these two, and `firefox` has one of its own (`e2e-firefox.yml`, nightly and on `run-e2e`); the lanes below (`permissions`, `device-change`, `crash-recovery`, `settings-persist`, `import-formats`, `watch-switches`, `menu-icon`, `naming-return`, `ask-first`, `first-start`) have no workflow step and are run by hand with `scripts/vm/run-gui-e2e.sh --lane <name>`.

**Denied permissions are testable only in the VM, and `run-gui-e2e.sh --deny` makes them real.** It rewrites the clone's TCC rows for the app with `auth_value` 0 (`microphone`, `screen-capture`, `audio-capture`) or writes its notification switch off (`notifications`) after the app is installed and before it starts, so the app sees a genuine denial, never a grant. `--lane permissions` runs `scripts/e2e-permission-scenario.sh --expect-denied LIST`, which asserts what the code promises for each denied permission and the unaffected behaviour for the rest: the `/state` permission health and its notification ("Permission Problem", or "Optional Permission Off" when only Screen Recording is denied), the microphone's state on `/v1/record` and in Settings > General, the manual-recording gate (Record Microphone from the menu and `POST /v1/record`, refused with 412 for a denied microphone, started despite a denied Screen Recording); with `--meeting` a simulated meeting (detection, the placeholder title without Screen Recording, and with neither audio grant a tap that delivers only zeros, reported as `digitalSilence` once the microphone corroborates); with `--consent` the browser-meeting prompt, which parks and is answerable from the menu while denied notifications hide it, and the Settings warning about that. Each check cites the code it comes from. The same script against a clone with a different `--deny` list is the counter-test and fails. Not reachable there: the "Record App..." refusal for a denied Screen Recording, which only an app recorded without a microphone gets (the picker needs a running target app), and the consent prompt's five-minute expiry.

**Input device changes are testable only in the VM: `--lane device-change`** runs `scripts/e2e-device-change-scenario.sh`, which needs a second input and a default input it may switch. It creates a public aggregate device over BlackHole 2ch as that input (`scripts/audio-device.swift`; a public aggregate outlives the process that created it, measured on macOS 27.2, so the helper holds it until a signal and destroys it then), plays a tone into BlackHole, starts a microphone recording, switches the system default input to the aggregate and then destroys the aggregate while it is the active input. Each change is checked in the app's own log through `GET /log` (default-input change, restart adopted, gap bridged with silence), on `/state` (buffers with signal arrive again, no fault, no stall, no microphone give-up: `channelHealth.micGiveUpCount` 0 after each change and once more after the stop, which also covers the last stretch before it; `scripts/lib/mic-give-up.sh`, where a missing count fails) and in the finished track (`scripts/lib/track_gaps.py`: as long as the recording within a second, its only holes at the changes, each shorter than a restart attempt's deadline; a copy with a hole spliced in is the checker's own counter-test). The counter-test pins the microphone to one aggregate (`micDeviceUID`, written while the app is quit) and moves the default input from BlackHole to a second aggregate: the pinned engine is kept, not restarted. Measured on macOS 27.2 in the VM: each change leaves one bridged hole of 0.15 to 0.5 s; a change can restart the engine twice (two to four adoptions for the two changes in five runs) (the default-input listener, then an engine configuration change about 0.1 s after the adoption), and removing the aggregate once met a transient 44.1 kHz format mismatch that the restart retry absorbed. `--pinned-strict` adds a second change and the hole check on the pinned track, and fails there: the kept engine's track still loses 0.3 to 0.4 s at the first change although no restart is logged, and the second change restarts the engine. Not reachable with an aggregate: a pinned device that vanishes, since destroying the aggregate under a pinned engine raised no change at all and the engine went on delivering.

**A crash and its relaunch: `--lane crash-recovery`** runs `scripts/e2e-crash-recovery-scenario.sh`. A recording ended by the menu's Quit is the counter-test: finished and enqueued, no previous-exit notice at the relaunch, its job restored rather than recovered, then processed to its end, which writes the processed-recordings ledger an established install has. A recording ended by SIGKILL leaves the crash signature (track and in-progress marker, no mix) and the liveness marker; the relaunch posts "Meeting Transcriber was not running", a watch start while the tracks are younger than the 30 s age guard leaves the recording alone, and one after it queues it under the title it was recorded with, "Microphone Recording", taken from the in-progress marker, which the menu lists and the pipeline finishes. Two staged recordings seeded before that relaunch check what a recording sidecar carries into recovery: its offset and title are taken when its `files.mix` names the mix, and zero and "Recovered Recording (<stem>)" when it names another; their queueing is also the barrier that shows the young pass ran. `--first-recording` crashes the first recording of a clone where no job has finished yet, so no processed-recordings ledger exists, and expects the recording recovered and queued all the same: the staging recovery creates the ledger before it rebuilds the mix, so the one-time migration never lists the rebuilt mix as processed (pipeline.md, the processed-recordings ledger). Measured: the killed track held all but about 0.1 s of the recording up to the kill.

**Settings survive a restart: `--lane settings-persist`** runs `scripts/e2e-settings-persist-scenario.sh`. It changes one to three controls per Settings tab, of each kind the window has (the Microsoft Teams picker, the Microphone picker set to BlackHole 2ch, the red menu bar icon switch, the WhisperKit Spoken language picker, the Your name field, the Keep unnamed meetings picker, the Notes language picker, Include full transcript, the Name files with AI meeting title switch, Verbose diagnostic logging), each away from the value it showed and checked on the control and on `/state` (the picker for unnamed meetings has no `/state` field and is checked on the control only); quits from the menu, relaunches, and reads every one back on both again. The counter-test is a setting left alone (Save raw transcript separately): after the restart it still reads the value it had before the changes. Measured on macOS 27.2: 54 checks in about 39 s of scenario time, the relaunch included.

**Imports per format through the open panel: `--lane import-formats`** runs `scripts/e2e-import-formats-scenario.sh`. It makes its fixtures in the guest from an 8 s cut of the test fixture with what a stock macOS has: `afconvert` for WAV at 16 kHz mono, 44.1 kHz stereo 16-bit and 48 kHz stereo float, AIFF, AAC in M4A and ALAC in CAF, and `scripts/make-video-fixture.swift` (AVFoundation only) for an H.264 and AAC movie as `.mov` and `.mp4`. Each is imported through "Process Audio/Video Files..." and the open panel and driven to its end on `GET /v1/jobs/<id>`: done, a transcript holding at least 70 % of the words the uncompressed WAV gave (which itself must give at least 10), and no decoder fallback in `GET /log` (the tier lines of `AudioMixer.loadAudioAsFloat32`, see [pipeline.md](pipeline.md), audio loading). The counter-test is noise under an `.m4a` name: it walks all three tiers, both fallback lines logged, and ends in `error` instead of hanging. Not covered: MP3, MKV and WebM, since the guest has no encoder for MP3 and no ffmpeg, which also means the ffmpeg tier is only seen failing. Measured on macOS 27.2: every format read by `AVAudioFile`, the movies included, each transcript 16 words like the WAV's; 47 checks in about 160 s of scenario time. Without ffmpeg the corrupt file ends as `AudioMixerError.undecodable` ("Could not decode the audio file: ..." with an ffmpeg hint, see [pipeline.md](pipeline.md), audio loading); the lane checks only that the error is not empty, the wording is pinned by `FFmpegHelperTests`.

**Every watch choice on `/state`: `--lane watch-switches`** runs `scripts/e2e-watch-switches-scenario.sh`. It makes each of the three choices (Off, Ask first, Record automatically) for every app in Settings > Meetings > Apps to Watch, flips the browser switch, and puts each back, asserting that the app's field in `/state.settings.detection` (listed in [debug-rpc.md](debug-rpc.md), `GET /state`) and `askBeforeRecordingApps` follow and that no other field moves. Then it adds Calculator with "Add App…" through the open panel, sets it to ask and to Off, and removes it again, asserting `watchCustomApps`, `watchCustomAppsOff` and its entry.

**The first launch and the welcome window: `--lane first-start`** runs `scripts/e2e-first-start-scenario.sh`. It moves the data folder, the logs and the preferences of the VM's account aside, so that the next launch is a first one, and asserts the window, the Mac's language in both settings, no notes provider, that a quit with the window open brings it back, that the red button (`gui-drive.swift close`) does not, and that Settings opens it again. Existing preferences without a language must show no window and keep German and the default provider; a data folder without preferences must be treated as a first launch. The window's test recording then has to name both tracks as working and leave no job, no recording and no sound file, and a recording started during the test has to get its microphone. The window has to show its last row without scrolling, or fill the height of the screen (the guest's has 1024 x 768 points), with its buttons in sight either way, and the last verdict has to be in sight after the test. The counter-test is the same lane with `--deny audio-capture,screen-capture -- --expect-app Silent`: the app side has to be reported as silent, with the button to its permission in sight; both are denied because either grant lets a tap hear. Not covered: the prompts of macOS (the VM's grants are written) and its Quit & Reopen. The last step presses Start Watching during a test and expects the window to close and watching to be on. Measured in the VM on macOS 27: the window fills the height it has there (678 points) and its page scrolls; every check passed, in 80 s of scenario time with the grants (Start Watching during a test included) and in 84 s with both denied. That was with an earlier step 6, which expected no window for data without preferences. With the step as it is now every check passed in three runs on macOS 27.2, with the grants, in 73 to 75 s of scenario time, on a build from just before the last edits to that change. An earlier build failed the denied run at one check, that the last verdict is in sight: the page had not scrolled to the end of the silent verdict, which is taller. So `wait-visible` does find a row that exists and is cut off.

**The menu bar icon with the menu open: `--lane menu-icon`** runs `scripts/e2e-menu-icon-scenario.sh`. During a microphone recording it takes 16 screenshots of the status item's own frame (`gui-drive.swift status-frame`) with the menu closed and 16 with it open, and expects at least three different pictures each time (`scripts/lib/count_distinct_images.py`, whose own test is `scripts/tests/test_count_distinct_images.sh`). It mutes the microphone with the menu open and expects no muted picture to look like an unmuted one (decided only when the unmuted round caught all six frames; otherwise the run ends as inconclusive with exit code 4, not as a pass), stops the recording with the menu open, and expects one single picture once the badge is static. The pauses between captures are uneven, since at an even pace a slow capture can keep landing on the same two frames; computed, not measured: three pictures are always caught while one capture takes up to 1.5 s. Each round prints its pace. Whether the menu is on screen comes from the window list (`gui-drive.swift wait-menu`), since its items are in the AX tree while it is closed too. The counter-test is a build from before the icon animated with the menu open, and only the "open" captures have one. Opening and closing the menu 30 times and the final "no crash" step (same process, no crash report) are a smoke check: the crash of issue #451 has never been reproduced on demand, so no build is known to fail them. Measured in the VM on macOS 27: six different pictures in each of the three rounds during the recording and one for the static badge, in about 183 s of scenario time, one capture every 0.5 s; a build of `main` from before the change shows one picture in both "open" rounds and fails them. The lane opens the menu with an AX press; a real click and the highlight under the pointer are not part of it.

**Return in the naming dialog: `--lane naming-return`** runs `scripts/e2e-naming-return-scenario.sh`. It imports the two-speaker fixture, waits until its job waits for names, and drives the dialog with real key events and a real mouse click (`gui-drive.swift click`, which is refused when another app covers the point), because the rule ([pipeline.md](pipeline.md), speaker naming window) depends on what an accessibility press does not have: a mouse event, and a window that loses the focus. Without a click two Returns confirm nothing, bring up the hint and leave the field's text alone; after a click and a change to TextEdit, TextEdit gets its Return and the next one in the dialog confirms nothing; after a click Return confirms with the typed name, which the transcript then shows. "Confirms nothing" is read only after a digit typed behind the Return has arrived. The counter-tests are a build from before the rule, which must fail steps 1, 2 and 3, and one that ignores the loss of the focus, which must fail steps 2 and 3; `scripts/tests/test_naming_return_scenario.sh` runs the script against a stand-in with these defects and others. The lane leaves the job, its transcript, the learned voice and TextEdit with its note behind, and its keys go to whatever window has the focus, so it refuses to start outside a VM (`kern.hv_vmm_present`). Run in the VM on 2026-12-28: 25 of 25 checks, the scenario in 55 s (28 s of that compiling the driver, 23 s until the job waits for names), and both counter-tests failed in exactly those steps.

**A call in a real Firefox: `--lane firefox`** runs `scripts/e2e-firefox-scenario.sh`. Firefox is detected by the microphone it holds, so nothing may be faked there: the page (`scripts/fixtures/browser-call.html`, steered through `browser-call-server.py`) opens BlackHole 2ch, the guest's default input, with `getUserMedia` and plays a 440 Hz tone that arrives over a loopback WebRTC connection. Only the page's own permission comes from a preference, in a fresh profile; macOS's microphone grant for Firefox is written into the clone (`guest-install-firefox.sh`). Firefox is the Mozilla release pinned by version and checksum in `scripts/vm/firefox-release.sh`; `scripts/vm/fetch-firefox.sh` puts it on the host, keeps the verified copy and prints the path for `--firefox-dmg`, which refuses any other file. It is never part of the golden image. The scenario asserts: no question with Firefox open or only playing; in a call the question parks and nothing is recorded; after a yes the tap names Firefox's main process, which alone holds the input, and the app track carries the tone; muted with `track.enabled = false` it keeps recording and no wait for the end begins; left with the tab open it ends after the minute a browser meeting is waited for and not before; with "Detect meetings in browsers" off there is no question; "Don't Record" means no recording and no second question, also for a call joined anew. The counter-test for the silences is in the run: switching the browser setting on during the same call brings the question. A page that releases the microphone while muted is reported, not judged. Each phase prints the processes that run audio (`scripts/audio-processes.swift`) and Firefox's power assertions. What it measured is in [detection.md](detection.md), Firefox browser meetings.

**What each watch choice does with a call: `--lane ask-first`** runs `scripts/e2e-ask-first-scenario.sh`. The call is `scripts/simulate-teams-call.swift`, compiled in the guest and run under the process name `MSTeams`: it holds the power assertion a Teams call holds and plays the test fixture, and each start is a new call with an assertion ID of its own. It is not signed by Microsoft, so the app does not know it as Teams and asks about it under every choice but Off; that the real Teams is recorded without a question is covered by unit tests only (`UnknownProcessConsentTests`). "Ask first" is chosen in the list and must survive a quit and a new start. Then a call answered with no: nothing recorded while the question is open nor after it, and no second question about that call. The next call asks again, and a yes makes exactly one recording. "Record automatically" asks as well, since the process is not known, and makes one recording after a yes, "Off" leaves the call alone, and the same call is then asked about once the choice is back on "Ask first", which shows that it was there to be found. Nobody answers that one: the question closes after five minutes, comes back a minute later and is withdrawn when the call ends, with nothing recorded. Recordings are counted on disk, as files in the staging folder and as sidecars in the output folder, whose mix and app track must hold the audio of the call, with record-only mode on so that no speech model is needed. A failed check saves `/state`, the app's log and a listing of both folders, which come out of the VM as `evidence/`. The questions are answered over the debug RPC, so a click on the notification or in the menu is not covered. A build without the choice fails at the first check and says so.

**One-time host setup, by hand, as the runner user**, which owns the Mini's auto-login GUI session that Virtualization.framework needs to boot a macOS guest: build the golden image with `scripts/vm/golden-build.sh`, and rebuild it when the base image, BlackHole or the grant list changes. Why that user, where the VMs live and the one-VM limit: `scripts/vm/lib.sh`. Booting VMs does not change that user's keychains (measured before and during a boot).

**Facts that cost a measurement each live in the script that depends on them:**
- the per-user TCC database location on macOS 27 and the identifier-only grants: `scripts/vm/guest-seed-tcc.sh`, `golden-build.sh --designated`;
- notification permission per app, written on every run rather than in the image: `scripts/vm/guest-seed-notifications.sh`;
- speech models baked into the image, since a per-run download failed the lane: `golden-build.sh --models`.
