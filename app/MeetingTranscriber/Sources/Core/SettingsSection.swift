import Foundation

/// A titled group of rows in the Settings window and the pane it is in. A
/// section moves to another pane by changing `tab` here and the pane that
/// draws it.
package enum SettingsSection: CaseIterable {
    case startup, mode, outputFolder, permissions
    case appsToWatch, askBeforeRecording, browserMeetings, neverRecordedApps, detection
    case microphone, echo, silentCapture
    case transcription, vocabulary, voiceActivityDetection, modelStorage
    case liveCaptions, liveCaptionsSource, captionOverlay, saveCaptions
    case diarization, speakerNaming, speakerIdentity, knownVoices
    case recordingStorage, recordingRetention, olderRecordings
    case aiProvider, connectionSettings, meetingNotes, meetingNotesTemplates
    case notionExport
    #if !APPSTORE
        case hooks, automation
    #endif
    case logging, recognitionStats, processingStats, tools
    case about
    #if !APPSTORE
        case updates
    #endif

    package var tab: SettingsTab {
        switch self {
        case .startup, .mode, .outputFolder, .permissions:
            .general

        case .appsToWatch, .askBeforeRecording, .browserMeetings, .neverRecordedApps, .detection:
            .meetings

        case .microphone, .echo, .silentCapture:
            .audio

        case .transcription, .vocabulary, .voiceActivityDetection, .modelStorage:
            .transcription

        case .liveCaptions, .liveCaptionsSource, .captionOverlay, .saveCaptions:
            .captions

        case .diarization, .speakerNaming, .speakerIdentity, .knownVoices:
            .speakers

        case .recordingStorage, .recordingRetention, .olderRecordings:
            .recordings

        case .meetingNotes, .meetingNotesTemplates, .aiProvider, .connectionSettings:
            .meetingNotes

        case .notionExport:
            .integrations

        #if !APPSTORE
            case .hooks, .automation:
                .integrations
        #endif

        case .logging, .recognitionStats, .processingStats, .tools:
            .diagnostics

        case .about:
            .about

        #if !APPSTORE
            case .updates:
                .about
        #endif
        }
    }

    package var title: String {
        switch self {
        case .startup: "Startup"
        case .mode: "Mode"
        case .appsToWatch: "Apps to Watch"
        case .askBeforeRecording: "Ask Before Recording"
        case .browserMeetings: "Browser Meetings"
        case .neverRecordedApps: "Never Record These Apps"
        case .detection: "Detection"
        case .microphone: "Microphone"
        case .voiceActivityDetection: "Voice Activity Detection"
        case .echo: "Echo"
        case .silentCapture: "Silent Tracks"
        case .transcription: "Transcription"
        case .vocabulary: "Vocabulary"
        case .modelStorage: "Model Storage"
        case .liveCaptions: "Live Captions"
        case .liveCaptionsSource: "Live Captions Source"
        case .captionOverlay: "Caption Overlay"
        case .saveCaptions: "Save Captions"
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
        case .olderRecordings: "Older Recordings"
        case .meetingNotes: "Meeting Notes"
        case .meetingNotesTemplates: "Meeting Notes Templates"
        case .aiProvider: "AI Provider"
        case .connectionSettings: "Connection Settings"
        case .permissions: "Permissions"
        case .logging: "Logging"
        case .tools: "Tools"
        case .about: "About"
        #if !APPSTORE // swiftlint:disable:this vertical_whitespace_between_cases
            case .hooks: "Hooks"
            case .automation: "Automation"
            case .updates: "Updates"
        #endif
        }
    }

    /// "Settings → Meeting Notes → AI Provider".
    package var location: String {
        "\(tab.location) → \(title)"
    }
}
