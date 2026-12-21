@testable import Core
@testable import MeetingTranscriber
@testable import Pipeline
@testable import ProtocolGen
import ServiceManagement
@testable import SpeechProcessing
import SwiftUI
import XCTest

/// The settings, and the little around them that decides which rows Settings
/// shows, for `SettingsCatalogTests`.
@MainActor
struct SettingsCatalogSituation {
    let name: String
    let settings: AppSettings
    /// What the Notion rows go by; the window builds the same from `settings`.
    let notion: NotionExportSettingsModel
    /// WhisperKit models left in `Documents`; nil when there are none.
    var leftoverModels: LegacyWhisperModelsState?
    /// Parts a pane only builds for itself, in a state the pane does not start in.
    var alsoDrawn: [SettingsCatalogPane] = []
    let fixture: RetentionQueueFixture
    #if !APPSTORE
        let hooks: HooksSettingsModel
    #endif

    /// Whether `need` holds here. Read from the state and not from the views,
    /// so that a view's own condition is checked and not repeated.
    func meets(_ need: SettingRequirement) -> Bool { // swiftlint:disable:this cyclomatic_complexity
        switch need {
        case .microphone: !settings.noMic
        case .voiceActivityDetection: settings.vadEnabled
        case let .engine(engine): settings.transcriptionEngine == engine
        case .customWhisperKitModel: settings.whisperKitCustomModelEnabled
        case .customVocabulary: settings.customVocabularyEnabled
        case .vocabularyEngine: settings.transcriptionEngine != .cohere
        case .captionOverlay: settings.liveCaptionsOverlayEnabled
        case .recordingStorageLimit: settings.recordingStorageLimitEnabled
        case .leftoverWhisperKitModels: leftoverModels != nil
        case .diarization: settings.diarize
        case let .diarizer(mode): settings.diarizerMode == mode
        case .watchedNativeApp: nativeAppSwitches.contains(true) || !settings.watchCustomApps.isEmpty
        case .deniedApps: !settings.consentDeniedApps.isEmpty
        case .notionExport: settings.notionExportEnabled
        case .notionConnection: notion.isNotionConnected
        case .meetingNotes: settings.protocolProvider != .none
        case let .provider(provider): settings.protocolProvider == provider
        case .customAPIKeyHeader: settings.openAIAPIKeyPlacement == .customHeader
        #if !APPSTORE // swiftlint:disable:this vertical_whitespace_between_cases
            case .updateChecks: settings.checkForUpdates
        #endif
        }
    }

    private var nativeAppSwitches: [Bool] {
        [
            settings.watchTeams, settings.watchZoom, settings.watchWebex, settings.watchWeChat, settings.watchTencentMeeting,
            settings.watchFaceTime, settings.watchWhatsApp, settings.watchSlack, settings.watchDiscord,
        ]
    }

    /// Everything there is to see: every pane with its groups open, and the
    /// parts drawn besides.
    var panes: [SettingsCatalogPane] {
        get throws { try panes(nil) + alsoDrawn }
    }

    /// Every pane of the window, built the way the window builds it. Its groups
    /// are as `navigator` has them, and all open without one.
    func panes(_ navigator: SettingsNavigator?) throws -> [SettingsCatalogPane] {
        var window = SettingsView(
            settings: settings,
            navigator: navigator ?? SettingsNavigator(),
            whisperKitEngine: WhisperKitEngine(),
            parakeetEngine: ParakeetEngine(),
            cohereEngine: CohereEngine(),
            updateChecker: UpdateChecker(provider: MockUpdateProvider()),
            loginItem: LoginItemController(registrar: InertLoginItem()),
            recognitionStatsLog: RecognitionStatsLog(),
            stageTimingLog: StageTimingLog(),
            recordingsDeleted: { _ in nil },
            recordingsDeletedByFolder: { _ in nil },
            legacyWhisperModels: leftoverModels,
            compressExistingRecordings: CompressExistingRecordingsState(
                compaction: fixture.makeCompaction(), countCompressible: { 0 }, compress: {},
            ),
            combinedRecordingExport: CombinedRecordingExport(),
        )
        #if !APPSTORE
            window = window.hooks(hooks)
        #endif
        // Drawn over its own model besides: the window's has not read the token
        // yet when it is looked at.
        let notionRows = NotionExportSettingsView(settings: settings, model: notion).environment(navigator)
        return try SettingsTab.allCases.map { try SettingsCatalogPane($0, window.detailView(for: $0).environment(navigator)) }
            + [SettingsCatalogPane(.integrations, notionRows)]
    }

    private init(_ name: String, _ testCase: XCTestCase, configure: (AppSettings) -> Void) throws {
        self.name = name
        settings = try testCase.makeIsolatedSettings()
        fixture = try RetentionQueueFixture(tmpDir: testCase.makeTempDirectory(prefix: "settings-catalog"))
        configure(settings)
        #if !APPSTORE
            hooks = Self.hooksModel(settings)
        #endif
        notion = NotionExportSettingsModel(settings: settings) { _ in StubNotionSettingsClient() }
    }

