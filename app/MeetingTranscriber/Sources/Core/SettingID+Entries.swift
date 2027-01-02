package extension SettingID {
    var entry: SettingsEntry {
        switch self {
        case .launchAtLogin: .init(A11yID.launchAtLoginToggle, "Launch at login", .startup)

        case .autoWatch: .init(A11yID.autoWatchToggle, "Start watching when the app opens", .startup)

        case .showWelcomeWindow: .init(A11yID.showWelcomeWindowButton, "Show Welcome Window", .startup)

        case .recordOnly: .init(A11yID.recordOnlyToggle, "Record-only mode", .mode)

        case .watchTeams: .init(A11yID.watchTeamsToggle, "Microsoft Teams", .appsToWatch)

        case .watchZoom: .init(A11yID.watchZoomToggle, "Zoom", .appsToWatch)

        case .watchWebex: .init(A11yID.watchWebexToggle, "Webex", .appsToWatch)

        case .watchWeChat: .init(A11yID.watchWeChatToggle, "WeChat", .appsToWatch)

        case .watchTencentMeeting: .init(A11yID.watchTencentMeetingToggle, "Tencent Meeting", .appsToWatch)

        case .watchFaceTime: .init(A11yID.watchFaceTimeToggle, "FaceTime and Phone", .appsToWatch)

        case .watchWhatsApp: .init(A11yID.watchWhatsAppToggle, "WhatsApp", .appsToWatch)

        case .watchSlack: .init(A11yID.watchSlackToggle, "Slack", .appsToWatch)

        case .watchDiscord: .init(A11yID.watchDiscordToggle, "Discord", .appsToWatch)

        case .watchCustomApps: .init(
                A11yID.watchCustomAppAddButton,
                "Add App\u{2026}",
                .appsToWatch,
                parts: [A11yID.watchCustomAppChoice(0), A11yID.watchCustomAppRemove(0)],
            )

        case .askBeforeRecordingApps:
            .init(
                A11yID.askBeforeRecordingApps, "Ask first or record automatically", .appsToWatch,
                parts: [A11yID.askBeforeRecordingNotificationSettingsButton],
            )

        case .watchBrowserMeetings:
            .init(
                A11yID.watchBrowserToggle, "Detect meetings in browsers", .browserMeetings,
                parts: [A11yID.browserNotificationSettingsButton],
            )

        case .consentDeniedApps:
            .init(
                A11yID.consentDenyListSection, "Answered with \"Never for this app\"", .neverRecordedApps,
                needs: [.deniedApps],
                parts: [A11yID.consentDeniedAppRemove(0)],
            )

        case .pollInterval: .init(A11yID.pollIntervalField, "Check for meetings every", .detection, parts: [A11yID.pollIntervalStepper], fold: .meetingTiming)

        case .gracePeriod: .init(
                A11yID.gracePeriodField,
                "Wait before ending a recording",
                .detection,
                parts: [A11yID.gracePeriodStepper],
                fold: .meetingTiming,
            )

        case .noMicrophone: .init(A11yID.noMicToggle, "No microphone (app audio only)", .microphone)

        case .microphone: .init(A11yID.microphonePicker, "Microphone", .microphone, enabledBy: [.microphone])

        case .startRecordingsMicMuted: .init(
                A11yID.startRecordingsMicMutedToggle,
                "Start recordings with the microphone muted",
                .microphone,
                enabledBy: [.microphone],
            )

        case .micMuteHotkey: .init(
                A11yID.micMuteHotkeyButton,
                "Microphone mute shortcut",
                .microphone,
                enabledBy: [.microphone],
                parts: [A11yID.micMuteHotkeyClearButton],
            )

        case .boostQuietBuiltInMic:
            .init(
                A11yID.boostQuietBuiltInMicToggle,
                "Boost the built-in microphone when another app uses voice processing",
                .microphone,
                enabledBy: [.microphone],
            )

        case .voiceActivityDetection: .init(A11yID.vadToggle, "Voice activity detection (VAD)", .voiceActivityDetection)

        case .voiceActivityThreshold: .init(
                A11yID.vadThresholdSlider,
                "Threshold",
                .voiceActivityDetection,
                needs: [.voiceActivityDetection],
                fold: .speechThreshold,
            )

        case .echoRemoval: .init(A11yID.echoRemovalPicker, "Remove echoed remote speech from", .echo)

        case .silentChannelIndicator: .init(A11yID.silentChannelIndicatorToggle, "Turn the menu bar icon red when a track goes silent", .silentCapture)

        case .silentTrackWatchdog: .init(
                A11yID.silentTrackWatchdogToggle,
                "Restart app audio capture when it goes silent",
                .silentCapture,
                fold: .captureRepair,
            )

        case .silenceWarningDelay: .init(A11yID.silenceWarningDelaySlider, "Warn after", .silentCapture)

        case .transcriptionEngine: .init(A11yID.transcriptionEnginePicker, "Engine", .transcription, parts: [A11yID.loadModelButton])

        case .whisperKitModel: .init(A11yID.whisperKitModelPicker, "Model", .transcription, needs: [.engine(.whisperKit)])

        case .whisperKitCustomRepo:
            .init(
                A11yID.whisperKitCustomRepoField, "Hugging Face repository", .transcription,
                needs: [.engine(.whisperKit), .customWhisperKitModel],
            )

        case .whisperKitCustomVariant:
            .init(
                A11yID.whisperKitCustomVariantField, "Variant", .transcription,
                needs: [.engine(.whisperKit), .customWhisperKitModel],
            )

        case .whisperKitCustomModelFolder:
            .init(
                A11yID.whisperKitCustomModelFolderField, "Or model folder", .transcription,
                needs: [.engine(.whisperKit), .customWhisperKitModel],
                parts: [A11yID.whisperKitCustomModelFolderChooseButton, A11yID.whisperKitCustomModelFolderClearButton],
            )

        case .whisperKitLanguage: .init(A11yID.whisperKitLanguagePicker, "Spoken language", .transcription, needs: [.engine(.whisperKit)])

        case .parakeetModel: .init(A11yID.parakeetModelPicker, "Model", .transcription, needs: [.engine(.parakeet)])

        case .parakeetLanguage: .init(A11yID.parakeetLanguagePicker, "Spoken language", .transcription, needs: [.engine(.parakeet)])

        case .cohereModel: .init(A11yID.cohereModelPicker, "Model", .transcription, needs: [.engine(.cohere)])

        case .cohereLanguage: .init(A11yID.cohereLanguagePicker, "Spoken language", .transcription, needs: [.engine(.cohere)])

        case .unloadModelsWhenIdle: .init(A11yID.unloadModelsWhenIdleToggle, "Unload models when idle", .modelStorage)

        case .customVocabulary: .init(A11yID.customVocabularyToggle, "Use custom vocabulary", .vocabulary, enabledBy: [.vocabularyEngine])

        case .customVocabularyFile:
            .init(
                A11yID.customVocabularyPathField, "Custom vocabulary file", .vocabulary,
                needs: [.customVocabulary], enabledBy: [.vocabularyEngine],
                parts: [A11yID.customVocabularyChooseButton],
            )

        case .terminologyRules:
            .init(
                A11yID.terminologyRulesFilePathField, "Preferred spellings", .vocabulary,
                parts: [A11yID.terminologyRulesFileChooseButton, A11yID.terminologyRulesEditor],
                fold: .preferredSpellings,
            )

        case .leftoverWhisperKitModels:
            .init(
                A11yID.legacyWhisperModelsTrashButton, "Move Selected to Trash\u{2026}", .modelStorage,
                needs: [.leftoverWhisperKitModels],
                parts: [A11yID.legacyWhisperModelToggle(0)],
            )

        case .captionMode: .init(A11yID.captionModePicker, "Show captions", .liveCaptions)

        case .standaloneCaptionsSource: .init(A11yID.standaloneCaptionsSourcePicker, "Listen to", .liveCaptionsSource)

        case .standaloneCaptionsMicrophone: .init(A11yID.standaloneCaptionsMicToggle, "Include microphone", .liveCaptionsSource, enabledBy: [.microphone])

        case .captionOverlay: .init(A11yID.liveCaptionsOverlayToggle, "Show caption overlay", .captionOverlay)

        case .captionSize: .init(A11yID.liveCaptionsSizePicker, "Caption size", .captionOverlay, enabledBy: [.captionOverlay], fold: .captionStyle)

        case .captionColors: .init(A11yID.liveCaptionsThemePicker, "Colors", .captionOverlay, enabledBy: [.captionOverlay], fold: .captionStyle)

        case .captionFont: .init(A11yID.liveCaptionsFontPicker, "Font", .captionOverlay, enabledBy: [.captionOverlay], fold: .captionStyle)

        case .captionOpacity: .init(A11yID.liveCaptionsOpacitySlider, "Background opacity", .captionOverlay, enabledBy: [.captionOverlay], fold: .captionStyle)

        case .captionSpeakerNames: .init(
                A11yID.liveCaptionsSpeakerNamesToggle,
                "Show speaker names",
                .captionOverlay,
                enabledBy: [.captionOverlay],
                fold: .captionStyle,
            )

        case .captionEngine: .init(A11yID.liveCaptionsEngineToggle, "Show caption engine", .captionOverlay, enabledBy: [.captionOverlay], fold: .captionStyle)

        case .saveCaptions: .init(A11yID.liveTranscriptFileToggle, "Save captions to a file", .saveCaptions)

        case .captionsFolder: .init(A11yID.liveTranscriptFolderButton, "Open Captions Folder", .saveCaptions)

        case .diarization: .init(A11yID.diarizationToggle, "Tell speakers apart", .diarization)

        case .diarizer: .init(A11yID.diarizerModePicker, "Method", .diarization, needs: [.diarization])

        case .minSpeakers: .init(A11yID.minSpeakersPicker, "Minimum speakers", .diarization, needs: [.diarization, .diarizer(.offline)], fold: .speakerCount)

        case .maxSpeakers: .init(A11yID.maxSpeakersPicker, "Maximum speakers", .diarization, needs: [.diarization, .diarizer(.offline)], fold: .speakerCount)

        case .clusterThreshold:
            .init(
                A11yID.clusterThresholdSlider, "Cluster threshold", .diarization,
                needs: [.diarization, .diarizer(.offline)],
                parts: [A11yID.diarizerTuningResetButton],
                fold: .diarizationTuning,
            )

        case .warmStartFa: .init(A11yID.warmStartFaSlider, "Warm-start Fa", .diarization, needs: [.diarization, .diarizer(.offline)], fold: .diarizationTuning)

        case .warmStartFb: .init(A11yID.warmStartFbSlider, "Warm-start Fb", .diarization, needs: [.diarization, .diarizer(.offline)], fold: .diarizationTuning)

        case .minSegmentDuration:
            .init(
                A11yID.minSegmentDurationSlider, "Min segment duration", .diarization,
                needs: [.diarization, .diarizer(.offline)],
                fold: .diarizationTuning,
            )

        case .excludeOverlap: .init(
                A11yID.excludeOverlapToggle,
                "Exclude overlap",
                .diarization,
                needs: [.diarization, .diarizer(.offline)],
                fold: .diarizationTuning,
            )

        case .autoOpenSpeakerNaming:
            .init(
                A11yID.autoOpenSpeakerNamingToggle, "Open naming window automatically", .speakerNaming,
                needs: [.diarization],
            )

        case .staleNamingTimeout: .init(A11yID.staleNamingTimeoutPicker, "Keep unnamed meetings for", .speakerNaming, needs: [.diarization])

        case .micName: .init(A11yID.micNameField, "Your name", .speakerIdentity)

        case .knownVoices: .init(A11yID.knownVoicesManageButton, "Manage Known Voices\u{2026}", .knownVoices)

        case .recognitionStats:
            .init(
                A11yID.recognitionStatsWindowPicker, "Period", .recognitionStats,
                parts: [A11yID.recognitionStatsLogFolderButton, A11yID.recognitionStatsReloadButton],
                fold: .recognitionStats,
            )

        case .processingStats:
            .init(
                A11yID.processingStatsWindowPicker, "Period", .processingStats,
                parts: [A11yID.processingStatsLogFolderButton, A11yID.processingStatsReloadButton],
                fold: .processingStats,
            )

        case .outputFolder: .init(A11yID.outputFolderChooseButton, "Save files to", .outputFolder, parts: [A11yID.outputFolderResetButton])

        case .notionExport: .init(A11yID.notionExportToggle, "Export to Notion database", .notionExport)

        case .notionAPIToken:
            .init(
                A11yID.notionAPIKeyField, "API token", .notionExport,
                needs: [.notionExport],
                parts: [A11yID.notionTestConnectionButton],
            )

        case .notionDatabase:
            .init(
                A11yID.notionDatabasePicker, "Database", .notionExport,
                needs: [.notionExport, .notionConnection],
                parts: [
                    A11yID.notionRefreshButton,
                    A11yID.notionConfirmDatabaseButton,
                    A11yID.notionUpgradeSchemaButton,
                    A11yID.notionParentPagePicker,
                    A11yID.notionParentPageField,
                    A11yID.notionInitDatabaseButton,
                    A11yID.notionDatabaseIDField,
                ],
            )

        case .notionSkipLocalMarkdown:
            .init(
                A11yID.notionSkipLocalMarkdownToggle, "Skip local Markdown file on success", .notionExport,
                needs: [.notionExport],
            )

        case .notionSpeakerTags: .init(A11yID.notionSpeakerTagsToggle, "Include speaker names as tags", .notionExport, needs: [.notionExport])

        #if !APPSTORE
            // One setting: a hook's own switches come and go with the list.
            case .hooks: .init(
                    A11yID.hookAddButton,
                    "Add Hook",
                    .hooks,
                    parts: BuiltInHookKind.allCases.map { A11yID.hookAddItem($0.rawValue) }
                        + [.toggle, .runAgain, .details, .clear, .edit, .remove].map { A11yID.hookBuiltIn(0, $0) } + [
                            A11yID.hookAddOwnItem,
                            A11yID.hookUnreadableRemoveButton(0),
                            A11yID.hookToggle(0),
                            A11yID.hookEventToggle(0, "recording.finished"),
                            A11yID.hookEventToggle(0, "transcript.finished"),
                            A11yID.hookEventToggle(0, "notes.finished"),
                            A11yID.hookNamesToggle(0),
                            A11yID.hookRunAgainButton(0),
                            A11yID.hookDetailsButton(0),
                            A11yID.hookClearButton(0),
                            A11yID.hookRemoveButton(0),
                        ],
                )
        #endif

        case .compressKeptRecordings: .init(A11yID.compressKeptRecordingsToggle, "Store recordings as FLAC (lossless)", .recordingStorage)

        case .compressExistingRecordings:
            .init(
                A11yID.compressExistingRecordingsButton, "Compress Existing Recordings\u{2026}", .olderRecordings,
                parts: [A11yID.compressExistingRecordingsCancelButton],
                fold: .olderRecordings,
            )

        case .keepCombinedRecording: .init(A11yID.keepCombinedRecordingToggle, "Keep combined recording", .recordingStorage)

        case .exportCombinedRecording:
            .init(
                A11yID.exportCombinedRecordingButton, "Export Combined Recording...", .recordingStorage,
                parts: [A11yID.exportCombinedRecordingCancelButton],
            )

        case .recordingRetention: .init(A11yID.recordingRetentionToggle, "Delete old recordings", .recordingRetention)

        case .recordingRetentionDays: .init(
                A11yID.recordingRetentionDaysField, "Delete after", .recordingRetention,
                parts: [A11yID.recordingRetentionDaysStepper],
            )

        case .recordingStorageLimit: .init(A11yID.recordingStorageLimitToggle, "Limit recording storage", .recordingRetention)

        case .recordingStorageLimitSize: .init(A11yID.recordingStorageLimitStepper, "Storage limit", .recordingRetention, enabledBy: [.recordingStorageLimit])

        case .notesLanguage: .init(A11yID.notesLanguagePicker, "Notes language", .meetingNotes)

        case .includeFullTranscript: .init(A11yID.includeFullTranscriptToggle, "Include full transcript", .meetingNotes)

        case .saveRawTranscript: .init(A11yID.saveRawTranscriptToggle, "Save raw transcript separately", .meetingNotes)

        case .aiTitleForFilenames: .init(A11yID.useAITitleForFilenamesToggle, "Name files with AI meeting title", .meetingNotes)

        case .addFrontmatter: .init(A11yID.addFrontmatterToNotesToggle, "Add YAML frontmatter", .meetingNotes)

        case .notifyOnNotesFailure: .init(A11yID.notifyOnMeetingNotesFailureToggle, "Notify when meeting notes fail", .meetingNotes)

        case .defaultTemplate: .init(A11yID.protocolTemplateDefaultPicker, "Default template", .meetingNotesTemplates, needs: [.meetingNotes])

        case .newTemplate:
            .init(
                A11yID.protocolTemplateNewButton, "New Template\u{2026}", .meetingNotesTemplates,
                needs: [.meetingNotes],
                parts: [
                    A11yID.protocolTemplateEdit(0),
                    A11yID.protocolTemplateOpenInEditor(0),
                    A11yID.protocolTemplateOpenWithApp(0, 0),
                    A11yID.protocolTemplateOpenWithOther(0),
                    A11yID.protocolTemplateShowInFinder(0),
                    A11yID.protocolTemplateDelete(0),
                ],
            )

        case .templatesFolder:
            .init(
                A11yID.protocolTemplatesOpenFolderButton, "Open Templates Folder", .meetingNotesTemplates,
                needs: [.meetingNotes],
            )

        case .notesProvider: .init(A11yID.notesProviderPicker, "Provider", .aiProvider)

        #if !APPSTORE
            case .claudeBinary: .init(A11yID.claudeBinaryPicker, "Claude CLI", .aiProvider, needs: [.provider(.claudeCLI)])

            case .claudeAPIKey: .init(A11yID.claudeAPIKeyField, "API key", .aiProvider, needs: [.provider(.claudeCLI)])
        #endif

        case .openAIConnection:
            .init(
                A11yID.openAIConnectionPicker, "Connection", .aiProvider,
                needs: [.provider(.openAICompatible)],
                parts: [A11yID.openAIConnectionAddButton, A11yID.openAIConnectionDeleteButton, A11yID.openAIConnectionRenameButton],
            )

        case .openAIModel:
            .init(
                A11yID.openAIModelField, "Model", .aiProvider,
                needs: [.provider(.openAICompatible)],
                parts: [A11yID.openAIRefreshModelsButton],
            )

        case .openAIEndpoint: .init(A11yID.openAIEndpointField, "Endpoint", .connectionSettings, needs: [.provider(.openAICompatible)])

        case .openAIAPIKey: .init(A11yID.openAIAPIKeyField, "API key", .connectionSettings, needs: [.provider(.openAICompatible)])

        case .openAIAuthentication:
            .init(
                A11yID.openAIAPIKeyPlacementPicker, "Authentication", .connectionSettings,
                needs: [.provider(.openAICompatible)],
                fold: .connectionOptions,
            )

        case .openAIHeaderName:
            .init(
                A11yID.openAIAPIKeyHeaderNameField, "Header name", .connectionSettings,
                needs: [.provider(.openAICompatible), .customAPIKeyHeader],
                fold: .connectionOptions,
            )

        case .openAITemperature:
            .init(
                A11yID.openAITemperatureToggle, "Override temperature", .connectionSettings,
                needs: [.provider(.openAICompatible)],
                parts: [A11yID.openAITemperatureValue],
                fold: .connectionOptions,
            )

        case .openAITopP:
            .init(
                A11yID.openAITopPToggle, "Override Top P", .connectionSettings,
                needs: [.provider(.openAICompatible)],
                parts: [A11yID.openAITopPValue],
                fold: .connectionOptions,
            )

        case .screenRecordingPermission: .init(A11yID.screenRecordingPermissionRow, "Screen Recording", .permissions)

        case .microphonePermission: .init(A11yID.microphonePermissionRow, "Microphone", .permissions, parts: [A11yID.permissionsRefreshButton])

        #if !APPSTORE
            case .accessibilityPermission: .init(A11yID.accessibilityPermissionRow, "Accessibility", .permissions)
        #endif

        case .verboseDiagnostics: .init(A11yID.verboseDiagnosticsToggle, "Verbose diagnostic logging", .logging)

        case .exportDiagnostics: .init(A11yID.exportDiagnosticsButton, "Export Diagnostics\u{2026}", .logging)

        case .diagnosticLogsFolder: .init(A11yID.diagnosticLogsFolderButton, "Open Diagnostic Logs Folder", .logging)

        #if !APPSTORE
            case .automationAPI: .init(A11yID.automationAPIToggle, "Local Automation API", .automation)

            case .checkForUpdates: .init(A11yID.checkForUpdatesToggle, "Check for updates", .updates)

            case .includePreReleases: .init(A11yID.includePreReleasesToggle, "Include pre-releases", .updates, needs: [.updateChecks])

            case .checkNow: .init(A11yID.checkNowButton, "Check Now", .updates, parts: [A11yID.updateDownload, A11yID.updateCopyBrewCommand])
        #endif
        }
    }
}
