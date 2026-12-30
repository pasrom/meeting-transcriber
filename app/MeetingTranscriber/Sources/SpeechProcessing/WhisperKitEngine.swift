// swiftlint:disable file_length - at the 600-line cap before `import Audio` was added for
// the module cut; splitting the file is a move, which belongs in a change of its own.
import Audio

// `@preconcurrency`: AVFoundation types lack Sendable annotations —
// same gap as AudioMixer.swift; preemptively guarded.
@preconcurrency import AVFoundation
import Core
import Foundation
import os.log
import WhisperKit

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "WhisperKitEngine")

@MainActor
@Observable
package final class WhisperKitEngine: TranscribingEngine, StreamingTranscribingEngine {
    /// A second, not a frame. WhisperKit decodes shorter audio since 1.2.0
    /// (before, it returned nothing for it, without throwing). Speech of half a
    /// second to a second then usually comes out right, but silence of that
    /// length comes back as "Vielen Dank.", timed 0 to 30 s, and nothing here
    /// can tell the two apart. So the old limit stays: the pipeline drops such
    /// a track with its note, and neither transcribe method hands anything
    /// shorter to the decoder, live caption partials included.
    package var minimumAudioFrames: Int {
        AudioConstants.targetSampleRate + 1
    }

    package internal(set) var modelVariant = "openai_whisper-large-v3-v20240930_turbo" {
        didSet {
            guard modelVariant != oldValue else { return }
            vocabularyPromptCache.invalidate()
        }
    }

    /// Where `modelVariant` comes from: the stock repository unless a custom model
    /// is configured. Compared along with the variant wherever the engine asks
    /// whether the loaded model is the requested one (see `WhisperKitModelOrigin`).
    var modelOrigin: WhisperKitModelOrigin = .stock {
        didSet {
            guard modelOrigin != oldValue else { return }
            vocabularyPromptCache.invalidate()
        }
    }

    package var language: String?
    /// Model and code pairs already logged, see `isNewLanguageGap`.
    var reportedLanguageGaps: Set<[String]> = []
    /// Path to the shared one-term-per-line vocabulary file. Whisper uses the
    /// terms as a soft decoder hint; unlike Parakeet CTC rescoring, it cannot
    /// guarantee a replacement in the resulting transcript.
    package var customVocabularyPath: String = "" {
        didSet {
            guard customVocabularyPath != oldValue else { return }
            vocabularyPromptCache.invalidate()
        }
    }

    package var customVocabularyBookmark: Data? {
        didSet {
            guard customVocabularyBookmark != oldValue else { return }
            vocabularyPromptCache.invalidate()
        }
    }

    /// An explicit opt-in for WhisperKit's experimental decoder prompt. It is
    /// off by default because a static glossary can reduce transcription
    /// completeness; Parakeet's CTC boosting does not carry that trade-off.
    package var vocabularyPromptEnabled = false {
        didSet {
            if !vocabularyPromptEnabled {
                vocabularyPromptTokenCount = 0
            }
        }
    }

    package private(set) var modelState: EngineModelState = .unloaded
    /// Why the last load attempt failed, worded for the user
    /// (`WhisperKitLoadFailureReason`), or nil while nothing has failed. Set only
    /// where a load or the launch download gives up with no model loaded, cleared when the next attempt
    /// starts, when a load succeeds, and when the requested model changes, so it
    /// never describes a model other than the one the state is about and never
    /// sits next to a working one.
    package private(set) var loadFailureReason: String?
    package private(set) var downloadProgress: Double = 0
    /// Transcription progress (0.0–1.0) based on WhisperKit's 30s window processing.
    package private(set) var transcriptionProgress: Double = 0
    private var pipe: WhisperKit?
    /// The released model's kind, so Settings keeps describing it while it is unloaded.
    private var releasedModelIsEnglishOnly = false
    /// Whether a model is loaded, for the load loop in `WhisperKitEngine+ModelLoad.swift`.
    var pipeInstalled: Bool {
        pipe != nil
    }

    /// Test-only override of the production decoding boundary. It never reaches
    /// app wiring; production always resolves this to `pipe`.
    private var decodingClientOverride: (any WhisperDecodingClient)?
    /// Test-only loader override used to count content reads on cache hits.
    private var vocabularyTermsLoaderOverride: ((String, WhisperVocabularyPrompt.FileRevision) -> WhisperVocabularyPrompt.VocabularyTermsLoadResult)?
    let modelLoad = SingleFlight<LoadAttempt>()
    private(set) var modelGeneration = 0
    /// True while `downloadModelIfMissing` fetches files; there is no model to release then.
    private var downloadOnlyInFlight = false
    /// The model-resolution boundary, per origin. Tests replace it wholesale; nothing
    /// needs to tell an override from the default, so this is a value rather than an
    /// optional beside a computed accessor.
    private var modelSource: @MainActor (WhisperKitModelOrigin) -> WhisperKitModelSource = WhisperKitModelSource.production(for:)
    private var vocabularyPromptCache = WhisperVocabularyPrompt.TokenCache()
    /// Debug/quality diagnostic for the effective prompt budget of the most
    /// recent decode. Zero means the decode ran without a vocabulary hint.
    private(set) var vocabularyPromptTokenCount = 0

    package init() {}

    /// Adopt `folder` as the loaded model. The one place the pipe is installed, so
    /// the mid-load reconcile below cannot be maintained in one branch and forgotten
    /// in the other.
    private func adoptPipe(
        variant: String,
        origin: WhisperKitModelOrigin,
        from folder: URL,
        source: WhisperKitModelSource,
    ) async throws {
        modelState = .loading
        downloadProgress = 1.0
        pipe = try await source.makePipe(variant, folder)
        modelState = .loaded

        // A model change that landed mid-load set `modelVariant` but saw a nil
        // `pipe`, so `applyModelVariant` couldn't drop it. Reconcile here so the
        // next transcription notice. Dropping it is what makes the attempt
        // superseded, and `loadModel` then runs again for the current variant.
        if modelVariant != variant || modelOrigin != origin {
            unloadModel()
        }
    }

    /// Load from a complete on-disk copy, reporting whether that succeeded. Runs
    /// before the download for the reason written down on `WhisperKitLocalSnapshot`.
    ///
    /// A false return means "not loaded from disk" for either reason, absent or
    /// unusable, and the caller falls back to the download. That keeps a corrupt
    /// copy repairable instead of permanently unloadable.
    private func loadFromLocalSnapshot(
        variant: String,
        origin: WhisperKitModelOrigin,
        source: WhisperKitModelSource,
    ) async -> Bool {
        guard let localFolder = await source.prepareAndLocate(variant) else { return false }
        do {
            try await adoptPipe(variant: variant, origin: origin, from: localFolder, source: source)
            return true
        } catch {
            // Type public, message redacted. Unlike a Cocoa NSError, whose
            // localizedDescription omits the path, the likely error here is
            // WhisperKit's own `modelsUnavailable("Model file not found at <path>")`,
            // whose message carries the full path and with it the account name. Do
            // not widen this to .public in a mechanical sweep. The variant is public
            // for a Hub model and redacted for a picked folder, whose name is the
            // user's own and can carry the account name as well; `os_log` privacy is
            // fixed per interpolation, hence the two lines.
            let kind = String(describing: type(of: error))
            switch origin {
            case .hub:
                logger.warning(
                    "WhisperKit: local model \(variant, privacy: .public) did not load, falling back to download (\(kind, privacy: .public): \(error.localizedDescription, privacy: .private))",
                )

            case .localFolder:
                logger.warning(
                    "WhisperKit: picked model folder \(variant, privacy: .private) did not load (\(kind, privacy: .public): \(error.localizedDescription, privacy: .private))",
                )
            }
            return false
        }
    }

    /// One load attempt, reporting the variant it was for.
    ///
    /// The variant is returned so a caller can tell a load that failed for what it
    /// asked for from one that was superseded while it ran. `SingleFlight` hands the
    /// same outcome to callers that joined this run rather than starting their own,
    /// which is what they would otherwise have no way to learn (issue #738).
    func performLoad(generation: Int) async -> LoadAttempt {
        // CoreML loads cannot be cancelled. A release invalidates their result,
        // including loads whose task had not started when the release arrived.
        defer {
            if generation != modelGeneration {
                unloadModel()
                loadFailureReason = nil
            }
        }
        // Snapshot the requested variant once. `modelVariant` is `@MainActor`
        // mutable (the reactive settings sync calls `applyModelVariant`), so
        // reading it separately for the download and the init could tear
        // across these awaits, downloading one variant's folder but
        // initialising WhisperKit under another variant's name. The origin and
        // `source` are read once for the same reason.
        let variant = modelVariant
        let origin = modelOrigin
        let source = modelSource(origin)
        loadFailureReason = nil

        if await loadFromLocalSnapshot(variant: variant, origin: origin, source: source) {
            return LoadAttempt(variant: variant, origin: origin, builtPipe: true, generation: generation)
        }

        guard generation == modelGeneration else {
            return LoadAttempt(variant: variant, origin: origin, builtPipe: false, generation: generation)
        }

        modelState = .downloading
        downloadProgress = 0
        do {
            let modelFolder = try await source.download(variant) { progress in
                Task { @MainActor in self.reportDownloadProgress(progress.fractionCompleted, generation: generation) }
            }
            // Released mid-download: skip the CoreML init, the `defer` resets the state.
            guard generation == modelGeneration else {
                return LoadAttempt(variant: variant, origin: origin, builtPipe: false, generation: generation)
            }
            try await adoptPipe(variant: variant, origin: origin, from: modelFolder, source: source)
            return LoadAttempt(variant: variant, origin: origin, builtPipe: true, generation: generation)
        } catch {
            // Same reason as the local branch above: since the download path now
            // also ends in `adoptPipe`, this can carry WhisperKit's path-bearing
            // `modelsUnavailable` message, not only a path-free URLError.
            logger.error(
                "WhisperKit model load failed (\(String(describing: type(of: error)), privacy: .public): \(error.localizedDescription, privacy: .private))",
            )
            // The redacted line above is for the log; the user gets a path-free
            // sentence in Settings and in the job error (see `ensureModel`). Only
            // for the model still requested: one changed mid-load has not been
            // tried yet, and `applyModelVariant` already cleared the reason for it.
            // And only with no pipe left: one still installed is the requested
            // model (any model change drops it), working beside "Model ready".
            if pipe == nil, variant == modelVariant, origin == modelOrigin {
                loadFailureReason = WhisperKitLoadFailureReason.describe(error, variant: variant, origin: origin)
            }
            // A failed *reload* keeps the prior pipe (see `unloadModel`), and the
            // state has to say so: `ensureModel` short-circuits on a non-nil pipe
            // and keeps transcribing, so reporting `.unloaded` would have Settings
            // offer "Load Model" and `/state` claim a failed preload while the
            // engine is in fact working. Only a load that leaves nothing behind
            // resets.
            if pipe == nil {
                modelState = .unloaded
                downloadProgress = 0
            } else {
                modelState = .loaded
                downloadProgress = 1.0
            }
        }

        return LoadAttempt(variant: variant, origin: origin, builtPipe: false, generation: generation)
    }

    /// Apply a model change coming from settings. Updates `modelVariant` and
    /// `modelOrigin` and, if a model is already loaded, drops it so the next transcription
    /// lazily reloads with the new variant — `ensureModel()` short-circuits on a
    /// non-nil `pipe`, so without this drop a settings change would never reach
    /// an already-loaded (e.g. launch-preloaded) engine. Safe against an
    /// in-flight transcription: `transcribeSegments` holds its own local `pipe`
    /// reference, so clearing this one only affects the *next* load. No-op when
    /// neither changed. `origin` defaults to the stock repository, so a custom
    /// model only reaches the engine when a caller names its origin.
    package func applyModelVariant(_ variant: String, origin: WhisperKitModelOrigin = .stock) {
        guard variant != modelVariant || origin != modelOrigin else { return }
        modelVariant = variant
        modelOrigin = origin
        // Whatever failed, it was another model.
        loadFailureReason = nil
        releasedModelIsEnglishOnly = false
        guard pipe != nil else { return }
        unloadModel()
    }

    /// Reset to the unloaded state: drop the loaded pipe and its progress. Shared
    /// by `applyModelVariant` and `adoptPipe`'s mid-load reconcile. The load
    /// `catch` deliberately does NOT call this — a failed *reload* keeps the
    /// prior pipe rather than clobbering a still-good model.
    private func unloadModel() {
        pipe = nil
        modelState = .unloaded
        downloadProgress = 0
    }

    package func releaseModel() {
        modelGeneration += 1
        // A launch download holds no model; its status, progress and reason stay.
        if !downloadOnlyInFlight {
            if let decodingClient { releasedModelIsEnglishOnly = !decodingClient.isMultilingual }
            unloadModel()
        }
        vocabularyPromptCache.invalidate()
        vocabularyPromptTokenCount = 0
    }

    /// Ensure model is loaded, loading it if necessary. A cancelled caller stops
    /// waiting at once; see `loadModel(untilCancelled:)`.
    private func ensureModel() async throws {
        // Production state is defined by the loaded WhisperKit instance. The
        // test decoder is only a narrow decode-boundary substitute and must not
        // make automation report a real model as loaded.
        if pipe != nil || decodingClientOverride != nil { return }
        // Same split as in `loadFromLocalSnapshot`: a picked folder's name stays out
        // of the log.
        switch modelOrigin {
        case .hub:
            logger.info("WhisperKit: model not loaded, loading \(self.modelVariant, privacy: .public)...")

        case .localFolder:
            logger.info("WhisperKit: model not loaded, loading picked folder \(self.modelVariant, privacy: .private)...")
        }
        try await loadModel(untilCancelled: true)
        guard pipe != nil else {
            logger.error("WhisperKit: model load FAILED, state=\(String(describing: self.modelState), privacy: .public)")
            throw TranscriptionError.modelNotLoaded(reason: loadFailureReason)
        }
        logger.info("WhisperKit: model loaded successfully")
    }

    private var decodingClient: (any WhisperDecodingClient)? {
        decodingClientOverride ?? pipe
    }

    /// Installs a capturing decoder for focused engine tests. Keeping this seam
    /// at the last boundary before WhisperKit lets tests observe real engine
    /// flow options without downloading or loading a speech model.
    func installDecodingClientForTesting(_ client: (any WhisperDecodingClient)?) {
        decodingClientOverride = client
    }

    /// Installs a model-resolution boundary for focused load tests, so a test can
    /// observe whether the Hub was contacted without downloading a speech model.
    func installModelSourceForTesting(_ source: WhisperKitModelSource) {
        modelSource = { _ in source }
    }

    /// Same, for a test that needs to see which origin a load resolved.
    func installModelSourceForTesting(_ makeSource: @escaping @MainActor (WhisperKitModelOrigin) -> WhisperKitModelSource) {
        modelSource = makeSource
    }

    /// Installs a vocabulary-content loader for focused cache tests. Metadata
    /// revision checks remain in the engine, so tests cannot bypass them.
    func installVocabularyTermsLoaderForTesting(
        _ loader: @escaping (String, WhisperVocabularyPrompt.FileRevision) -> WhisperVocabularyPrompt.VocabularyTermsLoadResult,
    ) {
        vocabularyTermsLoaderOverride = loader
    }

    /// Transcribe a WAV file. Returns lines in `[MM:SS] text` format matching Python output.
    func transcribe(audioPath: URL) async throws -> String {
        let segments = try await transcribeSegments(audioPath: audioPath, choices: transcriptionChoices)
        return segments.map { "\($0.formattedTimestamp) \($0.text)" }.joined(separator: "\n")
    }

    package var transcriptionChoices: TranscriptionChoices {
        TranscriptionChoices(
            language: language, customVocabularyPath: customVocabularyPath,
            customVocabularyBookmark: customVocabularyBookmark, vocabularyPromptEnabled: vocabularyPromptEnabled,
        )
    }

    /// Transcribe a WAV file and return structured segments.
    package func transcribeSegments(audioPath: URL, choices: TranscriptionChoices) async throws -> [TimestampedSegment] {
        try await ensureModel()
        guard let decodingClient else {
            throw TranscriptionError.modelNotLoaded()
        }

        transcriptionProgress = 0
        guard Self.seconds(of: audioPath).map({ $0 * Double(AudioConstants.targetSampleRate) >= Double(minimumAudioFrames) }) ?? true else {
            transcriptionProgress = 1.0
            return []
        }

        // Estimate total 30s windows from audio duration
        let totalWindows = max(1, Self.estimateWindowCount(audioPath: audioPath))

        let options = Self.decodingOptions(
            language: modelLanguage(choices.language, for: decodingClient),
            promptTokens: vocabularyPromptTokens(for: decodingClient, choices: choices),
        )

        let results = await decodingClient.transcribeFile(
            audioPaths: [audioPath.path],
            decodeOptions: options,
        ) { [weak self] progress in
            Task { @MainActor in
                guard let self else { return }
                self.transcriptionProgress = min(
                    Double(progress.windowId + 1) / Double(totalWindows),
                    1.0,
                )
            }
            return nil // continue transcription
        }

        let segments = try Self.segments(from: results.first)
        logUntimed(results.first)
        transcriptionProgress = 1.0
        return segments
    }

    /// Segments whose time does not come from their words, or only as a guess:
    /// all of them with a model that has no alignment output. Counts only.
    private func logUntimed(_ result: Result<[TranscriptionResult], any Error>?) {
        guard let results = try? result?.get() else { return }
        let written = results.flatMap(\.segments).filter { !Self.stripWhisperTokens($0.text).allSatisfy(\.isWhitespace) }
        let unsure = written.count { !($0.words ?? []).contains(where: \.isSpoken) }
        guard unsure > 0 else { return }
        logger.info("whisper_word_times untimed_or_guessed=\(unsure, privacy: .public) of=\(written.count, privacy: .public)")
    }

    /// Transcribe a raw 16 kHz mono Float32 PCM buffer (no file). Used by
    /// the live-transcription pipeline — `StreamingTranscriber` cuts
    /// VAD-bounded windows out of the audio sink and hands them here. The
    /// returned string is the joined plain text (no timestamps, no
    /// segments) because the live overlay only renders one line at a time.
    /// Same hallucination filter as `transcribeSegments`.
    package func transcribeSamples(_ samples: [Float]) async throws -> String {
        try await ensureModel()
        guard let decodingClient else { throw TranscriptionError.modelNotLoaded() }
        guard samples.count >= minimumAudioFrames else { return "" }
        // The explicit experimental prompt choice applies to both saved and
        // live WhisperKit transcription while retaining an immutable snapshot.
        let options = Self.decodingOptions(
            language: modelLanguage(language, for: decodingClient),
            promptTokens: vocabularyPromptTokens(for: decodingClient, choices: transcriptionChoices),
        )
        // One line without times, so its words are not timed either.
        let results = try await WordTimedSegmentSeeker.$isOff.withValue(true) {
            try await decodingClient.transcribeSamples(samples, decodeOptions: options)
        }
        return Self.filteredSegments(results).map(\.text).joined(separator: " ")
    }

    /// Unknown until a model is loaded; an English-only model then reports false.
    package var supportsCaptionLanguageDetection: Bool {
        decodingClient?.isMultilingual ?? !releasedModelIsEnglishOnly
    }

    /// Probe the language, loading the model on demand as live caption transcription does.
    package func detectLanguage(samples: [Float]) async throws -> CaptionLanguageDetection? {
        try await ensureModel()
        guard let decodingClient else { throw TranscriptionError.modelNotLoaded() }
        guard decodingClient.isMultilingual else { return nil }
        try Task.checkCancellation()
        let logProbabilities = try await decodingClient.languageLogProbabilities(samples: samples)
        try Task.checkCancellation()
        return Self.languageDetection(logProbabilities: logProbabilities)
    }

    static func languageDetection(logProbabilities: [String: Float]) -> CaptionLanguageDetection? {
        guard let top = logProbabilities.max(by: { $0.value < $1.value }),
              top.value.isFinite, top.value <= 0 else { return nil }
        // WhisperKit's langProbs contains natural-log probabilities from its token sampler.
        return CaptionLanguageDetection(language: top.key, probability: exp(top.value))
    }

    // Build the WhisperKit `DecodingOptions` for a transcription run.
    // `language` is `nil` for "Auto-detect" and a BCP-47 code otherwise.
    static func decodingOptions(language: String?, promptTokens: [Int]? = nil) -> DecodingOptions { // swiftlint:disable:this discouraged_optional_collection
        // WhisperKit defaults `detectLanguage` to `!usePrefillPrompt` (= false),
        // so without this it skips detection and falls back to English (#339).
        DecodingOptions(
            language: language,
            detectLanguage: language == nil,
            wordTimestamps: false,
            promptTokens: promptTokens,
        )
    }

    // Returns tokens for the active vocabulary file, cached per path, content
    // revision, and Whisper model variant. An absent or unreadable file produces
    // `nil`, which leaves `DecodingOptions` in its exact no-prompt configuration
    // instead of retaining stale cached terms.
    private func vocabularyPromptTokens(
        for decodingClient: any WhisperDecodingClient, choices: TranscriptionChoices,
    ) -> [Int]? { // swiftlint:disable:this discouraged_optional_collection
        guard choices.vocabularyPromptEnabled else {
            vocabularyPromptTokenCount = 0
            return nil
        }
        guard let vocabularyURL = VocabularyFileAccess.resolve(
            path: choices.customVocabularyPath, bookmark: choices.customVocabularyBookmark,
        ) else {
            vocabularyPromptTokenCount = 0
            return nil
        }
        let tokens = VocabularyFileAccess.withAccess(to: vocabularyURL) { url in
            vocabularyPromptTokens(for: decodingClient, at: url.path)
        }
        vocabularyPromptTokenCount = tokens?.count ?? 0
        return tokens
    }

    private func vocabularyPromptTokens(
        for decodingClient: any WhisperDecodingClient,
        at vocabularyPath: String,
    ) -> [Int]? { // swiftlint:disable:this discouraged_optional_collection
        guard let revision = WhisperVocabularyPrompt.fileRevision(at: vocabularyPath) else {
            vocabularyPromptCache.invalidate()
            return nil
        }

        let key = WhisperVocabularyPrompt.CacheKey(
            vocabularyPath: vocabularyPath,
            modelVariant: modelVariant,
            vocabularyRevision: revision,
        )
        if let value = vocabularyPromptCache.value(for: key) {
            switch value {
            case let .prompt(tokens): return tokens.isEmpty ? nil : tokens
            case .noPrompt: return nil
            }
        }
        guard revision.fileSize <= UInt64(WhisperVocabularyPrompt.maximumFileBytes) else {
            vocabularyPromptCache.storeNoPrompt(for: key)
            return nil
        }

        let loadResult: WhisperVocabularyPrompt.VocabularyTermsLoadResult = if let vocabularyTermsLoaderOverride {
            vocabularyTermsLoaderOverride(vocabularyPath, revision)
        } else {
            WhisperVocabularyPrompt.loadTerms(fromFileAt: vocabularyPath, revision: revision)
        }
        guard case let .loaded(terms) = loadResult,
              let tokenizer = decodingClient.tokenizer
        else {
            vocabularyPromptCache.storeNoPrompt(for: key)
            return nil
        }

        let tokens = WhisperVocabularyPrompt.tokens(
            for: terms,
            tokenize: tokenizer.encode(text:),
            specialTokenBegin: tokenizer.specialTokens.specialTokenBegin,
        )
        vocabularyPromptCache.store(tokens, for: key)
        return tokens.isEmpty ? nil : tokens
    }

    /// Estimate number of 30-second windows WhisperKit will process for the given audio file.
    private static func estimateWindowCount(audioPath: URL) -> Int {
        Int(ceil((seconds(of: audioPath) ?? 1) / 30.0))
    }

    /// Nil for a file AVAudioFile cannot read, which WhisperKit then reports.
    private static func seconds(of audioPath: URL) -> Double? {
        guard let audioFile = try? AVAudioFile(forReading: audioPath) else { return nil }
        return Double(audioFile.length) / audioFile.fileFormat.sampleRate
    }

    /// Remove Whisper special tokens like <|startoftranscript|>, <|en|>, <|0.00|>, etc.
    static func stripWhisperTokens(_ text: String) -> String {
        text.replacingOccurrences(of: #"<\|[^|]*\|>"#, with: "", options: .regularExpression)
    }
}

package enum TranscriptionError: LocalizedError {
    /// `reason` is the engine's `loadFailureReason` when the load that was just
    /// attempted failed, so the job error says why; nil where nothing is known.
    /// The message keeps its prefix either way, which is what consumers match on.
    case modelNotLoaded(reason: String? = nil)
    case streamingNotSupported
    /// WhisperKit failed on a file. Kept whole rather than as its message, so
    /// `TranscriptionFailureScope` can still tell a bad file from a bad model.
    case transcriptionFailed(underlying: any Error)

    package var errorDescription: String? {
        switch self {
        case let .modelNotLoaded(reason): "WhisperKit model not loaded" + (reason.map { ": \($0)" } ?? "")
        case .streamingNotSupported: "This engine does not support sample-based live transcription"
        case let .transcriptionFailed(underlying): "WhisperKit transcription failed: \(underlying.localizedDescription)"
        }
    }
}

extension TranscriptionError: LogSafeError {
    /// Without the load's reason, which can name a model folder of the user's.
    package var safeLogText: String {
        switch self {
        case .modelNotLoaded: "WhisperKit model not loaded"
        case .streamingNotSupported: localizedDescription
        case let .transcriptionFailed(underlying): "WhisperKit transcription failed: \(underlying.logText)"
        }
    }
}

// MARK: - Download without load

extension WhisperKitEngine {
    /// A `modelLoad` flight, so a job's load joins it instead of downloading twice.
    /// True when this call downloaded the files; a release does not stop or hide it.
    @discardableResult
    package func downloadModelIfMissing() async -> Bool {
        await modelLoad.run { [self] in await performDownload() }.downloadedOnly
    }

    private func performDownload() async -> LoadAttempt {
        let variant = modelVariant
        let origin = modelOrigin
        let source = modelSource(origin)
        // Matches no caller's generation, so a load that joined runs its own pass.
        var attempt = LoadAttempt(variant: variant, origin: origin, builtPipe: false, generation: -1)
        guard pipe == nil, case .hub = origin, await source.prepareAndLocate(variant) == nil else { return attempt }

        loadFailureReason = nil
        modelState = .downloading
        downloadProgress = 0
        downloadOnlyInFlight = true
        defer { downloadOnlyInFlight = false }
        do {
            _ = try await source.download(variant) { progress in
                Task { @MainActor in self.reportDownloadProgress(progress.fractionCompleted, generation: nil) }
            }
            attempt.downloadedOnly = true
        } catch {
            // Reported to joiners as their own failure, so it is not repeated.
            attempt.generation = modelGeneration
            logger.error(
                "WhisperKit model download failed (\(String(describing: type(of: error)), privacy: .public): \(error.localizedDescription, privacy: .private))",
            )
            // Shown in Settings like a failed launch preload's reason.
            if variant == modelVariant, origin == modelOrigin {
                loadFailureReason = WhisperKitLoadFailureReason.describe(error, variant: variant, origin: origin)
            }
        }
        if pipe == nil {
            modelState = .unloaded
            downloadProgress = 0
        }
        return attempt
    }

    /// `generation` is nil for the launch download, which a release leaves running.
    private func reportDownloadProgress(_ fraction: Double, generation: Int?) {
        guard generation.map({ $0 == modelGeneration }) ?? downloadOnlyInFlight else { return }
        downloadProgress = fraction
    }
}
