import Core
import SpeechProcessing

/// What a job is transcribed and diarized with. The queue reads it once, when
/// a job's run starts: a change in Settings reaches the next job without a new
/// queue, and never splits one job between two choices.
package struct JobProcessingSettings {
    package let engine: any TranscribingEngine
    package let diarizeEnabled: Bool
    /// Speaker-count bounds for the app track (or the mix); the mic track auto-detects.
    package let speakerRange: SpeakerCountRange
    /// nil means voice activity detection is off.
    package let vadConfig: VADConfig?

    package init(
        engine: any TranscribingEngine, diarizeEnabled: Bool,
        speakerRange: SpeakerCountRange, vadConfig: VADConfig?,
    ) {
        self.engine = engine
        self.diarizeEnabled = diarizeEnabled
        self.speakerRange = speakerRange
        self.vadConfig = vadConfig
    }
}
