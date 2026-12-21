import Foundation

/// What must hold for a setting's row to be shown, or for a shown row to be
/// enabled (`SettingsEntry.needs`, `SettingsEntry.enabledBy`).
package enum SettingRequirement: Hashable {
    /// "No microphone" is off.
    case microphone
    case voiceActivityDetection
    case engine(TranscriptionEngineSetting)
    /// WhisperKit's model picker is on "Custom model…".
    case customWhisperKitModel
    case customVocabulary
    /// The engine reads the custom vocabulary file.
    case vocabularyEngine
    case captionOverlay
    case recordingStorageLimit
    /// An earlier build left WhisperKit models in `Documents`.
    case leftoverWhisperKitModels
    case diarization
    case diarizer(DiarizerMode)
    /// Some app under Apps to Watch is on; browser meetings always ask.
    case watchedNativeApp
    /// Some app was answered "Never for this app".
    case deniedApps
    case notionExport
    /// Notion accepted the API token.
    case notionConnection
    /// Any provider but None.
    case meetingNotes
    case provider(ProtocolProvider)
    /// The OpenAI-compatible connection sends its key in a header of its own name.
    case customAPIKeyHeader
    #if !APPSTORE
        case updateChecks
    #endif
}
