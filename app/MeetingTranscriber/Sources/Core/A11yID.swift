import Foundation

/// Single source of truth for the accessibility identifiers used as automation
/// handles (ViewInspector `find`, the `/ui/tree` + `/ui/press` harness).
///
/// Referencing these constants from the SwiftUI `.accessibilityIdentifier`
/// modifier, the ViewInspector tests, and the `/ui/press` allowlist makes the
/// compiler catch a drifted identifier across those call sites — a raw string
/// literal duplicated per site drifts silently. Shell drivers (`test_rpc.sh`,
/// curl) use the raw string value and are not compiler-checked — keep them in
/// sync by hand when a value changes.
///
/// The controls of every setting have an entry, since the settings catalog
/// (`SettingID`) names them by it; help badges have none. Elsewhere add one on
/// demand when a test or the harness needs to find/drive a control. The string
/// values are the stable contract (VoiceOver + tests + allowlist read them) and
/// are heterogeneous on purpose (some kebab-case, some camelCase — they mirror
/// the pre-existing identifiers); don't "tidy" or otherwise change a value
/// without updating every site.
package enum A11yID {
    // Welcome window. Its other controls are the ones from Settings.
    package static let firstStartNotesStatus = "firstStartNotesStatus"
    package static let firstStartClaudeInstallLink = "firstStartClaudeInstallLink"
    package static let firstStartUseClaudeButton = "firstStartUseClaudeButton"
    package static let firstStartNotesSettingsButton = "firstStartNotesSettingsButton"
    /// "Not Now", or "Done" while the app is watching.
    package static let firstStartDoneButton = "firstStartDoneButton"
    package static let firstStartWatchButton = "firstStartWatchButton"
    package static let recordingTestButton = "recordingTestButton"

    /// Per track of the test recording: "microphone" or "app".
    package static func recordingTestLevel(_ track: String) -> String {
        "recordingTestLevel.\(track)"
    }

    package static func recordingTestVerdict(_ track: String) -> String {
        "recordingTestVerdict.\(track)"
    }

    /// Opens a pane of System Settings from the verdict of a track.
    package static func recordingTestPaneButton(_ pane: String, track: String) -> String {
        "recordingTestPaneButton.\(track).\(pane)"
    }

    // Settings.
    package static let recordOnlyToggle = "recordOnlyToggle"
    package static let autoWatchToggle = "autoWatchToggle"
    /// Stays off the `/ui/press` allowlist: a live press would add a real login item.
    package static let launchAtLoginToggle = "launchAtLoginToggle"
    package static let launchAtLoginHint = "launchAtLoginHint"
    package static let showWelcomeWindowButton = "showWelcomeWindowButton"
    package static let noMicToggle = "noMicToggle"
    package static let microphonePicker = "microphonePicker"
    package static let startRecordingsMicMutedToggle = "startRecordingsMicMutedToggle"
    package static let micOnlyStartsUnmutedNote = "micOnlyStartsUnmutedNote"
    package static let boostQuietBuiltInMicToggle = "boostQuietBuiltInMicToggle"
    package static let micMuteHotkeyButton = "micMuteHotkeyButton"
    package static let micMuteHotkeyConflict = "micMuteHotkeyConflict"
    package static let micMuteHotkeyClearButton = "micMuteHotkeyClearButton"
    package static let watchTeamsToggle = "watchTeamsToggle"
    package static let watchZoomToggle = "watchZoomToggle"
    package static let watchWebexToggle = "watchWebexToggle"
    package static let watchWeChatToggle = "watchWeChatToggle"
    package static let watchTencentMeetingToggle = "watchTencentMeetingToggle"
    package static let watchFaceTimeToggle = "watchFaceTimeToggle"
    package static let watchWhatsAppToggle = "watchWhatsAppToggle"
    package static let watchCustomAppAddButton = "watchCustomAppAddButton"
    package static let watchBrowserToggle = "watchBrowserToggle"
    package static let watchSlackToggle = "watchSlackToggle"
    package static let watchDiscordToggle = "watchDiscordToggle"
    package static let browserNotificationSettingsButton = "browserNotificationSettingsButton"
    package static let pollIntervalField = "pollIntervalField"
    package static let pollIntervalStepper = "pollIntervalStepper"
    package static let gracePeriodField = "gracePeriodField"
    package static let gracePeriodStepper = "gracePeriodStepper"
    package static let browserConsentWarning = "browserConsentWarning"
    package static let consentDenyListSection = "consentDenyListSection"
    package static let askBeforeRecordingApps = "askBeforeRecordingApps"
    package static let askBeforeRecordingWarning = "askBeforeRecordingWarning"
    package static let askBeforeRecordingNotificationSettingsButton = "askBeforeRecordingNotificationSettingsButton"
    package static let focusHint = "focusHint"
    package static let focusSettingsLink = "focusSettingsLink"

    /// Per-row Remove button in the never-record list, addressed by ROW INDEX,
    /// never by app name. `GET /ui/tree` publishes identifiers unredacted
    /// precisely because they are app-set and never user input; interpolating
    /// the app name would hand a holder of the local automation token the list
    /// of apps the user refused to have recorded, through the one field that
    /// endpoint deliberately does not sanitise.
    package static func consentDeniedAppRemove(_ index: Int) -> String {
        "consentDeniedAppRemove.\(index)"
    }

    /// The choice of an added app, and its Remove button: by ROW INDEX for the
    /// reason above. The built-in apps' choices keep the names they had as
    /// switches (`watchTeamsToggle`), since scripts outside this repository may
    /// use them.
    package static func watchCustomAppChoice(_ index: Int) -> String {
        "watchCustomAppChoice.\(index)"
    }

    package static func watchCustomAppRemove(_ index: Int) -> String {
        "watchCustomAppRemove.\(index)"
    }

    /// Menu bar job row's Retry button, addressed by ROW INDEX like
    /// `consentDeniedAppRemove`, so every row's button has its own handle and
    /// no meeting title ends up in an identifier.
    package static func jobRetryButton(_ index: Int) -> String {
        "jobRetryButton.\(index)"
    }

    package static func jobNotionRetryButton(_ index: Int) -> String {
        "jobNotionRetryButton.\(index)"
    }

    package static func jobNotesRetryButton(_ index: Int) -> String {
        "jobNotesRetryButton.\(index)"
    }

    package static func jobFinishWithoutNamesButton(_ index: Int) -> String {
        "jobFinishWithoutNamesButton.\(index)"
    }

    package static let retryAllMeetingNotesButton = "retryAllMeetingNotesButton"
    package static let generateNotesFromTranscriptButton = "generateNotesFromTranscriptButton"

    /// Menu bar items that answer an open browser consent prompt.
    package static let menuRecordPendingConsent = "menuRecordPendingConsent"
    package static let menuDeclinePendingConsent = "menuDeclinePendingConsent"

    /// Menu bar item that keeps a recording going past its limit.
    package static let menuKeepRecording = "menuKeepRecording"

    /// Menu bar item and status line of standalone live captions.
    package static let menuStandaloneCaptionsToggle = "menuStandaloneCaptionsToggle"
    package static let menuStandaloneCaptionsStatus = "menuStandaloneCaptionsStatus"
    package static let menuRetrySpeechModel = "menuRetrySpeechModel"

    package static let recordOnlyBanner = "recordOnlyBanner"
    package static let recordOnlyHintButton = "recordOnlyHintButton"
    /// Settings → Diagnostics: the line saying where the diagnostics export went.
    package static let diagnosticExportStatus = "diagnosticExportStatus"
    package static let accessibilityPermissionRow = "accessibilityPermissionRow"
    package static let screenRecordingPermissionRow = "screenRecordingPermissionRow"
    package static let microphonePermissionRow = "microphonePermissionRow"
    package static let permissionsRefreshButton = "permissionsRefreshButton"
    package static let verboseDiagnosticsToggle = "verboseDiagnosticsToggle"
    package static let exportDiagnosticsButton = "exportDiagnosticsButton"
    package static let diagnosticLogsFolderButton = "diagnosticLogsFolderButton"
    package static let automationAPIToggle = "automationAPIToggle"
    package static let automationAPIProblem = "automationAPIProblem"
    package static let transcriptionEnginePicker = "transcriptionEnginePicker"
    package static let loadModelButton = "loadModelButton"
    package static let unloadModelsWhenIdleToggle = "unloadModelsWhenIdleToggle"
    /// Opens a confirmation dialog, so it stays off the `/ui/press` allowlist.
    package static let legacyWhisperModelsTrashButton = "legacyWhisperModelsTrashButton"

    /// Per-variant checkbox in the old-models row, addressed by ROW INDEX like
    /// `consentDeniedAppRemove`.
    package static func legacyWhisperModelToggle(_ index: Int) -> String {
        "legacyWhisperModelToggle.\(index)"
    }

    package static let notesLanguagePicker = "notesLanguagePicker"
    package static let notesProviderPicker = "notesProviderPicker"
    package static let claudeBinaryPicker = "claudeBinaryPicker"
    package static let notifyOnMeetingNotesFailureToggle = "notifyOnMeetingNotesFailureToggle"
    package static let protocolTemplateDefaultPicker = "protocolTemplateDefaultPicker"
    /// New Template… opens a sheet, so it stays off the `/ui/press` allowlist.
    package static let protocolTemplateNewButton = "protocolTemplateNewButton"
    package static let protocolTemplateNewNameField = "protocolTemplateNewNameField"
    package static let protocolTemplateNewCancelButton = "protocolTemplateNewCancelButton"
    package static let protocolTemplateNewCreateButton = "protocolTemplateNewCreateButton"
    package static let protocolTemplatesOpenFolderButton = "protocolTemplatesOpenFolderButton"

    /// A template row's split button Edit, addressed by ROW INDEX, never by
    /// template name: the name is user input, for the reason on
    /// `consentDeniedAppRemove`. Its arrow opens a menu, so it and the items
    /// below stay off the `/ui/press` allowlist.
    package static func protocolTemplateEdit(_ index: Int) -> String {
        "protocolTemplateEdit.\(index)"
    }

    /// Edit's menu item "Open in <app>", addressed like `protocolTemplateEdit`.
    package static func protocolTemplateOpenInEditor(_ index: Int) -> String {
        "protocolTemplateOpenInEditor.\(index)"
    }

    /// An app in the Open With submenu of row `index`, by its position there.
    package static func protocolTemplateOpenWithApp(_ index: Int, _ position: Int) -> String {
        "protocolTemplateOpenWithApp.\(index).\(position)"
    }

    /// "Other…" in the Open With submenu of row `index`; it opens a panel.
    package static func protocolTemplateOpenWithOther(_ index: Int) -> String {
        "protocolTemplateOpenWithOther.\(index)"
    }

    package static func protocolTemplateShowInFinder(_ index: Int) -> String {
        "protocolTemplateShowInFinder.\(index)"
    }

    /// A template row's Delete button, addressed like `protocolTemplateEdit`.
    package static func protocolTemplateDelete(_ index: Int) -> String {
        "protocolTemplateDelete.\(index)"
    }

    /// Move to Trash in the confirmation of row `index`'s Delete. It sits in
    /// a dialog, so it stays off the `/ui/press` allowlist too.
    package static func protocolTemplateConfirmDelete(_ index: Int) -> String {
        "protocolTemplateConfirmDelete.\(index)"
    }

    package static let includeFullTranscriptToggle = "includeFullTranscriptToggle"
    package static let saveRawTranscriptToggle = "saveRawTranscriptToggle"
    package static let useAITitleForFilenamesToggle = "useAITitleForFilenamesToggle"
    package static let addFrontmatterToNotesToggle = "addFrontmatterToNotesToggle"
    package static let openAIAPIKeyField = "openAIAPIKeyField"
    package static let openAIEndpointField = "openAIEndpointField"
    package static let openAIModelField = "openAIModelField"
    package static let transcriptDestinationNote = "transcriptDestinationNote"
    package static let unknownNotesProviderNote = "unknownNotesProviderNote"
    package static let unreadableConnectionNote = "unreadableConnectionNote"
    package static let claudeAPIKeyBillingNote = "claudeAPIKeyBillingNote"
    package static let openAIConnectionPicker = "openAIConnectionPicker"
    package static let openAIConnectionRenameButton = "openAIConnectionRenameButton"
    package static let openAIRefreshModelsButton = "openAIRefreshModelsButton"
    package static let openAIConnectionAddButton = "openAIConnectionAddButton"
    package static let openAIConnectionDeleteButton = "openAIConnectionDeleteButton"
    package static let claudeAPIKeyField = "claudeAPIKeyField"
    package static let openAIAPIKeyPlacementPicker = "openAIAPIKeyPlacementPicker"
    package static let openAIAPIKeyHeaderNameField = "openAIAPIKeyHeaderNameField"
    package static let openAIAPIKeyHeaderNameWarning = "openAIAPIKeyHeaderNameWarning"
    package static let openAITemperatureToggle = "openAITemperatureToggle"
    package static let openAITemperatureValue = "openAITemperatureValue"
    package static let openAITopPToggle = "openAITopPToggle"
    package static let openAITopPValue = "openAITopPValue"
    package static let notionExportToggle = "notionExportToggle"
    package static let notionConfigurationNotice = "notionConfigurationNotice"
    package static let notionSkipLocalMarkdownToggle = "notionSkipLocalMarkdownToggle"
    package static let notionSpeakerTagsToggle = "notionSpeakerTagsToggle"
    package static let notionConfirmDatabaseButton = "notionConfirmDatabaseButton"
    package static let apiKeyNotice = "apiKeyNotice"
    package static let notionAPIKeyField = "notionAPIKeyField"
    package static let notionDatabasePicker = "notionDatabasePicker"
    package static let notionDatabaseIDField = "notionDatabaseIDField"
    package static let notionTestConnectionButton = "notionTestConnectionButton"
    package static let notionParentPagePicker = "notionParentPagePicker"
    package static let notionParentPageField = "notionParentPageField"
    package static let notionInitDatabaseButton = "notionInitDatabaseButton"
    package static let notionUpgradeSchemaButton = "notionUpgradeSchemaButton"
    package static let notionRefreshButton = "notionRefreshButton"
    // Hooks, all with the prefix `hook`: a test keeps them off what the debug
    // routes may press or type into. Rows are addressed by their index.
    package static let hookAddButton = "hookAddButton"
    package static let hookDocumentationLink = "hookDocumentationLink"
    package static func hookToggle(_ index: Int) -> String {
        "hookToggle.\(index)"
    }

    package static func hookEventToggle(_ index: Int, _ event: String) -> String {
        "hookEventToggle.\(index).\(event)"
    }

    /// The box that lets a hook suggest speaker names.
    package static func hookNamesToggle(_ index: Int) -> String {
        "hookNamesToggle.\(index)"
    }

    /// Why that box cannot be set, or what became of the last question.
    package static func hookNamesStatus(_ index: Int) -> String {
        "hookNamesStatus.\(index)"
    }

    package static func hookStatus(_ index: Int) -> String {
        "hookStatus.\(index)"
    }

    package static func hookRunAgainButton(_ index: Int) -> String {
        "hookRunAgainButton.\(index)"
    }

    package static func hookDetailsButton(_ index: Int) -> String {
        "hookDetailsButton.\(index)"
    }

    package static func hookClearButton(_ index: Int) -> String {
        "hookClearButton.\(index)"
    }

    package static func hookRemoveButton(_ index: Int) -> String {
        "hookRemoveButton.\(index)"
    }

    package static let notionOverwriteNote = "notionOverwriteNote"
    package static let hookNotionNote = "hookNotionNote"

    package static func hookAddItem(_ kind: String) -> String {
        "hookAddItem.\(kind)"
    }

    package static let hookAddOwnItem = "hookAddOwnItem"

    /// The controls of a ready-made hook in the list.
    package enum HookControl: String, CaseIterable {
        case toggle, status, advice, paused, saving, nothingRun, runAgain, details, clear, edit, remove
    }

    package static func hookBuiltIn(_ index: Int, _ control: HookControl) -> String {
        "hookBuiltIn.\(index).\(control.rawValue)"
    }

    package static func hookUnreadableRemoveButton(_ index: Int) -> String {
        "hookUnreadableRemoveButton.\(index)"
    }

    package static let hookFormFolder = "hookFormFolder"
    package static let hookFormChooseButton = "hookFormChooseButton"
    package static let hookFormAddressField = "hookFormAddressField"
    package static let hookFormSecretField = "hookFormSecretField"
    package static func hookFormEventToggle(_ event: String) -> String {
        "hookFormEventToggle.\(event)"
    }

    package static let hookFormNotesToggle = "hookFormNotesToggle"
    package static let hookFormTranscriptToggle = "hookFormTranscriptToggle"
    package static let hookFormProblem = "hookFormProblem"
    package static let hookFormOutdated = "hookFormOutdated"
    package static let hookFormAddressMissing = "hookFormAddressMissing"
    package static let hookFormSecretCleared = "hookFormSecretCleared"
    package static let hookFormFolderNote = "hookFormFolderNote"
    package static let hookFormSharedNote = "hookFormSharedNote"
    package static let hookFormOwnNote = "hookFormOwnNote"
    package static let hookFormConsent = "hookFormConsent"
    package static let hookFormConsentAgain = "hookFormConsentAgain"
    package static let hookFormTestButton = "hookFormTestButton"
    package static let hookFormTestResult = "hookFormTestResult"
    package static let hookFormWaiting = "hookFormWaiting"
    package static let hookFormCancelButton = "hookFormCancelButton"
    package static let hookFormSaveButton = "hookFormSaveButton"
    package static let recordingRetentionToggle = "recordingRetentionToggle"
    package static let recordingRetentionDaysField = "recordingRetentionDaysField"
    package static let recordingRetentionRefusal = "recordingRetentionRefusal"
    package static let recordingRetentionDaysStepper = "recordingRetentionDaysStepper"
    package static let recordingRetentionPausedNote = "recordingRetentionPausedNote"
    package static let recordingStorageLimitToggle = "recordingStorageLimitToggle"
    package static let recordingStorageLimitStepper = "recordingStorageLimitStepper"
    package static let recordingStorageStatus = "recordingStorageStatus"
    package static let compressKeptRecordingsToggle = "compressKeptRecordingsToggle"
    package static let compressKeptRecordingsUnavailable = "compressKeptRecordingsUnavailable"
    package static let keepCombinedRecordingToggle = "keepCombinedRecordingToggle"
    package static let compressExistingRecordingsButton = "compressExistingRecordingsButton"
    package static let compressExistingRecordingsCancelButton = "compressExistingRecordingsCancelButton"
    package static let compressExistingRecordingsProgress = "compressExistingRecordingsProgress"
    package static let compressExistingRecordingsSummary = "compressExistingRecordingsSummary"
    package static let compressExistingRecordingsUnavailable = "compressExistingRecordingsUnavailable"
    package static let exportCombinedRecordingButton = "exportCombinedRecordingButton"
    package static let exportCombinedRecordingCancelButton = "exportCombinedRecordingCancelButton"
    package static let exportCombinedRecordingStatus = "exportCombinedRecordingStatus"
    package static let vadToggle = "vadToggle"
    package static let vadThresholdSlider = "vadThresholdSlider"
    package static let outputFolderChooseButton = "outputFolderChooseButton"
    package static let outputFolderAwayNote = "outputFolderAwayNote"
    package static let outputFolderResetButton = "outputFolderResetButton"
    package static let staleNamingTimeoutPicker = "staleNamingTimeoutPicker"
    package static let echoRemovalPicker = "echoRemovalPicker"
    package static let diarizationToggle = "diarizationToggle"
    package static let diarizerModePicker = "diarizerModePicker"
    package static let autoOpenSpeakerNamingToggle = "autoOpenSpeakerNamingToggle"
    package static let captionModePicker = "captionModePicker"
    package static let liveCaptionsOverlayToggle = "liveCaptionsOverlayToggle"
    package static let liveCaptionsSizePicker = "liveCaptionsSizePicker"
    package static let liveCaptionsThemePicker = "liveCaptionsThemePicker"
    package static let liveCaptionsFontPicker = "liveCaptionsFontPicker"
    package static let liveCaptionsOpacitySlider = "liveCaptionsOpacitySlider"
    package static let liveCaptionsSpeakerNamesToggle = "liveCaptionsSpeakerNamesToggle"
    package static let liveCaptionsEngineToggle = "liveCaptionsEngineToggle"
    package static let liveTranscriptFileToggle = "liveTranscriptFileToggle"
    package static let liveTranscriptFolderButton = "liveTranscriptFolderButton"
    package static let standaloneCaptionsSourcePicker = "standaloneCaptionsSourcePicker"
    package static let standaloneCaptionsMicToggle = "standaloneCaptionsMicToggle"
    package static let liveCaptionsWarmupStatus = "liveCaptionsWarmupStatus"
    package static let liveCaptionsWarmupElapsed = "liveCaptionsWarmupElapsed"
    package static let silentChannelIndicatorToggle = "silentChannelIndicatorToggle"
    package static let silenceWarningDelaySlider = "silenceWarningDelaySlider"
    package static let silentTrackWatchdogToggle = "silentTrackWatchdogToggle"
    package static let clusterThresholdSlider = "clusterThresholdSlider"
    package static let warmStartFaSlider = "warmStartFaSlider"
    package static let warmStartFbSlider = "warmStartFbSlider"
    package static let minSegmentDurationSlider = "minSegmentDurationSlider"
    package static let excludeOverlapToggle = "excludeOverlapToggle"
    package static let diarizerTuningResetButton = "diarizerTuningResetButton"
    package static let speakerCapHint = "speaker-cap-hint"
    /// Expected-speakers bounds in Settings → Speakers.
    package static let minSpeakersPicker = "min-speakers-picker"
    package static let maxSpeakersPicker = "max-speakers-picker"

    /// Mic speaker-name field (Settings → Speakers). The `/ui/type` allowlist's
    /// only entry: a plain, non-secret text field whose write-back is readable in
    /// `/state`, which is what makes it a usable text-entry probe.
    package static let micNameField = "micNameField"
    package static let knownVoicesManageButton = "knownVoicesManageButton"
    package static let recognitionStatsWindowPicker = "recognitionStatsWindowPicker"
    package static let recognitionStatsLogFolderButton = "recognitionStatsLogFolderButton"
    package static let recognitionStatsReloadButton = "recognitionStatsReloadButton"
    package static let processingStatsWindowPicker = "processingStatsWindowPicker"
    package static let processingStatsLogFolderButton = "processingStatsLogFolderButton"
    package static let processingStatsReloadButton = "processingStatsReloadButton"
    package static let customVocabularyPathField = "customVocabularyPathField"
    package static let customVocabularyChooseButton = "customVocabularyChooseButton"
    package static let customVocabularyToggle = "customVocabularyToggle"
    package static let whisperKitModelPicker = "whisperKitModelPicker"
    package static let parakeetModelPicker = "parakeetModelPicker"
    package static let parakeetModelPending = "parakeetModelPending"
    package static let parakeetLanguagePicker = "parakeetLanguagePicker"
    /// Cohere Transcribe rows in Settings → Transcription (`CohereSettingsRows`).
    package static let cohereModelPicker = "cohereModelPicker"
    package static let cohereLanguagePicker = "cohereLanguagePicker"
    package static let cohereLanguageWarning = "cohereLanguageWarning"
    package static let cohereVocabularyNote = "cohereVocabularyNote"
    package static let whisperKitCustomRepoField = "whisperKitCustomRepoField"
    package static let whisperKitCustomVariantField = "whisperKitCustomVariantField"
    package static let whisperKitCustomModelFolderField = "whisperKitCustomModelFolderField"
    package static let whisperKitCustomModelFolderChooseButton = "whisperKitCustomModelFolderChooseButton"
    package static let whisperKitCustomModelFolderClearButton = "whisperKitCustomModelFolderClearButton"
    package static let whisperKitLanguagePicker = "whisperKitLanguagePicker"
    package static let terminologyRulesEditor = "terminologyRulesEditor"
    package static let terminologyRulesFilePathField = "terminologyRulesFilePathField"
    package static let terminologyRulesFileChooseButton = "terminologyRulesFileChooseButton"
    package static let terminologyRulesFilePreview = "terminologyRulesFilePreview"

    /// Settings sidebar row for one tab (`settings-tab-<rawValue>`). The detail
    /// pane renders only the selected tab, so a control in another tab is absent
    /// from the accessibility tree until its row is selected — a driver switches
    /// tabs through these first, since the window opens on the pane it was left on.
    package static func settingsTab(_ tab: SettingsTab) -> String {
        "settings-tab-\(tab.rawValue)"
    }

    /// The row that opens a group of rare settings (`settings-fold-<rawValue>`).
    /// Their controls are absent from the accessibility tree while it is closed.
    package static func settingsFold(_ fold: SettingsFold) -> String {
        "settings-fold-\(fold.rawValue)"
    }

    /// The search field above the sidebar, and one setting it found.
    package static let settingsSearchField = "settingsSearchField"
    package static func settingsSearchResult(_ setting: SettingID) -> String {
        "settings-search-\(setting.id)"
    }

    /// A tab row the `/ui/press` allowlist admits. A named constant rather
    /// than a literal at the allowlist, so the identifier has a single home.
    package static let settingsTabGeneral = settingsTab(.general)

    /// Same single-home pattern for the Speakers tab.
    package static let settingsTabSpeakers = settingsTab(.speakers)

    /// Same single-home pattern for the About tab.
    package static let settingsTabAbout = settingsTab(.about)

    // About tab, update actions: one per install route.
    package static let checkForUpdatesToggle = "checkForUpdatesToggle"
    package static let includePreReleasesToggle = "includePreReleasesToggle"
    package static let checkNowButton = "checkNowButton"
    package static let updateDownload = "update-download"
    package static let updateCopyBrewCommand = "update-copy-brew-command"

    // Speaker-naming dialog.
    package static let confirmButton = "confirm-button"
    package static let skipButton = "skip-button"
    package static let rerunButton = "rerun-button"
    package static let rerunMinPicker = "rerun-min-picker"
    package static let rerunMaxPicker = "rerun-max-picker"
    package static let rerunModePicker = "rerun-mode-picker"
    /// The pending-meeting menu at the top of the naming window, shown once
    /// more than one meeting waits. `scripts/drive-naming-field.swift
    /// select-job` finds it by this value.
    package static let namingJobPicker = "naming-job-picker"
    /// Why the session did not take the last answer (`SpeakerNamingRefusal`).
    package static let namingRefusalMessage = "naming-refusal-message"
    /// "Press Command-Return to confirm." or, in the enrollment sheet, "Enter a
    /// name to confirm.", after a Return in the naming dialog that did not.
    package static let namingReturnHint = "naming-return-hint"

    /// What the program that suggests names is doing, above the voices.
    package static let suggestedNamesStatus = "suggested-names-status"
    package static let useSuggestedNames = "use-suggested-names"

    /// The name it suggests for one voice.
    package static func suggestedName(_ speakerLabel: String) -> String {
        "suggested-name-\(speakerLabel)"
    }

    /// The checkbox that marks a voice to be left out of the transcript.
    package static func leaveOut(_ speakerLabel: String) -> String {
        "leave-out-\(speakerLabel)"
    }

    /// What a marked voice says in the transcript, under its checkbox.
    package static func leaveOutHint(_ speakerLabel: String) -> String {
        "leave-out-hint-\(speakerLabel)"
    }

    /// Per-speaker play button (`play-<label>`); the label varies at runtime.
    package static func play(_ speakerLabel: String) -> String {
        "play-\(speakerLabel)"
    }

    /// Prefix for the per-participant name chips (`participant-name-<name>`);
    /// the name is appended at the call site.
    package static let participantNamePrefix = "participant-name-"

    /// Prefix for the per-speaker name fields (`speaker-name-<label>`).
    /// Consumed out of band by `scripts/drive-naming-field.swift` (the
    /// `--naming-switch` e2e lane), which matches the raw `speaker-name-`
    /// string by AX identifier and is not compiler-checked. A rename here
    /// leaves the whole unit suite green and breaks only that self-hosted lane,
    /// which PRs do not run, so change both together.
    static let speakerNamePrefix = "speaker-name-"

    package static func speakerName(_ speakerLabel: String) -> String {
        "\(speakerNamePrefix)\(speakerLabel)"
    }

    package static func knownName(_ name: String) -> String {
        "known-name-\(name)"
    }

    package static func knownMore(_ speakerLabel: String) -> String {
        "known-more-\(speakerLabel)"
    }

    package static func knownLess(_ speakerLabel: String) -> String {
        "known-less-\(speakerLabel)"
    }

    /// For the people a program lists, as the two above.
    package static func listedMore(_ speakerLabel: String) -> String {
        "listed-more-\(speakerLabel)"
    }

    package static func listedLess(_ speakerLabel: String) -> String {
        "listed-less-\(speakerLabel)"
    }

    // Live captions overlay.
    package static let liveCaptionBackend = "liveCaptionBackend"
}
