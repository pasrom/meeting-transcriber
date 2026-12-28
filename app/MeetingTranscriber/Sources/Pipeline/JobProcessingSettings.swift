import Core
import Foundation
import SpeechProcessing

/// The choices a job's run starts with. The queue reads them once, when the run
/// starts: a change in Settings reaches the next job without a new queue, and
/// never splits one job between two values of these. Other settings are
/// read at other times; see "When a job reads its settings" in
/// `docs/architecture/pipeline.md`.
package struct JobProcessingSettings {
    static let defaultMicLabel = "Me"

    package let engine: any TranscribingEngine
    /// The language and vocabulary the engine had when the run started.
    private let transcriptionChoices: TranscriptionChoices
    package let diarizeEnabled: Bool
    /// Speaker-count bounds for the app track (or the mix); the mic track auto-detects.
    package let speakerRange: SpeakerCountRange
    /// nil means voice activity detection is off.
    package let vadConfig: VADConfig?
    /// The speaker of the microphone track ("Your name"), never blank and never
    /// the app track's tag.
    package let micLabel: String

    @MainActor
    package init(
        engine: any TranscribingEngine, diarizeEnabled: Bool,
        speakerRange: SpeakerCountRange, vadConfig: VADConfig?, micLabel: String,
    ) {
        self.engine = engine
        transcriptionChoices = engine.transcriptionChoices
        self.diarizeEnabled = diarizeEnabled
        self.speakerRange = speakerRange
        self.vadConfig = vadConfig
        // "Remote" is the reserved routing tag for the app/remote track
        // (DiarizationProcess.remoteSpeakerLabel). If the user names the mic
        // speaker that too, mergeDualSourceSegments tags both tracks identically
        // and labelSegments takes every segment for the app track's. Fall back
        // to the default so the two routing tags can never collide. An empty or
        // whitespace-only name falls back too: an earlier Settings caption
        // advised leaving the field empty to diarize the mic track, which the
        // pipeline never did, so such values are stored, and a blank label
        // leaves mic segments without a speaker in transcript and protocol.
        let isBlank = micLabel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        self.micLabel = isBlank || micLabel == DiarizationProcess.remoteSpeakerLabel ? Self.defaultMicLabel : micLabel
    }

    /// The one way a run transcribes, so that no track gets what Settings has
    /// handed the engine since.
    @MainActor
    func transcribeSegments(of audio: URL) async throws -> [TimestampedSegment] {
        try await engine.transcribeSegments(audioPath: audio, choices: transcriptionChoices)
    }
}