    static func all(_ testCase: XCTestCase) async throws -> [Self] { // swiftlint:disable:this function_body_length
        // As much on as goes together, with the pieces that open late.
        var offlineAndWhisperKit = try Self("Offline, WhisperKit, Notion", testCase) { settings in
            settings.noMic = false
            settings.micMuteHotkey = GlobalHotkey(keyCode: 46, modifiers: [.control, .option], characters: "m")
            settings.vadEnabled = true
            settings.transcriptionEngine = .whisperKit
            settings.whisperKitCustomModelEnabled = true
            settings.customVocabularyEnabled = true
            settings.diarize = true
            settings.diarizerMode = .offline
            settings.consentDeniedApps = ["App A"]
            settings.watchCustomApps = ["com.example.app"]
            settings.askBeforeRecordingApps = ["Microsoft Teams"]
            settings.watchBrowserMeetings = true
            settings.notionExportEnabled = true
            settings.notionAPIKey = "test-key"
            settings.notionDatabaseID = StubNotionSettingsClient.databaseID
            settings.protocolProvider = .openAICompatible
            settings.openAIAPIKeyPlacement = .customHeader
            settings.checkForUpdates = true
            settings.liveCaptionsOverlayEnabled = true
            settings.recordingRetentionEnabled = true
            settings.recordingStorageLimitEnabled = true
        }
        offlineAndWhisperKit.leftoverModels = try await leftoverModels(testCase)
        #if !APPSTORE
            await offlineAndWhisperKit.addFailedHook(testCase)
        #endif
        await offlineAndWhisperKit.notion.start()
        offlineAndWhisperKit.alsoDrawn = try lateRows(offlineAndWhisperKit.settings, testCase)

        // A second provider, header and engine; the rest as before.
        let bearer = try Self("OpenAI-compatible with a bearer key, stock model", testCase) { settings in
            settings.transcriptionEngine = .whisperKit
            settings.whisperKitCustomModelEnabled = false
            settings.diarize = true
            settings.diarizerMode = .sortformer
            settings.protocolProvider = .openAICompatible
            settings.openAIAPIKeyPlacement = .bearerToken
            settings.openAITemperature = 0.3
            settings.openAITopP = 0.5
            // A token Notion has not accepted yet.
            settings.notionExportEnabled = true
            settings.notionAPIKey = "test-key"
        }

        let off = try Self("everything off", testCase) { settings in
            settings.watchTeams = false
            settings.watchZoom = false
            settings.watchWebex = false
            settings.watchBrowserMeetings = true
            settings.noMic = true
            settings.vadEnabled = false
            settings.transcriptionEngine = .parakeet
            settings.whisperKitCustomModelEnabled = true
            settings.customVocabularyEnabled = false
            settings.diarize = false
            settings.diarizerMode = .offline
            settings.notionExportEnabled = false
            settings.protocolProvider = .none
            settings.openAIAPIKeyPlacement = .customHeader
            settings.checkForUpdates = false
            settings.liveCaptionsOverlayEnabled = false
            settings.recordingRetentionEnabled = false
            settings.recordingStorageLimitEnabled = false
        }
        // As after switching the export off in an open window: still connected.
        off.notion.isNotionConnected = true
        let cohere = try Self("Cohere", testCase) { settings in
            settings.transcriptionEngine = .cohere
            settings.customVocabularyEnabled = true
            settings.protocolProvider = .none
        }
        #if APPSTORE
            return [offlineAndWhisperKit, bearer, off, cohere]
        #else
            let claude = try Self("Claude CLI", testCase) { $0.protocolProvider = .claudeCLI }
            return [offlineAndWhisperKit, bearer, off, cohere, claude]
        #endif
    }

    static func leftoverModels(_ testCase: XCTestCase) async throws -> LegacyWhisperModelsState {
        let state = try modelsNotLookedForYet(testCase)
        await state.refresh()
        return state
    }

    static func modelsNotLookedForYet(_ testCase: XCTestCase) throws -> LegacyWhisperModelsState {
        let base = try testCase.makeTempDirectory(prefix: "settings-catalog-models")
        let variant = "openai_whisper-small"
        let scope = LegacyWhisperModelInventory.Scope(
            legacyBase: base,
            knownVariants: [variant],
            currentBase: base.appendingPathComponent("current"),
            currentRepoRoot: base.appendingPathComponent("current/models"),
            selectedVariant: nil,
        )
        let folder = WhisperKitModelMigration.legacyRepoRoot(for: WhisperKitLocalSnapshot.repoID, base: base)
            .appendingPathComponent(variant)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(count: 7).write(to: folder.appendingPathComponent("config.json"))
        return LegacyWhisperModelsState(scope: { scope }, trash: { _ in })
    }
}

/// The views only read the state the app has cached, so this is never asked.
private final class InertLoginItem: LoginItemRegistering {
    let status = SMAppService.Status.notRegistered

    func register() {}
    func unregister() {}
}
