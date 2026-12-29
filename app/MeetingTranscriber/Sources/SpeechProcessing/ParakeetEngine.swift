import Audio
import Core
import FluidAudio
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "ParakeetEngine")

/// Transcription engine backed by NVIDIA Parakeet TDT (v3 or its Ultra
/// post-training, `modelVersion`) via FluidAudio CoreML.
///
/// Supports 25 European languages. The model is about 480 MB on disk for v3 and
/// 630 MB for Ultra (CoreML, same infrastructure as the FluidAudio diarization models).
@MainActor
@Observable
package final class ParakeetEngine: TranscribingEngine, StreamingTranscribingEngine {
    package private(set) var modelState: EngineModelState = .unloaded
    package private(set) var downloadProgress: Double = 0
    /// Nil once another attempt starts or the checkpoint changes; a release keeps it.
    package private(set) var loadFailureReason: String?
    package private(set) var transcriptionProgress: Double = 0

    /// FluidAudio refuses anything shorter with
    /// `Invalid audio data provided. Must be at least 300ms of 16kHz audio`.
    /// Taken from its own constant so the threshold the pipeline checks and the
    /// one the engine enforces cannot drift apart, and stated here rather than
    /// in the pipeline so no other backend inherits a floor it does not have.
    package var minimumAudioFrames: Int {
        ASRConstants.minimumRequiredSamples(forSampleRate: AudioConstants.targetSampleRate)
    }

    /// Path to a custom vocabulary file for CTC boosting. A change is applied to
    /// the next job without restart (`vocabularyBooster(for:)`).
    package var customVocabularyPath = ""
    package var customVocabularyBookmark: Data?

    /// Optional ISO 639-1 language hint. Empty/nil = auto-detect (FluidAudio's
    /// v3 TDT decoder picks the script freely, which can drift Cyrillic ↔ Latin
    /// on multi-script audio). Codes that don't match `FluidAudio.Language`
    /// fall back to nil. Set from `AppSettings.parakeetLanguageOrNil`.
    package var language: String?

    package var transcriptionChoices: TranscriptionChoices {
        TranscriptionChoices(
            language: language, customVocabularyPath: customVocabularyPath,
            customVocabularyBookmark: customVocabularyBookmark,
        )
    }

    /// Maps a language code to the FluidAudio enum at call time, so the public
    /// surface stays `String?` and AppState doesn't need to import FluidAudio.
    private static func fluidLanguageHint(_ language: String?) -> Language? {
        language.flatMap(Language.init(rawValue:))
    }

    /// Which checkpoint loads, downloads and is looked for on disk. Follows
    /// `AppSettings.parakeetModel` through `applyModelVersion(_:)`. Observed, unlike
    /// `checkpoint`, whose decode count changes with every caption chunk.
    package private(set) var modelVersion = ParakeetModelSetting.v3
    @ObservationIgnored private var checkpoint = ParakeetCheckpointSwitch()

    private var asrManager: AsrManager?
    private let modelLoad = SingleFlight<Int>()
    private var modelGeneration = 0
    /// The generation of the latest checkpoint switch. A load released by a switch
    /// moves on to the new checkpoint; one released for any other reason gives up.
    private var switchGeneration: Int?
    /// The checkpoint `downloadModelIfMissing` is fetching files for; there is no
    /// model to release then. Nil when no launch download runs.
    private var launchDownloadVersion: ParakeetModelSetting?
    private var modelSource = ParakeetModelSource.fluidAudio

    /// The vocabulary the latest job asked for. Only a job with another choice or
    /// a release replaces it: Settings changes and captions leave it alone, so
    /// the second track of a job finds what the first one prepared.
    private var vocabulary: ParakeetPreparedVocabulary?
    private var prepareVocabulary = ParakeetVocabularyBooster.prepare

    // The CTC bridge is replaceable only in debug/test builds, where loading
    // production CTC models would make lifecycle tests impractical.
    #if DEBUG
        private var vocabularyRescoringOverride: ((String, [TokenTiming]) async throws -> ParakeetRescoredTokens.RescorerOutput?)?
        private var fileTranscriptionOverride: ((URL, Language?) async throws -> ASRResult)?
        private var sampleTranscriptionOverride: (([Float]) async throws -> ASRResult)?
    #endif

    package init() {}

    package func loadModel() async {
        try? await loadModel(untilCancelled: false)
    }

    package func releaseModel() {
        modelGeneration += 1
        clearModel()
    }

    private func clearModel() {
        asrManager = nil
        dropFinishedVocabulary()
        // A launch download holds no model; its status and progress stay, as
        // long as they belong to the checkpoint picked now.
        guard launchDownloadVersion != modelVersion else { return }
        modelState = .unloaded
        downloadProgress = 0
    }

    private func loadModel(untilCancelled: Bool) async throws {
        var generation = modelGeneration
        while true {
            let attempt = if untilCancelled {
                try await modelLoad.runUnlessCancelled { [self, generation] in await performLoad(generation: generation) }
            } else {
                await modelLoad.run { [self, generation] in await performLoad(generation: generation) }
            }
            if generation != modelGeneration {
                // A plain release: this caller gives up its load. A checkpoint
                // switch: it still wants a model, now the other one.
                guard modelGeneration == switchGeneration else { return }
                generation = modelGeneration
            } else if attempt == generation {
                return
            }
            // Otherwise this caller joined the launch download, or a load invalidated
            // by an earlier release. The old caller returns; this one still needs its
            // own model, a job only if no other caller has loaded it meanwhile.
            if untilCancelled, asrManager != nil {
                try Task.checkCancellation()
                return
            }
        }
    }

    private func performLoad(generation: Int) async -> Int {
        defer {
            if generation != modelGeneration { clearModel() }
        }
        loadFailureReason = nil
        // Should FluidAudio fetch files again after all, its first report says so.
        modelState = modelSource.isOnDisk(modelVersion.asrVersion) ? .loading : .downloading
        downloadProgress = 0
        logger.info("Parakeet: loading the \(self.modelVersion.rawValue, privacy: .public) checkpoint")
        do {
            asrManager = try await modelSource.load(
                modelVersion.asrVersion,
                { [weak self] in self?.reportDownloadProgress($0, generation: generation) },
                { [self] in
                    // Released meanwhile: a switch must not take this for a wanted load.
                    guard generation == modelGeneration else { return }
                    modelState = .loading
                    downloadProgress = 1
                },
            )
            modelState = .loaded
            downloadProgress = 1
        } catch {
            logger.error("Parakeet model load failed: \(error.logText, privacy: .public): \(error.localizedDescription, privacy: .private)")
            // A released load's failure belongs to the model given up on.
            if generation == modelGeneration { loadFailureReason = ParakeetLoadFailureReason.describe(error) }
            modelState = .unloaded
            downloadProgress = 0
        }
        return generation
    }

    /// Ensure model is loaded, loading it if necessary. The load is started
    /// or joined even by a caller already cancelled, so it is under way for
    /// the next job, but a cancelled caller stops waiting for it at once.
    private func ensureModel() async throws {
        if asrManager != nil { return }
        #if DEBUG
            if fileTranscriptionOverride != nil, sampleTranscriptionOverride != nil { return }
        #endif
        logger.info("Parakeet: model not loaded, loading…")
        try await loadModel(untilCancelled: true)
        guard asrManager != nil else {
            logger.error("Parakeet: model load FAILED, state=\(String(describing: self.modelState), privacy: .public)")
            throw ParakeetEngineError.modelNotLoaded(reason: loadFailureReason)
        }
        logger.info("Parakeet: model loaded successfully")
    }

    package func transcribeSegments(audioPath: URL, choices: TranscriptionChoices) async throws -> [TimestampedSegment] {
        checkpoint.beginDecode()
        defer { if checkpoint.endDecode() { adoptCheckpoint() } }
        try await ensureModel()
        let booster = try await vocabularyBooster(for: choices)

        transcriptionProgress = 0
        let result = try await decodeFile(audioPath, language: Self.fluidLanguageHint(choices.language))
        transcriptionProgress = 1.0

        var timings = ParakeetTokenGrouping.trimmingPaddedEnds(result.tokenTimings ?? [])
        // Apply CTC vocabulary rescoring if configured
        if let booster, !timings.isEmpty {
            timings = try await applyVocabularyRescoring(
                result: result, timings: ParakeetRescoredTokens.joiningSpaceTokens(timings), audioPath: audioPath,
                booster: booster,
            )?.tokenTimings ?? timings
        }

        guard !timings.isEmpty else {
            // No per-token timestamps: emit single segment spanning full duration
            return result.text.isEmpty ? [] : [
                TimestampedSegment(start: 0, end: result.duration, text: result.text.trimmingCharacters(in: .whitespaces)),
            ]
        }

        return ParakeetTokenGrouping.groupIntoSegments(timings)
    }

    /// Live transcription entry point: transcribe a raw 16 kHz mono Float32
    /// buffer without going through disk. Returns the decoded text without
    /// timestamps — `StreamingTranscriber` only needs the string to emit a
    /// partial/final caption. Each call gets a fresh decoder state so callers
    /// can be stateless across VAD segments.
    package func transcribeSamples(_ samples: [Float]) async throws -> String {
        checkpoint.beginDecode()
        defer { if checkpoint.endDecode() { adoptCheckpoint() } }
        try await ensureModel()
        let result = try await decodeSamples(samples)
        return result.text.trimmingCharacters(in: .whitespaces)
    }

    private func decodeFile(_ audioPath: URL, language: Language?) async throws -> ASRResult {
        #if DEBUG
            if let fileTranscriptionOverride {
                return try await fileTranscriptionOverride(audioPath, language)
            }
        #endif
        guard let manager = asrManager else { throw ParakeetEngineError.modelNotLoaded(reason: nil) }
        var decoderState = await TdtDecoderState.make(decoderLayers: manager.decoderLayerCount)
        return try await manager.transcribe(
            audioPath, decoderState: &decoderState, language: language,
        )
    }

    private func decodeSamples(_ samples: [Float]) async throws -> ASRResult {
        #if DEBUG
            if let sampleTranscriptionOverride {
                return try await sampleTranscriptionOverride(samples)
            }
        #endif
        guard let manager = asrManager else { throw ParakeetEngineError.modelNotLoaded(reason: nil) }
        var decoderState = await TdtDecoderState.make(decoderLayers: manager.decoderLayerCount)
        return try await manager.transcribe(
            samples, decoderState: &decoderState, language: Self.fluidLanguageHint(language),
        )
    }

    /// Run CTC keyword spotting on the audio and rescore the TDT transcript.
    /// Nil when that changes nothing.
    private func applyVocabularyRescoring(
        result: ASRResult,
        timings: [TokenTiming],
        audioPath: URL,
        booster: ParakeetVocabularyBooster,
    ) async throws -> ASRResult? {
        guard let output = try await booster.rescore(result.text, timings, audioPath)
        else { return nil }

        let pass = ParakeetRescoredTokens.Pass(output)
        logger.info("Parakeet: vocabulary rescoring \(pass.logSummary, privacy: .public)")
        return pass.rewriting(result, timings: timings)
    }

    // MARK: - Custom Vocabulary

    #if DEBUG
        /// Replaces the CTC models. The booster it returns changes nothing.
        func installVocabularyPreparationForTesting(
            _ prepare: @escaping @MainActor ([String]) async throws -> Void,
        ) {
            installVocabularyBoosterForTesting { terms in
                try await prepare(terms)
                return ParakeetVocabularyBooster { _, _, _ in nil }
            }
        }

        func installVocabularyBoosterForTesting(
            _ prepare: @escaping @MainActor ([String]) async throws -> ParakeetVocabularyBooster,
        ) {
            prepareVocabulary = prepare
        }

        /// Replaces the CTC spotting and rescoring pass, which needs the CTC
        /// models and real audio. Receives the decoded text and token timings,
        /// and returns the rescorer's own results, so the mapping still runs.
        func installVocabularyRescoringForTesting(
            _ rescore: @escaping (String, [TokenTiming]) async throws -> ParakeetRescoredTokens.RescorerOutput?,
        ) {
            vocabularyRescoringOverride = rescore
        }

        func installModelSourceForTesting(_ source: ParakeetModelSource) {
            modelSource = source
        }

        func installModelManagerForTesting(_ load: @escaping @MainActor () async -> AsrManager?) {
            modelSource.load = { _, _, _ in
                guard let manager = await load() else { throw ParakeetEngineError.modelNotLoaded(reason: nil) }
                return manager
            }
        }

        /// Replaces the on-disk check and the download-only step.
        func installModelDownloadForTesting(
            onDisk: Bool, download: @escaping @MainActor (@escaping @MainActor (Double) -> Void) async throws -> Void,
        ) {
            modelSource.isOnDisk = { _ in onDisk }
            modelSource.download = { _, report in try await download(report) }
        }

        /// Replaces only the file decode, so `ensureModel()` still goes through
        /// the model load (itself replaceable with `installModelManagerForTesting`).
        func installFileTranscriptionForTesting(_ file: @escaping (URL, Language?) async throws -> ASRResult) {
            fileTranscriptionOverride = file
        }

        /// The same for a caption chunk. Not both at once: with both decodes
        /// replaced, `ensureModel()` loads nothing.
        func installSampleTranscriptionForTesting(_ samples: @escaping ([Float]) async throws -> ASRResult) {
            sampleTranscriptionOverride = samples
        }
    #endif

    /// The vocabulary of `choices`, prepared, or nil without a usable one. Looks
    /// at the file each time, so an edit to it takes effect on the next call.
    ///
    /// The caller keeps what it gets: another job, a release or a Settings change
    /// while it decodes takes nothing from it. Throws only when cancelled.
    func vocabularyBooster(for choices: TranscriptionChoices) async throws -> ParakeetVocabularyBooster? {
        #if DEBUG
            if let vocabularyRescoringOverride {
                return ParakeetVocabularyBooster { transcript, timings, _ in
                    try await vocabularyRescoringOverride(transcript, timings)
                }
            }
        #endif
        guard !choices.customVocabularyPath.isEmpty else {
            dropFinishedVocabulary()
            return nil
        }
        let configuration = ParakeetVocabularyConfiguration.current(
            path: choices.customVocabularyPath, bookmark: choices.customVocabularyBookmark,
        )
        let current = if let vocabulary, vocabulary.configuration == configuration, !vocabulary.isCancelled {
            vocabulary
        } else {
            ParakeetPreparedVocabulary(configuration, after: vocabulary, preparedBy: prepareVocabulary)
        }
        vocabulary = current
        return try await current.booster()
    }

    /// An unfinished one stays known, so that the next one can wait for its end.
    private func dropFinishedVocabulary() {
        if vocabulary?.isFinished == true { vocabulary = nil }
    }
}

