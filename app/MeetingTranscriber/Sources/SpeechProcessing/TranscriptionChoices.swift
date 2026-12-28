import Foundation

/// The language and vocabulary one transcription uses. Settings reach an engine
/// at once, also during a job, so a job takes this value when its run starts
/// and hands it to every `transcribeSegments` call: both tracks of a recording
/// get the same. An engine ignores what it has no use for.
package struct TranscriptionChoices: Equatable, Sendable {
    /// As the engine's settings name it, nil for detection. Each engine turns it
    /// into what its loaded model takes when it decodes.
    package var language: String?
    /// The shared one-term-per-line file; empty for none. Named here, not read:
    /// an edit to the file itself reaches the next track.
    package var customVocabularyPath = ""
    package var customVocabularyBookmark: Data?
    /// WhisperKit's opt-in to the vocabulary as a decoder prompt.
    package var vocabularyPromptEnabled = false
}
