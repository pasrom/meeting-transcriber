import Foundation

package extension SettingID {
    /// What a user may look for that the setting's name, section and pane do not say.
    var searchWords: [String] {
        switch self {
        case .launchAtLogin: ["autostart", "login item", "open at startup"]

        case .autoWatch: ["automatic recording", "auto record", "detection", "autostart"]

        case .showWelcomeWindow: ["first start", "setup", "onboarding", "test recording", "microphone test", "sound check"]

        case .recordOnly: ["no transcription", "audio only"]

        case .watchTeams: ["meeting app"]

        case .watchZoom: ["meeting app"]

        case .watchWebex: ["meeting app", "Cisco"]

        case .watchWeChat: ["meeting app", "Weixin"]

        case .watchTencentMeeting: ["meeting app", "VooV"]

        case .watchFaceTime: ["meeting app", "iPhone", "call"]

        case .watchWhatsApp: ["meeting app", "call"]

        case .watchSlack: ["meeting app", "huddle"]

        case .watchDiscord: ["meeting app", "voice channel"]

        case .watchCustomApps: ["custom app", "other app", "own app"]

        case .askBeforeRecordingApps:
            [
                "ask before recording", "automatic recording", "auto record", "without asking", "consent", "confirm", "prompt", "question",
                "private call", "Focus", "Do Not Disturb",
            ]

        #if APPSTORE
            case .watchBrowserMeetings: ["browser web meetings", "Google Meet", "Chrome", "Firefox", "Focus", "Do Not Disturb"]
        #else
            case .watchBrowserMeetings: ["browser web meetings", "Google Meet", "Chrome", "Firefox", "Safari", "Focus", "Do Not Disturb"]
        #endif

        case .consentDeniedApps: ["never record", "block", "exclude", "ignore", "deny list"]

        case .pollInterval: ["poll interval", "seconds", "how often"]

        case .gracePeriod: ["grace period", "meeting end", "stop", "seconds"]

        case .noMicrophone: ["without microphone", "mute"]

        case .microphone: ["input device", "headset"]

        case .startRecordingsMicMuted: ["mic muted", "privacy"]

        case .micMuteHotkey: ["mute mic shortcut", "hotkey", "keyboard", "unmute"]

        case .boostQuietBuiltInMic: ["quiet", "volume", "gain", "level", "FaceTime", "browser"]

        case .voiceActivityDetection: ["silence", "speech", "pauses", "cut off"]

        case .voiceActivityThreshold: ["VAD", "sensitivity", "silence"]

        case .echoRemoval: ["echo cancellation", "AEC", "loudspeaker", "bleed", "duplicate", "twice"]

        case .silentChannelIndicator: ["detect silent capture channel", "no audio", "warning", "red icon"]

        case .silentTrackWatchdog: ["rebuild a silent app-audio capture", "no audio", "repair"]

        case .silenceWarningDelay: ["silent channel", "seconds", "notification"]

        case .transcriptionEngine: ["WhisperKit", "Whisper", "Parakeet", "Cohere", "speech recognition", "load model"]

        case .whisperKitModel: ["Whisper", "large", "small", "turbo", "custom model"]

        case .whisperKitCustomRepo: ["custom model", "download"]

        case .whisperKitCustomVariant: ["custom model", "Hugging Face"]

        case .whisperKitCustomModelFolder: ["custom model", "local", "offline"]

        case .whisperKitLanguage: ["auto-detect"]

        case .parakeetModel: ["Parakeet", "v3", "Ultra"]

        case .parakeetLanguage: ["auto-detect"]

        case .cohereModel: ["Cohere Transcribe", "variant"]

        case .cohereLanguage: ["auto-detect"]

        case .unloadModelsWhenIdle: ["memory", "RAM"]

        case .customVocabulary: ["names", "terms", "jargon", "hints"]

        case .customVocabularyFile: ["names", "terms", "text file"]

        case .terminologyRules: ["canonical terminology", "terminology rules", "replace", "correct", "rules file"]

        case .leftoverWhisperKitModels: ["old models", "Documents", "disk space", "delete"]

        case .captionMode: ["live transcript", "subtitles", "always"]

        case .standaloneCaptionsSource: ["app", "captions without recording"]

        case .standaloneCaptionsMicrophone: ["captions", "own voice"]

        case .captionOverlay: ["subtitles", "bar", "window"]

        case .captionSize: ["font size", "text size", "large"]

        case .captionColors: ["theme", "contrast", "captions"]

        case .captionFont: ["typeface", "captions"]

        case .captionOpacity: ["transparency", "captions"]

        case .captionSpeakerNames: ["captions", "labels"]

        case .captionEngine: ["model name", "captions"]

        case .saveCaptions: ["live transcript", "JSON Lines", "export"]

        case .captionsFolder: ["live transcript", "Finder"]

        case .diarization: ["speaker diarization", "who spoke", "speaker separation"]

        case .diarizer: ["diarizer", "Offline", "Sortformer", "Nemotron", "speaker separation"]

        case .minSpeakers: ["number of speakers", "count"]

        case .maxSpeakers: ["number of speakers", "count"]

        case .clusterThreshold: ["diarization tuning", "experimental", "similarity"]

        case .warmStartFa: ["diarization tuning", "experimental", "precision", "VBx"]

        case .warmStartFb: ["diarization tuning", "experimental", "recall", "VBx"]

        case .minSegmentDuration: ["diarization tuning", "experimental", "short turns"]

        case .excludeOverlap: ["diarization tuning", "experimental", "crosstalk"]

        case .autoOpenSpeakerNaming: ["popup", "name speakers", "notification"]

        case .staleNamingTimeout: ["waiting", "expire", "days", "name speakers"]

        case .micName: ["mic speaker name", "my name", "own voice"]

        case .knownVoices: ["voice profiles", "rename", "delete", "merge", "enroll"]

        case .recognitionStats: ["accuracy", "known voices", "window", "days"]

        case .processingStats: ["duration", "speed", "window", "days"]

        case .outputFolder: ["output folder", "recording folder", "location", "directory"]

        case .notionExport: ["integration", "sync"]

        case .notionAPIToken: ["Notion", "key", "secret"]

        case .notionDatabase: ["Notion", "page", "columns"]

        case .notionSkipLocalMarkdown: ["Notion", "no file"]

        case .notionSpeakerTags: ["Notion", "participants"]

        #if !APPSTORE
            case .hooks: ["script", "program", "automation", "webhook", "Obsidian", "copy notes", "after a meeting"]
        #endif

        case .compressKeptRecordings: ["compress", "smaller", "WAV", "disk space"]

        case .compressExistingRecordings: ["FLAC", "convert", "disk space"]

        case .keepCombinedRecording: ["mix", "single file", "disk space"]

        case .exportCombinedRecording: ["mix", "single file", "rebuild"]

        case .recordingRetention: ["clean up", "remove", "disk space", "after processing"]

        case .recordingRetentionDays: ["days", "keep recordings for", "clean up"]

        case .recordingStorageLimit: ["disk space", "delete oldest", "quota"]

        case .recordingStorageLimitSize: ["GB", "disk space", "quota"]

        case .notesLanguage: ["protocol", "summary", "German", "English"]

        case .includeFullTranscript: ["protocol", "append"]

        case .saveRawTranscript: ["text file"]

        case .aiTitleForFilenames: ["filename", "rename"]

        case .addFrontmatter: ["Obsidian", "metadata", "properties"]

        case .notifyOnNotesFailure: ["notification", "error", "alert"]

        case .defaultTemplate: ["prompt", "format", "notes"]

        case .newTemplate: ["prompt", "create", "edit", "delete"]

        case .templatesFolder: ["prompt", "Finder", "Markdown"]

        #if APPSTORE
            case .notesProvider: ["LLM", "OpenAI", "Ollama", "LM Studio", "none", "summary"]
        #else
            case .notesProvider: ["LLM", "Claude", "OpenAI", "Ollama", "LM Studio", "none", "summary"]
        #endif

        #if !APPSTORE
            case .claudeBinary: ["Claude Code", "command"]

            case .claudeAPIKey: ["Claude", "Anthropic", "billing"]
        #endif

        case .openAIConnection: ["OpenAI", "profile", "saved"]

        case .openAIModel: ["OpenAI", "LLM", "GPT", "Ollama"]

        case .openAIEndpoint: ["OpenAI", "URL", "server", "localhost"]

        case .openAIAPIKey: ["OpenAI", "token", "secret"]

        case .openAIAuthentication: ["advanced", "bearer", "header"]

        case .openAIHeaderName: ["advanced", "HTTP", "API key"]

        case .openAITemperature: ["advanced", "sampling"]

        case .openAITopP: ["advanced", "sampling", "nucleus"]

        case .screenRecordingPermission: ["privacy", "grant", "meeting title"]

        case .microphonePermission: ["privacy", "grant", "access"]

        #if !APPSTORE
            case .accessibilityPermission: ["privacy", "grant", "Teams", "participant names"]
        #endif

        case .verboseDiagnostics: ["debug", "troubleshoot"]

        case .exportDiagnostics: ["log", "bug report", "support"]

        case .diagnosticLogsFolder: ["log files", "Finder"]

        #if !APPSTORE
            case .automationAPI: ["RPC", "Stream Deck", "hotkey", "script", "mt-cli", "HTTP"]

            case .checkForUpdates: ["new version", "automatic"]

            case .includePreReleases: ["beta", "update"]

            case .checkNow: ["update", "new version", "download", "Homebrew"]
        #endif
        }
    }
}
