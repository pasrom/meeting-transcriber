import Audio
import Core
import FluidAudio
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "ParakeetEngine")

/// CTC keyword spotting and rescoring for one vocabulary, models included.
struct ParakeetVocabularyBooster {
    /// The rescorer's text and results for a decoded text, its token timings and
    /// the audio they came from, or nil when it changed nothing.
    let rescore: @MainActor (String, [TokenTiming], URL) async throws -> ParakeetRescoredTokens.RescorerOutput?

    /// Loads the CTC models, downloading them on first use.
    @MainActor
    static func prepare(terms: [String]) async throws -> Self {
        // FluidAudio loads from a path. Give it the bounded, deduplicated list
        // shared with WhisperKit rather than the original raw file, so both
        // engines honour the validation limits users see in Settings.
        let termsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("parakeet-vocabulary-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: termsURL) }
        try terms.joined(separator: "\n").write(to: termsURL, atomically: true, encoding: .utf8)
        let (vocabulary, models) = try await CustomVocabularyContext.loadWithCtcTokens(
            from: termsURL.path, ctcVariant: .ctc110m,
        )
        let spotter = CtcKeywordSpotter(models: models, blankId: models.vocabulary.count)
        let rescorer = try await VocabularyRescorer.create(
            spotter: spotter,
            vocabulary: vocabulary,
            config: .default,
            ctcModelDirectory: CtcModels.defaultCacheDirectory(for: models.variant),
        )
        logger.info("Parakeet: custom vocabulary loaded: \(vocabulary.terms.count) terms")

        return Self { transcript, timings, audioPath in
            // Audio is already 16kHz mono at this point (resampled by PipelineQueue)
            let (samples, _) = try await AudioMixer.loadAudioAsFloat32(url: audioPath)
            let spotted = try await spotter.spotKeywordsWithLogProbs(audioSamples: samples, customVocabulary: vocabulary)
            guard !spotted.logProbs.isEmpty else { return nil }

            let output = rescorer.ctcTokenRescore(
                transcript: transcript,
                tokenTimings: timings,
                logProbs: spotted.logProbs,
                frameDuration: spotted.frameDuration,
            )
            return output.wasModified ? (output.text, output.replacements) : nil
        }
    }
}

/// One preparation of one revision of a vocabulary file, run once however many
/// tracks ask for it.
///
/// It runs for as long as a job waits for it. The last one to be cancelled ends
/// it, or a download that hangs would hold up every later job too; the next job
/// then starts a new one, which resumes from the partial files. A failure stays:
/// trying again for every track only adds I/O and log noise. A new path, bookmark
/// or file revision is a new value.
@MainActor
final class ParakeetPreparedVocabulary {
    let configuration: ParakeetVocabularyConfiguration
    private let preparation: Task<ParakeetVocabularyBooster?, Never>
    private let waiting = SingleFlight<ParakeetVocabularyBooster?>()
    private var waitingJobs = 0
    private(set) var isFinished = false

    /// Whether its last job was cancelled before it was finished. It may still be
    /// under way: loading a Core ML model cannot be interrupted.
    var isCancelled: Bool {
        preparation.isCancelled
    }

    /// Starts once `predecessor` has ended, since both load into the same folder.
    init(
        _ configuration: ParakeetVocabularyConfiguration,
        after predecessor: ParakeetPreparedVocabulary?,
        preparedBy prepare: @escaping @MainActor ([String]) async throws -> ParakeetVocabularyBooster,
    ) {
        self.configuration = configuration
        let earlier = predecessor?.preparation
        preparation = Task {
            _ = await earlier?.value
            guard !Task.isCancelled else { return nil }
            let booster = await Self.makeBooster(configuration, prepare)
            return Task.isCancelled ? nil : booster
        }
    }

    /// Nil when the file has no usable terms or the preparation failed: the
    /// transcript then goes out without vocabulary. A cancelled caller stops
    /// waiting at once.
    func booster() async throws -> ParakeetVocabularyBooster? {
        waitingJobs += 1
        defer { waitingJobs -= 1 }
        do {
            return try await waiting.runUnlessCancelled { [self] in
                let booster = await preparation.value
                isFinished = true
                return booster
            }
        } catch {
            if waitingJobs == 1, !isFinished { preparation.cancel() }
            throw error
        }
    }

    private static func makeBooster(
        _ configuration: ParakeetVocabularyConfiguration,
        _ prepare: @MainActor ([String]) async throws -> ParakeetVocabularyBooster,
    ) async -> ParakeetVocabularyBooster? {
        guard let terms = configuration.terms(), !terms.isEmpty else {
            logger.warning("Parakeet: vocabulary file is unavailable or contains no usable terms")
            return nil
        }
        do {
            return try await prepare(terms)
        } catch where Task.isCancelled {
            logger.info("Parakeet: vocabulary preparation cancelled with its job")
            return nil
        } catch {
            logger.warning("Parakeet: vocabulary preparation failed for \(configuration.path): \(error.logText, privacy: .public)")
            return nil
        }
    }
}
