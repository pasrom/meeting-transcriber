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
/// Add an entry on demand when a test or the harness needs to find/drive a
/// control — don't spray identifiers onto controls nothing drives. The string
/// values are the stable contract (VoiceOver + tests + allowlist read them) and
/// are heterogeneous on purpose (some kebab-case, some camelCase — they mirror
/// the pre-existing identifiers); don't "tidy" or otherwise change a value
/// without updating every site.
enum A11yID {
    // Settings — section anchors + record-only controls.
    static let recordOnlyToggle = "recordOnlyToggle"
    static let autoWatchToggle = "autoWatchToggle"
    /// Stays off the `/ui/press` allowlist: a live press would add a real login item.
    static let launchAtLoginToggle = "launchAtLoginToggle"
    static let launchAtLoginHint = "launchAtLoginHint"
    static let startRecordingsMicMutedToggle = "startRecordingsMicMutedToggle"
    static let boostQuietBuiltInMicToggle = "boostQuietBuiltInMicToggle"
    static let micMuteHotkeyButton = "micMuteHotkeyButton"
    static let micMuteHotkeyConflict = "micMuteHotkeyConflict"
    static let watchBrowserToggle = "watchBrowserToggle"
    static let watchSlackToggle = "watchSlackToggle"
    static let watchDiscordToggle = "watchDiscordToggle"
    static let browserConsentWarning = "browserConsentWarning"
    static let consentDenyListSection = "consentDenyListSection"
    /// Per-row Remove button in the never-record list, addressed by ROW INDEX,
    /// never by app name. `GET /ui/tree` publishes identifiers unredacted
    /// precisely because they are app-set and never user input; interpolating
    /// the app name would hand a holder of the local automation token the list
    /// of apps the user refused to have recorded, through the one field that
    /// endpoint deliberately does not sanitise.
    static func consentDeniedAppRemove(_ index: Int) -> String {
        "consentDeniedAppRemove.\(index)"
    }

    static func watchCustomAppRemove(_ index: Int) -> String {
        "watchCustomAppRemove.\(index)"
    }

    /// Menu bar job row's Retry button, addressed by ROW INDEX like
    /// `consentDeniedAppRemove`, so every row's button has its own handle and
    /// no meeting title ends up in an identifier.
    static func jobRetryButton(_ index: Int) -> String {
        "jobRetryButton.\(index)"
    }

    static func jobNotionRetryButton(_ index: Int) -> String {
        "jobNotionRetryButton.\(index)"
    }

    static func jobNotesRetryButton(_ index: Int) -> String {
        "jobNotesRetryButton.\(index)"
    }

    static let retryAllMeetingNotesButton = "retryAllMeetingNotesButton"
    static let generateNotesFromTranscriptButton = "generateNotesFromTranscriptButton"

    /// Menu bar items that answer an open browser consent prompt.
    static let menuRecordPendingConsent = "menuRecordPendingConsent"
    static let menuDeclinePendingConsent = "menuDeclinePendingConsent"

    /// Menu bar item and status line of standalone live captions.
    static let menuStandaloneCaptionsToggle = "menuStandaloneCaptionsToggle"
    static let menuStandaloneCaptionsStatus = "menuStandaloneCaptionsStatus"

    static let recordOnlyBanner = "recordOnlyBanner"
    /// Settings → Advanced: the line saying where the diagnostics export went.
    static let diagnosticExportStatus = "diagnosticExportStatus"
    static let accessibilityPermissionRow = "accessibilityPermissionRow"
    static let transcriptionSection = "transcriptionSection"
    static let unloadModelsWhenIdleToggle = "unloadModelsWhenIdleToggle"
    static let vocabularySection = "vocabularySection"
    /// Opens a confirmation dialog, so it stays off the `/ui/press` allowlist.
    static let legacyWhisperModelsTrashButton = "legacyWhisperModelsTrashButton"

    /// Per-variant checkbox in the old-models row, addressed by ROW INDEX like
    /// `consentDeniedAppRemove`.
    static func legacyWhisperModelToggle(_ index: Int) -> String {
        "legacyWhisperModelToggle.\(index)"
    }

