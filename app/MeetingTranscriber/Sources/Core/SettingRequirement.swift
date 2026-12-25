import Foundation

/// What must hold for a setting's row to be shown at all. A row that is shown
/// but disabled has no requirement: it can be seen, so nothing needs saying.
package enum SettingRequirement: Hashable {
    /// "No Microphone" is off.
    case microphone
    case voiceActivityDetection
    case engine(TranscriptionEngineSetting)
    /// WhisperKit's model picker is on "Custom model…".
    case customWhisperKitModel
    case customVocabulary
    /// An earlier build left WhisperKit models in `Documents`.
    case leftoverWhisperKitModels
    case diarization
    case diarizer(DiarizerMode)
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
    case updateChecks
}
