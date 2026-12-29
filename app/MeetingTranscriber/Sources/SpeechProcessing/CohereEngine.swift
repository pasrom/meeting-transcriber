import Audio
import Core
import FluidAudio
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "CohereEngine")

/// Transcription engine backed by Cohere Transcribe 2.0 (full or Nano) through
/// FluidAudio's `CoherePipeline`. Opt-in and marked beta, since FluidAudio marks
/// the integration beta.
///
/// 14 languages (`PickerLanguages.cohere`). Batch only: it has no
/// `transcribeSamples` hook, so live captions use the engine-independent
/// streaming sessions for an explicit language and are off for auto-detect.
/// It has no vocabulary hints either; terminology normalization still runs
/// after it like after any engine.
///
/// Settings it runs with, and why (measured on an M3 Max, see the variant hint):
/// - `transcribeLong` with the library's default chunking: the 35 s sliding
///   window, or pause-aligned chunks for a named Japanese or Chinese, where the
///   sliding window loses sentences. `.pauseAligned` for everything was ruled
///   out: on long German audio it dropped whole sentences without any signal.
/// - `skipSilentWindows`: windows that stay below -60 dBFS never reach the
///   encoder, which covers muted microphones and idle system audio. The 2.0
///   models decode plain greedy without anti-loop filters, so silence should
///   not reach them at all.
/// - Word timestamps on: `CohereWordGrouping` builds segments from them.
/// - Compute units: the library defaults (encoder and decoder on the Neural
///   Engine), which keep the encoder off the GPU and its gigabytes of memory.
@MainActor
@Observable
package final class CohereEngine: TranscribingEngine {
    package private(set) var modelState: EngineModelState = .unloaded
    package private(set) var downloadProgress: Double = 0
    package private(set) var transcriptionProgress: Double = 0
    package private(set) var truncatedPassages = 0

    /// The checkpoint to load. Set through `applyVariant`, which drops a model
    /// of the other variant.
    package private(set) var variant: CohereModelVariant = .nano

    /// ISO 639-1 code of a Cohere language, or nil to let the model detect it.
    /// `EngineController` sets it from `AppSettings.cohereLanguageOrNil`, which
    /// is nil for a stored code Cohere does not support.
    package var language: String?

    /// The mel front-end needs one 10 ms hop of audio; anything shorter has no
    /// frame and `CoherePipeline` throws "Audio too short to extract mel features".
    package var minimumAudioFrames: Int {
        CohereAsrConfig.MelSpec.hopLength
    }

    /// Why the last load failed, carried into the job error.
    package private(set) var loadFailureReason: String?

    /// Folder the model repositories live in: FluidAudio's own models folder,
    /// where the Parakeet, VAD and diarization models are kept too (inside the
    /// container in the App Store build).
    private let modelsRoot: URL
    private var models: CoherePipeline.LoadedModels?
    private var loadedVariant: CohereModelVariant?
    private let pipeline = CoherePipeline()
    private let modelLoad = SingleFlight<Int>()
    private var modelGeneration = 0
    /// The variant `downloadModelIfMissing` is fetching files for; there is no
    /// model to release then. Nil when no launch download runs.
    private var launchDownloadVariant: CohereModelVariant?
    /// The generation whose load is fetching files, so a progress report that
    /// arrives after the fetch ended does not turn the status back.
    private var loadFetchingFiles: Int?

    #if DEBUG
        private var modelLoadOverride: (@MainActor (CohereModelVariant) async throws -> Void)?
        /// With a replaced load, whether the model files are still checked and
        /// fetched for real; off, a replaced load needs no files.
        private var modelLoadChecksFiles = false
        /// The decoder the last load asked for, for a test that replaces the load.
        private(set) var requestedDecoder: CoherePipeline.DecoderVariant?
        private var sampleLoadOverride: (@MainActor (URL) async throws -> [Float])?
        private var transcriptionOverride: (([Float], DecodeOptions) async throws -> CoherePipeline.TranscriptionResult)?
        private var modelDownloadOverride: (onDisk: Bool, download: @MainActor (@escaping @MainActor (Double) -> Void) async throws -> Void)?
    #endif

    /// What `transcribeLong` is called with. A value of its own so a test can
    /// see the options a decode gets without a model.
    struct DecodeOptions: Equatable {
        let language: CohereAsrConfig.Language?
        let chunking: CoherePipeline.ChunkingMode
        let skipSilentWindows: Bool
    }

    package var transcriptionChoices: TranscriptionChoices {
        TranscriptionChoices(language: language)
    }

    static func decodeOptions(language: String?) -> DecodeOptions {
        DecodeOptions(
            language: language.flatMap(CohereAsrConfig.Language.init(rawValue:)),
            chunking: .automatic,
            skipSilentWindows: true,
        )
    }

    package init(modelsRoot: URL = MLModelConfigurationUtils.defaultModelsDirectory()) {
        self.modelsRoot = modelsRoot
    }

    /// Switch the checkpoint. A loaded model of the other variant is released,
    /// and a load in flight is invalidated like any release (see `releaseModel`).
    package func applyVariant(_ next: CohereModelVariant) {
        guard next != variant else { return }
        variant = next
        loadFailureReason = nil
        releaseModel()
    }

    package func loadModel() async {
        try? await loadModel(untilCancelled: false)
    }

    package func releaseModel() {
        modelGeneration += 1
        clearModel()
    }

    private func clearModel() {
        models = nil
        loadedVariant = nil
        // A launch download holds no model; its status and progress stay, as
        // long as they belong to the variant picked now.
        guard launchDownloadVariant != variant else { return }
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
            // A new caller joined the launch download, or a load invalidated by an
            // earlier release. The old caller returns; this one still needs its own
            // model, a job only if no other caller has loaded it meanwhile.
            if untilCancelled, loadedVariant != nil {
                try Task.checkCancellation()
                return
            }
        }
    }

    private func performLoad(generation: Int) async -> Int {
        defer {
            if generation != modelGeneration { clearModel() }
        }
        let variant = variant
        loadFailureReason = nil
        do {
            if modelsOnDisk(variant) {
                modelState = .loading
            } else {
                modelState = .downloading
                downloadProgress = 0
            }
            // Also with every file present: a bundle can still lack its weights
            // or hold a partial download, which this fetches again.
            loadFetchingFiles = generation
            try await fetchModelFiles(variant) { [weak self] fraction in
                guard let self, generation == modelGeneration, loadFetchingFiles == generation else { return }
                showDownloadProgress(fraction)
            }
            // Here, not in a defer: a report hopping in during the CoreML load must find it cleared.
            loadFetchingFiles = nil
            guard generation == modelGeneration else { return generation }
            modelState = .loading
            downloadProgress = 1
            try await loadModels(variant)
            guard generation == modelGeneration else { return generation }
            loadedVariant = variant
            modelState = .loaded
            logger.info("Cohere \(variant.rawValue, privacy: .public): model loaded")
        } catch {
            loadFetchingFiles = nil
            let reason = CohereLoadFailureReason.describe(error)
            // A released load's failure belongs to the model given up on.
            if generation == modelGeneration { loadFailureReason = reason }
            logger.error(
                "Cohere \(variant.rawValue, privacy: .public) model load failed: \(reason, privacy: .public) (\(error.localizedDescription, privacy: .private))",
            )
            clearModel()
        }
        return generation
    }

    private func loadModels(_ variant: CohereModelVariant) async throws {
        let dir = modelDirectory(variant)
        let decoder = variant.decoder(in: dir)
        #if DEBUG
            requestedDecoder = decoder
            if let modelLoadOverride {
                try await modelLoadOverride(variant)
                return
            }
        #endif
        let loaded = try await CoherePipeline.loadModels(
            encoderDir: dir, decoderDir: dir, vocabDir: dir, model: variant.model, decoderVariant: decoder,
        )
        if loaded.alignment == nil {
            // Transcripts still come out; their segments are then timed by estimate.
            logger.warning("Cohere \(variant.rawValue, privacy: .public): word timestamp heads missing, segment times will be estimated")
        }
        models = loaded
    }

    /// Ensure the model is loaded, loading it if necessary. The load is started
    /// or joined even by a caller already cancelled, so it is under way for
    /// the next job, but a cancelled caller stops waiting for it at once.
    private func ensureModel() async throws {
        if loadedVariant != nil { return }
        logger.info("Cohere: model not loaded, loading")
        var generation = modelGeneration
        try await loadModel(untilCancelled: true)
        // A variant picked during the load released it, even one picked and
        // changed back since; the job loads what is picked now. Keyed on the
        // generation, not the variant, for that round trip. A load that failed
        // on its own leaves the generation as it was and is not retried.
        while loadedVariant == nil, modelGeneration != generation {
            generation = modelGeneration
            try await loadModel(untilCancelled: true)
        }
        guard loadedVariant != nil else {
            throw CohereEngineError.modelNotLoaded(reason: loadFailureReason)
        }
    }

    package func transcribeSegments(audioPath: URL, choices: TranscriptionChoices) async throws -> [TimestampedSegment] {
        try await ensureModel()
        let samples = try await samples(from: audioPath)
        // A variant picked while the audio was read released the model.
        try await ensureModel()
        let options = Self.decodeOptions(language: choices.language)
        transcriptionProgress = 0
        truncatedPassages = 0
        let result = try await decode(samples, options: options)
        transcriptionProgress = 1
        truncatedPassages = result.cappedWindows

        let duration = Double(samples.count) / Double(AudioConstants.targetSampleRate)
        let grouped = CohereWordGrouping.segments(
            text: result.text, words: result.wordTimings ?? [], audioDuration: duration, language: options.language,
        )
        logOutcome(result, grouped: grouped, duration: duration, languageNamed: options.language != nil)
        return grouped.segments
    }

    /// `transcribeLong` without its model argument: audio, language,
    /// chunking, whether silent windows are skipped.
    private typealias LongTranscription = (
        [Float], CohereAsrConfig.Language?, CoherePipeline.ChunkingMode, Bool,
    ) async throws -> CoherePipeline.TranscriptionResult

    private func decode(_ samples: [Float], options: DecodeOptions) async throws -> CoherePipeline.TranscriptionResult {
        let transcribeLong = try longTranscription()
        return try await transcribeLong(samples, options.language, options.chunking, options.skipSilentWindows)
    }

    /// `transcribeLong` on the loaded model, or the decode a test installed in
    /// its place, which then sees the arguments `decode` passes.
    private func longTranscription() throws -> LongTranscription {
        #if DEBUG
            if let transcriptionOverride {
                return { samples, language, chunking, skipSilentWindows in
                    try await transcriptionOverride(
                        samples,
                        DecodeOptions(language: language, chunking: chunking, skipSilentWindows: skipSilentWindows),
                    )
                }
            }
        #endif
        guard let models else { throw CohereEngineError.modelNotLoaded(reason: nil) }
        return { [pipeline] samples, language, chunking, skipSilentWindows in
            try await pipeline.transcribeLong(
                audio: samples, models: models, language: language, chunking: chunking, skipSilentWindows: skipSilentWindows,
            )
        }
    }

    /// Only counts and flags, never transcript text.
    private func logOutcome(
        _ result: CoherePipeline.TranscriptionResult,
        grouped: CohereWordGrouping.Result,
        duration: Double,
        languageNamed: Bool,
    ) {
        let audioSeconds = String(format: "%.1f", duration)
        let computeSeconds = String(format: "%.1f", result.totalSeconds)
        logger.info(
            "Cohere \(self.variant.rawValue, privacy: .public): \(audioSeconds, privacy: .public) s audio in \(computeSeconds, privacy: .public) s, language \(languageNamed ? "named" : "detected", privacy: .public), \(grouped.segments.count) segments",
        )
        if result.cappedWindows > 0 {
            logger.warning("Cohere: \(result.cappedWindows) window(s) ran out of decode budget; the end of those windows is missing from the transcript")
        }
        // FluidAudio's fixed texts with counts, no word of the transcript.
        if let reason = result.alignmentError {
            logger.warning("Cohere: word alignment incomplete: \(reason, privacy: .public)")
        }
        if grouped.estimated {
            logger.warning("Cohere: no word times, \(grouped.segments.count) segment times estimated from text length")
        } else if grouped.untimedWords > 0 {
            logger.warning("Cohere: \(grouped.untimedWords) word(s) without own time; their segments are marked as estimated")
        }
    }

    private func samples(from url: URL) async throws -> [Float] {
        #if DEBUG
            if let sampleLoadOverride { return try await sampleLoadOverride(url) }
        #endif
        return try await Self.loadSamples(url)
    }

    /// The pipeline hands over 16 kHz mono; anything else is resampled rather
    /// than decoded at the wrong rate. A file that cannot be read is the
    /// file's fault, so a two-track job can keep the other track.
    /// Nonisolated so the read and any resample run off the main actor.
    nonisolated private static func loadSamples(_ url: URL) async throws -> [Float] {
        let loaded: (samples: [Float], sampleRate: Int)
        do {
            loaded = try await AudioMixer.loadAudioAsFloat32(url: url)
        } catch {
            throw CohereEngineError.unreadableAudio(underlying: error)
        }
        let target = AudioConstants.targetSampleRate
        guard loaded.sampleRate != target else { return loaded.samples }
        return AudioMixer.resample(loaded.samples, from: loaded.sampleRate, to: target)
    }

    // MARK: - Model files

    func modelDirectory(_ variant: CohereModelVariant) -> URL {
        modelsRoot.appendingPathComponent(variant.model.repo.folderName, isDirectory: true)
    }

    /// Every file of the corrected 2.0 export with the word timestamp heads
    /// exists. Decides only whether the status starts at downloading; whether
    /// the files are complete is FluidAudio's own check in `fetchModelFiles`.
    private func modelsOnDisk(_ variant: CohereModelVariant) -> Bool {
        #if DEBUG
            if let modelDownloadOverride { return modelDownloadOverride.onDisk }
            // A test that replaces the load has no files and must not download them.
            if modelLoadOverride != nil, !modelLoadChecksFiles { return true }
        #endif
        let dir = modelDirectory(variant)
        return variant.requiredFiles(in: dir).allSatisfy { name in
            FileManager.default.fileExists(atPath: dir.appendingPathComponent(name).path)
        }
    }

    /// Fetches whatever of the variant's files is missing or incomplete, and
    /// nothing else. FluidAudio's `loadWithRecovery` judges each bundle as a
    /// load would need it: its `coremldata.bin`, its `model.mil` and the
    /// weights that names, and no `.partial` file of an interrupted download.
    /// A complete set is left alone without any network call, so a
    /// downloaded model loads offline (`ModelHub.download` alone lists the
    /// repository on Hugging Face first). The load itself stays outside: a
    /// load failure there would purge the folder and fetch the full model's
    /// 4 GB again, and a model this machine cannot run fails the same way.
    private func fetchModelFiles(
        _ variant: CohereModelVariant, report: @escaping @MainActor (Double) -> Void,
    ) async throws {
        #if DEBUG
            if let modelDownloadOverride {
                if !modelDownloadOverride.onDisk { try await modelDownloadOverride.download(report) }
                return
            }
            // A test that replaced the load never fetches the real files: the
            // full model is 4 GB.
            if modelLoadOverride != nil, !modelLoadChecksFiles { return }
        #endif
        try await ModelHub.loadWithRecovery(
            variant.model.repo,
            directory: modelsRoot,
            requiredFiles: variant.requiredFiles(in: modelDirectory(variant)),
            progressHandler: { progress in
                // The download weighs as the first half of a download-and-compile
                // run, and nothing is compiled here, so its fraction stops at 0.5.
                let fraction = min(1, progress.fractionCompleted * 2)
                Task { @MainActor in report(fraction) }
            },
            load: {},
        )
    }
}