    static let protocolSection = "protocolSection"
    static let protocolProviderSection = "protocolProviderSection"
    static let openAIConnectionSection = "openAIConnectionSection"
    static let notifyOnMeetingNotesFailureToggle = "notifyOnMeetingNotesFailureToggle"
    static let protocolTemplateDefaultPicker = "protocolTemplateDefaultPicker"
    /// New Template… opens a sheet, so it stays off the `/ui/press` allowlist.
    static let protocolTemplateNewButton = "protocolTemplateNewButton"
    static let protocolTemplateNewNameField = "protocolTemplateNewNameField"
    static let protocolTemplateNewCancelButton = "protocolTemplateNewCancelButton"
    static let protocolTemplateNewCreateButton = "protocolTemplateNewCreateButton"
    static let protocolTemplatesOpenFolderButton = "protocolTemplatesOpenFolderButton"

    /// A template row's split button Edit, addressed by ROW INDEX, never by
    /// template name: the name is user input, for the reason on
    /// `consentDeniedAppRemove`. Its arrow opens a menu, so it and the items
    /// below stay off the `/ui/press` allowlist.
    static func protocolTemplateEdit(_ index: Int) -> String {
        "protocolTemplateEdit.\(index)"
    }

    /// Edit's menu item "Open in <app>", addressed like `protocolTemplateEdit`.
    static func protocolTemplateOpenInEditor(_ index: Int) -> String {
        "protocolTemplateOpenInEditor.\(index)"
    }

    /// An app in the Open With submenu of row `index`, by its position there.
    static func protocolTemplateOpenWithApp(_ index: Int, _ position: Int) -> String {
        "protocolTemplateOpenWithApp.\(index).\(position)"
    }

    /// "Other…" in the Open With submenu of row `index`; it opens a panel.
    static func protocolTemplateOpenWithOther(_ index: Int) -> String {
        "protocolTemplateOpenWithOther.\(index)"
    }

    static func protocolTemplateShowInFinder(_ index: Int) -> String {
        "protocolTemplateShowInFinder.\(index)"
    }

    /// A template row's Delete button, addressed like `protocolTemplateEdit`.
    static func protocolTemplateDelete(_ index: Int) -> String {
        "protocolTemplateDelete.\(index)"
    }

    /// Move to Trash in the confirmation of row `index`'s Delete. It sits in
    /// a dialog, so it stays off the `/ui/press` allowlist too.
    static func protocolTemplateConfirmDelete(_ index: Int) -> String {
        "protocolTemplateConfirmDelete.\(index)"
    }

