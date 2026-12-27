import Foundation

/// Every setting of the Settings window, one case each: what a text, a script
/// or a search names when it means one. `entry` says what is known about
/// it and `searchWords` how else people call it; the compiler asks for both
/// with every new case.
///
/// `SettingsCatalogTests` draws every pane in a handful of situations. Of what
/// they draw, it is red when a control belongs to no setting, or when a
/// setting's control is missing, sits in another section than its entry says or
/// appears under other conditions. A control none of the situations draws is
/// seen only by the lint rule `settings_control_name`, and only when it is a
/// `Toggle` or `Picker` named by a literal.
package enum SettingID: CaseIterable {
    // General
    case launchAtLogin
    case autoWatch
    case showWelcomeWindow
    case recordOnly
    case outputFolder
    case screenRecordingPermission
    case microphonePermission
    #if !APPSTORE
        case accessibilityPermission
    #endif

    // Meetings
    case watchTeams
    case watchZoom
    case watchWebex
    case watchWeChat
    case watchTencentMeeting
    case watchFaceTime
    case watchWhatsApp
    case watchSlack
    case watchDiscord
    case watchCustomApps
    case askBeforeRecordingApps
    case watchBrowserMeetings
    case consentDeniedApps
    case pollInterval
    case gracePeriod

    // Audio
    case noMicrophone
    case microphone
    case startRecordingsMicMuted
    case micMuteHotkey
    case boostQuietBuiltInMic
    case echoRemoval
    case silentChannelIndicator
    case silenceWarningDelay
    case silentTrackWatchdog

    // Transcription
    case transcriptionEngine
    case whisperKitModel
    case whisperKitCustomRepo
    case whisperKitCustomVariant
    case whisperKitCustomModelFolder
    case whisperKitLanguage
    case parakeetModel
    case parakeetLanguage
    case cohereModel
    case cohereLanguage
    case customVocabulary
    case customVocabularyFile
    case terminologyRules
    case voiceActivityDetection
    case voiceActivityThreshold
    case unloadModelsWhenIdle
    case leftoverWhisperKitModels

    // Captions
    case captionMode
    case standaloneCaptionsSource
    case standaloneCaptionsMicrophone
    case captionOverlay
    case captionSize
    case captionColors
    case captionFont
    case captionOpacity
    case captionSpeakerNames
    case captionEngine
    case saveCaptions
    case captionsFolder

    // Speakers
    case diarization
    case diarizer
    case minSpeakers
    case maxSpeakers
    case clusterThreshold
    case warmStartFa
    case warmStartFb
    case minSegmentDuration
    case excludeOverlap
    case autoOpenSpeakerNaming
    case staleNamingTimeout
    case micName
    case knownVoices

    // Recordings
    case compressKeptRecordings
    case compressExistingRecordings
    case keepCombinedRecording
    case exportCombinedRecording
    case recordingRetention
    case recordingRetentionDays
    case recordingStorageLimit
    case recordingStorageLimitSize

    // Meeting Notes
    case notesProvider
    #if !APPSTORE
        case claudeBinary
        case claudeAPIKey
    #endif
    case openAIConnection
    case openAIModel
    case openAIEndpoint
    case openAIAPIKey
    case openAIAuthentication
    case openAIHeaderName
    case openAITemperature
    case openAITopP
    case notesLanguage
    case includeFullTranscript
    case saveRawTranscript
    case aiTitleForFilenames
    case addFrontmatter
    case notifyOnNotesFailure
    case defaultTemplate
    case newTemplate
    case templatesFolder

    // Integrations
    case notionExport
    case notionAPIToken
    case notionDatabase
    case notionSkipLocalMarkdown
    case notionSpeakerTags
    #if !APPSTORE
        case hooks
        case automationAPI
    #endif

    // Diagnostics
    case verboseDiagnostics
    case exportDiagnostics
    case diagnosticLogsFolder
    case recognitionStats
    case processingStats

    // About
    #if !APPSTORE
        case checkForUpdates
        case includePreReleases
        case checkNow
    #endif
}

/// One setting's entry in the catalog.
package struct SettingsEntry {
    /// The accessibility identifier of its control (`A11yID`).
    package let id: String
    /// The name its row shows.
    package let name: String
    /// Where it is; the pane follows from the section.
    package let section: SettingsSection
    /// What hides the row while it does not hold.
    package let needs: [SettingRequirement]
    /// What disables the shown row while it does not hold.
    package let enabledBy: [SettingRequirement]
    /// Identifiers of the further controls of the same setting: its Choose, Clear
    /// or Reset button, or the controls of each row of a list, given for row 0.
    package let parts: [String]
    /// The group its row is in, closed until opened; nil for a row that always shows.
    package let fold: SettingsFold?

    /// Everything that must hold before the setting can be changed, in the
    /// order to bring it about: what disables a row disables the switch that
    /// shows it as well.
    package var requirements: [SettingRequirement] {
        enabledBy + needs
    }

    init(
        _ id: String,
        _ name: String,
        _ section: SettingsSection,
        needs: [SettingRequirement] = [],
        enabledBy: [SettingRequirement] = [],
        parts: [String] = [],
        fold: SettingsFold? = nil,
    ) {
        self.id = id
        self.name = name
        self.section = section
        self.needs = needs
        self.enabledBy = enabledBy
        self.parts = parts
        self.fold = fold
    }
}

package extension SettingID {
    /// The accessibility identifier of the setting's control.
    var id: String {
        entry.id
    }

    var name: String {
        entry.name
    }

    /// The pane it is on. A text sending the user to the setting takes the pane
    /// from here ("Choose one in \(SettingID.notesProvider.tab.location)"), so
    /// that moving the setting takes the text along.
    var tab: SettingsTab {
        entry.section.tab
    }
}
