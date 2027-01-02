# Meeting Transcriber — macOS Architecture

## Overview

Native SwiftUI menu bar application that orchestrates meeting detection, recording, transcription, diarization, and protocol generation. Runs a background watch loop (`WatchLoop`) polling for active meetings and implementing a complete end-to-end pipeline.

**Key pattern:** Observable state models (`@Observable`) with PipelineQueue for decoupled post-processing.

---

## Pipeline

```
                ┌──────────────────────────────────────────────────┐
                │           MeetingTranscriberApp (@main)          │
                │   SwiftUI: MenuBarExtra + Settings + Naming      │
                └──────────────────────────┬───────────────────────┘
                                           │ owns
                ┌──────────────────────────▼───────────────────────┐
                │            AppState (@Observable @MainActor)     │
                │   concern controllers, settings, engines         │
                └────────┬─────────────────────────────────┬───────┘
                         │                                 │ optional
                         │                                 │ (#if !APPSTORE
                         │                                 │  + toggle/env)
                         │                                 ▼
                         │                  ┌──────────────────────────┐
                         │                  │  DebugRPCServer          │
                         │                  │  127.0.0.1:9876          │
                         │                  │  /state /healthz /metrics│
                         │                  │  /screenshot /log        │
                         │                  │  /action/openSettings    │
                         │                  │  /action/closeSettings   │
                         │                  │  /v1/* (automation API)  │
                         │                  │  Bearer-token + Origin   │
                         │                  │  reject. Driven by mt-cli│
                         │                  └──────────────────────────┘
                         │
                         ▼
                ┌─────────────────────────────────────────────────┐
                │           WatchLoop (@MainActor)                │
                │   idle → watching → recording → watching        │
                └────┬───────────────┬────────────────────┬───────┘
                     │ polls         │ starts/stops       │ enqueues
                     ▼               ▼                    ▼
        ┌─────────────────────┐  ┌────────────────┐  ┌────────────────────┐
        │ MeetingDetecting    │  │ DualSource-    │  │   PipelineQueue    │
        │  • MeetingDetector  │  │   Recorder     │  │   (@MainActor)     │
        │    (CGWindowList +  │  │                │  │                    │
        │     regex)          │  │  AudioTapLib   │  │  Sequential job    │
        │  • PowerAssertion-  │  │  (CATap +      │  │  processing →      │
        │    Detector (IOKit, │  │   AVAudioEng.) │  │  see breakdown     │
        │    sandbox-safe)    │  │  + AudioMixer  │  │  below             │
        │  • MicInputDetector │  │                │  │                    │
        │    (CoreAudio proc) │  │                │  │                    │
        └─────────────────────┘  └────────────────┘  └─────────┬──────────┘
                                                               │
        PipelineQueue per-job processing:                      │
        ┌──────────────────────────────────────────────────────▼─────────┐
        │ 1. Resample to 16 kHz mono (AudioMixer; AVAsset / ffmpeg fb)   │
        │ 2. (opt) FluidVAD silence-trim + timeline remap                │
        │ 3. Transcribe via active engine                                │
        │      └─ TranscribingEngine: WhisperKit | Parakeet | Cohere    │
        │         (dual-source: each track separately, then merge)       │
        │ 4. (opt) Diarize via FluidDiarizer                             │
        │      └─ Mode: .offline | .sortformer | .nemotron               │
        │      └─ Dual-source: app + mic diarized separately,            │
        │         IDs prefixed R_ (remote) / M_ (mic), then merged       │
        │ 5. SpeakerMatcher: cosine match against speakers.json          │
        │      (centroid + recent-FIFO, threshold 0.40, margin 0.10)     │
        │ 6. Speaker naming UI (suspended via CheckedContinuation)       │
        │ 7. Assign speakers to transcript by temporal overlap           │
        │ 8. Save transcript (.txt)                                      │
        │ 9. Protocol generation                                         │
        │      └─ ProtocolProvider: .claudeCLI | .openAICompatible | .none│
        │ 10. Save protocol (.md, transcript appended)                   │
        │ 11. Job done; export to Notion in the background (optional)    │
        └────────────────────────────────────────────────────────────────┘
```

State writes to `AppPaths.dataDir`; IPC + queue snapshots to `ipcDir`.

---

## Source Files

### Source layout

The app's sources are filed by layer in `app/MeetingTranscriber/Sources/<Layer>/`.
Every layer but `App` is a SwiftPM library target of its own. The other six depend
on `Core`, `SpeechProcessing` on `Audio` too, `Pipeline` on all five before it and
`Automation` on all six. `App` is the executable target, which depends on all
seven, and so does the one test target. The tables below are grouped by topic and
name each file without its layer folder;
`find app/MeetingTranscriber/Sources -name <file>` finds it.

| Layer | Holds | May use |
|-------|-------|---------|
| `Core` | `AppSettings` and the value types it stores, `AppPaths`, logging and diagnostics, notification plumbing (`AppNotifying`), concurrency helpers, the meeting app patterns | nothing |
| `Audio` | Capture (`DualSourceRecorder`), mixing, echo cancellation, channel health, recording files and sidecars | Core |
| `SpeechProcessing` | ASR engines, diarization and VAD, speaker matching, live caption sessions, the echo verdict | Core, Audio |
| `Detection` | Meeting detectors and the browser-meeting consent prompt | Core |
| `ProtocolGen` | Meeting-notes generation (Claude CLI, OpenAI-compatible), templates, Notion | Core |
| `Pipeline` | `PipelineQueue` and its stages, jobs and snapshots, speaker naming, the watch loop, permission health, recording retention | the five above |
| `Automation` | The debug RPC server, the `/v1` API and hooks, all `#if !APPSTORE` | all but App |
| `App` | `@main`, `AppState` and the controllers, every view including `Settings/`, the `/state` snapshot | everything |

`SpeechProcessing` is not called `Speech` because macOS ships a framework of that
name. A module of our own called `Speech` would shadow it: the app could never
import Apple's, and neither could a dependency built after ours (swift-custom-dump,
which swift-snapshot-testing brings along, has a target that does).

Packages are limited the same way: WhisperKit and FluidAudio in SpeechProcessing,
Pipeline and App, AudioTapLib in those and in Audio, CLocalVQE in Audio and App.
Detection may import AudioTapLib for Core Audio process objects; Core, ProtocolGen
and Automation import none.
`scripts/ci/layering-check` enforces both in the lint job. It matches names, not
symbols, so it cannot see a call to a member that an extension in a higher layer
adds, nor tell which of several overloads a call picks (it fails when any of them
is in a layer the file may not use). It reads file scope from indentation, so it
relies on the SwiftFormat layout the same job enforces, and reads each declaration
from its first line, so it misses one split across lines (keyword and name on
different lines, say); the script header lists its limits.

The compiler enforces the graph, member calls included: `Core` depends on no other
layer, `Audio` only on `Core` (and the AudioTapLib and CLocalVQE packages),
`SpeechProcessing` only on `Core` and `Audio` (and WhisperKit, FluidAudio and AudioTapLib),
`Detection` only on `Core` (and AudioTapLib), `ProtocolGen` only on `Core`,
`Pipeline` on those five (and WhisperKit, FluidAudio and AudioTapLib) and
`Automation` on those six. A name from any other app layer does
not resolve there, so such a call does not build.
`AppSettings` needs two answers from the engines (`SpeechSettingsSupport`); they
come in through its `init`. `layering-check` still runs over every layer. It is the
only guard for where a file is filed, and it also keeps the layers free of package
imports they may not use: SwiftPM does not reliably reject an import of a package
the target does not declare. The same goes for an import of another layer's module,
which the check rejects as well.

`Automation` is a target in the App Store build too, where every file in it is empty
(`#if !APPSTORE`) and so is the module: the flag comes in through `-Xswiftc`, which
the manifest cannot see. The app may import it there; there is nothing in it to use.

What another layer uses from one of the seven libraries is declared `package`,
never `public`: one package, no API promise. A new declaration in any of them that a file outside
its module names must be `package` (for a type, also the members and the
initializer that file uses; a memberwise or implicit initializer is internal, so
it needs an explicit `package init`). So must a `package` type's witness of a
protocol requirement, whether the protocol is a `package` one of the module or a
system one such as `LocalizedError`, and a type that a `package` member's
signature names. One that only tests use stays internal: the tests reach it
through `@testable import`. Every file outside the module that names one of its
declarations imports that module (`import Core`, `import Audio`,
`import SpeechProcessing`, `import Detection`, `import ProtocolGen`, `import Pipeline`,
`import Automation`), and every test file that does has the `@testable` form.

A new file goes in the lowest layer whose code it
needs. When that would be a layer it may not use, the type it needs usually
belongs lower, or the part that needs it belongs higher.

### App Entry & UI

