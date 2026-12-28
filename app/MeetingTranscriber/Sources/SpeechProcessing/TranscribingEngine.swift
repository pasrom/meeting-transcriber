import Foundation

/// Common interface for transcription engine implementations (WhisperKit, Parakeet, …).
@MainActor
package protocol TranscribingEngine: AnyObject {
    var modelState: EngineModelState { get }
    var downloadProgress: Double { get }
    var transcriptionProgress: Double { get } // swiftlint:disable:this unused_declaration

    /// Whether `transcribeSegments` returns per-utterance timestamps fine-grained
    /// enough to drive speaker diarization. WhisperKit and Parakeet do (default
    /// `true`). An engine that emits a single segment spanning the whole
    /// recording returns `false`, and the pipeline skips diarization with a
    /// warning (it would otherwise collapse the meeting onto one speaker).
    var providesTimestamps: Bool { get }

    /// The shortest input this engine will accept, in 16 kHz frames. The
    /// pipeline asks before handing a track over, so a track it would refuse is
    /// dropped with the rest of the recording kept rather than throwing the
    /// whole job away (issue #724).
    ///
    /// Default 1, which is the only floor that holds for every backend: a track
    /// with no frames at all has nothing to transcribe whatever the engine.
    /// Anything above that is one backend's rule and belongs to that backend, or
    /// a recording would be annotated as empty by a threshold its engine never
    /// had.
    var minimumAudioFrames: Int { get }

    /// Whether auto-detect captions should probe speech before starting transcription.
    var supportsCaptionLanguageDetection: Bool { get }
    func detectLanguage(samples: [Float]) async throws -> CaptionLanguageDetection?

    func loadModel() async
    /// Drops the model from memory; files on disk stay. A load in flight is
    /// invalidated. Default: nothing to drop, for engines without a model.
    func releaseModel()
    /// Why the last load or launch download failed, for Settings and the menu;
    /// nil when it did not.
    var loadFailureReason: String? { get }
    /// What Settings chose for this engine so far. A job reads it once, when its
    /// run starts. Default: nothing chosen, for engines without such settings.
    var transcriptionChoices: TranscriptionChoices { get }
    /// Transcribe a file with `choices`, not with what the engine holds by now.
    func transcribeSegments(audioPath: URL, choices: TranscriptionChoices) async throws -> [TimestampedSegment]
    /// In how many passages the last `transcribeSegments` ran out of output
    /// length, so that the end of what was said there may be missing. Default
    /// 0, for engines that cannot tell or have no such limit.
    var truncatedPassages: Int { get }
}

package extension TranscribingEngine {
    internal func releaseModel() {}

    var loadFailureReason: String? {
        nil
    }

    var transcriptionChoices: TranscriptionChoices {
        TranscriptionChoices()
    }

    var truncatedPassages: Int {
        0
    }

    var supportsCaptionLanguageDetection: Bool {
        false
    }

    /// Engines without a standalone language detector keep their existing caption route.
    func detectLanguage(samples _: [Float]) -> CaptionLanguageDetection? {
        nil
    }

    /// Most engines produce per-utterance timestamps; only the exceptions
    /// override this.
    var providesTimestamps: Bool {
        true
    }

    /// Only an engine with a documented floor of its own overrides this.
    internal var minimumAudioFrames: Int {
        1
    }
}

/// Engines that can transcribe an already-decoded `[Float]` buffer of
/// 16 kHz mono samples in memory — the API the live-transcription
/// pipeline feeds with VAD-bounded chunks straight off the audio tap.
///
/// Engines that can't do in-memory transcription (e.g. a chunk-batch-only
/// backend) simply don't conform. The caller's `as? StreamingTranscribingEngine`
/// cast is the static equivalent of
/// `TranscriptionEngineSetting.supportsLiveTranscription`.
@MainActor
package protocol StreamingTranscribingEngine: TranscribingEngine {
    /// Uses the engine's current language, so captions follow Settings at once.
    func transcribeSamples(_ samples: [Float]) async throws -> String
}

/// One standalone language probe; probability is linear, in the range 0...1.
package struct CaptionLanguageDetection: Sendable {
    package let language: String
    package let probability: Float
}