// MARK: - Checkpoint

extension ParakeetEngine {
    /// Unchanged → no-op. A switch waits for running decodes (`ParakeetCheckpointSwitch`),
    /// then releases the other checkpoint's model or preload; its files stay in FluidAudio's cache.
    /// `EngineController` decides when to call it, so whole jobs stay on one checkpoint.
    package func applyModelVersion(_ version: ParakeetModelSetting) {
        if checkpoint.request(version) { adoptCheckpoint() }
    }

    private func adoptCheckpoint() {
        modelVersion = checkpoint.current
        loadFailureReason = nil
        guard asrManager != nil || modelState != .unloaded else { return }
        releaseModel()
        switchGeneration = modelGeneration
    }
}

// MARK: - Download without load

extension ParakeetEngine {
    private func reportDownloadProgress(_ fraction: Double, generation: Int) {
        // Reports hop to the main actor, so one can arrive after the load ended.
        guard generation == modelGeneration, modelState == .downloading || modelState == .loading else { return }
        showDownloadProgress(fraction)
    }

    /// With all files fetched, Core ML prepares them, which reports no progress:
    /// that is loading, not a download standing at 100 %.
    private func showDownloadProgress(_ fraction: Double) {
        let state: EngineModelState = fraction < 1 ? .downloading : .loading
        if modelState != state { modelState = state }
        downloadProgress = fraction
    }