| File | Role |
|------|------|
| `AppLauncher.swift` | The actual `@main` — a process entry point that makes the one pre-launch diversion decision (e.g. `--localvqe-selftest`) before `MeetingTranscriberApp`/`AppState` construct, since a conforming `App` type cannot intercept its own launch |
| `FirstLaunch.swift` | First step of a launch after `InstanceLock`, before the liveness marker: gives a new install the language of the Mac, no notes provider and the welcome window |
| `FirstStartView.swift` · `FirstStartFooter.swift` · `FirstStartWindow.swift` | The welcome window (language, meeting notes, test recording), its end with Start Watching or Not Now, and when it is open |
| `ContentHeightWindow.swift` | Makes a `.windowResizability(.contentSize)` window as tall as its content wants, up to the screen's visible frame, since a grouped `Form` takes any height and SwiftUI would otherwise open it at a fixed 450 points; keeps the title bar on screen when the window grows past the bottom |
| `RecordingTest.swift` · `RecordingTestSection.swift` · `TrackVerdict.swift` · `TestSoundPlayer.swift` | The test recording: a live-only capture of the microphone and of a sound played by `afplay`, with a verdict per track; see `docs/architecture/recording.md` |
| `AppState+RecordingTest.swift` | Builds the welcome window's test recording: its hooks (microphone access, playing a sound, whether a manual recording or captions are already open) and the report to `PermissionsController` that the app side was heard |
| `NotesProviderCheck.swift` | Whether the Claude CLI is on disk, for the welcome window |
| `MeetingTranscriberApp.swift` | UI shell — SwiftUI scenes, windows, NSOpenPanel, NSWorkspace. Observes `.showSettings` / `.closeSettings` / `.showSpeakerNaming` notifications for RPC- and pipeline-driven scene control; logs menu-triggered protocol-open and quit requests |
| `Notification.Name+AppWindows.swift` | The `.showSpeakerNaming`, `.showSettings` and `.closeSettings` names the pipeline and the debug RPC server post to open or close a window; in Core so both can name them |
| `AppState.swift` | `@Observable @MainActor` composition root — wires the concern controllers (`engines`, `watching`, `pipeline`, `permissions`, `channelHealth`, `liveTranscription`, `rpcController`) and exposes the derived UI state (badge, status label) rather than owning it |
| `AppAudioHeardStore.swift` | Remembers that a recording or the test recording heard an app while Screen Recording was off, the only proof of the Audio Recording permission |
| `AppNotifying.swift` | The notification seam (`notify`, the browser-meeting consent prompt, the offer to keep a recording going, notification visibility) that keeps AppKit out of the watch loop and pipeline; `NotificationManager` is the real one, `SilentNotifier` the no-op |
| `AppState+MicMute.swift` | Mic-mute state and actions, hoisted out of the menu-bar body to stay under its type-check budget |
| `AppState+LiveCaptions.swift` | Caption overlay visibility, what defers a caption re-warm or keeps the engine loaded, and the menu's live captions item with what pressing it does |
| `AppState+Termination.swift` | What a quit waits for (see `TerminationFlush`), reading `watching` and `pipeline` at quit time |
| `IdleSleepGuard.swift`, `AppState+IdleSleep.swift` | Keeps the Mac from idle sleep while a recording or a job is under way, and what counts as that |
| `InstanceLock.swift` | One running copy per data folder and bundle identifier: a `flock` a second copy finds held, so it says that the app is already running and ends, or waits for one that is quitting |
| `LivenessMarker.swift` | Process-lifetime marker (issue #703): written at launch, touched once a minute, removed by a clean AppKit quit; the next launch reads it as `PreviousExit` to tell a crash, kill or power loss from a quit, which the per-recording marker cannot do for an idle app |
| `PreviousExitNotice.swift` | Wording of the launch-time notification for a run that ended without a quit: the window in which nothing was watching for meetings |
| `MenuBarView.swift` | Menu bar dropdown (state, actions, meeting info) |
| `PendingConsentMenuItem.swift` | The words of the menu item that mirrors an open consent prompt, for a browser meeting and for a call |
| `MenuStageProgressUpdater.swift` | Updates the active job's elapsed-time progress and the speech model download's percentage on the existing native menu items in place, instead of rebuilding SwiftUI menu content |
| `AppState+SpeechModelMenu.swift` | Hands the selected engine to the menu's progress updater, and starts the menu's retry |
| `SpeechModelMenuSection.swift` | The menu's rows for a speech model that is downloading, loading or failed, with a retry |
| `AnimatedMenuBarIcon.swift` | The status item's icon view; the one view that re-evaluates per animation frame |
| `MenuBarIconAnimator.swift` | Advances the icon's animation frame from a sleeping main-actor task, also while a menu is open |
| `QueueHeader.swift` | Heading and icon above the menu's job list, chosen from what the jobs are doing (working, waiting on the user, all finished, or a failure among them) |
| `ProtocolOpener.swift` | Opens local protocols with the default handler and prefers an already-running Notion desktop app for Notion pages, falling back to the default handler |
| `MenuBarIcon.swift` | Renders the animated waveform icon + badge overlays (permission, record-only, channel-silent) |
| `AppPickerView.swift` | App picker sheet for manual recording of any running app |
| `AudioImportTypes.swift` | File types offered by the batch-import and voice-enrollment `NSOpenPanel`s — single source of truth so the ffmpeg-gated vs. natively-decoded format lists stay pinned and testable |
| `A11yID.swift` | Shared accessibility-identifier namespace — one constant per control, referenced by the view modifier, ViewInspector tests, and the `/ui/press` allowlist |
| `SettingID.swift`, `SettingID+Entries.swift`, `SettingID+SearchWords.swift` | The settings catalog (Core): one case per setting with its identifier, name, section, conditions and search words. The Settings rows and the texts that send a user to a setting read from it |
| `SettingsTab.swift`, `SettingsSection.swift`, `SettingRequirement.swift` | The catalog's vocabulary (Core): the tabs, the sections and which tab each is on, and what can hide or disable a row |
| `SettingsSearch.swift`, `SettingID+StandaloneName.swift`, `SettingRequirement+Remedy.swift` | Search over the catalog (Core): which settings a query finds, in which order, under which name, and which setting to lead to while a found one is not shown or disabled |
| `SettingsFold.swift`, `AppSettings+Folds.swift` | The groups of rare settings (Core), and what a closed one says was changed in it |
| `SettingsView.swift` | Settings window — `NavigationSplitView` shell (sidebar of tabs) hosting eleven topic-grouped sub-views in `Sources/App/Settings/` |
| `Settings/GeneralSettingsView.swift` | Startup (Launch at login, Start watching when the app opens = `AppSettings.autoWatch`) · Mode (Record-only) · Output Folder (`OutputFolderSection`) |
| `Settings/MeetingsSettingsView.swift` | Apps to Watch (Teams/Zoom/Webex/WeChat/Tencent Meeting/FaceTime and Phone/WhatsApp/Slack/Discord, added apps) · Browser Meetings · Detection (how often to check and how long to wait before ending, in a group) |
| `Settings/AudioSettingsView.swift` | Microphone (device, start muted, microphone mute shortcut, boost) · Echo · Silent Tracks |
| `Settings/LiveTranscriptFileSettings.swift` | Captions settings rows for the live transcript file: the toggle, its hover help and the folder button |
| `Settings/MicMuteHotkeyRow.swift` | Settings row that captures the shortcut toggling mic mute during a recording. The wait for it takes every key the app gets, so it ends with the row, when "No microphone" disables it and when the Settings window closes or another window takes the keyboard |
| `Settings/TranscriptionSettingsView.swift` | ASR engine picker · engine-specific options · model status · Vocabulary section |
| `Settings/TranscriptionSettingsView+Text.swift` | The pane's vocabulary help texts |
| `Settings/CohereSettingsRows.swift` | Cohere's variant picker with its measured hint, the Beta note, the 14-language picker and the warning for a stored language Cohere does not support |
| `Settings/CaptionsSettingsView.swift` | Captions tab: Live Captions (Show captions picker, warmup status) · Live Captions Source · Caption Overlay · Live transcript file; caption backend help and first-use model consent |
| `Settings/ModelStorageSection.swift` | Transcription settings' Model Storage section: unloading idle models, and moving WhisperKit model variants an earlier build left in `Documents` to the Trash |
| `Settings/VoiceActivityDetectionSection.swift` | VAD toggle and threshold, in Transcription |
| `Settings/LegacyWhisperModelsState.swift` | Lists the leftover WhisperKit variants in `Documents` and moves the ones the user picked to the Trash (backs the rows of `ModelStorageSection`) |
| `Settings/SpeakersSettingsView.swift` | Diarization with the group Diarization Tuning (Experimental) · Speaker Naming (open the naming window automatically, how long unnamed meetings wait) · Speaker Identity (your name) · Known Voices |
| `Settings/RecordingsSettingsView.swift` | Recording storage (FLAC toggle, Keep combined recording, Export Combined Recording) · recording retention · older recordings (Compress Existing Recordings) |
| `Settings/MeetingNotesSettingsView.swift` | AI Provider (provider, Claude CLI binary and key, connection picker, model) · Connection Settings · Meeting Notes (notes language, output toggles) · Meeting Notes Templates section |
| `Settings/IntegrationsSettingsView.swift` | Notion Database Export · Hooks (`HooksSettingsSection`, `#if !APPSTORE`) · Automation (Local Automation API, `#if !APPSTORE`) |
| `OutputSettingsLogic.swift` | Pure derivations for the Settings panes of what the app writes (home-relative display path, picker options, FLAC and retention labels); `OutputDirectoryResolver` uses the display path too |
| `Settings/ConnectionTestResult.swift` | A connection test's result line in Settings (OpenAI-compatible endpoint, Notion) |
| `Settings/ProtocolTemplatesSettingsView.swift` | Meeting Notes Templates section: default template picker, per template file the split button Edit (Open in the editor app, Open With, Show in Finder) and Delete (to the Trash, confirmed; the confirmation says that meetings waiting with the template fall back to the built-in one), New Template…, Open Templates Folder; its state and writes live in the `@Observable` `ProtocolTemplatesModel`, also for the New Template window |
| `Settings/NewProtocolTemplateSheet.swift` | The New Template window: Name field, a note on what Create does, Cancel and Create. Create only writes the file from the built-in template and closes the window; it opens nothing |
| `Settings/TemplateEditor.swift` | Which app a template opens in (the one chosen last under Open With, remembered by bundle identifier in `AppSettings.templateEditorBundleIdentifier`, else the default app for Markdown files), the Open With list, and the help text and Finder lines that name it |
| `Settings/TemplateOpener.swift` | The templates section's only way to the Mac: Markdown app lookups by content type, opening a file in an app, Finder and the app picker; tests inject a fake |
| `Settings/RecordingRetentionRows.swift` | "Delete old recordings" and its period, a field with a stepper that can be set while the switch is off. Shows the draft's note and question |
| `Settings/RecordingRetentionPeriodDraft.swift` | The period being typed or clicked, until Return, switching on, or leaving the field, its pane or its window. While deletion is on, a shorter period counts only on Return or by the stepper. Anything that is no period is put back with a note under the row, and keeps the switch off when that was clicked. A change that deletes recordings asks first and reaches the settings with the yes |
| `Settings/RecordingRetentionQuestionAlert.swift` | That question as a sheet, an `NSAlert` because both Return and Escape have to cancel |
| `Settings/OutputFolderChange.swift` | A choice of output folder on its way into the settings; asks the same way when it brings recordings back into the reach of "Delete old recordings" |
| `Settings/RecordingStorageLimitRows.swift` | The storage-limit toggle, stepper and status line (usage, what cannot be deleted yet, pending deletion) under recording retention |
| `Settings/CompressExistingRecordingsRows.swift` | "Compress Existing Recordings" under recording storage: the button, its confirmation, progress with Cancel and the last run's summary, over the compactor's explicit run (`CompressExistingRecordingsState`, one per `PipelineController`) |
| `Settings/RecordingsSettingsView+KeepCombinedRecording.swift` | The "Keep combined recording" row of Recording Storage: off, the mix is deleted after processing and Export Combined Recording can rebuild it |
| `Settings/RecordingsSettingsView+ExportCombinedRecording.swift` | "Export Combined Recording" under recording storage: the button, status and Cancel over `CombinedRecordingExport` (one per `PipelineController`), and the system open and save panels behind `CombinedRecordingExportPanels` |
| `CombinedRecordingExport.swift` | The two panels of "Export Combined Recording" behind a protocol, so a test never builds a real `NSOpenPanel`/`NSSavePanel` |
| `CombinedRecordingExportPlan.swift` | What "Export Combined Recording" makes of the files picked: rebuilds the `_mix` from the `_app`/`_mic` tracks and the sidecar's mic delay with `AudioMixer.mix`, or copies a mix that is still there; refuses a destination inside the recording's own folder or a recordings folder, where the file would look like the app's own and go untracked |
| `Settings/TranscriptDestinationNote.swift` | Line under the AI provider that says who gets the transcripts: the server the notes request really uses, or the service behind the Claude CLI |
| `Settings/OpenAIConnectionSection.swift` | Connection Settings section: selected connection's endpoint and API key, and the group Authentication and Sampling (key placement, sampling overrides) |
| `Settings/OpenAIConnectionControls.swift` | Saved OpenAI-compatible connection picker with Add/Delete/Rename buttons |
| `Settings/OpenAIConnectionPrompts.swift` | State of the Add and Rename (name prompt) and Delete confirmation dialogs |
| `Settings/OpenAIConnectionDrafts.swift` | What is being typed into the selected connection's endpoint, header name and model fields, kept out of `AppSettings` until a `DraftTextField` commits; a field never typed into has no edit, so committing cannot write an outdated value |
| `Settings/SystemSettingsPane.swift` | The panes of System Settings the app opens, for the permission rows, the welcome window and the Focus hint |
| `Settings/PermissionPageOpener.swift` | The way from a permission row to its page in System Settings: asks macOS first, and leaves the page closed while macOS shows its own dialog |
| `Settings/PermissionsSection.swift` | Permissions rows in General (Screen Recording, Microphone, Accessibility) over `PermissionsStatus` |
| `Settings/DiagnosticsSettingsView.swift` | Logging (verbose logging, export, logs folder) · Recognition Stats · Processing Stats · Tools (ffmpeg) |
| `Settings/DiagnosticExportStatus.swift` | What Settings → Diagnostics reports after Export Diagnostics, including the "found nothing recent" case |
| `Settings/AboutSettingsView.swift` | Version · bundle identifier · build date · project link · Updates |
| `Settings/SettingToggle.swift` | `SettingToggle`, `SettingPicker`, `SettingButton` and `Text(.x)`: Settings controls that take name and identifier from the catalog |
| `Settings/SettingsSidebar.swift` | The sidebar: the search field, and below it the panes or the settings found |
| `Settings/SettingsSearchField.swift`, `Settings/SettingsSearchState.swift` | The system's search field with the keys of a result list, and what is typed and highlighted in it |
| `Settings/FocusesPaneList.swift` | Gives the sidebar's list the keyboard when the window opens |
| `Settings/SettingsFoldRows.swift` | The one group of rare settings (`SettingsFold`): the row that opens it and says what was changed in it, and its rows while it is open |
| `Settings/SettingsNavigator.swift` | Which groups are open, for the session, and `reveal`, which leads to a setting: its pane, its group opened, its row in view and lit up. Also what the Notion settings tell the rest of the window while they are on screen; held by the app and put into the environment by `SettingsView` |
| `Settings/SettingRowMark.swift` | The mark behind every setting's row that lights up and scrolls to it when it is revealed; a row built by hand takes it with `.settingRow(.x)` |
| `Settings/PaneScrolling.swift` | Scrolls a pane to a row through AppKit, since `ScrollViewReader` leaves a grouped form where it is |
| `Settings/SettingsSectionHeader.swift` | A Settings section's title with its optional "?" badge, and the `Section(.x)` initializer every pane uses |
| `Settings/HelpBadge.swift` / `Settings/SettingsHelp.swift` | Reusable "?" help-popover badge + its shared copy, used across Settings sections |
| `Settings/View+RowDisabled.swift` | `rowDisabled(_:)`: disables a settings row and dims it with its label |
| `Settings/AppsToWatchSection.swift` | Apps to Watch in the Meetings pane: one row per app with its choice (Off, Ask first, Record automatically), and the warning when a question may not be seen |
| `Settings/ConsentWarningBox.swift` | The box saying that a recording prompt may not be seen, for browser meetings and for apps that ask first |
| `Settings/FocusHint.swift` | The caption saying that a Focus can hide the question before a recording, with the link to the Focus settings, and in which section of the Meetings pane it stands |
| `Settings/NeverRecordedAppsSection.swift` | Never Record These Apps in the Meetings pane: the apps answered with "Never for this app", with name and icon where installed, and Remove |
| `Settings/RecordOnlyHint.swift` | Row at the top of every pane that says what record-only mode leaves out there, with a button to General; it disables nothing |
| `Settings/DraftTextField.swift` | Text field that commits its value on Return or focus loss (`leave`, when the two differ) rather than every keystroke, for settings an observer syncs immediately (custom WhisperKit model fields, API keys) |
| `Settings/APIKeyDraft.swift` | What an API key field shows and what is typed into it, while the saved key is read in the background; nothing typed reaches the Keychain before a commit |
| `Settings/APIKeyRow.swift` | The row of a meeting-notes API key, and the line below a key field that says when the saved key could not be read or saved |
| `Settings/ProtocolAPIKeyDrafts.swift` | The drafts of the meeting-notes API key fields, and their commit when the Settings window closes or the app quits |
| `Settings/WhisperKitCustomModelDrafts.swift` | Draft state for the custom WhisperKit model fields, kept out of `AppSettings` until a `DraftTextField` commits |
| `Settings/Notification+SettingsWindow.swift` | The Settings window's scene id, and a `Notification` helper telling draft owners when that window has closed |
| `SpeakerNamingView.swift` | Speaker naming dialog after diarization |
| `SpeakerSamplePlayer.swift` | The voice samples of that dialog: one at a time, and only the one asked for last |
| `SpeakerNamingView+Snippet.swift` | Cuts a speaker's audio snippet and builds its WAV data for a naming row, split out of `SpeakerNamingView` |
| `SpeakerNamingRowState.swift` | Per-presentation state of the naming dialog (the rows, keyed by speaker label, and the re-run's speaker range), held as a reference type so a write is observable from outside the view |
| `NamingJobPicker.swift` | Menu of the meetings waiting for names, above the naming dialog once more than one waits (a menu so the content-sized window stays narrow) |
| `NamingReturnKeyGate.swift` | Whether plain Return confirms the naming dialog or only says how to, so a Return meant for another app does not store a voice (see `architecture/pipeline.md`) |
| `NamingInputMonitor.swift` | Reports plain Return, clicks and the loss of the focus in the naming dialog's window to that gate, and takes the Return before a text field gets it |
| `NamingGraceKey.swift` | Identity of one keyboard-grace window in the naming dialog — what counts as "a new grace window" (data revision + pending-job count), so the gate re-locks when another job steals focus |
| `KnownVoicesView.swift` | Manage persisted speaker DB (rename, delete, merge) — embedded in `SpeakersSettingsView` |
| `RecognitionStatsView.swift` | Recognition stats display — aggregate counts from `recognition_log.jsonl` |
| `VoiceEnrollmentView.swift` | Voice enrollment sheet — seeds `speakers.json` from an existing audio file |
| `AppSettings.swift` | `@Observable` settings persisted to UserDefaults |
| `AppSettings+Computed.swift` | Values derived from stored `AppSettings` toggles, split out to keep `AppSettings.swift` under the line cap |
| `AppSettings+OutputDirectory.swift` | Everything derived from `customOutputDirBookmark`, split out to keep `AppSettings.swift` under the line cap |
| `AppSettings+Vocabulary.swift` | Custom-vocabulary file selection, sandbox bookmark resolution, and validation state — shared by both ASR engines |
| `AppSettings+WhisperKitCustomModel.swift` | Editing, stale-bookmark repair and validation of the custom WhisperKit model fields |
| `AppSettings+CohereLanguage.swift` | Cohere's language selection (`.detect` / `.language` / `.unsupported`) and the language derived on first launch |
| `HookConfiguration.swift` | A hook as the user added it: program, on or off, subscribed events, and its stored form (`#if !APPSTORE`) |
| `AppSettings+Hooks.swift` | Adding, removing and changing hooks; every way reports through `onHooksChanged` (`#if !APPSTORE`) |
| `BuiltInHook.swift` | A ready-made hook as the user set it up: its settings, subscribed events, enabled flag and the consent number agreed to; names no script, which is decided at every start. `BuiltInHookList` is the stored list plus entries another version wrote that this one cannot read, kept as they are and never run (`#if !APPSTORE`) |
| `BuiltInHookSettings.swift` | What a ready-made hook is set to, without anything secret (`copyNotes` / `obsidian` / `webhook`), and `HookDestination`, a webhook's address and secret kept in the Keychain as one entry so a changed address always asks for the secret again (`#if !APPSTORE`) |
| `AppSettings+BuiltInHooks.swift` | Adding, changing, enabling and removing a ready-made hook, each serialized per hook so a change still waiting on the Keychain finishes or fails before the next one starts; a changed destination gets a new Keychain instance so a run still reading the old settings can't reach the new secret (`#if !APPSTORE`) |
| `BuiltInHookState.swift` | Removes a retired ready-made hook's on-disk state folder (`~/.local/state/meeting-transcriber-hooks`), by instance, never following a link in its place (`#if !APPSTORE`) |
| `BuiltInHookTest.swift` | "Send a Test" / "Write a Test File": runs a ready-made hook once with settings that need not be saved, outside the dispatcher's queues, and reports whether it worked (`#if !APPSTORE`) |
| `HookPath.swift` | Splits a path into parts without touching the disk, so a hook whose folder answers slowly never holds up the app, and names the file or folder at the end of it (`#if !APPSTORE`) |
| `HookProgram.swift` | What is started for a hook: the user's own, by path, or `BuiltInHookProgram`, a ready-made one with its settings, instance and the destination it reads (blocking) at every start (`#if !APPSTORE`) |
| `HookSubscriber.swift` | One protocol both hook lists conform to, so `AppSettings.hookSubscribers` hands the dispatcher the user's own and the ready-made hooks as one list (`#if !APPSTORE`) |
| `SpeechSettingsSupport.swift` | The WhisperKit folder check and Cohere's language list, which `AppSettings` validates with; passed into its `init` by the engine layer, so no settings object exists without them |
| `AppSettings+OpenAIConnections.swift` | Add, select, rename and delete saved OpenAI-compatible connections |
| `AppSettings+TerminologyRules.swift` | Optional terminology-rules file: selection, bookmark, per-job read and the Settings status; the text area remains the default source |
| `LegacyDefaultsMigration.swift` | One-shot carry-over of settings from the pre-rename bundle identifier, since `UserDefaults` is scoped per identifier |
| `InstallTraces.swift` | Whether earlier runs left preferences, under today's or, until carried over, the previous bundle identifier, which tells an existing user from a new install |
| `LoginItemController.swift` | Launch at login via `SMAppService.mainApp`, behind `LoginItemRegistering` so tests use a fake; the status is read from macOS and never stored in `AppSettings` |
| `UpdateChecker.swift` | Checks GitHub releases for newer versions, drives the menu bar update badge |
| `UpdateInstallRoute.swift` | Routes an available update to the right install path: a Homebrew cask (stable or beta from our tap, or one from the official homebrew/cask, told apart by the tap in Homebrew's install receipt) vs. a manually dragged `.app` |
| `Settings/ParakeetPickers.swift` | Parakeet rows of Settings → Transcription (model, whether a switch still waits, and language), shown while Parakeet is the engine |
| `Settings/PickerLanguages.swift` | Language picker entries for the WhisperKit, Parakeet and Cohere language selectors |
| `Settings/NotesLanguagePicker.swift` | The language of the notes, in Settings and in the welcome window; its options merge the stored language into `AppSettings.protocolLanguages` so a value no longer offered still shows |
| `Settings/NotesProviderPicker.swift` | Who writes the notes, in Settings and in the welcome window: the provider picker, with "Not Available" for a stored provider this build does not have and the note for a selected connection that cannot be read, else `TranscriptDestinationNote` |
| `Settings/SpokenLanguagePicker.swift` | The language spoken in meetings, for the engine in use, in Settings and in the welcome window: switches between `PickerLanguages`' WhisperKit, Parakeet and Cohere lists, and names a stored Cohere code it does not support rather than showing nothing for it |
| `LiveCaptionsState.swift` | `@Observable` live-captions state (per-channel hypotheses + finalised utterances) |
| `LiveCaptionChannel.swift` | Which capture source a caption came from; the raw values are the `/state` wire format |
| `LiveCaptionLine.swift` | A finalised caption with its channel and speaker label, as the overlay and `/state` show it |
| `LiveCaptionsOverlay.swift` | SwiftUI caption-bar content (recent finals + per-channel hypotheses) hosted in `LiveCaptionsWindow` |
| `LiveCaptionsWindowController.swift` | Borderless click-through NSPanel hosting the caption overlay; Option-drag moves it by screen-coordinate deltas, clamped to the screen visible frame (see `architecture/transcription.md`) |
| `CaptionBarPlacement.swift` | Where the live-caption bar is placed on screen each time it is shown or resized |
| `CaptionDragSession.swift` | Tracks an Option-drag of the caption panel into the placement that gets saved |
| `LiveCaptionsSize.swift` | Caption-bar size presets (Small/Medium/Large): font size paired with the fixed panel dimensions that fit it; `AppSettings.liveCaptionsSize` |
| `LiveCaptionsStyle.swift` | Caption-bar look apart from size: color theme, font design, background opacity, speaker-name and engine labels; `AppSettings.liveCaptionsStyle` |
| `ProcessingStatsView.swift` | Read-only average per-stage processing durations from `stage_timing.jsonl` (Settings → Diagnostics) |

### Core Pipeline

| File | Role |
|------|------|
| `WatchLoop.swift` | Main orchestrator: detect → record → enqueue PipelineJob |
| `WatchLoop+Presentation.swift` | Title cleanup and the `TranscriberState` mapping, split out of `WatchLoop` for size |
| `WatchLoop+ManualRecording.swift` | The poll loop that decides when a manually started recording ends, split out of `WatchLoop` |
| `ManualRecordingLimit.swift` | How long the running manual recording may last, and the offer to keep it going |
| `WatchLoopEndPolicy.swift` | Pure decision logic for `waitForMeetingEnd` (grace-period / max-duration) |
| `WatchLoop+MeetingEnd.swift` | Meeting-end poll loop for auto-detected meetings (`waitForMeetingEnd`) and its result, split out of `WatchLoop` |
| `WatchLoop+CallsLeftAlone.swift` | Skips a call the user stopped recording until it has ended |
| `WatchLoopState.swift` | Value-type snapshot of `WatchLoop`'s observable fields (for tests and RPC) |
| `ManualRecordingMonitorPolicy.swift` | Pure decision logic for manual recording stop conditions (process-died vs max-duration) |
| `MeetingDetecting.swift` | `MeetingDetecting` protocol + `DetectedMeeting` model |
| `MeetingDetector.swift` | Window title polling, pattern matching, confirmation counting, cooldown. Not the production detector (that is `CompositeMeetingDetector` over `PowerAssertionDetector` + `MicInputDetector`); production uses only its `systemWindowList` to look up meeting titles |
| `MeetingTitleMatcher.swift` | Compiled idle/meeting title regex semantics for one `AppMeetingPattern` |
| `MeetingTitleOrigin.swift` | Whether a job's title is known to name the meeting (read from a vouched-for meeting window or typed) or not (made up by the app, or a real title nothing vouches for), decided where the title is created; only a known meeting title reaches the meeting-notes prompt |
| `PowerAssertionDetector.swift` | IOKit power assertion–based meeting detection (sandbox-safe); carries the Chrome WebRTC pattern for browser meetings (issue #503) |
| `PowerAssertionDetector+Diagnostics.swift` | "Saw something that looks like a meeting and did not act on it" diagnostic, split out of `PowerAssertionDetector` (line-cap) |
| `PowerAssertionDetector+SystemAssertions.swift` | The IOKit read of the power assertions, split out of `PowerAssertionDetector` (line-cap) |
| `ProcessSigner.swift` | The Apple team that signed a running process, and which processes are known as the app their name says, and for how long (`PowerAssertionDetector`) |
| `WatchedPatterns.swift` | The patterns a detector goes by: the current "Apps to Watch" choice for finding a meeting, the set it was found with for judging one already found |
| `MicInputDetector.swift` | Third `MeetingDetecting` strategy: watches which processes hold `kAudioProcessPropertyIsRunningInput` via the Core Audio process-object API — covers call apps (WeChat, Tencent Meeting, FaceTime, WhatsApp, Slack Huddles, Discord) with no reliable power-assertion signal; each app opt-in and off by default. Also carries Safari browser meetings (WebKit GPU process attributed to Safari) and Firefox browser meetings (its main process), selected by "Detect meetings in browsers" and consent-gated |
| `MeetingPatterns.swift` | Regex patterns for Teams, Zoom, Webex, browser (Chrome WebRTC) |
| `CallAudioProcess.swift` | The table of apps whose call audio another process carries (Phone and FaceTime: the daemon `avconferenced`), read by detection and by tap resolution (issue #1148) |
| `CallLeftAlone.swift` | A call the user stopped recording while it goes on, and `runningCalls()`, which finds them |
| `ConsentAnswer.swift` | Three-way outcome of a consent prompt (yes / no / unanswered) — kept distinct from a `Bool` so a decline and a timeout get different pauses before the same call is asked about again (issue #543) |
| `BrowserConsentReadiness.swift` | Whether a browser-meeting consent prompt can actually reach the user — polls `NotificationVisibility` since the prompt is itself a notification and a broken notification channel can't report its own brokenness |
| `ConsentPromptCoordinator.swift` | Coordinates an async yes/no recording-consent prompt: register pending decision by id, resolve once via answer or timeout |
| `WatchLoop+Consent.swift` | Recording-consent gate, split out of `WatchLoop`: browser meetings (`requiresRecordingConsent`) and native apps set to ask first |
| `ConsentQuestion.swift` | One question asked before a recording, with the identity an answer from the menu names |
| `WatchLoop+CallConsent.swift` | Follows a call that was asked about, native or in a browser, until it ends, so the answer is about that call |
| `WatchLoop+MicMute.swift` | Sets the active recording's mic mute for `/v1/mic-mute` and toggles it for the menu bar and hotkey. Handles mute carry-over between recordings |
| `WatchLoop+Quit.swift` | The part of a quit `WatchLoop` answers for: whether there is work to wait for, finishing it, and what an empty stop means meanwhile |
| `UnfinishedWork.swift` | Tasks a quit waits for (a watch task finishing its recording, a manual stop), shared by the loops of one `WatchingController` |
| `WatchLoop+Enqueue.swift` | Where a stopped recording goes (pipeline queue or record-only folder), with the mix and the record-only move off the main actor |
| `TerminationFlush.swift` | What AppKit waits for between a quit request and process exit, so a quit can't land before the pending pipeline-snapshot write reaches disk |
| `DualSourceRecorder.swift` | Orchestrates AudioTapLib capture + mic, mixes tracks |
| `DualSourceRecorder+RawArrayGain.swift` | The raw-array boost's remembered gain (issue #1090): hands `MicRawArrayGainStore`'s gains to the capture when a recording starts and writes back what it earned when it stops, only while `boostQuietBuiltInMic` is on |
| `MicRawArrayGainStore.swift` | The gain the raw-array boost earned per input device, kept between recordings in `UserDefaults` (issue #1090) so a call on the same device starts where the last one settled instead of climbing from the default for half a minute |
| `MicRawArrayGainStore+Gains.swift` | Reads and writes the earned gains, clamped into `AudioCaptureConfiguration.micRawArrayGainRangeDB` on the way in and out; a value that is not a finite number is never written or read |
| `DualSourceRecorder+TapPIDs.swift` | Which processes a recording taps, split out of `DualSourceRecorder` to stay under the line cap |
| `RecordingResult.swift` | `RecordingResult` and `CaptureFormat`, the value types of a finished recording, split out of `DualSourceRecorder` (line cap) |
| `InProgressRecording.swift` | What a running recording is about, kept in its in-progress marker so a crash does not lose the title, app, participants, start and the offset between the tracks |
| `MicMuteLog.swift` | Mute times of a recording still in progress, persisted beside its tracks so a recovered job can explain and filter them |
| `MicDelayCheck.swift` | Tells an offset between the two tracks that can be real, whatever its size, from one the recording has no room for |
| `MicDelayNormalisation.swift` | Turns a microphone that started before the app tap (issue #693) back into the alignment every downstream consumer already understands |
| `RecorderError.swift` | Why a recording could not start or produced nothing to process |
| `E2EMicFault.swift` | Fault-injection build (`-DE2E_FAULT_INJECTION`) choosing which microphone fault to inject, so one bundle serves every e2e lane that needs one |
| `RecordingProvider.swift` | Protocol abstraction over `DualSourceRecorder` for mock injection in `WatchLoop` tests |
| `WatchLoop+RecordOnly.swift` | Record-only output branch (moves WAVs + writes `RecordingSidecar`), split out of `WatchLoop` |
| `ProtocolResumePolicy.swift` | Decides what the snapshot restore does with a job interrupted mid-run: resume from the saved transcript, just finish, or run in full. Keys on the interrupted stage, never on "a transcript exists", because stage 1 writes a draft without speaker labels |
| `AudioPersistencePolicy.swift` | Decides per finished-job source file whether to relocate it into the output folder or leave it in place (staging-dir recording vs. user-picked import) |
| `RelocatedAudioRepoint.swift` | Repoints a restored job's audio when its snapshot still names staging paths stage 3 has already emptied, because the snapshot write can lag the move: only for a slot `AudioPersistencePolicy` would have relocated, whose staging file is gone and whose stem-matching file exists in the output folder, in every kept container, WAV first |
| `TranscribingEngine.swift` | `TranscribingEngine` protocol + `mergeDualSourceSegments` default impl |
| `TranscriptionChoices.swift` | The language and vocabulary one transcription uses, taken from the engine when a job starts |
| `TimestampedSegment.swift` | A transcribed segment with timestamps and optional speaker label: the value type every transcription/diarization/VAD pass adjusts in place |
| `TranscriptNote.swift` | Puts a recording-level annotation at the top of a transcript, through the one place every rendered transcript passes |
| `DualTrackViability.swift` | Which tracks of a dual-source recording carry enough audio to transcribe, so an empty mic/app track doesn't take the other one's job down with it |
| `DualTrackTranscription.swift` | What a dual-source job keeps from its two transcription passes, including a track dropped after its own decode failure |
| `TranscriptionFailureScope.swift` | Whether a transcription failure belongs to the file being transcribed or to the engine itself |
| `WhisperKitEngine.swift` | WhisperKit transcription engine (99 languages, ~1.6 GB default model) |
| `WhisperKitEngine+ModelLoad.swift` | The model load's retry loop, split out of `WhisperKitEngine` (line cap) |
| `LargeModelComputeUnits.swift` | Where to run WhisperKit's audio encoder: macOS 27 on M1 to M3 silently runs a Core ML model over 1 GiB of weights on the CPU instead of the Neural Engine when asked for `.cpuAndNeuralEngine`, so a large encoder (the default model's is 1.27 GB) is sent to the GPU instead, WhisperKit's own workaround; no CI lane can tell, since the quality job runs on virtual Macs |
| `WhisperKitEngine+Segments.swift` | Turns WhisperKit's output into transcript segments; pure, so the failure rules and hallucination filter are tested without a model |
| `WordTimedSegmentSeeker.swift` | `WordTimedSegmentSeeker`: times WhisperKit's segments by their words without touching text or windows |
| `WhisperKitEngine+Language.swift` | `language` as the loaded model can actually take it: WhisperKit does not refuse a code its tokenizer has no token for, it silently decodes with the wrong token in its place, so this checks the token round-trips and falls back to detection otherwise (Cantonese only resolves on large-v3-family models, which alone learned its token) |
| `WhisperDecodingClient.swift` | Narrow decode boundary used by `WhisperKitEngine` — production forwards to WhisperKit, tests capture the exact options passed |
| `WhisperVocabularyPrompt.swift` | Converts the shared custom-vocabulary file into a bounded WhisperKit decoder prompt (experimental, off by default) |
| `WhisperKitLocalSnapshot.swift` | Where WhisperKit keeps its downloaded models, and whether a complete copy of a variant is already present |
| `WhisperKitModelSource.swift` | The steps `WhisperKitEngine.loadModel()` takes to reach a usable pipe, named so a test can observe which ran |
| `WhisperKitModelOrigin.swift` | Where the files of a WhisperKit model variant come from, part of a model's identity alongside its variant name |
| `WhisperKitModelError.swift` | Why a custom WhisperKit model cannot be loaded, worded for the Settings line and a failed job's error |
| `WhisperKitModelMigration.swift` | Moves WhisperKit models an earlier build downloaded into `Documents/huggingface` over to the current local-snapshot base, so an existing install doesn't re-download |
| `WhisperKitLoadFailureReason.swift` | The one sentence a failed WhisperKit model load is reported with, in Settings and in the job's error text |
| `LegacyWhisperModelInventory.swift` | A WhisperKit variant folder an earlier build left in `Documents/huggingface`; backs the Settings → Transcription Storage cleanup |
| `AppSettings+WhisperKitModel.swift` | The WhisperKit model the settings ask for: a variant and where it comes from |
| `AppSettings+SpeechSupport.swift` | `SpeechSettingsSupport.live` (the engines' real checks) and the `AppSettings` init every caller above the settings layer uses, which passes it |
| `WhisperKitCustomModelValidation.swift` | State of the custom WhisperKit model fields and the line Settings shows for it, held (not persisted) by `AppSettings` |
| `ParakeetEngine.swift` | NVIDIA Parakeet TDT v3 (or its Ultra post-training) via FluidAudio (25 EU languages, ~480 MB, Ultra ~630 MB) |
| `ParakeetModelSource.swift` | The FluidAudio calls that look for, download and load a Parakeet checkpoint, each handed the version, and the setting → version mapping |
| `ParakeetModelSetting.swift` | The Parakeet checkpoint setting (v3 / Ultra), kept free of FluidAudio types |
| `ParakeetCheckpointSwitch.swift` | Holds a Parakeet checkpoint switch until running decodes end; `EngineController` holds it for whole jobs, recordings and captions |
| `ParakeetTokenGrouping.swift` | Pure token-grouping logic extracted from `ParakeetEngine` (testable) |
| `SentencePeriod.swift` | Whether a period ends a sentence or stands in a number, a date or an abbreviation |
| `ParakeetRescoredTokens.swift` | Writes the CTC vocabulary replacements FluidAudio reports into the token timings, so they reach the segments `ParakeetTokenGrouping` builds |
| `ParakeetEngineError.swift` | The error of a job whose Parakeet model did not load, with the reason |
| `ParakeetEngine+Testing.swift` | `#if DEBUG` test seams built from `ParakeetEngine`'s own ones: parks the whole model load without downloading or compiling a model, and installs the final ASR decode boundary for focused lifecycle tests; production always uses `AsrManager` |
| `CohereEngine.swift` | Cohere Transcribe 2.0 via FluidAudio (14 languages, opt-in, Beta): download, load and release like Parakeet, `transcribeLong` with silent windows skipped |
| `FluidAudioLoadFailureReason.swift` | The path-free sentences the FluidAudio engines share for a failed model load or download, and Parakeet's own |
| `CohereLoadFailureReason.swift` | The path-free sentence a failed Cohere model load or download is reported with in Settings, the job error and the log |
| `CohereModelVariant.swift` | The two Cohere checkpoints (Nano INT8, full FP16) with their Settings labels and measured hints |
| `CohereModelVariant+FluidAudio.swift` | The FluidAudio checkpoint behind each Cohere variant, apart so the stored variant needs no FluidAudio |
| `CohereWordGrouping.swift` | Pure grouping of Cohere word times into transcript segments, with the decoded text as the source of truth and a defined fallback when alignment is missing |
| `AppSettings+Cohere.swift` | Which language codes Cohere supports, from FluidAudio's list |
| `ParakeetVocabularyConfiguration.swift` | Identity of one Parakeet CTC vocabulary configuration (path + bookmark + file revision) |
| `ParakeetVocabularyBooster.swift` | CTC spotting and rescoring for one vocabulary, and the prepared vocabulary the engine keeps for the next track |
| `VocabularyFileAccess.swift` | Resolves persisted sandbox access for the shared custom-vocabulary/terminology files, brackets reads with the matching security scope |
| `TerminologyNormalizer.swift` | Opt-in post-ASR canonical-spelling rules (`Canonical => variant \| variant`), engine-independent |
| `TerminologyNormalizer+Segments.swift` | Applies the rules to transcript segments, copy-and-mutate so `suppressed` survives |
| `StreamingTranscriber.swift` | Per-channel live transcription actor (FluidVAD streaming → `engine.transcribeSamples` → partial/final captions) |
| `StreamingCaptionSplitter.swift` | Text-only sentence boundaries over a prefix-monotonic cumulative transcript; never resets the decoder |
| `CaptionChannelFeed.swift` | Duration-bounded audio queue with one serialized consumer per caption channel |
| `PipelineQueue.swift` | Decouples recording from post-processing, sequential job pipeline |
| `PipelineQueue+Stages.swift` | Per-stage job processing (transcribe → diarize → naming → protocol), split out of `PipelineQueue` (line-cap) |
| `ArtifactRenamePlan.swift` | Plans the rename of one job's on-disk artifacts from one stem to another (the "use the AI title for filenames" feature); pure, so the decisions are tested without a queue |
| `MeetingNotesFrontmatter.swift` | The YAML block "Add YAML frontmatter" puts above the local notes: builds it from the job and strips it again for a Notion retry |
| `PipelineQueue+Notion.swift` | Optional Notion export step and page tracking for protocol retries and re-exports |
| `NotionClient.swift` | Notion API client: page create and re-export, schema checks, request batching within Notion's limits, 429 backoff |
| `NotionModels.swift` | Request and response types for the Notion API |
| `MarkdownToNotionBlocks.swift` | Converts protocol Markdown and the transcript into Notion blocks |
| `NotionExporting.swift` | Protocol for exporting one meeting's notes to Notion, and the result of an export (`NotionPageResult`) |
| `NotionExportDeadline.swift` | Bounds one export's overall time: the Notion client limits each request, but an export is many of them |
| `NotionReplacePlan.swift` | Decides what a replace of an existing Notion page has to write and delete, from the page's current root blocks alone |
| `NotionRequestBatches.swift` | Keeps each request inside Notion's documented limits so a long meeting can't fail identically on every retry |
| `NotionClientError.swift` | Failures of the Notion client, with the fixed cause text shown in a job warning (never Notion's own response text) |
| `JobOpenTarget.swift` | Decides what a finished job's Open action opens: the Notion page or a local file |
| `Settings/HooksSettingsSection.swift`, `Settings/HooksSettingsModel.swift` | The Hooks section of Integrations: add after a file picker and a confirmation, switch, events, failures (`#if !APPSTORE`) |
| `Settings/HookConsentText.swift`, `Settings/HookStatusText.swift` | What the user reads before a program is added, and a hook's status line |
| `Settings/BuiltInHookForm.swift`, `Settings/BuiltInHookFormView.swift` | The form of a ready-made hook: settings, consent, test, and the wait for the Keychain (`#if !APPSTORE`) |
| `Settings/BuiltInHookDraft.swift`, `Settings/HookFolderFinding.swift` | What is in the form's fields and whether it sends more than was agreed to; what is known about the folder |
| `Settings/BuiltInHookRows.swift` | A ready-made hook in the list, and an entry this version cannot read |
| `Settings/BuiltInHookText.swift`, `Settings/BuiltInHookConsentText.swift`, `Settings/HookFailureReason.swift` | The words for the ready-made hooks: row, notes, consent, and why a run failed |
| `Settings/NotionExportSettingsView.swift`, `Settings/NotionExportSettingsModel.swift` | Notion settings UI and its connection and schema state |
| `PipelineQueue+Recovery.swift` | Snapshot restore for `PipelineQueue` |
| `PipelineQueue+ResumeDispositions.swift` | What that restore does with each job that was interrupted mid-run |
| `PipelineSnapshotStore.swift` | The one writer of a pipeline snapshot file per directory, so a replaced queue's late write can't race a new queue's and put older state back on disk |
| `StagingRecoveryGate.swift` | One staging recovery at a time per process (processed-recordings ledger seeding, header repair, crash re-mix, temp cleanup), so two overlapping recoveries on one crashed stem can't corrupt it; one that cannot be mixed is tried once per process, or again with more free space (`FailedRecoveries`) |
| `PipelineQueue+MeetingNotes.swift` | Retrying meeting notes that failed, from the saved transcript (per job and all at once), and notes-only jobs for transcripts the user picks |
| `PipelineQueue+EarlierWarnings.swift` | Rewrites a restored job's warnings that name a Settings location an earlier version used, matched by their saved text, to today's, so a warning does not point at a place in Settings that has since moved |
| `PipelineQueue+FinishedNotes.swift` | Reports once that a job is done and its run settled the transcript (`onTranscriptFinished`), and once that a job is done and its run saved notes (`onNotesFinished`), and keeps the file from a Notion-only export when somebody took the report. Decides which files may be copied for somebody who may read less than the app (`copySource`) |
| `URL+ResolvingEveryLink.swift` | The path of a folder without a link in it, for files that may be copied with the app's rights |
| `PipelineQueue+Uploads.swift` | Files the automation API received: a job made from an upload owns its audio (`PipelineJob.uploadID`) and never by where the file sits, so only that job can delete it; deletes it once nothing else still reads it, and ends a restored upload job in `.error` instead of dropping it when its upload was already deleted |
| `PipelineQueue+RunDestination.swift` | Where one run writes when the queue's folder turns out to be away: `RunDestination` starts at the queue's folder and, once a job asks and finds a stand-in, stays with it even if the real folder comes back before the job is done, since the meeting's files refer to each other |
| `PipelineQueue+Retention.swift` | The queue's side of recording retention: records what stage 3 moved, marks a recording due once its output is written, runs passes with the tracks its unfinished jobs hold |
| `PipelineController+Retention.swift` | When retention passes run (launch, hourly, after a rebuild, once the settings settle), and the pass before a queue is built; the compactor's launch run and the explicit "Compress Existing Recordings" run (`compressExistingRecordings`, `compressibleRecordingCount`) |
| `RecordingRetention.swift` | Runs retention passes: decides on the main actor, deletes off it via `RecordingFileDeleter`, rechecks each delete |
| `RecordingRetentionPolicy.swift` | Pure decision per registry entry: delete, keep (with the reason) or drop |
| `RecordingRetentionRegistry.swift` | The list of relocated recordings retention may delete (`retained_recordings.json`), the only thing the cleaner acts on |
| `RecordingStorageLimitPolicy.swift` | Pure storage-limit step (clear, warn, wait, delete), the oldest-first pick, and the stored warning that says which recordings a delete may take |
| `RecordingCompaction.swift` | Converts a finished recording's WAV tracks to FLAC in the output folder and, when "Keep combined recording" is off, removes the now-redundant mix; triggered when a job reaches `.done`, at launch for anything still marked, and by "Compress Existing Recordings" (`RecordingCompactionPlan.Request.everyEntry`); acts only on `RecordingRetentionRegistry` entries, never a folder listing |
| `RecordingCompactionPlan.swift` | Pure selection and per-track rules for a compaction run: which registry entries a request covers, why one is skipped (`EntrySkip`), what to do with one WAV track (`encode`/`resume`/`forgetSource`/`skip`), and the run's logged summary (`RecordingCompactionSummary`) |
| `RecordingCompactionWorker.swift` | The file-system half of a compaction run, off the main actor: reads file facts, encodes and verifies a FLAC copy, syncs a folder, sweeps leftover partials, rebuilds a mix for `KeptMixProof`; every step is an injectable closure (`Steps`) so a test can fail or intercept one |
| `RecordingCompaction+Types.swift` | `Context` (what one run needs from its caller: excluded paths, a way to repoint a finished job's audio, the output root and its security scope) and `RequestedRun`, the user's-run state Settings reads |
| `RecordingCompaction+Registry.swift` | What the compactor asks the registry about its marks: whether a request has any work, whether an entry still lists a WAV track, the count `/state` shows |
| `RecordingCompaction+FileSystem.swift` | The live file-system steps: `lstat`-based file facts (type, size, eviction), an exclusive rename that never replaces an existing name (`RENAME_EXCL`, falling back to a hard link then a checked rename on FAT/exFAT), the partial-copy sweep, and rewriting a recording sidecar's track names after a conversion |
| `RecordingCompaction+Track.swift` | One WAV track's path through a compaction run (encode → verify → commit → remove source), and the main-actor commit turn that rechecks everything before the rename |
| `RecordingCompaction+MixDrop.swift` | The mix-drop part of a run ("Keep combined recording" off): removes a two-track recording's combined file only after `KeptMixProof` rebuilt it exactly from the two tracks and the sidecar's delay, in a main-actor commit turn that rechecks everything first |
| `KeptMixPolicy.swift` | Whether a compaction run may try to remove a two-track recording's kept `_mix` with "Keep combined recording" off: pure skip reasons over the four files compaction reads (`Skip`, and `isPermanent` for one a later run cannot do better on), and `KeptMixProof`, which removes the mix only once it rebuilds it from the two tracks and the sidecar's mic delay and finds it sample-equal to the stored one |
| `KeptRecordingCodecProbe.swift` | Whether this Mac can write the lossless FLAC container kept recordings are compressed to: writes and verifies one second of synthetic PCM through `KeptRecordingCompressor.prepare` once per launch and checks the result is native FLAC; `KeptRecordingCodecStatus` backs the Settings caption and the codec name `/state` and the log use |
| `KeptRecordingCompressor.swift` | Lossless FLAC copies of a finished recording's WAV tracks: writes a hidden partial beside the source, decodes it again and compares every sample, flushes it to disk, and refuses a source that is not integer PCM of at most 24 bits or whose `data` chunk disagrees with the file's size; giving the copy its final name, tracking it and removing the source is the caller's (`RecordingCompaction`) |
| `PipelineQueue+OrphanRecovery.swift` | Orphaned-recording recovery for `PipelineQueue`: the staging scan and the jobs it creates |
| `PipelineQueue+StagingLeftovers.swift` | Recordings a move to the output folder left behind in staging — the folder could not be written, its drive was away, or the app quit halfway — moved into `<root>/recordings` under the name their job would have given them; orphan recovery passes these by and no job offers them, so without this they stay out of sight for good |
| `StagingLeftoverList.swift` | File-backed list (`staging_leftovers.json`) of the recordings `PipelineQueue+StagingLeftovers` still has to move, written when a job leaves its recording behind and cleared once it has moved; a file that cannot be read counts as empty and is set aside before the next write |
| `PipelineQueue+RecordOnlyRecovery.swift` | Delivers a recovered recording to the record-only folder instead of processing it, when the mode is or was on |
| `PipelineQueue+EchoBleed.swift` | Warns when a dual-source recording carries the same speech on both tracks (loudspeaker bleeding into the microphone) — measurement half of the echo mitigation (issue #581) |
| `PipelineQueue+EchoCancellation.swift` | Removes the far end from the microphone track before anything reads it — cancellation half of the echo mitigation, the other branch of `EchoRemedy` |
| `EchoBleedDetector.swift` | Decides `.notMeasured` / `.clean` / `.affected` for a dual-source recording, from per-10s-window envelope correlation between the two tracks |
| `EchoSegmentClassifier.swift` | Per microphone segment, decides whether the app track's energy explains it (`.echoOnly`, suppressed from the transcript) or the local speaker also spoke (`.mixed`/`.ownVoice`, kept) |
| `EchoEmbeddingQuarantine.swift` | Holds mic-track speaker embeddings back from `speakers.json` on an echo-affected recording, so a voice learned from contaminated audio is never folded into a stored centroid |
| `EchoRemedy.swift` | Decides which of the two echo remedies (cancellation vs. transcript dedup) a recording gets — they do not compose |
| `EchoCancelling.swift` | Abstraction seam for acoustic echo cancellation; `LocalVQECanceller` is the concrete implementation |
| `EchoCancellationSelfCheck.swift` | Judges a cancellation run from the canceller's own per-window report — a difference between far-end and no-far-end windows, not a level, so a run that quietly removed nothing is caught |
| `EchoFrameChunking.swift` | Pure hop arithmetic for streaming a signal through LocalVQE's fixed-256-sample-hop frame API |
| `LocalVQECanceller.swift` | `EchoCancelling` implementation over the vendored LocalVQE static library (`CLocalVQE`) — owns the C context lifecycle, drives the streaming frame API hop by hop |
| `LocalVQECanceller+File.swift` | File-to-file half of `LocalVQECanceller` — the shape the pipeline calls |
| `LocalVQEModel.swift` | Resolves the bundled LocalVQE AEC model (`localvqe-*.gguf`) the canceller runs against; refuses to silently fall back when an override path is missing |
| `LocalVQESelftest.swift` | Hidden `--localvqe-selftest` CLI probe proving the statically linked library resolves its compute backend from inside a signed `.app` bundle (`#if !APPSTORE`) |
| `FinishedRecording.swift` | What a watch loop says about a recording it ended and saved: title, app, times, and the job or the record-only files |
| `FinishedNotes.swift` | What a finished job reports about its transcript and the notes it saved, and `CaptureWindow`, the time in which this app recorded |
| `PipelineJob.swift` | Pipeline job model (waiting → transcribing → diarizing → generatingProtocol → done) |
| `JobProcessingSettings.swift` | The engine with its language and vocabulary, diarization switch, speaker range, VAD and "Your name" a job runs with, read from Settings once when its run starts |
| `PipelineSnapshot.swift` | Pure I/O helpers for persisting `PipelineQueue` jobs to disk (atomic rename) |
| `PipelineSnapshot+Unreadable.swift` | What happens to the parts of `pipeline_queue.json` this version cannot read — a job a newer version saved before a downgrade, a damaged entry —: carried over unchanged with every save so the version that knows it finds it again, with the file as first found copied aside once, before any save |
| `PipelineEventLog.swift` | Append-only JSONL log of `PipelineQueue` job state transitions |
| `StageTimingStats.swift` | Per-stage wall-clock duration tracking, backs `ProcessingStatsView`; rows older than 90 days, the longest span shown there, leave `stage_timing.jsonl` with the first write of a launch |
| `ProcessedRecordingsLedger.swift` | File-backed ledger of mix-file paths that completed the pipeline (dedupes recovery re-processing) |
| `InFlightRunRegistry.swift` | Process-wide record of currently-executing pipeline runs, so a second `PipelineQueue` built while the first is still working can't double-start the same job/audio (issue #558) |
| `SnapshotWriterActor.swift` | Actor isolating pipeline queue snapshot writes (prevents main-actor stalls on macOS 26 rename deadlock) |
| `SpeakerNamingSession.swift` | Collaborator `PipelineQueue` calls for the speaker-naming work still owned by the queue, split out for size |
| `SpeakerNamingSessionDelegate.swift` | The delegate protocol the naming session reaches the queue through, split out of `SpeakerNamingSession` for size |
| `SpeakerNamingSession+Late.swift` | Late-confirm and late re-diarization paths for speaker naming |
| `SpeakerNamingSession+LeaveOut.swift` | A confirm that leaves voices out: renders the transcript without them, writes it, and finishes a saved answer after a restart |
| `LeaveOutAnswer.swift` | That answer, kept on the job until it is finished, and the errors of one that is not |
| `SpeakerNamingSession+TeachVoices.swift` | What a confirm teaches the speaker database, and the voices it holds back |
| `SpeakerNamingSession+Handler.swift` | The injected naming handler standing in for the dialog in tests and headless runs, split out of `SpeakerNamingSession+Late` (line cap) |
| `NamingAnswerGate.swift` | Whether the naming dialog still takes an answer for the job it shows, and why the last one was refused: an answer is handed over at most once per job |
| `SpeakerNamingRefusal.swift` | Why the naming session did not take an answer from the dialog; the dialog shows the message and stays usable instead of going dead |
| `SpeakerSlotRename.swift` | Renames the speaker slot of rendered transcript lines (`[MM:SS] Speaker: text`), and tells whether a transcript without its segments has such slots |
| `SpeakerNamingData.swift` | `PipelineQueue.SpeakerNamingData`/`.Segment`/`SpeakerNamingResult` value types, nested under `PipelineQueue` for source compat |
| `StaleNamingTimeout.swift` | How long a meeting may wait for speaker names before the launch-time cleanup accepts the automatic names (1 day · 7 days · never) |
| `SpeakerNamingStore.swift` | Disk persistence for a job's speaker-naming sidecars, keyed by per-job slug; pure I/O, no queue state |
| `PipelineQueue+NamingRestore.swift` | Naming data of jobs waiting for speaker names, read back from the output folder when a queue takes them over: tells a folder that cannot be reached (drive unmounted) from data that is truly missing, and either retries once the drive may be back or finishes the job without names; a job's data may also be open in the naming window while this runs |
| `SpeakerKey.swift` | Speaker identity in the dual-track pipeline: raw diarizer id + track; single home for the `R_`/`M_` prefix convention |
| `NamingWindowPolicy.swift` | Pins the "Name Speakers" window so it stays available while the user works in other apps (issue #504) |
| `LiveTranscriptionController.swift` | Wires the per-channel live-caption pipeline (streaming or re-transcribe) to both `DualSourceRecorder` sinks (mic + app), feeds `LiveCaptionsState` |
| `LiveCaptionEchoCanceller.swift` | Pre-ASR live microphone echo cancellation via bundled LocalVQE when `echoCancellationEnabled` is on (one context per recording, 1 CPU thread, waits briefly for the app reference, load-gated backlog pass-through) |
| `LiveCaptionEchoReference.swift` | `LiveAudioTimeline` sample-count timeline for live buffers, and `LiveCaptionEchoReference`, the bounded app-audio reference store |
| `LiveTranscriptionController+Nemotron.swift` | Nemotron streaming-pipeline construction, split out for size; injectable factory for testing the build + model-load-failure fallback |
| `LiveTranscriptionController+StreamingModels.swift` | The streaming caption model set a controller loads (Nemotron or Parakeet EOU), its download ahead of the warm-up queue (one per model folder at a time across controllers), and the English EOU pipeline build |
| `LiveTranscriptionController+LanguageProbe.swift` | Auto-detect captions with WhisperKit: holds caption audio, detects the recording's language, then installs Parakeet EOU (English) or re-transcribe; also the stop-time `flush()` |
| `LiveTranscriptionController+EventSink.swift` | The event sink every caption pipeline delivers its partials and finals through, to the captions and the speaker matcher |
| `LiveTranscriptionController+Sinks.swift` | Recording audio sinks forwarding each channel to its caption and language-probe feeds |
| `CaptionLanguageProbe.swift` | Per-channel VAD probe that collects 4 s of speech for language detection, and the pure decision rule (probability ≥ 0.8, two English windows for EOU, up to 4 attempts) |
| `LiveTranscriptFile.swift` | Opt-in, append-only JSON Lines file of one recording's finalized live captions, for a local tool to follow (see `architecture/transcription.md`) |
| `LiveTranscriptEnds.swift` | Live transcript ends still waiting for their events, and the caption flushes that start them, for a quit to wait for and the exit to finish |
| `LiveTranscriptionCoordinator.swift` | `@Observable` coordinator: builds + arms `LiveTranscriptionController`, feeds `LiveCaptionsState` |
| `SerialWorkQueue.swift` | Main-actor jobs run one after another; the coordinator queues a recording's caption reset there when it starts without waiting for standalone captions' flush |
| `StandaloneCaptionsController.swift` | Live captions without a recording: a live-only capture of one chosen app, handed to a recording and back (see `architecture/transcription.md`) |
| `StandaloneCaptionsController+Health.swift` | Reader observation, session give-up / raw-array health polling, and app-PID/name lookups for `StandaloneCaptionsController` (type-body cap) |
| `StandaloneCaptionsController+RPC.swift` | `/v1/captions` control action + `CaptionsStatusDTO` status snapshot for `StandaloneCaptionsController` (type-body cap) |
| `StandaloneCaptionsMenuItem.swift` | The menu's live captions item (standalone captions or the current recording's) and status line, from plain values |
| `Settings/CaptionModeSettings.swift` | Settings → Captions "Show captions" picker: Off, During recordings (`liveTranscriptionEnabled`) or Always (standalone captions, the runtime toggle the menu also has) |
| `Settings/StandaloneCaptionsSourceSettings.swift` | Settings → Captions "Live Captions Source" section: what standalone captions hear (source app, microphone) |
| `Settings/CaptionStyleSettings.swift` | Settings → Captions "Caption Overlay" style rows: colors, font, background opacity, speaker names, caption engine label |
| `Settings/CaptionStylePreview.swift` | Sample caption bar under the style rows, drawn with `LiveCaptionsBar` in the chosen size and style |
| `LiveCaptionPipeline.swift` | Per-channel live captioning strategy protocol (English EOU streaming \| Nemotron streaming \| WhisperKit/Parakeet re-transcribe) |
| `LiveCaptionsGate.swift` | Pure decision logic for live captions routing: master toggle + explicit engine language (`en` → English EOU streaming, a language in `LiveCaptionLanguages` → Nemotron streaming, auto-detect or any other language → re-transcribe or none) — shared by `AppState`, coordinator, and controller. Overlay visibility is a separate UI AND (`overlayVisible`); it is not a strategy input |
| `LiveCaptionLanguages.swift` | The language tags the Nemotron tokenizer was trained on, which decide live-caption coverage (prompt-dictionary keys are spellings and do not count). The region is dropped where the tokenizer has one dialect, because the pickers produce bare codes, and kept where it has several (`pt-BR`, `en-GB`) |
| `EouStreamingCaptionSession.swift` | English low-latency streaming caption session via FluidAudio Parakeet EOU, backed by `UtteranceRingBuffer` |
| `NemotronStreamingCaptionSession.swift` | Multilingual (non-English) low-latency streaming caption session via FluidAudio Nemotron |
| `NemotronAsrManager.swift` | Production seam wrapping FluidAudio's Nemotron model + Silero VAD for `NemotronStreamingCaptionSession` |
| `UtteranceRingBuffer.swift` | Rolling 16 kHz sample buffer addressable by absolute ms timestamp (feeds streaming caption sessions) |
| `AsyncSerialGate.swift` | First-come-first-served async mutual exclusion that suspends waiters instead of blocking a thread; serialises Nemotron 3 runs and model loads |
| `ModelWarmupQueue.swift` | Serial FIFO gate for model warm-up loads: avoids compiling/loading the ASR engine and live-caption models concurrently at launch; an op still running 300 s after it started gives up its place (see `architecture/transcription.md`) |
| `LiveCaptionsWarmup.swift` | The live-caption model warm-up state, as Settings, the menu and `/state` show it |
| `EngineModelState.swift` | App-owned model lifecycle state for a `TranscribingEngine`, decoupled from any ASR vendor's own enum |
| `EngineController.swift` | `@Observable @MainActor` engine selection + model lifecycle controller (language/vocabulary sync, preload) |
| `PipelineController.swift` | `@Observable` controller owning `PipelineQueue` lifecycle (wired by `AppState`) |
| `BlockingTranscribeResult.swift` | The blocking-transcribe seam behind `POST /v1/transcribe` and its outcome (no file, completed, timed out) |
| `PipelineController+ProductionEnvironment.swift` | How `QueueEnvironment` is wired in production, with the staging-folder recovery handed to each new queue, split out of `PipelineController` (line cap) |
| `PipelineController+Quit.swift` | The pipeline side of a quit (see `TerminationFlush`): whether a snapshot write is still owed, and waiting for it |
| `PipelineController+Hooks.swift` | Builds the one `HookDispatcher` of the app over the settings' list and tells it of every change (`#if !APPSTORE`) |
| `PipelineController+Notion.swift` | Builds the first queue at launch when no saved job would start working by itself (meetings waiting for names, failed jobs, a Notion export or meeting notes to retry), so they show without a user action |
| `PipelineController+MeetingNotes.swift` | Generate Meeting Notes from Transcript: refuses without a notes provider, asks before it makes another set for a transcript that has notes, notifies about skipped files |
| `ExistingNotesQuestion.swift` | That question as an alert: names the transcripts and says that existing notes stay |
| `MissingNotesProviderAlert.swift` | The answer to that menu item while the notes provider is None or cannot be asked, with a button to the setting |
| `TranscriptPanelDelegate.swift` | Enables only `.txt` files in the Generate Meeting Notes from Transcript panel |
| `OutputDirectoryResolver.swift` | Decides a recording's output folder at the two seams that capture it (queue build, record-only write); notifies once per episode when the chosen folder cannot be reached and the default stands in |
| `PipelineController+OutputFolder.swift` | Keeps the queue on the chosen output folder while it comes and goes: on a volume mount, rebuilds the queue if the folder is now reachable; has a built queue look for it again before each job it starts, without replacing it while a meeting waits for names; and answers where a record-only recording writes |
| `WatchingController.swift` | `@Observable` controller owning `WatchLoop` lifecycle (wired by `AppState`) |
| `WatchingController+Derived.swift` | `isWatching` / `isRecording` / `isManualRecording`, split out of `WatchingController` for size |
| `WatchingController+Detectors.swift` | Which detection strategies auto-watch runs, and how the "Apps to Watch" toggles filter them — line-cap split, pure and settings-driven |
| `WatchingController+WatchControl.swift` | The `/v1/watch` control surface: meeting watching as an idempotent resource a remote caller can drive |
| `WatchingController+RecordControl.swift` | The `/v1/record` control surface: microphone-only recording as an idempotent resource a remote caller can drive |
| `WatchingController+Resume.swift` | Puts watching back after a manual recording, or after a start that recorded nothing |
| `WatchingController+RecorderFactory.swift` | The per-recording recorder factory `WatchLoop` is handed, configured for it, split out of `WatchingController` (line cap) |
| `WatchingController+LoopWiring.swift` | The callbacks every held `WatchLoop` is wired to (mic-mute hotkey sync, the recorder-stopped report for `ChannelHealthController`), split out of `WatchingController` (line cap) |
| `WatchingController+CaptionFlush.swift` | Starts the live-caption flush when a recording ends, split out of `WatchingController` (line cap) |
| `WatchingController+MicMute.swift` | Registers/unregisters the mic-mute global hotkey against the active `WatchLoop`, notifying when registration fails |
| `WatchingController+Quit.swift` | The watching side of a quit (see `TerminationFlush`): stop watching and hand any in-progress recording to the pipeline before the snapshot flushes |
| `WatchStatusDTO.swift` | Wire shape for `GET`/`POST /v1/watch` — the meeting-watching lifecycle as a small, stable projection |
| `RecordStatusDTO.swift` | Wire shape for `GET`/`POST /v1/record` — the microphone-recording lifecycle, same audience as `WatchStatusDTO` (Stream Deck key, Shortcut, shell script) |
| `MicMuteStatusDTO.swift` | Request action and status for `GET`/`POST /v1/mic-mute`, including whether the recording can be muted |
| `CaptionsStatusDTO.swift` | Request action, outcome and status for `GET`/`POST /v1/captions`, also `/state`'s `liveCaptions.standalone` |
| `WavHeaderRepair.swift` | Repairs unfinalized WAV files from crash-interrupted recordings (RIFF/data chunk size fix) |
| `FluidDiarizer.swift` | On-device speaker diarization via FluidAudio CoreML/ANE |
| `FluidDiarizer+SortformerEmbeddings.swift` | Post-hoc WeSpeaker embedding extraction for the Sortformer and Nemotron 3 modes — overlap-excluded masks feed `SpeakerMatcher` (DiariZen-style hybrid) |
| `FluidDiarizer+Nemotron.swift` | Nemotron 3 mode: the streaming loop that feeds a recording through `Nemotron3Diarizer` in 60 s pieces, one run at a time per instance; the model load sits behind an injectable seam and a process-wide load gate |
| `FluidDiarizer+NemotronModelLoad.swift` | The real Nemotron 3 model load (HuggingFace download, CoreML load on CPU + Neural Engine), the default of that seam |
| `SpeakerMatcher.swift` | Speaker embedding DB + cosine similarity matching |
| `SpeakerMatcher+Logging.swift` | Forensic match-decision logging (pseudonymized speaker names via `String.pseudonymized`) |
| `SpeakerMatcher+Editing.swift` | Rename, delete and merge for Known Voices and the debug RPC, each routed through `mutateDB` |
| `SpeakerMatcher+UnreadableDB.swift` | Tells a missing `speakers.json` apart from one that exists but can't be used, and whether a change actually reached disk |
| `LiveSpeakerMatcher.swift` | Actor for real-time speaker matching per finalized live-caption utterance; same WeSpeaker CoreML model as batch path; caches mask frame count in `UserDefaults` for fast cold start |
| `VoiceChangeDetector.swift` | Finds where the voice on one live-caption channel changes, from the nearest enrolled voice over short overlapping windows, so a caption line can end where its speaker stops rather than at a word count or a pause; only enrolled voices count, confirmed over several windows in a row to smooth a momentary nearest match |
| `StoredSpeaker.swift` | Codable speaker DB entry model (centroid + FIFO embeddings + metadata) |
| `DiarizationProcess.swift` | Diarization result types, DiarizationProvider protocol, speaker assignment (standard + dual-track) |
| `SpeakerCountRange.swift` | Optional minimum and maximum speaker count a diarization run is asked for (Offline only) |
| `SpeakerBoundPicker.swift` | Menu for one speaker bound: "Any", then each count up to the mode's cap (Settings and the naming dialog's re-run) |
| `ProtocolGenerator.swift` | Shared protocol utilities: `ProtocolGenerating` protocol, prompts, file I/O, `ProtocolError` |
| `ProtocolTemplateID.swift` | Which meeting-notes template a job or the default setting names: the built-in prompt or a Markdown file by name, persisted as one string (`""` for the built-in) so a value this build does not know still decodes, instead of throwing and dropping the whole restored queue |
| `ProtocolTemplates.swift` | `ProtocolTemplateName`'s naming rules (one visible path component, no leading dot, no duplicate); `ProtocolTemplateStore`, which lists every `*.md` file of the templates folder anew on each call and resolves an ID to its text, falling back to the built-in prompt with a warning when the file is missing, unreadable or blank; and `ProtocolTemplateMigration`, the one-shot carry-over of an earlier build's single custom prompt into a template that becomes the default |
| `NotesTimeCheck.swift` | Removes times from the notes that no transcript line has, for the built-in template and copies of it; judges only square brackets |
| `ProtocolGenerator+PromptTitle.swift` | The meeting title as the prompt receives it (`promptTitle(from:)`): one line, capped, without a Teams title's organisation and account, nil when nothing names the meeting. `titleWithoutAccount` cuts only the account, for a title that leaves the app |
| `MeetingNotesFailure.swift` | The kind of a meeting-notes failure, decided from the `ProtocolError` case, with the notification's fixed sentence and, for a kind with one remedy, the hint that names it |
| `ClaudeCLIProtocolGenerator.swift` | Claude CLI subprocess protocol generation (`#if !APPSTORE`) |
| `ClaudeCLIProtocolGenerator+SafeMode.swift` | Starts the CLI without the user's own Claude Code customizations (`CLAUDE_CODE_SAFE_MODE=1`) so a protocol run can't pick up their global `CLAUDE.md` or hooks |
| `ClaudeCLIProtocolGenerator+Answer.swift` | Puts the notes together from the messages the Claude CLI prints, without those it replaced |
| `ClaudeCLIProtocolGenerator+SessionPersistence.swift` | Keeps the meeting transcript out of the Claude CLI's own session store (`--no-session-persistence` + auto-memory disabled + empty-folder cleanup) |
| `ClaudeCLIProtocolGenerator+Subprocess.swift` | One run of the CLI: its pipes, stdin delivery and bounded lifetime |
| `ClaudeCLIProtocolGenerator+ToolRestriction.swift` | Starts the CLI with no tools and no MCP servers, since the transcript piped in is untrusted text: `--tools "" --disallowedTools "mcp__*" --safe-mode` when `--help` lists `--safe-mode`, otherwise `--tools ""` + `--strict-mcp-config` |
| `BoundedProcess.swift` | A subprocess run with a time limit: stops it at the deadline or on task cancellation, SIGTERM then SIGKILL |
| `ChildProcess.swift` | What `BoundedProcess` needs of a subprocess; Foundation's `Process` is one, a hook's `DisclaimedProcess` another |
| `ProcessOutput.swift` | Reads a subprocess's stdout/stderr pipes with no thread blocked in a read; each stream ends at EOF or a drain grace after the process exits |
| `OpenAIProtocolGenerator.swift` | OpenAI-compatible API protocol generation (Ollama, LM Studio, etc.) |
| `OpenAIProtocolGenerator+Stream.swift` | Parses the server-sent events of a streamed answer |
| `OpenAIProtocolGenerator+Refusals.swift` | Reads from a server's refusal which request parameter it names, and how much room the context window has left |
| `OpenAIProtocolGenerator+Ollama.swift` | Asks Ollama for the context window it loaded the model with, to notice a transcript it dropped part of |
| `OpenAIProtocolGenerator+LogText.swift` | What the public log may say about a request: a refusal's `type` and `code`, read only as short identifiers so a server's quoted prose (the transcript included) never reaches it, and an endpoint with its user, password and query stripped, any of which can hold a key |
| `CrossOriginRedirectRefuser.swift` | Keeps a custom API key header, and the transcript with it, from following a redirect to another origin |
| `PromptTokenFloor.swift` | The fewest tokens a text can take, to tell from a server's count that it cut the prompt to its context window |
| `StoredKeyProtocolGenerator.swift` | Writes notes with a provider whose API key it reads from the Keychain first, in the background and once per run |
| `UnavailableProviderGenerator.swift` | Stands in for a stored provider this build does not have, or a selected connection that cannot be read: sends nothing and fails |
| `OpenAIConnection.swift` | One saved OpenAI-compatible connection (key in the Keychain) |
| `RecordingSidecar.swift` | Metadata sidecar written next to recordings in record-only mode |
| `RecordingFileSuffix.swift` | Filename suffix constants for dual-source recordings (`_app.wav`, `_mic.wav`, `_mix.wav`) |
| `SilentRecordingMonitor.swift` | Pure state machine detecting fully-silent recordings (both channels below threshold) |
| `PipelineQueue+DigitalSilence.swift` | Warns when the app-audio track, or a single-track recording, is nothing but zeros: read from the file, where 16-bit recordings put anything below about -96 dBFS at exactly 0, so a two-track recording's microphone is left out (a headset muted or gated reads the same) and is instead watched live by `ChannelFaultMonitor` |
| `ChannelHealthMonitor.swift` | Pure state machine for per-channel asymmetric silence detection (one channel live, other dead) — levels + hysteresis, drives the menu-bar tint |
| `ChannelHealthController.swift` | `@Observable` controller polling channel dBFS levels and driving `ChannelHealthMonitor` |
| `RecordingSpaceMonitor.swift` | Warns while a recording runs when the Mac's disk or the output folder's will not hold much more of it, without blocking on a slow volume |
| `RecordingSpaceNeed.swift` | How much disk space a recording takes per second up to the end of its processing, and how long it can go on with what is free |
| `VolumeSpace.swift` | The free space of the volume holding a folder, as macOS reports it for important usage |
| `ChannelHealthController+Alerts.swift` | Notification copy for each capture fault and for a recording that stayed silent, as pure static builders split out of the controller (line cap) |
| `ChannelHealthController+LogLines.swift` | The diagnostics lines `ChannelHealthController` writes, built as pure testable strings, split out of the controller (line cap) |
| `ChannelFaultMonitor.swift` | Pure state machine deciding whether a channel has stopped delivering, from per-buffer ages rather than levels (issue #614) — drives the "Capture Channel Silent" notification, deliberately separate from the level-based tint |
| `PairedImportPanelDelegate.swift` | `NSOpenPanel` delegate + accessory view for paired dual-source file import |
| `PairedRecordingResolver.swift` | Groups recording URLs into dual-source groups (app + mic pairs, singletons) for reimport |
| `AudioCapturing.swift` | The part of `AudioTapLib.AudioCaptureSession` one recording drives — the consumer-side protocol `DualSourceRecorder` depends on |
| `DualSourceRecorder+BuildRecording.swift` | Turning a finished capture session into the files the pipeline consumes, split out of `DualSourceRecorder` |
| `RecordingSource.swift` | What a single recording captures (app PID + mic on/off), replacing an untyped tuple |
| `ManualRecordingInfo.swift` | Info about a manually started recording session, as opposed to one a detector started |
| `ManualRecordingRequest.swift` | What the user asked `WatchingController` to record by hand (app-picker vs. microphone-only) |
| `AppPickerStartState.swift` | Whether the app picker can start a recording, and if not, why |
| `MicrophoneRecordingAvailability.swift` | Whether the menu bar's "Record Microphone" item can start a recording, and if not, why |
| `ConsentDenyList.swift` | Persisted "Never for this app" browser-meeting consent denials (issue #503 follow-up), checked before any followed call |

### Audio Processing

| File | Role |
|------|------|
| `AudioMixer.swift` | Resampling, mixing, echo suppression, WAV I/O |
| `AudioMixer+AssetFallback.swift` | Tier 2 of `AudioMixer.loadAudioAsFloat32`: decodes via `AVAssetReader`, split out of `AudioMixer` (line cap) |
| `AudioMixer+FrameReads.swift` | Reads a span of an `AVAudioFile` a chunk at a time until every requested frame is in, since one `read(into:)` can return short; split out of `AudioMixer` (line cap) |
| `AudioMixerError.swift` | What the mixer and the readers and writers around it throw, with the wording that is safe to log |
| `AudioMixer+Streaming.swift` | Streams a long import's decode + resample incrementally so it never needs one buffer for the whole recording |
| `AudioMixer+TrackCount.swift` | How many audio tracks a file holds, by AVFoundation or, for an ffmpeg-only extension, ffmpeg; every tier of `loadAudioAsFloat32` and the streaming resample read the first track only, since the others are often another language or already a mix of the rest |
| `AudioConstants.swift` | Shared audio pipeline constants (target sample rate) |
| `FFmpegHelper.swift` | ffmpeg CLI detection + 16 kHz mono WAV conversion fallback for file-import formats AVAsset can't decode |
| `FluidVAD.swift` | VAD preprocessing via FluidAudio Silero v6 — silence trimming + `VadSegmentMap` timeline remapping |
| `LiveAudioResampler.swift` | Streams live `LiveAudioBuffer` through `AVAudioConverter` → 16 kHz mono Float32 (feeds `StreamingTranscriber`) |
| `SampleRateDriftDetector.swift` | Watches actual vs declared CATap sample rate (catches USB hot-plug + HFP↔A2DP renegotiation drift) |
| `tools/audiotap/Sources/AppAudioCapture.swift` | CATapDescription + IOProc → ring → FileHandle |
| `tools/audiotap/Sources/AppAudioCapture+PIDTranslation.swift` | Translates PIDs to CoreAudio `AudioObjectID`s (multi-process tap for Electron apps like Teams 2.x) |
| `tools/audiotap/Sources/AppAudioCapture+DebugLogging.swift` | Per-buffer dBFS/RMS logging helpers extracted from `AppAudioCapture` (line-cap split) |
| `tools/audiotap/Sources/AppAudioCapture+LiveSink.swift` | Live-buffer forwarding of the app track into `LiveAudioBuffer` sinks (line-cap split) |
| `tools/audiotap/Sources/AppAudioCapture+AggregateDescription.swift` | The CFDictionary describing the private aggregate device wrapping a process tap (line-cap split from `AppAudioCapture`) |
| `tools/audiotap/Sources/AppAudioCapture+Restart.swift` | Output-device-change restart path: off-main-queue, generation-tagged, deadline-bounded attempts (issue #588; line-cap split) |
| `tools/audiotap/Sources/AppAudioCapture+MissedOutputChange.swift` | Reads the default output again once a tap is in use and rebuilds it if the output changed while it was being built |
| `tools/audiotap/Sources/AppAudioCapture+Stop.swift` | The end of the app capture: waits a bounded time for the track's file, whose writer then finishes and closes it |
| `tools/audiotap/Sources/UnfinishedTrack.swift` | A track of a stopped recording whose last audio is not in its file yet, for whoever has to wait for it |
| `tools/audiotap/Sources/AppAudioCapture+SettledStart.swift` | First tap start beside a Bluetooth microphone: waits off the main thread for the output to settle (issue #693) |
| `tools/audiotap/Sources/OutputRouteSettle.swift` | When a Bluetooth output counts as settled: pure rule over its device, transport and rates |
| `tools/audiotap/Sources/AppAudioCapture+RateQueries.swift` | The sample-rate property queries and the priority ladder between them, split out of `AppAudioCapture` (line cap) |
| `tools/audiotap/Sources/AppAudioCapture+TapBuffer.swift` | Which buffer of the aggregate device's input carries the process tap (issue #803) |
| `tools/audiotap/Sources/AppAudioCapture+SilentTrackDiagnostics.swift` | Log call sites for the silent-track instrumentation (issue #672), split from `AppAudioCapture` (line cap) |
| `tools/audiotap/Sources/AppAudioCapture+SilentTrackWatchdog.swift` | The opt-in silent-track watchdog (issue #672 part 2): rebuilds the tap once the app track has sat at exact zeros past `SilentTrackWatchdogPolicy`'s trigger |
| `tools/audiotap/Sources/SilentTrackObserver.swift` | Notices when the app track enters and leaves a run of exact zeros while buffers keep arriving, so the transition lands in the log, not just the end state (issue #672) |
| `tools/audiotap/Sources/SilentTrackDiagnostics.swift` | Owns the queue, re-entrancy guard and observer state the silent-track instrumentation needs that a value type can't hold |
| `tools/audiotap/Sources/SilentTrackWatchdogPolicy.swift` | Decides when a run of exact zeros (or a tap that never delivered a first buffer, issue #693) is worth rebuilding the tap for, how often, and when to stop trying |
| `tools/audiotap/Sources/SilentTrackWatchdogLimits.swift` | The silent-track watchdog's limits, public so user-facing copy names the values the policy enforces rather than restating them |
| `tools/audiotap/Sources/NoFirstBufferProbeSchedule.swift` | When an app-audio capture that has delivered nothing is probed, and what the resulting diagnostic line says |
| `tools/audiotap/Sources/ProcessOutputState.swift` | What a tapped process's CoreAudio object says about its own output (issue #672) |
| `tools/audiotap/Sources/DroppedHelperState.swift` | Whether a helper `ChromiumHelperFilter` left out of the tap runs output, read by the silent-track probes and kept apart from the tapped processes (issue #1096) |
| `tools/audiotap/Sources/AudioProcessObject.swift` | One entry of Core Audio's process object list: object, pid, bundle ID |
| `tools/audiotap/Sources/AppAudioCapture+ProcessTap.swift` | Creates the process tap, once more without the call audio process if macOS refuses it (issue #1148) |
| `tools/audiotap/Sources/CallAudioProcessLookup.swift` | Finds the processes outside an app that carry its call audio, by bundle ID, at every tap build (issue #1148) |
| `tools/audiotap/Sources/CallAudioProcessWatch.swift` | Listens for changes of the process list during a recording, for a call audio process that appears late |
| `tools/audiotap/Sources/AppAudioCapture+CallAudio.swift` | Rebuilds the tap for such a process, and logs a tap's first buffer (issue #1148) |
| `tools/audiotap/Sources/MissedCallPolicy.swift` | Decides whether a capture that has delivered nothing misses a call another process carries, and reads the evidence (issue #1148) |
| `tools/audiotap/Sources/AppAudioCapture+MissedCall.swift` | Asks that policy at the no-first-buffer probes, and every 40 s while a call is suspected or reported; the session's `appUntappedCalls` |
| `tools/audiotap/Sources/TappedProcess.swift` | One process the tap was built from, kept so its state can be read again later |
| `tools/audiotap/Sources/AggregateRunState.swift` | What the aggregate device says about itself and which output device it is bound to (issue #693), since `AudioDeviceStart` returning `noErr` says the object exists, not that IO is running |
| `tools/audiotap/Sources/DeliveredRateTracker.swift` | Measures the rate the tap is actually delivering, so a device that renegotiates its nominal rate in place (without a default-device change) is still followed (issue #673) |
| `tools/audiotap/Sources/TapIOTiming.swift` | How much of the app track was filled with silence and how long the IO callbacks took, came late, or waited for the writer, for the `App audio IO` log lines |
| `tools/audiotap/Sources/AppTapSession.swift` | Owns one tap attempt's HAL resources (tap, aggregate device, IOProc) and their release ordering, injectable for testing without hardware |
| `tools/audiotap/Sources/MicCaptureHandler.swift` | Microphone → WAV |
| `tools/audiotap/Sources/MicCaptureError.swift` | Why the microphone capture could not start: no input device, a hardware format CoreAudio reports as invalid, or the first engine start not returning within its deadline (issue #778) |
| `tools/audiotap/Sources/MicCaptureHandler+Restart.swift` | Mic-side device-change restart path: off-main-queue, generation-tagged, deadline-bounded attempts (issue #588; same pattern as `AppAudioCapture+Restart`) |
| `tools/audiotap/Sources/MicCaptureHandler+FirstStart.swift` | The first engine start under a deadline (issue #778), since bringing up an engine can loop inside AVFAudio and never return |
| `tools/audiotap/Sources/MicCaptureHandler+Recovery.swift` | Recovery of a first start that missed its deadline and then came back (issue #1092): one new attempt on a fresh engine, once the app tap in place has delivered |
| `tools/audiotap/Sources/MicCaptureHandler+OutputFile.swift` | Creation of the microphone's WAV, owner-only before anything is published, and removal of one only a stale attempt created |
| `tools/audiotap/Sources/MicCaptureHandler+Mute.swift` | Silences/restores the track from the next buffer on without reopening the input, which is what can wedge a Bluetooth headset (issues #693, #588) |
| `tools/audiotap/Sources/MicCaptureHandler+Progress.swift` | Whether the microphone capture is getting anywhere, main-queue only like `session` |
| `tools/audiotap/Sources/MicCaptureHandler+DebugFault.swift` | Debug fault injection for the e2e lanes (issues #379, #724/#706), split from `MicCaptureHandler` (line cap); inert unless the fault-injection build enables it |
| `tools/audiotap/Sources/MicCaptureHandler+ChannelDiagnostics.swift` | The raw-array state and diagnostics of a session that takes the explicit channel-0 path (issue #1090): latches whether the recording ever entered it, applies the session's `MicRawArrayGain` to channel 0 and publishes the boosted level, and logs the channel-0 and raw-channel-levels lines |
| `tools/audiotap/Sources/MicChannelLevelProbe.swift` | Per-channel RMS of the raw mic tap buffer over the first 3 s of a channel-0 session (issue #1090), since channel 0 alone cannot tell a quiet array element from a quiet room; also the unconditional channel-0 and raw-channel-levels log lines |
| `tools/audiotap/Sources/MicRawArrayDetector.swift` | Recognises the built-in mic's voice-processing raw array state (issue #1090) by transport type and a 3-channel format, since another app's voice processing cannot be read or switched off through a public API |
| `tools/audiotap/Sources/MicRawArrayGain.swift` | Makeup gain for the built-in mic's raw array state (issue #1090), applied to channel 0 before it is quantised to 16 bits: adapts toward a target speech level only on speech-like windows above a rolling noise estimate, slews at a bounded rate, holds in silence and while muted, and limits peaks sample by sample; realtime-safe, one instance per engine session, no allocation or lock wait in `process` |
| `tools/audiotap/Sources/MicRawArrayGainMemory.swift` | The gain a raw-array session earned per input device, kept for the rest of the recording (`MicRawArrayGainMemory`) and handed to the app to remember across recordings (`MicRawArraySettledGain`); `MicRawArrayGainTracker` builds each session's starting gain from it and collects what the session earned when it ends |
| `tools/audiotap/Sources/MicCaptureStall.swift` | The microphone's stall as the capture layer reports it (issues #724, #706): released after going without audio for the whole budget |
| `tools/audiotap/Sources/MicCaptureProgressPolicy.swift` | What a microphone capture that has not delivered should do next |
| `tools/audiotap/Sources/MicCaptureHandler+Delivery.swift` | The delivery watch (issue #1107): reads what `MicDeliveryMonitor` saw since the last progress check, asks `MicDeliveryPolicy` whether to rebuild, keep or give up, and logs or reports accordingly; the last rebuild before a bound falls back to the system default input with a configured microphone left in place |
| `tools/audiotap/Sources/MicDeliveryMonitor.swift` | Follows one engine's buffers for a rate it was not started for and runs of exact zeros (issue #1107), from their own host-time stamps on the render thread; `MicDeliveryPolicy` decides whether that rebuilds, bounded by rebuilds in a row and per recording so a wedge-prone bring-up cannot loop forever, and `MicDeliveryWatch` holds the per-recording state `judgeDelivery` acts on |
| `tools/audiotap/Sources/MicMuteTimeline.swift` | When the microphone was muted, in seconds of the written track; saved at each toggle so recovery can close a mute left open by a crash |
| `tools/audiotap/Sources/MicMuteSchedule.swift` | Which captured samples a mute covers, by capture time, for a track written later than it is captured |
| `tools/audiotap/Sources/MicInputSession.swift` | The microphone read by an IO proc on its device: bring-up, device changes and the teardown order; one session = one opened input, discarded and rebuilt on restart |
| `tools/audiotap/Sources/AppTapIntake.swift` | The ring between the app tap's IO proc and the write queue, and the thread that empties it |
| `tools/audiotap/Sources/CMicInput/` | C module with the realtime side of both captures: the IO proc, the sample ring, and the gate that proves its callbacks are over |
| `tools/audiotap/Sources/MicInputWorker.swift` | The thread between the ring and the tap block |
| `tools/audiotap/Sources/MicInputAssembler.swift` | Joins IO proc callbacks into blocks of about 100 ms without a gap in them |
| `tools/audiotap/Sources/MicInputFormat.swift` | The `AVAudioFormat` a device's input streams are handed on as |
| `tools/audiotap/Sources/MicInputHAL.swift`, `MicInputHAL+System.swift` | Every CoreAudio call the session makes, as closures a test can script, and the real ones |
| `tools/audiotap/Sources/MicInputListeners.swift` | Property listeners whose late notifications reach nobody |
| `tools/audiotap/Sources/MicInputProbe.swift` | The default input opened only to learn whether audio arrives, for the app's permission check |
| `tools/audiotap/Sources/MicInputSource.swift` | Which session the recorder uses; a fault-injection build can switch back to the engine |
| `tools/audiotap/Sources/MicEngineSession.swift` | The protocol `MicCaptureHandler` drives its input through, and the former `AVAudioEngine` input behind it, kept for comparison in fault-injection builds |
| `tools/audiotap/Sources/MicConfigurationChangePolicy.swift` | Whether a configuration change on a pinned microphone engine has to restart it (issues #706, #724) |
| `tools/audiotap/Sources/MicDevicePinOutcome.swift` | What came of recording from the configured device, as its own type rather than a raw `OSStatus` |
| `tools/audiotap/Sources/MicInputDevice.swift` | The input device the microphone diagnostics actually name, which may differ from the system default |
| `tools/audiotap/Sources/DefaultInputListenerRegistrar.swift` | Registers/removes the mic handler's listeners for default-input and device-list changes, as a seam so a test can watch them without reaching a real device, and the app track's for the default output and the process list |
| `tools/audiotap/Sources/MicCaptureHandler+DeviceReturn.swift` | Goes back to the configured microphone once it can be opened again, looked for repeatedly while it is missing and at once when the device list changes; the look runs on a queue of its own since the HAL read can block as long as Core Audio is stuck (issue #588), and a doubling pause after a failed return keeps a headset that comes and goes from cutting the recording each time |
| `tools/audiotap/Sources/MicChannelMap.swift` | Decides when a discrete multi-channel mic input needs an explicit converter `channelMap` — `AVAudioConverter`'s implicit downmix silently writes digital silence for most non-stereo layouts |
| `tools/audiotap/Sources/MicConverterFactory.swift` | Builds the tap → WAV converter for one mic capture, applying `MicChannelMap`'s explicit channel selection when needed |
| `tools/audiotap/Sources/AudioCaptureSession.swift` | Orchestrator (start/stop, computes micDelay) |
| `tools/audiotap/Sources/AudioCaptureConfiguration.swift` | What one capture records and how — the single list a new capture option is added to |
| `tools/audiotap/Sources/LiveOnlyChannels.swift` | The channels a caption-only capture opens for its live sinks, writing no file |
| `tools/audiotap/Sources/AudioCaptureResult.swift` | Result struct |
| `tools/audiotap/Sources/LiveAudioBuffer.swift` | Real-time audio sample snapshot yielded from capture callbacks (app track's write queue + microphone tap block) |
| `tools/audiotap/Sources/CurrentLevel.swift` | Pure function: dBFS level read with staleness decay (stale tap → silence) |
| `tools/audiotap/Sources/LevelPublisher.swift` | Cross-thread dBFS slot: audio callback writes, UI thread reads |
| `tools/audiotap/Sources/AppNoiseFloorSensor.swift` | Rolling 120 s share of app-tap samples in buffers below one 16-bit step; raises a flag at 90%, clears at 50% (issue #699). Warning only: feeds `ChannelFaultMonitor`'s `noiseFloor` fault, never the shared energy definition or the tap itself |
| `tools/audiotap/Sources/ChannelSignalAges.swift` | How long ago a channel last delivered a buffer, and last delivered one carrying signal — a single dBFS reading can't tell "dead", "muted", and "quiet room" apart, ages can (feeds `ChannelFaultMonitor`) |
| `tools/audiotap/Sources/DebugRMSReporter.swift` | Throttled RMS accumulator/reporter for audio debug logging |
| `tools/audiotap/Sources/Helpers.swift` | `machTicksToSeconds`, `getDefaultOutputDeviceUID`, `writeAllToFileHandle` |
| `tools/audiotap/Sources/MicRestartPolicy.swift` | Pure decision logic for mic engine restart on device change |
| `tools/audiotap/Sources/CaptureRestartRetryPolicy.swift` | Retry/backoff policy for a failed capture restart, shared by both the app-audio and mic channels (issue #379) |
| `tools/audiotap/Sources/RestartArbiter.swift` | Bounds how long a *single* restart attempt may run — generation-tagged so a wedged attempt that eventually returns is rejected rather than adopted, and forbids output-file creation forever once timed out (issue #588) |
| `tools/audiotap/Sources/OutputDeviceChangeCoordinator.swift` | State machine for output device change + tap restart flow |
| `tools/audiotap/Sources/ProcessTreeEnumerator.swift` | Enumerates all PIDs under an `.app` bundle (Electron/Teams child-process support) |
| `tools/audiotap/Sources/ProcessResponsibility.swift` | Groups a helper process with the app macOS holds *responsible* for it — needed for Safari, whose call audio comes from WebKit XPC services outside `Safari.app` rather than child processes under its bundle (issue #524); private symbol via `dlsym`, so it is `nil` under `APPSTORE` |
| `tools/audiotap/Sources/ChromiumHelperFilter.swift` | Keeps a Chromium/Electron app's audio service (`--utility-sub-type=audio.mojom.AudioService`) in the tap set and drops its other helpers, keeping renderers too when the caller asks (stable Discord, whose renderer ran input and output for a whole measured call); tapping the video-capture service alongside stalled the tap before its first IO cycle (issue #791). Leaves the set alone when no audio service is found |
| `tools/audiotap/Sources/ProcessArguments.swift` | Reads another process's argv via `KERN_PROCARGS2` (pure parser + live sysctl reader); empty when the kernel will not say, which every caller reads as "no opinion" |
| `tools/audiotap/Sources/SystemSettingsPaths.swift` | User-facing System Settings navigation paths (e.g. Screen Recording pane, renamed in macOS 15), kept in one place so the tap-error hint, permission UI, and channel-health notification name it identically |
| `tools/audiotap/Sources/SampleRateQuery.swift` | Pure functions for sample rate detection and cross-validation |
| `tools/audiotap/Sources/AVAudioNode+SafeInstallTap.swift` | Safe `installTapOnBus` wrapper catching `NSException` via `CExceptionCatcher` (issue #379) |
| `tools/audiotap/Sources/AppAudioCapture+Resampling.swift` | Capture-time resampling for CATap buffers (line-cap split from `AppAudioCapture`) |
| `tools/audiotap/Sources/AppTrackWriter.swift` | Writes the app track's file and moves past what a failed write lost, so the track stays aligned |
| `tools/audiotap/Sources/AVAudioFile+WriteAll.swift` | Writes a buffer of the microphone track and says how much of it landed, which `AVAudioFile` itself does not |
| `tools/audiotap/Sources/TrackOutageLog.swift` | Reports each stretch in which a track could not be written once, at its start and its end |
| `tools/audiotap/Sources/AppAudioCapture+TapError.swift` | Tap-creation error mapping (line-cap split from `AppAudioCapture`) |
| `tools/audiotap/Sources/AppAudioCapture+Levels.swift` | The level, signal-age and noise-floor getters the channel-health poll reads (line-cap split from `AppAudioCapture`) |
| `tools/audiotap/Sources/Error+LogText.swift` | What a public log line may say about an error: the text of the package's own, domain and code of any other |
| `tools/audiotap/Sources/CExceptionCatcher/` | Obj-C module catching AVFoundation `NSException` from `installTapOnBus` |
| `tools/audiotap/Sources/DebugTapFault.swift` | Fault-injection config for mic device-change E2E to verify NSException recovery |
| `tools/audiotap/Sources/MicCaptureHandler+Stop.swift` | The end of the microphone track: waits a bounded time for the file, which is otherwise finished and closed when the disk answers |
| `tools/audiotap/Sources/MicCaptureHandler+Timeline.swift` | Timeline tracking for `MicCaptureHandler` across device-change restarts |
| `tools/audiotap/Sources/MicCaptureHandler+SumOfSquares.swift` | Per-buffer sums of squares for the microphone's debug RMS line (line-cap split from `MicCaptureHandler`) |
| `tools/audiotap/Sources/MicCaptureHandler+Events.swift` | What the microphone's decision points record in the capture event log |
| `tools/audiotap/Sources/CaptureEventLog.swift` | The per-recording capture event log (issue #1108): typed events, a bounded ring, device tokens |
| `tools/audiotap/Sources/Logger.swift` | Capture-library logger named `Logger`: unified log plus `AudioTapLogSink` when the app has installed one |
| `tools/audiotap/Sources/StreamingMonoResampler.swift` | Streaming mono resampler for the live 16 kHz audio path |
| `tools/audiotap/Sources/TapFormatResolver.swift` | Derives mic tap format from hardware format (prevents installTap channel-count mismatch) |
| `tools/audiotap/Sources/TimelineAnchor.swift` | Wall-clock timeline anchor across device-change restarts (keeps track aligned to real time) |

### Support

| File | Role |
|------|------|
| `TranscriberStatus.swift` | Status + state enum models |
| `AppPaths.swift` | Centralized path constants (ipcDir, dataDir, logSubsystem, speakersDB) |
| `AXHelper.swift` | Shared accessibility API helper (used by ParticipantReader) |
| `GlobalHotkey.swift` | A key combination that works while another app is frontmost: the stored shape `AppSettings` persists |
| `GlobalHotkey+Keyboard.swift` | Capturing a combination from a key event, the conflict rules, and the Carbon registrar that holds the mic-mute shortcut (needs no permission) |
| `NotificationManager.swift` | macOS notifications |
| `SilentNotifier.swift` | No-op notifier for CLI targets and tests that don't need notifications |
| `NotificationUrgency.swift` | How urgently a notification must reach the user — two cases (vs. the five `UNNotificationInterruptionLevel` offers) mapped to whether a given notification should pierce Focus |
| `NotificationScheduling.swift` | Port over the `UNUserNotificationCenter` slice `NotificationManager` uses, so posting/registration is testable against a fake scheduler |
| `NotificationRingBuffer.swift` | Bounded, thread-safe log of recently-posted notifications (`#if !APPSTORE`) |
| `DateFormatter+FilenameStamp.swift` | `DateFormatter` pinned to Gregorian calendar + POSIX locale for filename timestamp stamps |
| `StoredAPIKey.swift` | An API key read and saved without waiting for the Keychain, with one read for everyone who asks meanwhile |
| `KeychainHelper.swift` | `KeychainAccess`, the Keychain calls `AppSettings` is given (tests pass a stand-in), and their implementation over the Security framework |
| `RecognitionStats.swift` | Recognition event model + `recognition_log.jsonl` reader/writer — backs `RecognitionStatsView` |
| `Permissions.swift` | Mic/accessibility permissions, project root detection |
| `PermissionRow.swift` | Permission status row UI component (icon, detail, help popover, link to its page in System Settings while it is missing) |
| `PermissionHealthCheck.swift` | TCC verdict + live probe → `PermissionStatus`; drives exclamation badge overlay |
| `PermissionNeeds.swift` | Which permissions the settings make use of; the rest are not reported as problems |
| `PermissionHooks.swift` | The six permission questions the health check and a start of watching or recording ask macOS, in one seam so a test of the whole `AppState` can stand in for all six; some open the microphone or raise a system prompt |
| `PermissionHealthCheck+MicProbeDeadline.swift` | The microphone permission probe: opens the default input through `MicInputProbe`, waits for audio, and bounds the opening, which can wait for good on a stuck audio server (issue #778) |
| `PermissionProblem+Texts.swift` | What the user is told about a permission: the notification's title and text, and why a recording was refused |
| `NotificationVisibility.swift` | What the notification centre will actually *do* with a posted notification (alert style, Time Sensitive, scheduled delivery) — authorisation alone can read `.authorized` while the prompt never shows |
| `ParticipantReader.swift` | Teams participant extraction via Accessibility API |
| `DebugRPCServer.swift` | Embedded HTTP RPC server core (routing, auth) for shell-driven inspection. `#if !APPSTORE`, opt-in via Settings → Integrations → Local Automation API or `MEETINGTRANSCRIBER_DEBUG_RPC=1`. Bearer-token + Origin reject; binds 127.0.0.1 only. Endpoint handlers split into companion files below (line-cap) |
| `RPCConnectionReader.swift` | Reads one `DebugRPCServer` connection from accept to close: the head up to 64 KiB, a request within that read whole and routed, anything else refused without routing and drained rather than reset so the client can read its status; admits `POST /v1/upload` on the main actor and streams its body straight to the sink, never into memory. An idle timer and a head deadline bound a connection without progress; a plain actor entered from each transport callback, since a queue-backed actor needs the macOS 15 isolation check the app's macOS 14 floor does not have |
| `RPCRequestFraming.swift` | Pure framing decisions for one connection: where the head ends (`HeadAccumulator`), and, checked in an order that tells a caller without the token nothing about the limits, whether to read a request into memory, stream `POST /v1/upload`'s body to a file, or reject it (411/400/413) — no socket here, so every rule is tested without a connection |
| `DebugRPCServer+V1.swift` | `/v1` versioned automation API routing + response envelopes (`POST /v1/transcribe`, `/v1/jobs`, naming, `/v1/watch`, `/v1/record`, `/v1/mic-mute`, `/v1/captions`) |
| `DebugRPCServer+Metrics.swift` | `GET /metrics` handler — cumulative CPU/RAM/instruction counters via `proc_pid_rusage` |
| `DebugRPCServer+Screenshot.swift` | `GET /screenshot` handler (PNG of the largest visible window via ScreenCaptureKit) |
| `DebugRPCServer+UITree.swift` | `GET /ui/tree` handler — read-only accessibility tree of an allowlisted window |
| `DebugRPCServer+UIPress.swift` | `POST /ui/press` handler — presses an allowlisted control via in-process `AXUIElementPerformAction`, or via `MouseInjection` when `"via":"click"` is requested |
| `DebugRPCServer+UIType.swift` | `POST /ui/type` handler — types into an allowlisted plain-text field via `KeyboardInjection` |
| `DebugRPCServer+AXElement.swift` | Shared self-pid `AXUIElement` tree walk backing `/ui/tree` and `/ui/press` |
| `DebugRPCServer+Log.swift` | `GET /log` handler: the app's own recent log entries from `DiagnosticLogStore`, read off the main actor, one read at a time |
| `DebugRPCServer+MeetingNotes.swift` | `POST /v1/jobs/<id>/notes/retry`, `POST /v1/jobs/notes/retry` and `POST /v1/jobs/notes/generate`, wired through `MeetingNotesActions` |
| `CaptionsRPCActions.swift` | What the `/v1/captions` routes do, wired to `StandaloneCaptionsController` in `AppState+RPC.swift` |
| `DebugRPCServer+Upload.swift` | `POST /v1/upload?filename=<name>`: admits a file by its head before any body byte is stored (400/415/429/507/500), streams its body through `RPCConnectionReader` straight to `UploadStore` so it never passes through memory or the main actor, and answers an upload ID; `/v1/jobs` and `/v1/transcribe` turn an ID into a job through the same `UploadActions` seam, and a sweep on listener bind deletes an earlier server's leftover uploads no unfinished job names |
| `UploadStore.swift` | The uploads of one `DebugRPCServer`: admission (type, size, in-flight and folder limits), unused uploads by a 32-hex-character ID nobody can turn into a path, and the start sweep; one per server, so an ID is as short-lived as the token. `FileUploadSink` writes `<id>.<ext>.part`, 0600 and `O_EXCL`, renamed to `<id>.<ext>` when complete |
| `HookPayload.swift` | The JSON object a hook reads, a public contract with its own version; see `docs/architecture/hooks.md` |
| `HookDispatcher.swift` | A queue per hook in memory: order, limit, failures, Run Again, consent checked at every start, one notification per series of failures |
| `HookRunner.swift` | Starts a hook over `BoundedProcess` with a fixed environment and a ten-minute limit; the rules are in `docs/architecture/hooks.md` |
| `DisclaimedProcess.swift` | The start itself, by `posix_spawn`: a program responsible for itself, so without the app's privacy permissions, or no start at all |
| `HookFileCopy.swift` | A file a hook finds in its working folder: its path there, where it is copied from, and whether that can be done |
| `HookFolderOwner.swift` | The process a run's working folder is there for, written on the folder, so that only abandoned ones are removed |
| `HookWorkspace.swift` | One run's working folder with the copies of the files, a large recording as a clone, its input and its bounded standard error, both files that are already unlinked |
| `HookCopying.swift` | Makes those copies on a thread of its own under the ten-minute limit, so that a volume that stopped answering does not hold a hook |
| `HookFileProblem.swift` | Why a file is not started as a hook: file type, mode and owner, checked before every start |
| `HookRun.swift` | How one start of a hook ended, with the text for the user and the log |
| `RPCServerEvent.swift` | What a server tells its owner: listening, or failed and why |
| `SpeakerDBActions.swift` | Outcome and closure types of the speaker-DB `/action/*` routes (line-cap split from `DebugRPCServer.swift`) |
| `DebugRPCServer+SettingsWindow.swift` | `POST /action/openSettings` and `/action/closeSettings`: mirrors the menu bar's `.showSettings`/`.closeSettings` notifications; closing no-ops when the window is not open |
| `KeyboardInjection.swift` | Types text into the app's own UI via posted key events (not an AX set-value, which wouldn't fire a SwiftUI `TextField` binding) — backs `POST /ui/type` |
| `MouseInjection.swift` | Clicks a point in the app's own UI via posted mouse events (real hit-testing, unlike some `kAXPressAction` controls that report success without effect) — backs `POST /ui/press` `"via":"click"` |
| `HTTPRequest.swift` | Minimal HTTP/1.1 request parsing for `DebugRPCServer` (pure value type, line-cap split) |
| `HTTPResponse.swift` | Minimal HTTP/1.1 response serialization for `DebugRPCServer` (pure value type, line-cap split) |
| `RPCResourceMetrics.swift` | JSON-serializable resource-usage snapshot of the running process, backs `GET /metrics` |
| `JobStatusDTO.swift` | Wire + persisted shape for `GET /v1/jobs` and `GET /v1/jobs/<id>` (live or terminal job status, result paths, finish time, and optional Notion page details) |
| `EchoDetectionDTO.swift` | The echo verdict in machine-readable form and what was done about it, on `JobStatusDTO.echo` and the persisted job |
| `NamingStatusDTO.swift` | Wire shape for `GET /v1/jobs/<id>/naming` — per-speaker auto-name suggestion + speaking time + participants |
| `IdempotencyStore.swift` | Bounded FIFO map of `Idempotency-Key` → created job IDs for the `/v1` enqueue routes |
| `TerminalJobStore.swift` | File-backed store of recent finished-job statuses (survives queue reaping + app restart) |
| `AppSettings+WatchedApps.swift` | The rows of Apps to Watch, the choice per app as a view of what is stored, and what adding or removing an app does to it |
| `BuiltInCallApp.swift` | The native call apps with a row of their own: setting, detection pattern and stored switch |
| `AppSettings+RPC.swift` | Builds the read-only settings projection for the debug RPC `/state` endpoint |
| `AppState+RPC.swift` | Builds `RPCStateSnapshot` from live `AppState` for the `/state` endpoint; the server gets it encoded, as `Data`, and knows none of its fields (`#if !APPSTORE`) |
| `RPCStateSnapshot.swift` | JSON-serializable RPC state snapshot type (`#if !APPSTORE`) |
| `RPCStateSnapshot+ChannelHealth.swift` | Its `channelHealth` object: capture faults, levels, signal ages, stall and give-up counts (`#if !APPSTORE`) |
| `RPCStateSnapshot+CaptureEvents.swift` | One entry of `channelHealth.events`, the recording's capture event log flattened for JSON (`#if !APPSTORE`) |
| `Bundle+AppVersion.swift` | Bundle extension: `appVersion` + `gitCommitHash` from `Info.plist` |
| `DiagnosticExporter.swift` | Writes a shareable `.log` file from the daily log files, or from the lines in memory when they have none (Settings → Diagnostics → Export Diagnostics) |
| `PersistentDiagnosticLog.swift` | Daily diagnostic log files, retention cleanup, and leftover `log stream` orphan reaping |
| `DiagnosticLogStore.swift` | In-process diagnostic log buffer and file writer; does not need admin rights or `OSLogStore` |
| `AppLogger.swift` | App logger that writes to the unified log and to `DiagnosticLogStore` |
| `Logger.swift` | Module `typealias Logger = AppLogger` (or `Core.AppLogger`) so call sites keep the name `Logger` |
| `DiagnosticLogMessage.swift` | Log-line interpolation that keeps os_log privacy and stores hidden values as `<private>` |
| `DiagnosticsLogging.swift` | Seam for where a component writes the diagnostics lines a field report is triaged from, so a test can assert a line was written at its claimed call site |
| `Error+LogText.swift` | `error.logText`, what a public log line may say about an error, and `LogSafeError`, the promise that lets a type show its own text there |
| `String+LogRedaction.swift` | String extensions: `.pseudonymized` (SHA-256 4-hex prefix) and `.redactedName` for log privacy |
| `FileManager+OwnerOnly.swift` | `FileManager` extension: owner-only file permission constant (`rw-------`) as single source of truth, and the write that gives a file this mode from its creation on |
| `UserDefaults+Bool.swift` | Reads a stored flag tolerantly (`defaults write`'s untyped "1"/"yes"/"true" strings count), unlike a plain `object(forKey:) as? Bool` cast (issue #814) |
| `SecurityScopeAccess.swift` | Opens and closes security-scoped access to a user-picked folder, always on the bookmark-resolved root URL, never on a URL derived or rebuilt from it |
| `InFlightCounter.swift` | Counts work handed to tasks of its own and waits, with a deadline, until none is left |
| `KeyedSerialGate.swift` | Runs async bodies that share a key one at a time; a waiter runs its own body afterwards (unlike `SingleFlight`, it does not take the running one's outcome) |
| `SingleFlight.swift` | Single-flight async deduplication coordinator (concurrent callers await one shared run and receive its outcome) |
| `RPCServerController.swift` | `@Observable` controller owning `DebugRPCServer` lifecycle, its restarts after a failure and the status Settings shows (`#if !APPSTORE`, wired by `AppState`) |
| `PermissionsController.swift` | `@Observable` controller for permission health checks (wired by `AppState`, re-runs on activation) |

### Companion CLIs

| Path | Role |
|------|------|
| `tools/mt-cli/` | Thin Swift client for `DebugRPCServer`. Subcommands: `state`, `healthz`, `screenshot`, `open-settings`, `close-settings`, `confirm-browser-consent`, `wav-verdict`, `seed-speaker`, `rename-speaker`, `delete-speaker`, `merge-speakers`, `ui-tree`, `ui-press`, `watch`, `record`, `log`. Reads token from `~/Library/Application Support/MeetingTranscriber/.rpc-token`. Skill doc at `tools/mt-cli/skill.md`. |
| `tools/meeting-simulator/` | Test fixture: spawns a fake meeting window for E2E detection tests |

---

## State Machine

```
WatchLoop:     idle → watching → recording → watching (enqueues PipelineJob)
PipelineQueue: waiting → transcribing → [diarizing] → generatingProtocol → done (Notion export runs in the background; 60s auto-remove after any pending export, deferred while a native menu is open)
                                                                            ↳ error
```

**Transitions** are observable via `WatchLoop.state` and `PipelineQueue.jobs`, triggering:
- Menu bar icon/label updates
- macOS notifications (recording started, protocol ready, error)

### Menu Bar Icon Animations

`BadgeKind.compute(watchLoopActive:watchLoopState:transcriberState:activeJobState:updateAvailable:permissionProblem:consentPending:standaloneCaptions:)` is the pure function that maps the combined `WatchLoop` + pipeline state into one of `BadgeKind.inactive | .recording | .transcribing | .diarizing | .processing | .userAction | .done | .error | .updateAvailable | .captioning`. `MenuBarIcon.image(badge:animationFrame:permissionOverlay:recordOnlyOverlay:micSilentOverlay:appSilentOverlay:micMutedOverlay:)` then renders the matching animation frame.

`MenuBarIconAnimator` advances the frame every 0.4 s while the badge is animated, also with the app's menu open; for a static badge it schedules nothing. The app owns it and `AnimatedMenuBarIcon` runs it in a `.task(id: badge)`. Of several runs at once (a label rebuilt or shown twice) one advances the frame and another takes over when it ends. It is a main-actor task that sleeps, not a timer, and has to stay one: menu tracking runs the main loop in event-tracking mode, where a `.default` timer stands still, and a `.common` timer calls its main-actor closure straight from the run loop, which is where the app crashed with the menu open (issue #451). Measured on macOS 27.3, in a program without any menu: after an Objective-C exception had unwound through a Swift job and been swallowed, such a closure faulted in the executor check with the signature of #451, a timer block with `MainActor.assumeIsolated` trapped, and ticks inside a task did not fault. Without that exception the closure ticked in event-tracking mode without a fault. The cause in #451 is not known: the probe's fault came outside event-tracking mode, so it does not explain why the `.default` mode helped, and the other candidate is a bug in the runtime itself, as suspected in the report swiftlang/swift#89197. That SwiftUI redraws the status item's label while its menu is open was seen on macOS 27.3; older versions were not tried.

| State | GIF | Triggered by | Code path |
|-------|-----|--------------|-----------|
| **Idle** | <img src="menu-bar-idle.gif" width="60"> | `WatchLoop.state == .idle / .watching` and `PipelineQueue` empty | `BadgeKind.inactive` |
| **Recording** | <img src="menu-bar-recording.gif" width="60"> | `WatchLoop.state == .recording` (waveform bars bounce) | `BadgeKind.recording` |
| **Transcribing** | <img src="menu-bar-transcribing.gif" width="60"> | `PipelineJob.state == .transcribing` or `TranscriberState.recordingDone` (bars morph into text glyphs) | `BadgeKind.transcribing` |
| **Diarizing** | <img src="menu-bar-diarizing.gif" width="60"> | `PipelineJob.state == .diarizing` (bars split into colored speaker groups) | `BadgeKind.diarizing` |
| **Protocol** | <img src="menu-bar-protocol.gif" width="60"> | `PipelineJob.state == .generatingProtocol` (lines appear sequentially) | `BadgeKind.processing` |
| **Live captions** | | Standalone live captions capturing, no recording (static bars, two subtitle lines in the corner); outranks a queued job | `BadgeKind.captioning` |

The icon is rendered as a SwiftUI `Image` template (auto-tinted by AppKit for light/dark mode) **unless** an overlay applies: overlays force non-template rendering to keep the colored badge intact. The error badge is non-template for the same reason. AppKit does not tint a non-template image, so its bars are drawn black or white by the image's drawing handler, from the appearance it is drawn in. That is the menu bar's own appearance, which can be dark while the app is light.

### Permission problem badge

<p>
<img src="menu-bar-permission.gif" width="80" alt="Permission problem badge">
</p>

A red circle with a white "!" is composited in the bottom-right corner by `MenuBarIcon.drawExclamationBadge` whenever `PermissionHealthCheck` reports a permission the settings make use of (`PermissionNeeds`) as `.denied` or `.broken`, or a Mac without an input device. The overlay sits **on top of whatever primary state animation** is currently active — the user still sees what the app is doing while being told something is wrong. See "Permission health check + badge overlay" below for the full health-check semantics.

### Record-only mode badge

<p>
<img src="menu-bar-record-only.gif" width="80" alt="Record-only mode">
</p>

A persistent small red dot in the bottom-right corner indicates that **Record-only mode** is enabled (`AppSettings.recordOnly == true`). In this mode a stop (`WatchLoop.stopAndEnqueue`) moves dual-source WAVs into `<outputDir>/recordings/` together with a `<basename>_meta.json` `RecordingSidecar` and skips the entire post-processing pipeline (VAD, transcription, diarization, protocol). Intended for fleet topologies where macOS clients capture and a separate machine (e.g. a Linux GPU host via Syncthing) processes the audio. The sidecar's `trigger` field (`auto` | `manual`, schema version 2) tells that consumer which call site produced the recording, so it can treat a short auto-detected capture (likely a false trigger) differently from a short deliberate manual one.

Like the permission badge, the dot is rendered as a persistent overlay on top of whatever primary animation is currently active — so the mode is always clearly indicated whether the app is idle, recording, or running anything else. **Precedence:** when both apply, the red exclamation (permission badge) wins, because a missing permission can cost audio while record-only is a deliberate user choice.

### Per-channel asymmetric-silence indicator

When one capture channel goes silent while the other is still carrying audio for longer than the configured debounce window, the waveform bars in the menu bar are tinted **red** to surface the half-broken capture at a glance. `MenuBarIcon.image(..., micSilentOverlay:appSilentOverlay:)` paints the **top half** red when the mic channel is the silent one and the **bottom half** red when the app-audio channel is the silent one. When both apply, both halves are red (effectively all-red bars). Like the permission badge, this overlay forces non-template rendering so the red stays red in dark mode.

The flags driving this overlay (`AppState.micSilentActive` / `AppState.appSilentActive`) are flipped by a ~10 Hz polling task that reads `WatchLoop.activeRecorder?.{mic,app}LevelDBFS` and feeds the values into a pure `ChannelHealthMonitor` state machine. The monitor uses two dBFS thresholds — `silenceThresholdDBFS` (-60) and `speechThresholdDBFS` (-50) — with hysteresis: an episode only starts when one channel is below silence *and* the other is above speech, and only resolves when the supposedly-silent side crosses back above the speech threshold. Transient dips into the dead zone between the thresholds (natural pauses between syllables) keep the debounce timer running rather than resetting it.

**Settings → Audio → Silent Tracks → Turn the menu bar icon red when a track goes silent** turns the tint on or off (default on); the **Warn after** slider (30–300 s, default 90 s) sets the window. The toggle governs the tint alone: notifications are posted whether or not it is on, because a user who finds the red icon distracting is not asking to be left uninformed about a dead capture channel. The per-channel notification comes from `ChannelFaultMonitor`, which asks whether that channel has stopped delivering (no buffers, or buffers of digital zeroes) rather than whether it is quiet. On the app channel it also reports a floor below one 16-bit step (`AppNoiseFloorSensor`, issue #699): buffers that carry energy, so they never read as digital silence, but for two minutes at least 90% of them sit below 2^-15 RMS, which a tap of a silent meeting app never delivers. A write of either track that fails, on a full disk for example, is reported at once, with one notification per recording for both. The symmetric `Recording Appears Silent` still comes from `SilentRecordingMonitor` and its dBFS thresholds, so it remains level-based and can fire on a call in which nobody is speaking; moving it onto the ages needs the gap between the two monitors closed first.

**Precedence ordering** (highest wins, composes over the others underneath):

1. Permission badge (red exclamation) — actually breaks recording
2. Channel-silent tint (red waveform halves) — degraded recording
3. Record-only dot (persistent red dot) — user-chosen mode
4. Primary state animation (idle / recording / transcribing / diarizing / protocol)

---

## Audio Pipeline

### Capture

```
AudioTapLib (CATapDescription)
├─ Input: App PID → CoreAudio process tap → aggregate device
├─ Output: Interleaved float32 (mono or stereo) → FileHandle (raw PCM)
├─ Mic: IO proc on the input device → mono WAV file (MicCaptureHandler)
└─ Metadata: micDelay, actualSampleRate, actualChannels via AudioCaptureResult
```

**Key:** CATapDescription is TCC-gated: it needs the "Audio Recording" grant (`NSAudioCaptureUsageDescription`) or, as a fallback, Screen Recording. With neither, the tap starts without an error and captures silence. Handles output device changes by recreating tap automatically.

**Start order (issue #693):** `AudioCaptureSession.start()` opens the microphone first and the app tap second, and with a Bluetooth microphone and output it builds the tap only once the output has settled, because a headset changing its profile under a tap that has not run yet can leave the tap silent for the whole recording. The rule, its numbers and what is not measured are in `architecture/recording.md` ("Start order"). Downstream, the measured `micDelay` is normally negative (the microphone leads), which `MicDelayNormalisation` turns into a padded app track and a reported delay of 0; two cases it does not cover are a dual-source recording whose `_mic.wav` turns out unreadable, where the raw negative value is still what gets reported, and a crash-recovered recording whose in-progress marker holds no offset, which `DualSourceRecorder.recoverCrashedRecording` mixes from the file starts (`architecture/recording.md`, the offset between the two tracks).

**Restart bounding (issue #588):** a device-change restart on either channel can wedge inside CoreAudio and never return (seen in `AVAudioEngine.inputNode`, looping on a dangling Bluetooth sub-device). `RestartArbiter` bounds how long a single restart attempt may run: attempts carry a generation and run off the main queue, so a result from a wedged attempt that eventually returns is rejected rather than adopted. `CaptureRestartRetryPolicy` bounds how many attempts are made and is shared by both channels. A channel that gives up tells the user directly (`AudioCaptureSession`/`DualSourceRecorder` expose which one) instead of only decaying to silence, which the asymmetric-silence detector would otherwise misreport as a routing/mute problem rather than a channel that is gone for good.

**Safari support (issue #524):** the app-audio tap targets processes via macOS's *responsible-process* attribution (`ProcessResponsibility`) as well as bundle-path enumeration (`ProcessTreeEnumerator`) — Safari's call audio comes from WebKit XPC services outside `Safari.app`, unlike Electron/Chrome helpers that live inside their own bundle.

### Processing (DualSourceRecorder.stop())

```
App temp: already 16kHz mono float32 (resampled at capture time)
  → Save app.wav (16kHz mono)
  → Load mic.wav (already 16kHz from MicCaptureHandler)
  → Echo suppression (RMS-based gate, 20ms windows)
  → Delay alignment (prepend zeros by MIC_DELAY)
  → Mix (average tracks)
  → Save mix.wav (16kHz mono)
```

All recordings are normalized to 16kHz at capture time — no resampling needed in the pipeline.

### Echo Mitigation (issue #581)

The RMS-based echo suppression above is a capture-time gate; it does not catch a loudspeaker recording where the remote voices bleed into the microphone track after both tracks are already saved. Two independent, non-composing remedies run in the transcribe stage, decided per recording by `EchoRemedy`:

- **Detection first, always:** `EchoBleedDetector` (`PipelineQueue+EchoBleed.swift`) scores per-10s-window envelope correlation between the app and mic tracks, centred on the recorder's own `micDelay`, and reports `.notMeasured` / `.clean` / `.affected` as `PipelineJob.echo` (surfaced on `GET /v1/jobs/<id>`).
- **Cancellation (off by default):** `LocalVQECanceller`, over the vendored `CLocalVQE` static library, removes the far end from the microphone *audio* before transcription. `EchoCancellationSelfCheck` judges the run from the canceller's own per-window report before its output is adopted.
- **Transcript dedup (opt-in, off by default, and only on an `.affected` verdict):** `EchoSegmentClassifier` decides per mic segment whether the app track's energy explains it; explained segments are marked `suppressed` and left out of the transcript, so the far end isn't written twice. It ships off because a local speaker who only ever talks while the far end does is explained away and removed with them, which `EchoSegmentClassifierTests` pins as an expected failure.
- **Embedding quarantine:** on an `.affected` recording, `EchoEmbeddingQuarantine` holds mic-track speaker embeddings back from `speakers.json`, since a voice learned from contaminated audio would otherwise be folded permanently into a stored centroid.

Full design rationale (why the two remedies can't compose, the model provisioning, and the self-check semantics) lives in `docs/architecture/echo.md`.

---

## Transcription

### Engine Selection

`TranscribingEngine` protocol abstracts ASR backends. `AppSettings.transcriptionEngine` selects the active engine.

| | WhisperKit | Parakeet TDT v3 / Ultra | Cohere Transcribe 2.0 (Beta) |
|---|---|---|---|
| **Languages** | 99 | 25 European | 14 |
| **Model size** | ~1.6 GB (default) | v3 ~480 MB, Ultra ~630 MB | Nano ~0.51 GB, full ~4.3 GB |
| **Speed** | ~10–20× RTF (M4 Pro) | v3 ~110× RTF (M4 Pro) | Nano ~55×, full ~21× RTF (M3 Max, one run) |
| **Language selection** | Manual or auto-detect | Auto-detect only | Manual (14) or auto-detect |
| **Timestamps** | Per-segment | Per-token | Per-word (alignment heads) |
| **macOS** | 14+ | 14+ | 14+ |
| **Hallucinations** | Can occur | Not measured | Silent windows skipped before decoding |
| **Custom vocabulary** | Decoder-prompt hint | CTC boosting | Not supported |

### WhisperKit Engine

- **Model:** `openai_whisper-large-v3-v20240930_turbo` (CoreML/ANE; the encoder on the GPU on M1 to M3 with macOS 27, see `docs/architecture/transcription.md`)
- **Pre-loading:** Model downloaded and loaded at app launch (when selected)
- **Lazy fallback:** `ensureModel()` loads on-demand if not ready

### Parakeet Engine

- **Model:** NVIDIA Parakeet TDT v3 via FluidAudio (CoreML/ANE), or Parakeet Ultra (`AppSettings.parakeetModel`, see `docs/architecture/transcription.md`)
- **Pre-loading:** Model downloaded and loaded at app launch (when selected)
- **Token grouping:** `groupTokensIntoSegments` groups per-token timings into sentence-level segments (split at a sentence end, before a pause of a second or at 20 tokens; a period inside a number or after an abbreviation is none)

### Cohere Engine

- **Model:** Cohere Transcribe 2.0 via FluidAudio (CoreML, library compute units): Nano INT8 (default) or full FP16, `AppSettings.cohereModel`
- **Opt-in:** never the default engine; labelled Beta in Settings
- **Download:** FluidAudio's own cache check (`ModelHub.loadWithRecovery`, each bundle with its weights and no partial download) decides what is fetched into FluidAudio's models folder, next to Parakeet's; a complete set loads without any network call
- **Decoding:** `CoherePipeline.transcribeLong`, default chunking, `skipSilentWindows` on; the language is passed when set, nil means the model detects it
- **Word grouping:** `CohereWordGrouping` splits at sentence ends, a 1 s pause or 20 words; text the alignment left untimed keeps its place with estimated times (a long run as segments of its own over its gap), marked `timesEstimated` so the mute filter and the echo classifier do not judge it by them
- **Live captions:** no re-transcribe hook; captions only through the language-driven streaming sessions

### Modes

1. **Single source:** `transcribeSegments(audioPath:)` → `[TimestampedSegment]` with start/end/text
2. **Dual source:** `transcribeSegments(appAudio:)` + `transcribeSegments(micAudio:)` → `mergeDualSourceSegments(appSegments:micSegments:)` → `[TimestampedSegment]` merged by timestamp
   - App segments labeled "Remote"
   - Mic segments labeled with user's mic name (default "Me"; `PipelineQueue` resolves an empty or whitespace-only name, and the reserved "Remote", to "Me")
   - `mergeDualSourceSegments` is a protocol extension on `TranscribingEngine` — shared by all engines

### Post-processing (WhisperKit only)

- **Token stripping:** Regex `<\|[^|]*\|>` removes `<|startoftranscript|>`, `<|en|>`, etc.
- **Hallucination filtering:** Skip consecutive identical segments

### Custom Vocabulary & Terminology Normalization

- **Custom vocabulary** is one shared one-term-per-line file (`AppSettings.customVocabularyPath`, resolved through `VocabularyFileAccess` for sandbox bookmark access), not per engine. `AppSettings.customVocabularyEnabled` switches it on or off for both engines. Parakeet applies it via CTC boosting. WhisperKit applies it via `WhisperVocabularyPrompt` turning the file into a bounded decoder-prompt hint — WhisperKit shares its 224-token decoder context between that prompt and generated tokens, so a dense recording can lose whole sentences to it; Parakeet is the recommended engine for vocabulary boosting.
- **Terminology normalization** (`TerminologyNormalizer`) is a separate, engine-independent post-ASR pass, applied to transcript segments right after transcription: opt-in `Canonical => spoken variant | another variant` rules, configured in Settings → Transcription → Vocabulary → Preferred spellings, either in the text area or in an optional rules file that is read again at the start of every job (details in `docs/architecture/transcription.md`).

---

## Live Captions

Optional in-meeting caption overlay, "Show captions" in Settings → Captions: Off, During
recordings (`AppSettings.liveTranscriptionEnabled`, off by default) or Always (standalone captions
too); leaving Off downloads a ~0.6 GB model on first use behind a consent alert. "Show caption overlay", in its own section,
(`AppSettings.liveCaptionsOverlayEnabled`, default on) hides `LiveCaptionsOverlay`; during a
recording with no live transcript file open as well, the recording's caption audio is paused,
pre-pause buffered/held audio and in-flight decodes are discarded, and `/state.liveCaptions.paused`
is true, as after "Stop Live Captions" in the menu; standalone captions with no caption file as well capture nothing until the bar or the file
comes back (see `docs/architecture/transcription.md`).

`LiveCaptionsGate.strategy(liveEnabled:engineLanguage:engineSupportsLive:)` is the pure decision
function — shared by `AppState`, `LiveTranscriptionCoordinator`, and `LiveTranscriptionController`
— that picks the per-channel backend from the active engine's **explicitly configured** language
(not auto-detect):

| Engine language | Strategy | Backend |
|---|---|---|
| `en` | English streaming | `EouStreamingCaptionSession` (FluidAudio Parakeet EOU) |
| a language Nemotron was trained on (`LiveCaptionLanguages`) | Nemotron streaming | `NemotronStreamingCaptionSession` / `NemotronAsrManager` (FluidAudio Nemotron multilingual) |
| auto-detect (`nil`) or any other language | re-transcribe | `StreamingTranscriber` via the active engine's `transcribeSamples`, if supported |
| auto-detect or any other language + engine doesn't support live re-transcribe | none | captions off |

The gate's re-transcribe for auto-detect is where a recording starts. With WhisperKit active,
`LiveTranscriptionController` first detects each recording's language and streams English through
Parakeet EOU instead (see `docs/architecture/transcription.md`).

Both streaming sessions are engine-independent (they drive their own FluidAudio models directly),
so they're available even when the active `TranscribingEngine` has no live re-transcribe hook.
`LiveTranscriptionController` wires the resolved per-channel pipeline to both `DualSourceRecorder`
sinks (mic + app) and feeds `LiveCaptionsState`, which backs the `LiveCaptionsOverlay` window.
`ModelWarmupQueue` serializes model warm-up loads (ASR engine + streaming models) so they don't
compile/load concurrently at launch, except that an op still running at its stall deadline stops
holding the ops after it. The streaming models' first download runs before the queue, one per
model folder at a time across rebuilt controllers (`KeyedSerialGate`); their loads are not gated (see
`architecture/transcription.md`).

---

## Diarization

### FluidDiarizer (On-device)

On-device speaker diarization using FluidAudio (CoreML/ANE). No HuggingFace token or Python subprocess needed. Models downloaded automatically on first run (~50 MB); Nemotron 3 mode downloads its own ~200 MB model the first time it is used.

Three modes selected via `AppSettings.diarizerMode`:
- **`.offline`** (default) — `OfflineDiarizerManager`, standard speaker segmentation
- **`.sortformer`** — `SortformerDiarizer`, overlap-aware diarization (handles simultaneous speech); speaker embeddings extracted post-hoc via `FluidDiarizer+SortformerEmbeddings` using overlap-excluded WeSpeaker masks
- **`.nemotron`**: `Nemotron3Diarizer`, NVIDIA's Nemotron 3 Diarization (an 8-speaker streaming Sortformer), overlap-aware for up to eight speakers; the `fast128` preset (~200 MB, downloaded on first use). The recording is streamed through the model in 60 s pieces, so the mel spectrogram of the whole file is never held; embeddings come from the same post-hoc WeSpeaker extraction as `.sortformer`. Like `.sortformer`, it ignores the speaker range

Flow: `FluidDiarizer.run(audioPath, speakers)` → selected diarizer → `DiarizationResult` with segments, speaking times, and speaker embeddings.

**Experimental tuning:** Five `OfflineDiarizerConfig` parameters are exposed in `AppSettings` and editable in Settings → Speakers → Diarization Tuning (Experimental): `clusterThreshold` (0.6), `warmStartFa` (0.1), `warmStartFb` (0.8), `minSegmentDurationSeconds` (0, FluidAudio's is 1.0), `excludeOverlap` (true). All others default to FluidAudio community values; see `docs/architecture/diarization.md`.

### Speaker Matching

`SpeakerMatcher` matches diarization speaker embeddings against a persistent speaker database (`speakers.json`) using cosine similarity (threshold: 0.40, confidence margin: 0.10). Stores a running-mean centroid (primary match anchor) plus a recent-samples FIFO (max 3, fallback when centroid match is borderline). Quality filter: embeddings from segments shorter than 3 s are excluded from the centroid but kept as fallback samples. Speakers are ranked by recency and use count in the naming UI. Enables recognition of returning speakers across meetings.

### Speaker Assignment

For each transcript segment, find the diarization segment with the longest temporal overlap:
```
overlap = max(0, min(seg.end, dSeg.end) - max(seg.start, dSeg.start))
```
No overlap → nearest-segment fallback by gap distance. Only if no diarization segments exist → "UNKNOWN".

### Dual-Track Diarization

When dual-source recording (app + mic) is available:
1. Transcribe app/mic tracks separately → "Remote" / micLabel segments
2. Diarize app track and mic track separately via FluidAudio
3. `mergeDualTrackDiarization()` — prefix speaker IDs (`R_` for remote, `M_` for local), merge segments by time
4. `preMatchParticipants()`: pre-fills the one Teams participant name left over, only when a roster name is already on a voice-matched speaker with at least 3 s of speech and exactly one unnamed cluster with at least 3 s of speech meets exactly one unused name, on any track; shorter clusters are neither counted nor named (issue #1063), and nothing is filled when a cluster with that much speech lost its stored name to a closer one
5. Speaker naming UI — all speakers editable with participant suggestions
6. `assignSpeakersDualTrack()` — app segments matched against app diarization, mic segments against mic diarization

**Re-run after a name change:** a re-run renders the transcript again from the stored segments, which carry "Your name" as it was at the recording. Only the "Remote" tag separates the tracks: every other line is the microphone's, whatever name it was stored with, and where the microphone is not diarized it shows the current name.

**Single-source fallback:** When only mix audio is available, diarize the mix and use `assignSpeakers()` with nearest-segment fallback.

### Speaker Naming UI

`SpeakerNamingView` shown when diarization finds speakers: by itself while "Open naming window automatically" (`AppSettings.autoOpenSpeakerNaming`) is on, otherwise when the user opens it from "Name Speakers…" in the menu bar. Each row shows label, auto-matched name, speaking time, and audio playback. All rows are editable. Supports re-run with a different mode and speaker range (minimum and maximum, each "Any" for no bound).

A row's checkbox "Leave out of transcript and notes" marks a voice that is not part of the meeting. It takes the place of the name field and shows how many passages go and how the first ones start. A passage is what the voice says until another one speaks or it pauses for more than two seconds; the transcript can show several voices under one name as one line. The marks belong to what the window shows now: a successful re-run or another meeting starts without them, and Skip keeps every voice, which the marked row says. Rows have no checkbox when the naming data has no transcript segments, as in the enrollment sheet and for meetings from an earlier version. What Confirm does with the marks is in [pipeline.md](architecture/pipeline.md), Speaker naming window.

---

## Protocol Generation

### Provider Selection

`AppSettings.protocolProvider` selects the active provider:
- **`.claudeCLI`** — Claude CLI subprocess (`#if !APPSTORE`)
- **`.openAICompatible`** — Any OpenAI-compatible HTTP API (Ollama, LM Studio, llama.cpp, etc.)
- **`.none`**: skip LLM generation; save transcript only. What a new install starts with, see [permissions-lifecycle.md](architecture/permissions-lifecycle.md), New install

`AppSettings.includeFullTranscriptInProtocol` and
`AppSettings.saveRawTranscriptSeparately` default to `true` to preserve the
legacy output. Their values are captured when a job enters the queue, so a
later settings change affects only subsequent recordings. The raw `.txt` and
verbatim segment sidecar are deleted only after a job completes successfully
with a saved protocol. If protocol generation is disabled, fails, or the job
ends in an error, the raw transcript is retained with a warning; recordings are
governed by their separate retention policy.

`AppSettings.useAITitleForFilenames` (off by default, captured per job the same
way) names a job's files after the meeting title in the generated protocol's
heading instead of the timestamped slug: `sprint_planning.md`,
`sprint_planning.txt`, `sprint_planning_mix.wav` and so on. It can only act once
a protocol exists, so with the `.none` provider, a failed generation, or a
heading that is a placeholder, bracketed or has no alphanumerics, the
timestamped names stay. The rename moves every artifact of the job in both
`protocols/` and `recordings/`, found from the closed suffix lists rather than a
prefix scan, because a bare-title stem is a prefix of other jobs' stems. A title
is taken only if none of its artifacts exist, otherwise `_<shortID>` is
appended, and nothing is overwritten. If any move fails, the ones already done
are undone and the job keeps its old stem and paths.

`AppSettings.addFrontmatterToNotes` (off by default, captured per job the same
way) starts the local notes file with a YAML block of what the app knows about
the meeting; what it leaves out and what Notion gets are in
[pipeline.md](architecture/pipeline.md).

The prompt is the job's meeting-notes template (built-in, or a Markdown file managed in Settings → Meeting Notes); the rules, the title, the fallback warning and the migration of `protocol_prompt.md` are in [pipeline.md](architecture/pipeline.md).

`AppSettings.protocolLanguage` (default `"German"`; a new install stores the language of the Mac instead, see [permissions-lifecycle.md](architecture/permissions-lifecycle.md), New install) is substituted into the prompt as `{LANGUAGE}`. Every template can also use `{MEETING_DATE}` (`YYYY-MM-DD`) and `{MEETING_TIME}` (`HH:mm`), derived from the captured recording start time. Imports and recovered recordings without a sidecar resolve those time placeholders to `Unknown` rather than their enqueue or processing time. Only recordings with a captured start receive the authoritative meeting-metadata block, so existing templates receive reliable temporal context without needing to add the placeholders.

### Notion Export

When `AppSettings.notionExportEnabled` is on, `PipelineQueue` saves the generated
protocol locally first, moves the job to `done`, then exports the Markdown to the
selected Notion database in the background, so a slow Notion cannot hold up the next
job and a quit costs no second LLM call. The local copy is kept by default;
`notionSkipLocalMarkdownOnSuccess` removes it only after a successful export or
retry, and not once `onNotesFinished` was taken for it. Export failures add a job warning with a short cause and keep the local copy.
`notionSpeakerTagsEnabled` separately opts in to sending confirmed speaker names as
tags and defaults off. Date and Tags are written only when the selected database
has recognized columns.

The job records its Notion page and database IDs as soon as the page is created,
so retries and protocol re-exports can use the same destination. Re-export after
speaker renaming replaces the page's root content with the current protocol. New
content is appended before prior root blocks are archived: a failed append keeps
the previous content, and a retry reconciles any partial new content. A successful
re-export replaces manual edits to the app-owned page, except blocks of a type
that never holds protocol text (`NotionReplacePlan.keptTypes`: sub-pages,
databases, media, embeds, links), which stay, above the new content. A delete
that answers 404, or 400 for an archived block, counts as done once a fresh
listing no longer shows the block; Notion answers 404 for lost access as well.
The client pins Notion API version `2022-06-28`; databases with multiple data
sources are rejected rather than guessing which source should receive the meeting.

A failed export retains the completed job and its local Markdown backup across
queue cleanup and app restarts, even if the original audio is no longer present.
The menu's **Retry Notion Export** action is available when export is enabled and
the backup file exists; it reads the saved protocol and reuses the recorded page
ID for the same database, plus saved speaker names when tags are enabled. It does
not transcribe audio or generate a new protocol. Success clears the export-failure
warning and starts the normal 60-second completed-job lifetime. If a completed
job's in-progress export is interrupted, recovery marks it failed with an
"interrupted when the app quit" warning for this same retry path; see
`pipeline.md` for when these jobs come back at launch. If the app stops during protocol generation for a pending export,
recovery regenerates from the saved corrected transcript when the saved
transcript and naming state permit protocol-only recovery, even if an older
Markdown file exists.

When a Notion target is routed and the Notion desktop app is running, the app
receives the page handoff. Otherwise, the original Notion URL is opened with
the system's default handler. If the desktop app rejects the handoff, the
original URL is also opened with the default handler. Local protocol files
always use the default handler.

### Claude CLI Invocation

When the installed CLI's `--help` lists `--safe-mode`:

```bash
/usr/bin/env claude -p - --output-format stream-json --verbose --model sonnet --tools "" --disallowedTools "mcp__*" --safe-mode
```

When it does not (for example Claude Code 2.1.165):

```bash
/usr/bin/env claude -p - --output-format stream-json --verbose --model sonnet --tools "" --strict-mcp-config
```

- **Input:** Meeting metadata + protocol prompt (with variables substituted) + transcript piped to stdin
- **No tools:** the transcript is untrusted text, so the session starts without built-in tools or MCP servers. The generator asks `claude --help` which restriction the CLI knows. A CLI that lists `--safe-mode` gets `--tools "" --disallowedTools "mcp__*" --safe-mode` and not `--strict-mcp-config`, which a managed enterprise MCP config refuses. A CLI that does not list `--safe-mode` keeps `--tools ""` and `--strict-mcp-config`. The next `--help` probe is skipped only with a remembered yes for both `--safe-mode` and `--no-session-persistence`. A CLI that lists only one of them, or neither, is asked on each protocol run, so an update is picked up without restarting the app, and an answer read now replaces the remembered one. When `--help` cannot be read, which includes one that fails or prints nothing, a remembered yes counts; without one the run gets `--tools ""` and `--strict-mcp-config`, and `--no-session-persistence` as well, because without it the transcript could stay in the CLI's session store. When a run is refused `--safe-mode` or `--no-session-persistence`, that yes is dropped and `--help` is read once more; a help text that was read and does not list the refused flag earns a retry without it. For `--no-session-persistence` so does a help text that could be read neither before the run nor after it, so that an old CLI still writes the notes. The help read after a refused `--safe-mode` decides about both flags, so a CLI older than both needs one retry. A flag that was refused is not passed again for the same protocol. Each retry still carries a tool restriction. A CLI too old for the options it is given fails the protocol with a message asking for an update; it is never run without a tool restriction. On a managed Mac, a CLI whose `--help` was read and did not list `--safe-mode` and that then refuses `--strict-mcp-config` because an enterprise MCP config is present is `MeetingNotesFailure.claudeCLINeedsUpdate`, whose hint asks to update the CLI. That hint is not shown when `--help` could not be read, because the CLI may already know `--safe-mode`. `--no-session-persistence` is left out when `--help` was read and does not list it, and on the retry after the CLI refused it
- **Output:** Stream-json parsed line-by-line: the text blocks of the `assistant` messages, joined, without those the CLI replaced
- **Environment:** `CLAUDECODE` env var stripped to allow nested invocation; `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1` and `CLAUDE_CODE_SAFE_MODE=1` forced, so the run uses no auto memory and does not load the user's `CLAUDE.md`, hooks, skills or plugins, while the `env` block and `apiKeyHelper` of their `settings.json` still apply. `--safe-mode` and `CLAUDE_CODE_SAFE_MODE` exist from Claude Code 2.1.169 on. Settings managed by an administrator and the hooks of managed plugins still apply in safe mode. Each run logs `claude_cli_launch` with the restriction flags chosen and whether `--help` was a cache hit, probed, or unread
- **Timeout:** 10 minutes

### Output Structure

```markdown
# Meeting Protocol - [Title]
## Summary
## Participants
## Topics Discussed
## Decisions
## Tasks (table)
## Open Questions

---

## Full Transcript
[appended when enabled]
```

---

## Data Flow

### Observable State Propagation

```
AppSettings (UserDefaults)
  → WatchLoop (@Observable: state, detail, currentMeeting, lastError)
  → PipelineQueue (@Observable: jobs, isProcessing, pendingSpeakerNaming)
    → AppState (computed: currentBadge via BadgeKind.compute(), currentStatus, currentStateLabel)
      → MeetingTranscriberApp (reads appState.*, passes to views)
        → MenuBarView (receives status + callbacks + pipeline queue)
        → SettingsView (receives @Bindable settings)
        → SpeakerNamingView (receives pendingSpeakerNaming data)
```

### File Locations

| Content | Path |
|---------|------|
| Recordings | `~/Library/Application Support/MeetingTranscriber/recordings/` |
| Protocols | `~/Downloads/MeetingTranscriber/` by default, or the folder chosen in Settings → General |
| IPC | `~/Library/Application Support/MeetingTranscriber/ipc/` (`~/.meeting-transcriber/` is only read once, as a migration source) |
| Speaker DB | `~/Library/Application Support/MeetingTranscriber/speakers.json` |
| WhisperKit models | `~/Library/Application Support/MeetingTranscriber/huggingface/` |
| Pipeline logs | `~/Library/Application Support/MeetingTranscriber/ipc/pipeline_queue.json`, `pipeline_log.jsonl` |
| AudioTapLib | Linked as SPM library (no separate binary) |

---

## Testing Hooks

| Component | Injection Point |
|-----------|----------------|
| MeetingDetector | `windowListProvider` closure (mock window list) |
| PowerAssertionDetector | `assertionProvider` + `windowListProvider` closures |
| MicInputDetector | `processProvider` + `windowListProvider` + `responsibleAppProvider` closures |
| DiarizationProvider | `diarizationFactory` closure in PipelineQueue |
| ProtocolGenerating | `protocolGenerator` protocol in PipelineQueue |
| RecordingProvider | `recorderFactory` closure in WatchLoop |
| ProtocolGenerator | `claudeBin` parameter |
| NotificationManager | `NotificationScheduling` port over `UNUserNotificationCenter` (fake scheduler in tests) |
| ConsentPromptCoordinator | Injected timeout clock; pure register/resolve-once API (no UI dependency) |
| LiveCaptionsGate.strategy | Pure static function — call directly with any input combination, no controller needed |
| AppNotifying | `notifier` parameter in `AppState.init` (`SilentNotifier` default, `RecordingNotifier` in tests) |
| BadgeKind.compute | Pure static function — call directly with any input combination, no WatchLoop needed |
| DebugRPCServer | Out-of-process inspection via HTTP. Debug endpoints: `GET /state /healthz /metrics /screenshot /log`, `POST /action/openSettings /action/closeSettings`. Versioned automation API under `/v1` (`POST /v1/upload`, `POST /v1/transcribe`, `POST /v1/jobs`, `GET /v1/jobs`, `GET /v1/jobs/<id>`, `GET`/`POST /v1/jobs/<id>/naming`, `POST /v1/jobs/<id>/naming/skip`, `POST /v1/jobs/<id>/notes/retry`, `POST /v1/jobs/notes/retry`, `POST /v1/jobs/notes/generate`, `GET`/`POST /v1/watch`, `GET`/`POST /v1/record`, `GET`/`POST /v1/mic-mute`, `GET`/`POST /v1/captions`); see `docs/automation-api.md`. `#if !APPSTORE`; started by the Settings toggle or the env flag. `boundPort` exposes OS-assigned port for in-process integration tests. `tools/mt-cli/` is the matching inspection CLI. `scripts/test_rpc.sh` is a live smoketest (build + launch + drive + assert). |

---

## Permissions

| Permission | Required For | Notes |
|------------|-------------|-------|
| Screen Recording | Real meeting titles; fallback grant for the app-audio tap. Detection does not need it | CGWindowListCopyWindowInfo |
| Microphone | Mic recording | CoreAudio input (`AudioDeviceStart`) |
| Accessibility | Participant reading (optional; not applicable in the App Store build) | Teams AX tree |
| Audio Recording | App audio capture | CATapDescription (Screen Recording also accepted) |

### Permission health check + badge overlay

`PermissionHealthCheck` verifies each of the three TCC permissions the build uses by combining the system verdict with a live probe (e.g. `CGWindowListCopyWindowInfo` returning non-empty window titles for Screen Recording). Each permission resolves to `PermissionStatus.healthy | .denied | .broken | .notDetermined | .noInputDevice | .notApplicable` (the last is the App Store build's Accessibility verdict: that build does not use the grant, so it is not probed and raises no badge or notification) — `.broken` means "TCC says allowed but the probe disagrees," which happens when macOS hasn't actually wired the permission through and the user needs to toggle it off and on in System Settings.

The app runs the check at launch and on activation, and judges a manual recording by its result; when the microphone probe runs and when it is skipped is in `docs/architecture/permissions-lifecycle.md`. When the result is unhealthy:

1. `MeetingTranscriberApp` passes `permissionOverlay: true` to `MenuBarIcon.image(...)`, which composites a red circle with a white "!" in the bottom-right corner over the current badge (`MenuBarIcon.drawExclamationBadge`). This bypasses the cached template icons and renders a non-template image because the overlay must stay red in both light and dark mode.
2. `BadgeKind.compute(...)` returns `.error` when idle-with-problem, so the icon also reflects the problem state when no job is active.
3. A notification is posted via `NotificationManager` with the list of affected permissions, titled "Optional Permission Off" when only optional ones are missing (deduplicated: only re-posted when the problem set actually changes).

The overlay lives over the *currently active* animation (idle, recording, transcribing, …) so the user still sees what the app is doing and is simultaneously told "one of the permissions is wrong."

<p>
<img src="menu-bar-permission.gif" width="80" alt="Permission problem badge">
</p>

---

## Settings UI

`SettingsView` is a thin `NavigationSplitView` shell: a sidebar lists the tabs in the groups of `SettingsGroup`, the detail pane shows the selected one, and the window title names it. The selection is `AppSettings.settingsPane`, so the window opens where it was left; a value the build does not know reads as General. Each tab is a self-contained `View` in `Sources/App/Settings/` owning only the bindings it needs and its own local `@State`. The settings window is resizable (`minWidth: 760, idealWidth: 860, maxWidth: 1000`).

| Tab | Sections | Bindings | Local state |
|---|---|---|---|
| **General** | Startup (with the button that opens the welcome window again) · Mode · Output Folder · Permissions | `settings`, `loginItem?` | `permissions` |
| **Meetings** | Apps to Watch · Browser Meetings · Never Record These Apps · Detection | `settings` | `addAppRefusals` |
| **Audio** | Microphone (device, start muted, microphone mute shortcut, boost) · Echo · Silent Tracks | `settings` | `audioDevices` |
| **Transcription** | Engine + per-engine options + status · Vocabulary · VAD · Model Storage (idle-model retention, leftover WhisperKit models in `Documents`) | `settings`, three engines | — |
| **Captions** | Live Captions (mode, warmup status) · Live Captions Source · Caption Overlay · Live Transcript File | `settings`, three engines, `captionWarmup` | — |
| **Speakers** | Diarization with the group Diarization Tuning (Experimental) · Speaker Naming · Speaker Identity · Known Voices | `settings`, `enrollmentDiarizerFactory` | `knownVoicesSheet` |
| **Recordings** | Recording Storage (FLAC toggle, Keep combined recording, Export Combined Recording) · Recording Retention · Older Recordings (Compress Existing Recordings) | `settings` | combined-recording export and compaction state are handed in |
| **Meeting Notes** | AI Provider · Connection Settings (endpoint, key, Authentication and Sampling) · Meeting Notes (language, output toggles) · Meeting Notes Templates | `settings`, `templateStore` | `claudeBinaries` (#if !APPSTORE), connection-test state, `availableModels`; the templates section keeps its state in `ProtocolTemplatesModel` |
| **Integrations** | Notion Database Export · Hooks and Automation (both `#if !APPSTORE`) | `settings`, `hooksModel?` (#if !APPSTORE) | connection state in `NotionExportSettingsModel`, a picked program and the open form in `HooksSettingsModel` |
| **Diagnostics** | Logging · Recognition Stats · Processing Stats · Tools (ffmpeg) | `settings`, `recognitionStatsLog`, `stageTimingLog` | export status |
| **About** | Build identity · Updates | `settings`, `updateChecker?` | — |

**Search:** the field above the sidebar (Command-F) searches the catalog by name, search words and place (`SettingsSearch`). Arrows move through the results, Return or a click reveals the setting, Escape clears, and so does closing the window. A result has a name that stands without its section (`SettingID.standaloneName`). The window opens with the focus in the list of panes, not in the field. A setting whose row is not there or disabled is listed last with what it needs, and leads to the setting that changes that; one that nothing in Settings would bring is not listed. No pane is built for a search, so the conditions are answered by `SettingConditions`, and a test holds them against the drawn panes. The field is an `NSSearchField` and not `.searchable`, for the reasons measured in its header.

**Groups of rare settings:** what few people change, or only read, is behind a row that opens it (`SettingsFoldRows`), closed until somebody opens it in this session: Timing (Meetings), Automatic Repair (Audio), Sensitivity and Spelling Corrections (Transcription), Appearance with its preview (Captions), Number of Speakers and Diarization Tuning (Speakers), Convert to FLAC (Recordings), Authentication and Sampling (Meeting Notes), both statistics (Diagnostics) and Build Details (About). `SettingsEntry.fold` puts a setting in its group. The closed row shows which settings in it differ from their default (`AppSettings.foldSummary`), so a new setting in a group needs its line in `changedValue(of:)`. A group opens by itself for an invalid header name, for spelling rules with a mistake or a missing file, and while older recordings are being compressed. The statistics read their log only while open.

**Conditional rendering rules:**
- `EchoRemoval` is the one echo choice (Off, Transcript, Microphone Audio) over the stored `echoCancellationEnabled` and `echoDedupEnabled`; see `docs/architecture/echo.md`
- `noMic` disables the microphone rows (Audio). Speaker Identity (Speakers) stays: the microphone track of an imported pair takes your name too
- `diarize` hides the diarizer-mode picker and the Minimum speakers and Maximum speakers menus; a mode other than Offline hides the two menus too (the stored range is kept)
- `vadEnabled` hides the VAD threshold slider
- `transcriptionEngine` switches between the WhisperKit / Parakeet / Cohere option panels
- `unloadModelsWhenIdle` (default on) skips the launch ASR load (a missing model is still downloaded at launch) and releases in-memory ASR and batch VAD models at a safe pipeline drain; the toggle sits in Model Storage. Turning it off restores launch preload and retains models across drains and engine switches. With the setting on, unloaded status reads "Loads when needed" while `/state` continues to report `"unloaded"`.
- `protocolProvider` switches the AI Provider section between Claude CLI / OpenAI-compatible / None; OpenAI-compatible shows the saved-connection controls (`OpenAIConnectionControls`, see `docs/architecture/pipeline.md`) and the model row there, and adds a Connection Settings section with the selected connection's endpoint, key and the group Authentication and Sampling (key placement, sampling overrides), which an invalid header name keeps open. The explanations for these sections are `HelpBadge` popovers on the section headers (`SettingsHelp`), not footers, except the note that a Claude CLI API key is billed separately from the subscription, which stays in view under the key. None also hides the prompt row
- `#if APPSTORE` removes the Claude CLI provider option entirely
- `updateChecker == nil` hides the entire Updates section in About; the App Store build has neither

**Cross-cutting concerns owned by sub-views:**
- `MeetingNotesSettingsView` owns OpenAI-endpoint connection testing (`fetchModels()`; the list replaces a model only when none is set or it is still `AppSettings.defaultOpenAIModel`) and custom-prompt I/O (`openCustomPrompt`, `importCustomPrompt`, reset confirmation)
- `GeneralSettingsView` owns permission live-probing (`PermissionsStatus.current()`, on appearing and when the app comes back to the front)
- `AboutSettingsView` owns version and build and update-check controls

---

## Key Architectural Decisions

1. **@Observable over @StateObject** — Fine-grained reactivity, macOS 14+
2. **PipelineQueue decoupling** — Recording and post-processing run independently; WatchLoop enqueues jobs and resumes watching
3. **AudioTapLib as SPM library** — Direct in-process audio capture via CATapDescription (App Store compatible)
4. **Dual-source recording** — Enables speaker separation without diarization (app=Remote, mic=Me)
5. **Graceful degradation** — Diarization optional, continues on partial failure
6. **Launch model warm-up**: with "Unload models when idle" on (the default), launch only downloads the selected engine's model (WhisperKit, Parakeet or Cohere) when it is not on disk and leaves the engine unloaded, so the first job still pays the model load but never the download; with it off, the selected engine is loaded at launch and the first meeting has no delay
7. **5s cooldown** — Prevents re-detecting same meeting after handling
8. **FluidAudio on-device diarization** — Replaces Python pyannote subprocess, no external dependencies
9. **Dual-track diarization** — App and mic tracks diarized separately, avoiding echo/cross-talk interference
10. **Embedded debug RPC + automation API** — In-process HTTP server (`DebugRPCServer`) exposes state, resource metrics (`GET /metrics`), screenshot, and scene actions for shell-driven inspection and integration tests, plus a versioned `/v1` automation API (headless transcribe + job/naming control, plus `/v1/watch` and `/v1/record` for Stream Deck/hotkey control and `/v1/mic-mute` for the active recording's microphone; reference in `docs/automation-api.md`). Off by default, opt-in via the `Settings → Integrations → Local Automation API` toggle or the `MEETINGTRANSCRIBER_DEBUG_RPC=1` env var, excluded from App Store builds via `#if !APPSTORE`. Action endpoints route through existing `Notification.Name` observers in `MeetingTranscriberApp`, so RPC-driven flows mirror real menu-bar paths.
11. **No expensive work in SwiftUI hot paths** — view bodies, computed properties read by the body, and per-render closures must not call disk I/O, JSON decode, factory constructors, regex compilation, or other non-trivial work. SwiftUI re-renders on every `@State`/`@Observable` change and fans out aggressively, so what looks cheap once becomes a CPU pin fast. Push heavy values up: store as `@State`, inject as a stored property, or surface via an `@Observable` model. Caches that mirror the underlying source (e.g. `PipelineQueue.knownSpeakerNames` mirroring the speakers DB) must wire invalidation from every mutation site in the same PR — see issue #155 → PR #158 → PR #159 for the cautionary tale.
