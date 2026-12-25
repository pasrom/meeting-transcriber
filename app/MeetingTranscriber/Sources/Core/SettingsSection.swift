import Foundation

/// A titled group of rows in the Settings window and the pane it is in. A
/// section moves to another pane by changing `tab` here and the pane that
/// draws it.
package enum SettingsSection: CaseIterable {
    case startup, mode
    case appsToWatch, detection
    case microphone, voiceActivityDetection, echo, perChannelIndicator
    case transcription, vocabulary, whisperKitStorage
    case liveCaptions, liveCaptionsSource, captionOverlay, saveCaptions
    case diarization, speakerNaming, speakerIdentity, knownVoices, recognitionStats, processingStats
    case outputFolder, notionExport, recordingStorage, recordingRetention
    case meetingNotes, meetingNotesTemplates, aiProvider, connectionSettings
    #if !APPSTORE
        case hooks
    #endif
    case permissions, diagnostics
    case about, updates

    package var tab: SettingsTab {
        switch self {
        case .startup, .mode:
            .general

        case .appsToWatch, .detection:
            .meetings

        case .microphone, .voiceActivityDetection, .echo, .perChannelIndicator:
            .audio

        case .transcription, .vocabulary, .whisperKitStorage:
            .transcription

        case .liveCaptions, .liveCaptionsSource, .captionOverlay, .saveCaptions:
            .captions

        case .diarization, .speakerNaming, .speakerIdentity, .knownVoices, .recognitionStats, .processingStats:
            .speakers

        case .outputFolder, .notionExport, .recordingStorage, .recordingRetention,
             .meetingNotes, .meetingNotesTemplates, .aiProvider, .connectionSettings:
            .output

        #if !APPSTORE
            case .hooks:
                .output
        #endif

        case .permissions, .diagnostics:
            .advanced

        case .about, .updates:
            .about
        }
    }

    package var title: String {
        switch self {
        case .startup: "Startup"
        case .mode: "Mode"
        case .appsToWatch: "Apps to Watch"
        case .detection: "Detection"
        case .microphone: "Microphone"
        case .voiceActivityDetection: "Voice Activity Detection"
        case .echo: "Echo"
        case .perChannelIndicator: "Per-Channel Indicator"
        case .transcription: "Transcription"
        case .vocabulary: "Vocabulary"
        case .whisperKitStorage: "Storage"
        case .liveCaptions: "Live captions"
        case .liveCaptionsSource: "Live captions source"
        case .captionOverlay: "Caption overlay"
        case .saveCaptions: "Save captions"
        case .diarization: "Diarization"
        case .speakerNaming: "Speaker Naming"
        case .speakerIdentity: "Speaker Identity"
        case .knownVoices: "Known Voices"
        case .recognitionStats: "Recognition Stats"
        case .processingStats: "Processing Stats"
        case .outputFolder: "Output Folder"
        case .notionExport: "Notion Database Export"
        case .recordingStorage: "Recording Storage"
        case .recordingRetention: "Recording Retention"
        case .meetingNotes: "Meeting Notes"
        case .meetingNotesTemplates: "Meeting Notes Templates"
        case .aiProvider: "AI Provider"
        case .connectionSettings: "Connection Settings"
        case .permissions: "Permissions"
        case .diagnostics: "Diagnostics"
        case .about: "About"
        case .updates: "Updates"
        #if !APPSTORE // swiftlint:disable:this vertical_whitespace_between_cases
            case .hooks: "Hooks"
        #endif
        }
    }

    /// "Settings → Output → AI Provider".
    package var location: String {
        "\(tab.location) → \(title)"
    }
}
