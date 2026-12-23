import Core
import Pipeline
import SpeechProcessing
import SwiftUI
import UserNotifications

struct SettingsView: View {
    @Bindable var settings: AppSettings
    var whisperKitEngine: WhisperKitEngine
    var parakeetEngine: ParakeetEngine
    /// Not defaulted: a fresh engine here would show "Loads when needed" for
    /// a model the controller's engine has loaded.
    var cohereEngine: CohereEngine
    var updateChecker: UpdateChecker?
    /// Backs the Launch at Login toggle. Nil hides the row, which is what tests get.
    var loginItem: LoginItemController?

    /// Notification visibility from `PermissionsController`, forwarded to the
    /// General tab so it can warn when browser-meeting consent cannot reach the
    /// user. Nil until the first permission check completes.
    var notificationVisibility: NotificationVisibility?
    /// Required: the same actor instance the pipeline writes to, so the Stats
    /// tab and the pipeline don't race two writers on `recognition_log.jsonl`.
    var recognitionStatsLog: RecognitionStatsLog
    /// Same actor instance the pipeline writes to, so the Processing Stats tab
    /// and the pipeline don't race two writers on `stage_timing.jsonl`.
    var stageTimingLog: StageTimingLog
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
    /// What the launch probe found, for the FLAC toggle in Output.
    var keptRecordingCodec: KeptRecordingCodecStatus = .unknown
    /// The "Compress Existing Recordings" rows in Output; nil leaves them out.
    var compressExistingRecordings: CompressExistingRecordingsState?
    var combinedRecordingExport: CombinedRecordingExport?

    #if !APPSTORE
        /// The user's hooks in Output; nil leaves them out.
        private(set) var hooksModel: HooksSettingsModel?

        /// Apart from the initializer, whose arguments cannot differ by build
        /// variant at the call.
        func hooks(_ model: HooksSettingsModel?) -> Self {
            var view = self
            view.hooksModel = model
            return view
        }
    #endif

    @State private var selection: SettingsTab = .general

    var body: some View {
        splitView
    }

    private var splitView: some View {
        NavigationSplitView {
            List(SettingsTab.allCases, selection: $selection) { tab in
                Label(tab.label, systemImage: tab.systemImage)
                    .tag(tab)
                    .accessibilityIdentifier(A11yID.settingsTab(tab.rawValue))
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 240)
        } detail: {
            detailView(for: selection)
        }
        .navigationTitle("Settings")
        .frame(
            minWidth: 760,
            idealWidth: 860,
            maxWidth: 1000,
            minHeight: 520,
            idealHeight: 640,
            maxHeight: .infinity,
        )
    }

    @ViewBuilder
    func detailView(for tab: SettingsTab) -> some View {
        switch tab {
        case .general:
            GeneralSettingsView(
                settings: settings,
                notificationVisibility: notificationVisibility,
                loginItem: loginItem,
            )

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
                recognitionStatsLog: recognitionStatsLog,
                stageTimingLog: stageTimingLog,
                enrollmentDiarizerFactory: enrollmentDiarizerFactory,
                namingDialogActive: namingDialogActive,
                pipelineBusy: pipelineBusy,
                onSpeakerMutate: onSpeakerMutate,
                matcherFactory: speakerMatcherFactory,
            )

        case .output:
            OutputSettingsView(
                settings: settings, keptRecordingCodec: keptRecordingCodec, compressExisting: compressExistingRecordings,
                combinedRecordingExport: combinedRecordingExport,
            )
            #if !APPSTORE
            .hooks(hooksModel)
            #endif

        case .advanced:
            AdvancedSettingsView(settings: settings)

        case .about:
            AboutSettingsView(settings: settings, updateChecker: updateChecker)
        }
    }
}

enum SettingsTab: String, CaseIterable, Identifiable {
    case general, audio, transcription, captions, speakers, output, advanced, about

    var id: String {
        rawValue
    }

    var label: String {
        switch self {
        case .general: "General"
        case .audio: "Audio"
        case .transcription: "Transcription"
        case .captions: "Captions"
        case .speakers: "Speakers"
        case .output: "Output"
        case .advanced: "Advanced"
        case .about: "About"
        }
    }

    var systemImage: String {
        switch self {
        case .general: "gear"
        case .audio: "mic"
        case .transcription: "waveform"
        case .captions: "captions.bubble"
        case .speakers: "person.2"
        case .output: "doc.text"
        case .advanced: "wrench.and.screwdriver"
        case .about: "info.circle"
        }
    }
}
