package extension SettingID {
    /// The name for a list of results. A row's label leaves out what the section
    /// around it says, or goes on from the row above.
    var standaloneName: String {
        switch self {
        case .watchCustomApps: "Add another app to watch"

        case .askBeforeRecordingApps: "Ask before recording, or record automatically"

        case .consentDeniedApps: "Apps never to record"

        case .microphone: "Recording microphone"

        case .voiceActivityThreshold: "Voice activity threshold"

        case .echoRemoval: "Remove echoed remote speech"

        case .silenceWarningDelay: "Warn about a silent track after"

        case .transcriptionEngine: "Transcription engine"

        case .whisperKitModel: "WhisperKit model"

        case .whisperKitCustomVariant: "WhisperKit model variant"

        case .whisperKitCustomModelFolder: "WhisperKit model folder"

        case .whisperKitLanguage: "WhisperKit spoken language"

        case .parakeetModel: "Parakeet model"

        case .parakeetLanguage: "Parakeet spoken language"

        case .cohereModel: "Cohere model"

        case .cohereLanguage: "Cohere spoken language"

        case .leftoverWhisperKitModels: "Move old WhisperKit models to Trash"

        case .standaloneCaptionsSource: "App to caption"

        case .standaloneCaptionsMicrophone: "Include microphone in captions"

        case .captionColors: "Caption colors"

        case .captionFont: "Caption font"

        case .captionOpacity: "Caption background opacity"

        case .captionSpeakerNames: "Show speaker names in captions"

        case .diarizer: "Diarization method"

        case .recognitionStats: "Period of speaker confirmations"

        case .processingStats: "Period of average durations"

        case .notionAPIToken: "Notion API token"

        case .notionDatabase: "Notion database"

        case .notionSpeakerTags: "Include speaker names as Notion tags"

        case .recordingRetentionDays: "Delete recordings after"

        case .recordingStorageLimitSize: "Recording storage limit"

        case .notesProvider: "AI provider"

        case .openAIConnection: "AI provider connection"

        case .openAIModel: "AI provider model"

        case .openAIEndpoint: "AI provider endpoint"

        case .openAIAPIKey: "AI provider API key"

        case .openAIAuthentication: "AI provider authentication"

        case .openAIHeaderName: "API key header name"

        case .openAITemperature: "Override AI provider temperature"

        case .openAITopP: "Override AI provider Top P"

        case .screenRecordingPermission: "Screen Recording permission"

        case .microphonePermission: "Microphone permission"

        #if !APPSTORE
            case .claudeBinary: "Claude CLI program"

            case .claudeAPIKey: "Claude API key"

            case .accessibilityPermission: "Accessibility permission"

            case .hooks: "Hooks"

            case .checkNow: "Check for updates now"
        #endif

        default: name
        }
    }
}