// MARK: - Download without load

extension CohereEngine {
    /// A `modelLoad` flight, so a job's load joins it instead of downloading twice.
    package func downloadModelIfMissing() async {
        _ = await modelLoad.run { [self] in await performDownload() }
    }

    private func showDownloadProgress(_ fraction: Double) {
        if modelState != .downloading { modelState = .downloading }
        downloadProgress = fraction
    }

    private func performDownload() async -> Int {
        // Matches no caller's generation, so a load that joined runs its own pass.
        let joinersRetry = -1
        let variant = variant
        guard loadedVariant == nil else { return joinersRetry }
        loadFailureReason = nil
        if !modelsOnDisk(variant) {
            modelState = .downloading
            downloadProgress = 0
        }
        launchDownloadVariant = variant
        defer { launchDownloadVariant = nil }
        do {
            // Also with every file present, for a bundle left incomplete.
            try await fetchModelFiles(variant) { [weak self] fraction in
                // Progress of a variant no longer picked is not this engine's to show.
                guard let self, launchDownloadVariant == variant, self.variant == variant else { return }
                showDownloadProgress(fraction)
            }
        } catch {
            let reason = CohereLoadFailureReason.describe(error)
            // A failure of a variant no longer picked is not this one's.
            if variant == self.variant { loadFailureReason = reason }
            logger.error(
                "Cohere \(variant.rawValue, privacy: .public) model download failed: \(reason, privacy: .public) (\(error.localizedDescription, privacy: .private))",
            )
        }
        if loadedVariant == nil {
            modelState = .unloaded
            downloadProgress = 0
        }
        return joinersRetry
    }
}

