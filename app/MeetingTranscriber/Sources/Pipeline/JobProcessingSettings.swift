import Core
import Foundation
import SpeechProcessing

/// The choices a job's run starts with. The queue reads them once, when the run
/// starts: a change in Settings reaches the next job without a new queue, and
/// never splits one job between two values of these five. Other settings are
/// read at other times; see "When a job reads its settings" in
/// `docs/architecture/pipeline.md`.
package struct JobProcessingSettings {
    static let defaultMicLabel = "Me"

    package let engine: any TranscribingEngine
    package let diarizeEnabled: Bool
    /// Speaker-count bounds for the app track (or the mix); the mic track auto-detects.
    package let speakerRange: SpeakerCountRange
    /// nil means voice activity detection is off.
    package let vadConfig: VADConfig?
    /// The speaker of the microphone track ("Your name"), never blank and never
    /// the app track's tag.
    package let micLabel: String

    package init(
        engine: any TranscribingEngine, diarizeEnabled: Bool,
        speakerRange: SpeakerCountRange, vadConfig: VADConfig?, micLabel: String,
    ) {
        self.engine = engine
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
}