    /// A `modelLoad` flight, so a job's load joins it instead of downloading twice.
    package func downloadModelIfMissing() async {
        _ = await modelLoad.run { [self] in await performDownload() }
    }

    private func performDownload() async -> Int {
        // Matches no caller's generation, so a load that joined runs its own pass.
        let joinersRetry = -1
        let version = modelVersion
        guard asrManager == nil, !modelSource.isOnDisk(version.asrVersion) else { return joinersRetry }
        loadFailureReason = nil
        modelState = .downloading
        downloadProgress = 0
        launchDownloadVersion = version
        defer { launchDownloadVersion = nil }
        do {
            // A release leaves this download running and its status standing. A
            // switch to the other checkpoint takes the status away, and back.
            try await modelSource.download(version.asrVersion) { [weak self] fraction in
                guard let self, launchDownloadVersion == modelVersion else { return }
                showDownloadProgress(fraction)
            }
        } catch {
            // A failure of a checkpoint no longer picked is not this one's.
            if version == modelVersion { loadFailureReason = ParakeetLoadFailureReason.describe(error) }
            logger.error("Parakeet model download failed: \(error.logText, privacy: .public): \(error.localizedDescription, privacy: .private)")
        }
        if asrManager == nil {
            modelState = .unloaded
            downloadProgress = 0
        }
        return joinersRetry
    }
}