// MARK: - Test seams

#if DEBUG
    extension CohereEngine {
        /// Replaces the CoreML load, so a test can load or park it without
        /// model files. A throw counts as a failed load. With `checksFiles`
        /// the model files are still checked (and fetched) for real before it.
        func installModelLoadForTesting(
            checksFiles: Bool = false, _ load: @escaping @MainActor (CohereModelVariant) async throws -> Void,
        ) {
            modelLoadOverride = load
            modelLoadChecksFiles = checksFiles
        }

        /// Replaces reading the audio file, so a test can park a job between
        /// its model load and its decode.
        func installSampleLoadForTesting(_ load: @escaping @MainActor (URL) async throws -> [Float]) {
            sampleLoadOverride = load
        }

        /// Replaces the on-disk check and the download step.
        func installModelDownloadForTesting(
            onDisk: Bool, download: @escaping @MainActor (@escaping @MainActor (Double) -> Void) async throws -> Void,
        ) {
            modelDownloadOverride = (onDisk, download)
        }

        /// Replaces the decode, so the engine's own handling of a result (segments,
        /// language, degraded alignment) is tested without a model.
        func installTranscriptionForTesting(
            _ transcribe: @escaping ([Float], DecodeOptions) async throws -> CoherePipeline.TranscriptionResult,
        ) {
            transcriptionOverride = transcribe
        }
    }
#endif

package enum CohereEngineError: LocalizedError {
    case modelNotLoaded(reason: String?)
    /// The audio file could not be read. Belongs to the file, not the engine.
    case unreadableAudio(underlying: any Error)

    package var errorDescription: String? {
        switch self {
        case let .modelNotLoaded(reason):
            "Cohere Transcribe model not loaded" + (reason.map { ": \($0)" } ?? "")

        case let .unreadableAudio(underlying):
            "Cohere Transcribe could not read the audio: \(underlying.localizedDescription)"
        }
    }
}

extension CohereEngineError: LogSafeError {
    package var safeLogText: String {
        switch self {
        case .modelNotLoaded: "Cohere Transcribe model not loaded"
        case let .unreadableAudio(underlying): "Cohere Transcribe could not read the audio: \(underlying.logText)"
        }
    }
}