    static let includeFullTranscriptToggle = "includeFullTranscriptToggle"
    static let saveRawTranscriptToggle = "saveRawTranscriptToggle"
    static let useAITitleForFilenamesToggle = "useAITitleForFilenamesToggle"
    static let openAIAPIKeyField = "openAIAPIKeyField"
    static let openAIEndpointField = "openAIEndpointField"
    static let openAIModelField = "openAIModelField"
    static let claudeAPIKeyBillingNote = "claudeAPIKeyBillingNote"
    static let openAIConnectionPicker = "openAIConnectionPicker"
    static let openAIConnectionRenameButton = "openAIConnectionRenameButton"
    static let openAIRefreshModelsButton = "openAIRefreshModelsButton"
    static let openAIAdvancedToggle = "openAIAdvancedToggle"
    static let openAIConnectionAddButton = "openAIConnectionAddButton"
    static let openAIConnectionDeleteButton = "openAIConnectionDeleteButton"
    static let claudeAPIKeyField = "claudeAPIKeyField"
    static let openAIAPIKeyPlacementPicker = "openAIAPIKeyPlacementPicker"
    static let openAIAPIKeyHeaderNameField = "openAIAPIKeyHeaderNameField"
    static let openAIAPIKeyHeaderNameWarning = "openAIAPIKeyHeaderNameWarning"
    static let openAITemperatureToggle = "openAITemperatureToggle"
    static let openAITemperatureValue = "openAITemperatureValue"
    static let openAITopPToggle = "openAITopPToggle"
    static let openAITopPValue = "openAITopPValue"
    static let notionSection = "notionSection"
    static let notionExportToggle = "notionExportToggle"
    static let notionConfigurationNotice = "notionConfigurationNotice"
    static let notionSkipLocalMarkdownToggle = "notionSkipLocalMarkdownToggle"
    static let notionSpeakerTagsToggle = "notionSpeakerTagsToggle"
    static let notionConfirmDatabaseButton = "notionConfirmDatabaseButton"
    static let notionAPIKeyField = "notionAPIKeyField"
    static let notionDatabasePicker = "notionDatabasePicker"
    static let notionDatabaseIDField = "notionDatabaseIDField"
    static let notionTestConnectionButton = "notionTestConnectionButton"
    static let notionParentPagePicker = "notionParentPagePicker"
    static let notionParentPageField = "notionParentPageField"
    static let notionInitDatabaseButton = "notionInitDatabaseButton"
    static let notionUpgradeSchemaButton = "notionUpgradeSchemaButton"
    static let notionRefreshButton = "notionRefreshButton"
    static let outputFolderSection = "outputFolderSection"
    static let recordingRetentionToggle = "recordingRetentionToggle"
    static let recordingRetentionDaysStepper = "recordingRetentionDaysStepper"
    static let recordingStorageLimitToggle = "recordingStorageLimitToggle"
    static let recordingStorageLimitStepper = "recordingStorageLimitStepper"
    static let recordingStorageStatus = "recordingStorageStatus"
    static let compressKeptRecordingsToggle = "compressKeptRecordingsToggle"
    static let compressKeptRecordingsUnavailable = "compressKeptRecordingsUnavailable"
    static let keepCombinedRecordingToggle = "keepCombinedRecordingToggle"
    static let compressExistingRecordingsButton = "compressExistingRecordingsButton"
    static let compressExistingRecordingsCancelButton = "compressExistingRecordingsCancelButton"
    static let compressExistingRecordingsProgress = "compressExistingRecordingsProgress"
    static let compressExistingRecordingsSummary = "compressExistingRecordingsSummary"
    static let compressExistingRecordingsUnavailable = "compressExistingRecordingsUnavailable"
    static let exportCombinedRecordingButton = "exportCombinedRecordingButton"
    static let exportCombinedRecordingCancelButton = "exportCombinedRecordingCancelButton"
    static let exportCombinedRecordingStatus = "exportCombinedRecordingStatus"
    static let vadSection = "vadSection"
    static let staleNamingTimeoutPicker = "staleNamingTimeoutPicker"
    static let echoCancellationToggle = "echoCancellationToggle"
    static let echoDedupToggle = "echoDedupToggle"
    static let diarizationSection = "diarizationSection"
    static let autoOpenSpeakerNamingToggle = "autoOpenSpeakerNamingToggle"
    static let captionsSection = "captionsSection"
    static let captionModePicker = "captionModePicker"
    static let liveCaptionsOverlayToggle = "liveCaptionsOverlayToggle"
    static let liveCaptionsSizePicker = "liveCaptionsSizePicker"
    static let liveTranscriptFileToggle = "liveTranscriptFileToggle"
    static let liveTranscriptFolderButton = "liveTranscriptFolderButton"
    static let standaloneCaptionsSourcePicker = "standaloneCaptionsSourcePicker"
    static let standaloneCaptionsMicToggle = "standaloneCaptionsMicToggle"
    static let liveCaptionsWarmupStatus = "liveCaptionsWarmupStatus"
    static let liveCaptionsWarmupElapsed = "liveCaptionsWarmupElapsed"
    static let channelIndicatorSection = "channelIndicatorSection"
    static let silentTrackWatchdogToggle = "silentTrackWatchdogToggle"
    static let experimentalTuningDisclosure = "experimentalTuningDisclosure"
    static let speakerCapHint = "speaker-cap-hint"
    /// Expected-speakers bounds in Settings → Speakers.
    static let minSpeakersPicker = "min-speakers-picker"
    static let maxSpeakersPicker = "max-speakers-picker"

