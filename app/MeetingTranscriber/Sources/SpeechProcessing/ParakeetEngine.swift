import Audio
import Core
import FluidAudio
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "ParakeetEngine")

/// Transcription engine backed by NVIDIA Parakeet TDT (v3 or its Ultra
/// post-training, `modelVersion`) via FluidAudio CoreML.
///
/// Supports 25 European languages with ~10× faster transcription than Whisper Large v3
/// and lower hallucination risk. Model download is ~50 MB (CoreML, same infrastructure
/// as the FluidAudio diarization models).
@MainActor
@Observable
package final class ParakeetEngine: TranscribingEngine, StreamingTranscribingEngine {
    package private(set) var modelState: EngineModelState = .unloaded
    package private(set) var downloadProgress: Double = 0
    package private(set) var transcriptionProgress: Double = 0

    /// FluidAudio refuses anything shorter with
    /// `Invalid audio data provided. Must be at least 300ms of 16kHz audio`.
    /// Taken from its own constant so the threshold the pipeline checks and the
    /// one the engine enforces cannot drift apart, and stated here rather than
    /// in the pipeline so no other backend inherits a floor it does not have.
    package var minimumAudioFrames: Int {
        ASRConstants.minimumRequiredSamples(forSampleRate: AudioConstants.targetSampleRate)
    }

    /// Path to a custom vocabulary file for CTC boosting. A change while the
    /// model is loaded is applied to the next transcription without restart.
    package var customVocabularyPath: String = "" {
        didSet {
            guard customVocabularyPath != oldValue else { return }
            invalidateVocabularyConfiguration()
        }
    }

    package var customVocabularyBookmark: Data? {
        didSet {
            guard customVocabularyBookmark != oldValue else { return }
            invalidateVocabularyConfiguration()
        }
    }

    /// Optional ISO 639-1 language hint. Empty/nil = auto-detect (FluidAudio's
    /// v3 TDT decoder picks the script freely, which can drift Cyrillic ↔ Latin
    /// on multi-script audio). Codes that don't match `FluidAudio.Language`
    /// fall back to nil. Set from `AppSettings.parakeetLanguageOrNil`.
    package var language: String?

    /// Maps `language` to the FluidAudio enum at call time. Kept private so
    /// the public surface stays `String?` and AppState doesn't need to import
    /// FluidAudio.
    private var fluidLanguageHint: Language? {
        guard let language, !language.isEmpty else { return nil }
        return Language(rawValue: language)
    }

    /// Which checkpoint loads, downloads and is looked for on disk. Follows
    /// `AppSettings.parakeetModel` through `applyModelVersion(_:)`.
    var modelVersion: ParakeetModelSetting {
        checkpoint.current
    }

    private var checkpoint = ParakeetCheckpointSwitch()

    private var asrManager: AsrManager?
    private let modelLoad = SingleFlight<Int>()
    private var modelGeneration = 0
    /// True while `downloadModelIfMissing` fetches files; there is no model to release then.
    private var downloadOnlyInFlight = false

    // CTC vocabulary boosting state
    private struct VocabularyBooster {
        let context: CustomVocabularyContext
        let spotter: CtcKeywordSpotter
        let rescorer: VocabularyRescorer
    }

    private var vocabularyBooster: VocabularyBooster?

    // The CTC bridge is replaceable only in debug/test builds, where loading
    // production CTC models would make lifecycle tests impractical.
    #if DEBUG
        private var vocabularyPreparationOverride: (([String]) async throws -> Void)?
        private var vocabularyRescoringOverride: ((String, [TokenTiming]) async throws -> ParakeetRescoredTokens.RescorerOutput?)?
        private var fileTranscriptionOverride: ((URL) async throws -> ASRResult)?
        private var sampleTranscriptionOverride: (([Float]) async throws -> ASRResult)?
        private var modelLoadOverride: (@MainActor () async -> AsrManager?)?
        private var modelDownloadOverride: (onDisk: Bool, download: @MainActor (@escaping @MainActor (Double) -> Void) async throws -> Void)?
    #endif

    /// The exact vocabulary revision currently being prepared or already
    /// handled. Unlike a path-only marker it changes when a user edits a file.
    private var vocabularyPreparationState: ParakeetVocabularyPreparationState?
    private var vocabularyRefreshGate = ParakeetVocabularyRefreshGate()

    package init() {}

    private func invalidateVocabularyConfiguration() {
        _ = vocabularyRefreshGate.invalidate()
        vocabularyPreparationState = nil
        // Do not rescore a new recording with terms from the file that was just
        // replaced. `ensureVocabularyConfiguration()` prepares the new booster
        // before the next decode begins.
        vocabularyBooster = nil
    }

    package func loadModel() async {
        try? await loadModel(untilCancelled: false)
    }

    package func releaseModel() {
        modelGeneration += 1
        clearModel()
    }

    private func clearModel() {
        asrManager = nil
        invalidateVocabularyConfiguration()
        // A launch download holds no model; its status and progress stay.
        guard !downloadOnlyInFlight else { return }
        modelState = .unloaded
        downloadProgress = 0
    }

    private func loadModel(untilCancelled: Bool) async throws {
        let generation = modelGeneration
        while true {
            let attempt = if untilCancelled {
                try await modelLoad.runUnlessCancelled { [self] in await performLoad(generation: generation) }
            } else {
                await modelLoad.run { [self] in await performLoad(generation: generation) }
            }
            guard generation == modelGeneration, attempt != generation else { return }
            // A new caller joined a load invalidated by an earlier release.
            // The old caller returns; this one still needs its own model.
        }
    }

    private func performLoad(generation: Int) async -> Int {
        defer {
            if generation != modelGeneration { clearModel() }
        }
        #if DEBUG
            if let modelLoadOverride {
                // In flight like a real load, so a release can tell one is under way.
                modelState = .downloading
                asrManager = await modelLoadOverride()
                modelState = asrManager == nil ? .unloaded : .loaded
                downloadProgress = asrManager == nil ? 0 : 1
                return generation
            }
        #endif
        modelState = .downloading
        downloadProgress = 0
        logger.info("Parakeet: loading the \(self.modelVersion.rawValue, privacy: .public) checkpoint")
        do {
            let models = try await AsrModels.downloadAndLoad(version: asrVersion) { [weak self] progress in
                Task { @MainActor in self?.reportDownloadProgress(progress.fractionCompleted, generation: generation) }
            }
            modelState = .loading
            downloadProgress = 1.0
            let manager = AsrManager(config: .default)
            try await manager.loadModels(models)
            asrManager = manager
            modelState = .loaded
        } catch {
            logger.error("Parakeet model load failed: \(error.localizedDescription, privacy: .public)")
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
            throw TranscriptionError.modelNotLoaded()
        }
        logger.info("Parakeet: model loaded successfully")
    }

    package func transcribeSegments(audioPath: URL) async throws -> [TimestampedSegment] {
        checkpoint.beginDecode()
        defer { if checkpoint.endDecode() { releaseOtherCheckpoint() } }
        try await ensureModel()
        await ensureVocabularyConfiguration()

        transcriptionProgress = 0
        var result = try await decodeFile(audioPath)
        transcriptionProgress = 1.0

        // Apply CTC vocabulary rescoring if configured
        if canRescoreVocabulary, let timings = result.tokenTimings, !timings.isEmpty {
            result = try await applyVocabularyRescoring(
                result: result, timings: timings, audioPath: audioPath,
            )
        }

        guard let timings = result.tokenTimings, !timings.isEmpty else {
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
        defer { if checkpoint.endDecode() { releaseOtherCheckpoint() } }
        try await ensureModel()
        let result = try await decodeSamples(samples)
        return result.text.trimmingCharacters(in: .whitespaces)
    }

    private func decodeFile(_ audioPath: URL) async throws -> ASRResult {
        #if DEBUG
            if let fileTranscriptionOverride {
                return try await fileTranscriptionOverride(audioPath)
            }
        #endif
        guard let manager = asrManager else { throw TranscriptionError.modelNotLoaded() }
        var decoderState = await TdtDecoderState.make(decoderLayers: manager.decoderLayerCount)
        return try await manager.transcribe(
            audioPath, decoderState: &decoderState, language: fluidLanguageHint,
        )
    }

    private func decodeSamples(_ samples: [Float]) async throws -> ASRResult {
        #if DEBUG
            if let sampleTranscriptionOverride {
                return try await sampleTranscriptionOverride(samples)
            }
        #endif
        guard let manager = asrManager else { throw TranscriptionError.modelNotLoaded() }
        var decoderState = await TdtDecoderState.make(decoderLayers: manager.decoderLayerCount)
        return try await manager.transcribe(
            samples, decoderState: &decoderState, language: fluidLanguageHint,
        )
    }

    /// Run CTC keyword spotting on the audio and rescore the TDT transcript.
    private func applyVocabularyRescoring(
        result: ASRResult,
        timings: [TokenTiming],
        audioPath: URL,
    ) async throws -> ASRResult {
        guard let output = try await rescoreVocabulary(transcript: result.text, timings: timings, audioPath: audioPath)
        else { return result }

        let pass = ParakeetRescoredTokens.Pass(output)
        logger.info("Parakeet: vocabulary rescoring \(pass.logSummary, privacy: .public)")
        return pass.rewriting(result, timings: timings)
    }

    // MARK: - Custom Vocabulary

    #if DEBUG
        func installVocabularyPreparationForTesting(
            _ prepare: @escaping ([String]) async throws -> Void,
        ) {
            vocabularyPreparationOverride = prepare
        }

        /// Replaces the CTC spotting and rescoring pass, which needs the CTC
        /// models and real audio. Receives the decoded text and token timings,
        /// and returns the rescorer's own results, so the mapping still runs.
        func installVocabularyRescoringForTesting(
            _ rescore: @escaping (String, [TokenTiming]) async throws -> ParakeetRescoredTokens.RescorerOutput?,
        ) {
            vocabularyRescoringOverride = rescore
        }

        /// Replaces the whole model load, so a test can park it without
        /// downloading or compiling a model.
        func installModelLoadForTesting(_ load: @escaping @MainActor () async -> Void) {
            modelLoadOverride = {
                await load()
                return nil
            }
        }

        func installModelManagerForTesting(_ load: @escaping @MainActor () async -> AsrManager?) {
            modelLoadOverride = load
        }

        /// Replaces the on-disk check and the download-only step.
        func installModelDownloadForTesting(
            onDisk: Bool, download: @escaping @MainActor (@escaping @MainActor (Double) -> Void) async throws -> Void,
        ) {
            modelDownloadOverride = (onDisk, download)
        }

        /// Replaces only the file decode, so `ensureModel()` still goes through
        /// the model load (itself replaceable with `installModelManagerForTesting`).
        func installFileTranscriptionForTesting(_ file: @escaping (URL) async throws -> ASRResult) {
            fileTranscriptionOverride = file
        }

        /// Installs the final ASR decode boundary for focused lifecycle tests. It
        /// is excluded from release builds; production always uses `AsrManager`.
        func installTranscriptionForTesting(
            file: @escaping (URL) async throws -> ASRResult,
            samples: @escaping ([Float]) async throws -> ASRResult,
        ) {
            fileTranscriptionOverride = file
            sampleTranscriptionOverride = samples
        }
    #endif

    /// Ensures the exact current file revision is ready before a decode. This
    /// makes an edit to an existing file take effect on the next transcription,
    /// and avoids an unstructured background task racing the decode.
    func ensureVocabularyConfiguration() async {
        let configuration = vocabularyConfiguration(for: customVocabularyPath, bookmark: customVocabularyBookmark)
        guard vocabularyPreparationState?.configuration != configuration else { return }
        await configureVocabulary(
            configuration,
            attempt: vocabularyRefreshGate.current,
            requiresCurrentSelection: true,
        )
    }

    private func vocabularyConfiguration(for path: String, bookmark: Data?) -> ParakeetVocabularyConfiguration {
        guard let vocabularyURL = VocabularyFileAccess.resolve(path: path, bookmark: bookmark) else {
            return ParakeetVocabularyConfiguration(path: path, bookmark: bookmark, revision: nil)
        }
        let revision = VocabularyFileAccess.withAccess(to: vocabularyURL) { url in
            WhisperVocabularyPrompt.fileRevision(at: url.path)
        }
        return ParakeetVocabularyConfiguration(path: path, bookmark: bookmark, revision: revision)
    }

    private func configureVocabulary(
        _ configuration: ParakeetVocabularyConfiguration,
        attempt: Int,
        requiresCurrentSelection: Bool,
    ) async {
        guard canAdoptVocabulary(
            configuration, attempt: attempt, requiresCurrentSelection: requiresCurrentSelection,
        ) else { return }
        // A new revision must never rescore with the prior revision while CTC
        // models are written or loaded. Mark it in-flight so concurrent decodes
        // do not duplicate the same preparation work.
        vocabularyBooster = nil
        vocabularyPreparationState = .preparing(configuration)

        guard !configuration.path.isEmpty else {
            adoptNoVocabulary(configuration, attempt: attempt, requiresCurrentSelection: requiresCurrentSelection)
            return
        }

        guard let terms = vocabularyTerms(for: configuration), !terms.isEmpty else {
            adoptNoVocabulary(configuration, attempt: attempt, requiresCurrentSelection: requiresCurrentSelection)
            logger.warning("Parakeet: vocabulary file is unavailable or contains no usable terms")
            return
        }

        if await prepareVocabularyUsingOverrideIfPresent(
            terms,
            configuration: configuration,
            attempt: attempt,
            requiresCurrentSelection: requiresCurrentSelection,
        ) { return }

        // FluidAudio loads from a path. Give it the bounded, deduplicated list
        // shared with WhisperKit rather than the original raw file, so both
        // engines honour the validation limits users see in Settings.
        do {
            let preparedVocabularyURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("parakeet-vocabulary-\(UUID().uuidString).txt")
            defer { try? FileManager.default.removeItem(at: preparedVocabularyURL) }
            try terms.joined(separator: "\n").write(
                to: preparedVocabularyURL,
                atomically: true,
                encoding: .utf8,
            )
            let (vocab, ctcModels) = try await CustomVocabularyContext.loadWithCtcTokens(
                from: preparedVocabularyURL.path,
                ctcVariant: .ctc110m,
            )
            guard canAdoptVocabulary(
                configuration, attempt: attempt, requiresCurrentSelection: requiresCurrentSelection,
            ) else { return }

            let spotter = CtcKeywordSpotter(models: ctcModels, blankId: ctcModels.vocabulary.count)
            let rescorer = try await VocabularyRescorer.create(
                spotter: spotter,
                vocabulary: vocab,
                config: .default,
                ctcModelDirectory: CtcModels.defaultCacheDirectory(for: ctcModels.variant),
            )
            guard canAdoptVocabulary(
                configuration, attempt: attempt, requiresCurrentSelection: requiresCurrentSelection,
            ) else { return }
            vocabularyBooster = VocabularyBooster(context: vocab, spotter: spotter, rescorer: rescorer)
            vocabularyPreparationState = .ready(configuration)
            logger.info("Parakeet: custom vocabulary loaded: \(vocab.terms.count) terms")
        } catch {
            adoptVocabularyFailure(
                configuration,
                attempt: attempt,
                requiresCurrentSelection: requiresCurrentSelection,
                error: error,
            )
        }
    }

    private func prepareVocabularyUsingOverrideIfPresent(
        _ terms: [String],
        configuration: ParakeetVocabularyConfiguration,
        attempt: Int,
        requiresCurrentSelection: Bool,
    ) async -> Bool {
        #if DEBUG
            guard let vocabularyPreparationOverride else { return false }
            do {
                try await vocabularyPreparationOverride(terms)
            } catch {
                adoptVocabularyFailure(
                    configuration,
                    attempt: attempt,
                    requiresCurrentSelection: requiresCurrentSelection,
                    error: error,
                )
                return true
            }
            guard canAdoptVocabulary(
                configuration, attempt: attempt, requiresCurrentSelection: requiresCurrentSelection,
            ) else { return true }
            vocabularyBooster = nil
            vocabularyPreparationState = .ready(configuration)
            return true
        #else
            false
        #endif
    }

    // swiftlint:disable:next discouraged_optional_collection
    private func vocabularyTerms(for configuration: ParakeetVocabularyConfiguration) -> [String]? {
        guard let vocabularyURL = VocabularyFileAccess.resolve(
            path: configuration.path, bookmark: configuration.bookmark,
        ) else { return nil }
        // swiftlint:disable:next discouraged_optional_collection
        return VocabularyFileAccess.withAccess(to: vocabularyURL) { url -> [String]? in
            guard let revision = WhisperVocabularyPrompt.fileRevision(at: url.path) else { return nil }
            return WhisperVocabularyPrompt.terms(fromFileAt: url.path, revision: revision)
        }
    }

    private func adoptNoVocabulary(
        _ configuration: ParakeetVocabularyConfiguration,
        attempt: Int,
        requiresCurrentSelection: Bool,
    ) {
        guard canAdoptVocabulary(
            configuration, attempt: attempt, requiresCurrentSelection: requiresCurrentSelection,
        ) else { return }
        vocabularyBooster = nil
        vocabularyPreparationState = .unavailable(configuration)
    }

    private func adoptVocabularyFailure(
        _ configuration: ParakeetVocabularyConfiguration,
        attempt: Int,
        requiresCurrentSelection: Bool,
        error: any Error,
    ) {
        guard canAdoptVocabulary(
            configuration, attempt: attempt, requiresCurrentSelection: requiresCurrentSelection,
        ) else { return }
        vocabularyBooster = nil
        vocabularyPreparationState = .failed(configuration)
        logger.warning("Parakeet: vocabulary preparation failed for \(configuration.path): \(error.localizedDescription, privacy: .public)")
    }

    private func canAdoptVocabulary(
        _ configuration: ParakeetVocabularyConfiguration,
        attempt: Int,
        requiresCurrentSelection: Bool,
    ) -> Bool {
        guard requiresCurrentSelection else { return true }
        return vocabularyRefreshGate.isCurrent(attempt)
            && configuration == vocabularyConfiguration(
                for: customVocabularyPath, bookmark: customVocabularyBookmark,
            )
    }
}

// MARK: - Vocabulary rescoring

extension ParakeetEngine {
    private var canRescoreVocabulary: Bool {
        #if DEBUG
            if vocabularyRescoringOverride != nil { return true }
        #endif
        return vocabularyBooster != nil
    }

    /// The rescorer's text and results, or nil when it changed nothing.
    private func rescoreVocabulary(
        transcript: String,
        timings: [TokenTiming],
        audioPath: URL,
    ) async throws -> ParakeetRescoredTokens.RescorerOutput? {
        #if DEBUG
            if let vocabularyRescoringOverride {
                return try await vocabularyRescoringOverride(transcript, timings)
            }
        #endif
        guard let booster = vocabularyBooster else { return nil }
        // Audio is already 16kHz mono at this point (resampled by PipelineQueue)
        let (audioSamples, _) = try await AudioMixer.loadAudioAsFloat32(url: audioPath)

        let spotResult = try await booster.spotter.spotKeywordsWithLogProbs(
            audioSamples: audioSamples,
            customVocabulary: booster.context,
        )
        guard !spotResult.logProbs.isEmpty else { return nil }

        let rescoreOutput = booster.rescorer.ctcTokenRescore(
            transcript: transcript,
            tokenTimings: timings,
            logProbs: spotResult.logProbs,
            frameDuration: spotResult.frameDuration,
        )
        return rescoreOutput.wasModified ? (rescoreOutput.text, rescoreOutput.replacements) : nil
    }
}

// MARK: - Checkpoint

extension ParakeetEngine {
    private var asrVersion: AsrModelVersion {
        switch modelVersion {
        case .v3: .v3
        case .ultra: .ultra
        }
    }

    /// Unchanged → no-op. A switch waits for running decodes (`ParakeetCheckpointSwitch`),
    /// then releases the other checkpoint's model or preload; its files stay in FluidAudio's cache.
    package func applyModelVersion(_ version: ParakeetModelSetting) {
        if checkpoint.request(version) { releaseOtherCheckpoint() }
    }

    private func releaseOtherCheckpoint() {
        guard asrManager != nil || modelState != .unloaded else { return }
        releaseModel()
    }
}

// MARK: - Download without load

extension ParakeetEngine {
    /// `generation` is nil for the launch download, which a release leaves running.
    private func reportDownloadProgress(_ fraction: Double, generation: Int?) {
        guard generation.map({ $0 == modelGeneration }) ?? downloadOnlyInFlight else { return }
        downloadProgress = fraction
    }

    /// A `modelLoad` flight, so a job's load joins it instead of downloading twice.
    package func downloadModelIfMissing() async {
        _ = await modelLoad.run { [self] in await performDownload() }
    }

    private func performDownload() async -> Int {
        // Matches no caller's generation, so a load that joined runs its own pass.
        let joinersRetry = -1
        guard asrManager == nil, !modelsOnDisk else { return joinersRetry }
        modelState = .downloading
        downloadProgress = 0
        downloadOnlyInFlight = true
        defer { downloadOnlyInFlight = false }
        do {
            let report: @MainActor (Double) -> Void = { [weak self] fraction in
                self?.reportDownloadProgress(fraction, generation: nil)
            }
            try await downloadModels(report)
        } catch {
            logger.error("Parakeet model download failed: \(error.localizedDescription, privacy: .public)")
        }
        if asrManager == nil {
            modelState = .unloaded
            downloadProgress = 0
        }
        return joinersRetry
    }

    private var modelsOnDisk: Bool {
        #if DEBUG
            if let modelDownloadOverride { return modelDownloadOverride.onDisk }
        #endif
        return AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: asrVersion), version: asrVersion)
    }

    private func downloadModels(_ report: @escaping @MainActor (Double) -> Void) async throws {
        #if DEBUG
            if let modelDownloadOverride {
                try await modelDownloadOverride.download(report)
                return
            }
        #endif
        _ = try await AsrModels.download(version: asrVersion) { progress in
            Task { @MainActor in report(progress.fractionCompleted) }
        }
    }
}
