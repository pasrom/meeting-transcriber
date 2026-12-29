import Core
import Pipeline
import SpeechProcessing
import SwiftUI
import UserNotifications

struct SettingsView: View {
    @Bindable var settings: AppSettings
    /// Not defaulted: a fresh one with every update would close the groups again.
    let navigator: SettingsNavigator
    var whisperKitEngine: WhisperKitEngine
    var parakeetEngine: ParakeetEngine
    /// Not defaulted: a fresh engine here would show "Loads when needed" for
    /// a model the controller's engine has loaded.
    var cohereEngine: CohereEngine
    var updateChecker: UpdateChecker?
    /// Backs the Launch at Login toggle. Nil hides the row, which is what tests get.
    var loginItem: LoginItemController?

    /// Notification visibility from `PermissionsController`, forwarded to the
    /// Meetings tab so it can warn when browser-meeting consent cannot reach the
    /// user. Nil until the first permission check completes.
    var notificationVisibility: NotificationVisibility?
    /// What General shows as granted; tests answer without asking macOS.
    var readPermissions: () -> PermissionsStatus = { .current() }
    /// Required: the same actor instance the pipeline writes to, so the
    /// Diagnostics tab and the pipeline don't race two writers on `recognition_log.jsonl`.
    var recognitionStatsLog: RecognitionStatsLog
    /// Same actor instance the pipeline writes to, so the Diagnostics tab
    /// and the pipeline don't race two writers on `stage_timing.jsonl`.
    var stageTimingLog: StageTimingLog
    /// Asked before a change deletes recordings. Required: without it the
    /// question could name no number, and nothing else would show that.
    let recordingsDeleted: RecordingRetentionPeriodDraft.Count
    /// The same for a change of the output folder.
    let recordingsDeletedByFolder: OutputFolderChange.Count
    /// See `PipelineController.queueIsOnStandIn`.
    var queueIsOnStandIn: () -> Bool = { false }
    /// Factory for the voice-enrollment diarizer. nil → enroll button hidden.
    var enrollmentDiarizerFactory: (() -> any DiarizationProvider)?
    /// True when a meeting is currently waiting on a naming dialog. We gate
    /// the enroll button to avoid two `SpeakerNamingView` instances.
    var namingDialogActive: Bool = false
    /// True when the pipeline is processing a job — soft hint only.
    var pipelineBusy: Bool = false
    var onSpeakerMutate: (() -> Void)?
    /// Builds the matcher Known Voices and enrollment edit through.
    var speakerMatcherFactory: () -> SpeakerMatcher = { SpeakerMatcher() }
    /// The old-models row's state, built once by `EngineController`. Nil leaves the row
    /// out, which is what tests and the App Store build get.
    var legacyWhisperModels: LegacyWhisperModelsState?
    var captionWarmup: LiveCaptionsWarmup = .idle
    /// What the launch probe found, for the FLAC toggle in Recordings.
    var keptRecordingCodec: KeptRecordingCodecStatus = .unknown
    /// The "Compress Existing Recordings" rows in Recordings; nil leaves them out.
    var compressExistingRecordings: CompressExistingRecordingsState?
    var combinedRecordingExport: CombinedRecordingExport?

    #if !APPSTORE
        /// The user's hooks in Integrations; nil leaves them out.
        private(set) var hooksModel: HooksSettingsModel?
        /// Shown below the Local Automation API switch when it is not running.
        private(set) var automationServer: RPCServerStatus = .off

        /// Apart from the initializer, whose arguments cannot differ by build
        /// variant at the call.
        func hooks(_ model: HooksSettingsModel?) -> Self {
            var view = self
            view.hooksModel = model
            return view
        }

        func automationServer(_ status: RPCServerStatus) -> Self {
            var view = self
            view.automationServer = status
            return view
        }
    #endif

    @State private var search = SettingsSearchState()
    @State private var columnVisibility = NavigationSplitViewVisibility.automatic

    var body: some View {
        splitView
            .environment(navigator)
            .background(searchShortcut)
    }

    private var splitView: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SettingsSidebar(
                settings: settings, search: search, navigator: navigator,
                hasLeftoverWhisperKitModels: legacyWhisperModels?.models.isEmpty == false,
            )
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 240)
        } detail: {
            detailView(for: settings.settingsPane)
        }
        .navigationTitle(settings.settingsPane.label)
        .frame(
            minWidth: 760,
            idealWidth: 860,
            maxWidth: 1000,
            minHeight: 520,
            idealHeight: 640,
            maxHeight: .infinity,
        )
    }

    /// Shows the sidebar first when it was hidden.
    private var searchShortcut: some View {
        Button("Search Settings") {
            columnVisibility = .all
            search.focus()
        }
        .keyboardShortcut("f")
        .opacity(0)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    func detailView(for tab: SettingsTab) -> some View {
        switch tab {
        case .general:
            GeneralSettingsView(
                settings: settings,
                loginItem: loginItem,
                readPermissions: readPermissions,
                recordingsDeleted: recordingsDeletedByFolder,
            )

        case .meetings:
            MeetingsSettingsView(settings: settings, notificationVisibility: notificationVisibility)

        case .audio:
            AudioSettingsView(settings: settings)

        case .transcription:
            TranscriptionSettingsView(
                settings: settings,
                whisperKitEngine: whisperKitEngine,
                parakeetEngine: parakeetEngine,
                cohereEngine: cohereEngine,
                legacyModels: legacyWhisperModels,
            )

        case .captions:
            CaptionsSettingsView(
                settings: settings,
                whisperKitEngine: whisperKitEngine,
                parakeetEngine: parakeetEngine,
                cohereEngine: cohereEngine,
                captionWarmup: captionWarmup,
            )

        case .speakers:
            SpeakersSettingsView(
                settings: settings,
                enrollmentDiarizerFactory: enrollmentDiarizerFactory,
                namingDialogActive: namingDialogActive,
                pipelineBusy: pipelineBusy,
                onSpeakerMutate: onSpeakerMutate,
                matcherFactory: speakerMatcherFactory,
            )

        case .recordings:
            RecordingsSettingsView(
                settings: settings, keptRecordingCodec: keptRecordingCodec, compressExisting: compressExistingRecordings,
                combinedRecordingExport: combinedRecordingExport, recordingsDeleted: recordingsDeleted, queueIsOnStandIn: queueIsOnStandIn,
            )

        case .meetingNotes:
            MeetingNotesSettingsView(settings: settings)

        case .integrations:
            IntegrationsSettingsView(settings: settings)
            #if !APPSTORE
                .hooks(hooksModel)
                .automationServer(automationServer)
            #endif

        case .diagnostics:
            DiagnosticsSettingsView(
                settings: settings, recognitionStatsLog: recognitionStatsLog, stageTimingLog: stageTimingLog,
            )

        case .about:
            AboutSettingsView(settings: settings, updateChecker: updateChecker)
        }
    }
}