    /// Mic speaker-name field (Settings → Speakers). The `/ui/type` allowlist's
    /// only entry: a plain, non-secret text field whose write-back is readable in
    /// `/state`, which is what makes it a usable text-entry probe.
    static let micNameField = "micNameField"
    static let customVocabularyPathField = "customVocabularyPathField"
    static let customVocabularyToggle = "customVocabularyToggle"
    static let whisperKitModelPicker = "whisperKitModelPicker"
    /// Cohere Transcribe rows in Settings → Transcription (`CohereSettingsRows`).
    static let cohereModelPicker = "cohereModelPicker"
    static let cohereLanguagePicker = "cohereLanguagePicker"
    static let cohereLanguageWarning = "cohereLanguageWarning"
    static let cohereVocabularyNote = "cohereVocabularyNote"
    static let whisperKitCustomRepoField = "whisperKitCustomRepoField"
    static let whisperKitCustomVariantField = "whisperKitCustomVariantField"
    static let whisperKitCustomModelFolderField = "whisperKitCustomModelFolderField"
    static let terminologyRulesEditor = "terminologyRulesEditor"
    static let terminologyRulesFilePathField = "terminologyRulesFilePathField"
    static let terminologyRulesFilePreview = "terminologyRulesFilePreview"

    /// Settings sidebar row for one tab (`settings-tab-<rawValue>`). The detail
    /// pane renders only the selected tab, so a control in another tab is absent
    /// from the accessibility tree until its row is selected — a driver switches
    /// tabs through these before driving anything outside General.
    static func settingsTab(_ rawValue: String) -> String {
        "settings-tab-\(rawValue)"
    }

    /// A tab row the `/ui/press` allowlist admits. A named constant rather
    /// than a literal at the allowlist, so the identifier has a single home.
    static let settingsTabSpeakers = settingsTab("speakers")

    /// Same single-home pattern for the About tab.
    static let settingsTabAbout = settingsTab("about")

    // About tab, update actions: one per install route.
    static let updateDownload = "update-download"
    static let updateCopyBrewCommand = "update-copy-brew-command"

    // Speaker-naming dialog.
    static let confirmButton = "confirm-button"
    static let skipButton = "skip-button"
    static let rerunButton = "rerun-button"
    static let rerunMinPicker = "rerun-min-picker"
    static let rerunMaxPicker = "rerun-max-picker"
    static let rerunModePicker = "rerun-mode-picker"
    /// The pending-meeting menu at the top of the naming window, shown once
    /// more than one meeting waits. `scripts/drive-naming-field.swift
    /// select-job` finds it by this value.
    static let namingJobPicker = "naming-job-picker"
    /// Why the session did not take the last answer (`SpeakerNamingRefusal`).
    static let namingRefusalMessage = "naming-refusal-message"

    /// Per-speaker play button (`play-<label>`); the label varies at runtime.
    static func play(_ speakerLabel: String) -> String {
        "play-\(speakerLabel)"
    }

    /// Prefix for the per-participant name chips (`participant-name-<name>`);
    /// the name is appended at the call site.
    static let participantNamePrefix = "participant-name-"

    /// Prefix for the per-speaker name fields (`speaker-name-<label>`).
    /// Consumed out of band by `scripts/drive-naming-field.swift` (the
    /// `--naming-switch` e2e lane), which matches the raw `speaker-name-`
    /// string by AX identifier and is not compiler-checked. A rename here
    /// leaves the whole unit suite green and breaks only that self-hosted lane,
    /// which PRs do not run, so change both together.
    static let speakerNamePrefix = "speaker-name-"

    static func speakerName(_ speakerLabel: String) -> String {
        "\(speakerNamePrefix)\(speakerLabel)"
    }

    static func knownName(_ name: String) -> String {
        "known-name-\(name)"
    }

    static func knownMore(_ speakerLabel: String) -> String {
        "known-more-\(speakerLabel)"
    }

    static func knownLess(_ speakerLabel: String) -> String {
        "known-less-\(speakerLabel)"
    }

    // Live captions overlay.
    static let liveCaptionBackend = "liveCaptionBackend"
}
