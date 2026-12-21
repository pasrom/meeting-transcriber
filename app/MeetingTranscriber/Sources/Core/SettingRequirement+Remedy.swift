/// The setting that makes a requirement hold, and how to say so in one line.
package struct SettingRemedy: Equatable {
    package let setting: SettingID
    package let text: String
}

package extension SettingRequirement {
    /// Nil when no setting brings it about: the row then stands for something
    /// that is not there, and nothing can lead to it.
    var remedy: SettingRemedy? {
        switch self {
        case .microphone: Self.needs(.noMicrophone, "off")
        case .voiceActivityDetection: Self.needs(.voiceActivityDetection, "on")
        case let .engine(engine): Self.needs(.transcriptionEngine, engine.label)
        case .customWhisperKitModel: Self.needs(.whisperKitModel, "Custom model\u{2026}")
        case .customVocabulary: Self.needs(.customVocabulary, "on")
        case .vocabularyEngine: Self.otherEngine
        case .captionOverlay: Self.needs(.captionOverlay, "on")
        case .recordingStorageLimit: Self.needs(.recordingStorageLimit, "on")
        case .leftoverWhisperKitModels, .deniedApps: nil
        case .watchedNativeApp: SettingRemedy(setting: .watchTeams, text: "Needs an app in \(SettingsSection.appsToWatch.title)")
        case .diarization: Self.needs(.diarization, "on")
        case let .diarizer(mode): Self.needs(.diarizer, mode.label)
        case .notionExport: Self.needs(.notionExport, "on")
        case .notionConnection: SettingRemedy(setting: .notionAPIToken, text: "Needs a connection to Notion")
        case .meetingNotes: SettingRemedy(setting: .notesProvider, text: "Needs a \(SettingID.notesProvider.name.lowercased())")
        case let .provider(provider): Self.needs(.notesProvider, provider.label)
        case .customAPIKeyHeader: Self.needs(.openAIAuthentication, OpenAIAPIKeyPlacement.customHeader.label)
        #if !APPSTORE // swiftlint:disable:this vertical_whitespace_between_cases
            case .updateChecks: Self.needs(.checkForUpdates, "on")
        #endif
        }
    }

    /// All but one engine read the file, so it names that one.
    private static let otherEngine = SettingRemedy(
        setting: .transcriptionEngine,
        text: "Not with \(SettingID.transcriptionEngine.name): \(TranscriptionEngineSetting.cohere.label)",
    )

    private static func needs(_ setting: SettingID, _ value: String) -> SettingRemedy {
        SettingRemedy(setting: setting, text: "Needs \(setting.name): \(value)")
    }
}

/// Answers a requirement from the settings and the little the panes know
/// besides, without building a pane.
@MainActor
package struct SettingConditions {
    let settings: AppSettings
    let hasLeftoverWhisperKitModels: Bool
    /// Asked only when it matters, since the answer can need the Keychain.
    let isNotionConnected: () -> Bool

    package init(settings: AppSettings, hasLeftoverWhisperKitModels: Bool, isNotionConnected: @escaping () -> Bool) {
        self.settings = settings
        self.hasLeftoverWhisperKitModels = hasLeftoverWhisperKitModels
        self.isNotionConnected = isNotionConnected
    }

    package func meets(_ need: SettingRequirement) -> Bool { // swiftlint:disable:this cyclomatic_complexity
        switch need {
        case .microphone: !settings.noMic
        case .voiceActivityDetection: settings.vadEnabled
        case let .engine(engine): settings.transcriptionEngine == engine
        case .customWhisperKitModel: settings.whisperKitCustomModelEnabled
        case .customVocabulary: settings.customVocabularyEnabled
        case .vocabularyEngine: settings.transcriptionEngine.supportsCustomVocabulary
        case .captionOverlay: settings.liveCaptionsOverlayEnabled
        case .recordingStorageLimit: settings.recordingStorageLimitEnabled
        case .leftoverWhisperKitModels: hasLeftoverWhisperKitModels
        case .diarization: settings.diarize
        case let .diarizer(mode): settings.diarizerMode == mode
        case .watchedNativeApp: settings.watchesNativeApps
        case .deniedApps: !settings.consentDeniedApps.isEmpty
        case .notionExport: settings.notionExportEnabled
        case .notionConnection: isNotionConnected()
        case .meetingNotes: settings.protocolProvider != .none
        case let .provider(provider): settings.protocolProvider == provider
        case .customAPIKeyHeader: settings.openAIAPIKeyPlacement == .customHeader
        #if !APPSTORE // swiftlint:disable:this vertical_whitespace_between_cases
            case .updateChecks: settings.checkForUpdates
        #endif
        }
    }
}
