import Core
import Foundation
import Observation
import Pipeline
import SpeechProcessing

// MARK: - EngineController

/// Owns the transcription-engine concern: the engine instances
/// (`WhisperKitEngine`, `ParakeetEngine`, `CohereEngine`),
/// the active-engine selection, and keeping each engine's model / language /
/// vocabulary in line with `AppSettings` (both an up-front sync at construction
/// and a self-rearming reactive observer for runtime changes).
///
/// Extracted from `AppState` as the final concern-specific controller in the
/// god-class split. It syncs settings and arms its observer in `init`;
/// `AppState` then supplies queue and recording/flush probes for idle retention.
/// `AppState` exposes it as
/// `engines` and the pipeline / live-transcription coordinators read
/// `engines.activeTranscriptionEngine`; the watch-start path calls
/// `engines.syncEngineSettings()` for its belt-and-suspenders up-front sync.
///
/// Not `@Observable` — its stored engine references are `let`s and consumers
/// observe the engine instances themselves (each is `@Observable`), so the
/// controller exposes no observable state of its own. It still uses
/// `withObservationTracking` internally to watch the settings keys, which works
/// regardless of this type's annotation (same as `LiveTranscriptionCoordinator`).
@MainActor
final class EngineController {
    let whisperKit: WhisperKitEngine
    let parakeetEngine: ParakeetEngine
    let cohereEngine: CohereEngine
    /// The Settings row for WhisperKit models earlier builds left in
    /// `Documents`, built once here rather than on every Settings body pass.
    let legacyWhisperModels: LegacyWhisperModelsState?

    private let settings: AppSettings
    private var queueProvider: () -> PipelineQueue? = { nil }
    private var isRecording: () -> Bool = { false }
    private var captionsUseEngine: () -> Bool = { false }
    private var isCapturingForCaptions: () -> Bool = { false }
    private var awaitsRecordingJob: () -> Bool = { false }
    /// The Parakeet checkpoint `applyParakeetModel()` last saw in use.
    private var seenParakeetModel: ParakeetModelSetting
    private var previousLifetimeState: LifetimeState?
    private var pendingIdlePreferenceChange = false
    private var pendingInactiveRelease = false
    private var pendingDrain = false
    private var observationGeneration = 0

    private struct LifetimeState {
        let unloadWhenIdle: Bool
        let engine: TranscriptionEngineSetting
        let busy: Bool
        let captionsUseEngine: Bool
        /// Standalone captions decode on the engine now. Not part of `busy`:
        /// they queue no job, so they hold no other engine and no drain.
        let captionsDecoding: Bool
        /// A stopped recording is still being mixed and has no job yet. Not part
        /// of `busy` either, whose end unloads the model.
        let awaitsRecordingJob: Bool
        let drainID: UUID?
        // Keep the previous queue until the next observation turn: a rebuild
        // must not hide a drain that occurred just before the replacement.
        let queue: PipelineQueue?
    }

    private var lifetimeState: LifetimeState {
        let queue = queueProvider()
        return LifetimeState(
            unloadWhenIdle: settings.unloadModelsWhenIdle,
            engine: settings.transcriptionEngine,
            busy: isRecording() || Self.hasWork(queue),
            captionsUseEngine: captionsUseEngine(),
            captionsDecoding: captionsUseEngine() && isCapturingForCaptions(),
            awaitsRecordingJob: awaitsRecordingJob(),
            drainID: Self.lastDrainID(of: queue),
            queue: queue,
        )
    }

    /// Its own body on purpose. Read inline in `lifetimeState`, this lookup and
    /// the first read of the settings shared one getter, whose type-check time
    /// sat at the limit `Package.swift` sets for a function body and went over
    /// it on the CI runners.
    private static func lastDrainID(of queue: PipelineQueue?) -> UUID? {
        queue?.lastDrainID
    }

    private static func hasWork(_ queue: PipelineQueue?) -> Bool {
        guard let queue else { return false }
        return queue.isProcessing || !queue.pendingJobs.isEmpty || !queue.activeJobs.isEmpty
    }

    /// Shared serial warm-up queue. The launch model preload runs through it so
    /// it doesn't compile concurrently with the live-caption models (the
    /// simultaneous ANE / CoreML-compiler peak that starves the system on a
    /// meeting join). Defaulted so tests get an isolated queue.
    private let warmupQueue: ModelWarmupQueue

    // Dependency-default factories keep `init`'s body-type-check under the 300 ms
    // budget — an inline `@Observable` engine constructor forces the type-checker
    // to re-solve that engine's own init constraints at this call site (the same
    // reason AppState uses factory helpers for its defaults).

    private static func makeWhisperKit() -> WhisperKitEngine {
        WhisperKitEngine()
    }

    private static func makeParakeet() -> ParakeetEngine {
        ParakeetEngine()
    }

    private static func makeCohere() -> CohereEngine {
        CohereEngine()
    }

    /// Nil in the App Store build, which leaves the row out. Its `Documents` is
    /// the container's own, which iCloud does not sync, and that sync was the
    /// reason for the row; worse, a sandboxed `trashItem` moves container items
    /// into the container's private Trash, so nothing would be freed and
    /// Finder's Trash would never show them.
    private static func makeLegacyWhisperModels(settings: AppSettings) -> LegacyWhisperModelsState? {
        #if APPSTORE
            nil
        #else
            LegacyWhisperModelsState(settings: settings)
        #endif
    }

    init(settings: AppSettings, warmupQueue: ModelWarmupQueue = ModelWarmupQueue()) {
        self.settings = settings
        self.warmupQueue = warmupQueue
        self.seenParakeetModel = settings.parakeetModel
        self.whisperKit = Self.makeWhisperKit()
        self.parakeetEngine = Self.makeParakeet()
        self.cohereEngine = Self.makeCohere()
        self.legacyWhisperModels = Self.makeLegacyWhisperModels(settings: settings)

        // Bring engines in line with the current settings up front so the first
        // transcription doesn't run against stale defaults, then start observing
        // for runtime changes. The stored checkpoint is seeded, or the first sync
        // would take it for a switch and load it for captions beside their warm-up.
        parakeetEngine.applyModelVersion(settings.parakeetModel)
        syncEngineSettings()
        observeEngineSettings()
    }

    /// The active transcription engine based on the current settings.
    var activeTranscriptionEngine: any TranscribingEngine {
        engine(for: settings.transcriptionEngine)
    }

    private func engine(for setting: TranscriptionEngineSetting) -> any TranscribingEngine {
        switch setting {
        case .whisperKit: whisperKit
        case .parakeet: parakeetEngine
        case .cohere: cohereEngine
        }
    }

    /// Every engine but the selected one. With two engines this was the other
    /// one; a third must not be left resident because nobody looks at it.
    private var inactiveEngineSettings: [TranscriptionEngineSetting] {
        TranscriptionEngineSetting.allCases.filter { $0 != settings.transcriptionEngine }
    }

    /// Whether any engine other than the selected one holds or is getting a model.
    /// Reads every state before deciding, so the observer below tracks all of
    /// them rather than only those a short-circuit happened to reach.
    private var anyInactiveEngineModelHeld: Bool {
        inactiveEngineSettings.map { engine(for: $0).modelState }.contains { $0 != .unloaded }
    }

    /// Pre-load the active engine's model (applying its settings-derived config
    /// first) so the first transcription doesn't pay the cold-load cost. Called
    /// from the menu-bar `.task` at launch. With idle unloading on, it only
    /// downloads a model that is not on disk yet, so the first job need not.
    func preloadActiveModel(whenIdle: Bool = false) async {
        guard !settings.unloadModelsWhenIdle else {
            guard !whenIdle else { return }
            syncEngineSettings()
            await warmupQueue.run("ASR launch download") { [self] in
                switch settings.transcriptionEngine {
                case .whisperKit: await fetchTokenizer(afterDownload: whisperKit.downloadModelIfMissing())
                case .parakeet: await parakeetEngine.downloadModelIfMissing()
                case .cohere: await cohereEngine.downloadModelIfMissing()
                }
            }
            return
        }
        // Push settings into the active engine through the one canonical sync
        // (idempotent — it already ran at init), then load it. Routing the
        // variant/language writes through `syncEngineSettings` keeps a single
        // settings→engine path instead of re-inlining a whisperKit-only subset.
        syncEngineSettings()
        // Serialize against the live-caption model warm-up so the two big CoreML
        // loads don't compile at once. `run` awaits the load, so the caller still
        // returns only after the model is loaded.
        await warmupQueue.run(whenIdle ? "ASR preload" : "ASR launch preload") { [self] in
            guard !settings.unloadModelsWhenIdle else { return }
            guard !whenIdle || !lifetimeState.busy else {
                pendingIdlePreferenceChange = true
                return
            }
            // loadModel() rebuilds unconditionally; a toggle flip may find it loaded.
            guard activeTranscriptionEngine.modelState != .loaded else { return }
            await activeTranscriptionEngine.loadModel()
        }
    }

    /// WhisperKit fetches its tokenizer only during a load, so a fresh download
    /// is loaded once while the machine is online, then released if still idle.
    private func fetchTokenizer(afterDownload downloaded: Bool) async {
        guard downloaded else { return }
        if whisperKit.modelState != .loaded { await whisperKit.loadModel() }
        releaseIfIdle(.whisperKit)
    }

    /// Release a model loaded for nothing that is running now, as the setting asks.
    private func releaseIfIdle(_ setting: TranscriptionEngineSetting) {
        let state = lifetimeState
        if state.unloadWhenIdle, state.engine == setting, !state.busy, !state.captionsUseEngine {
            engine(for: setting).releaseModel()
        }
    }

    /// The menu's retry after a failed download or load. Always a whole load,
    /// also with idle unloading on: it fetches what is missing and shows that the
    /// model works, and a picked model folder has nothing to download.
    func retryModelLoad() async {
        syncEngineSettings()
        await warmupQueue.run("ASR retry") { [self] in
            let setting = settings.transcriptionEngine
            // The failure may be gone since the menu was drawn: a load running, or
            // done and, with idle unloading on, released again.
            guard engine(for: setting).modelState == .unloaded, engine(for: setting).loadFailureReason != nil else { return }
            await engine(for: setting).loadModel()
            releaseIfIdle(setting)
        }
    }

    /// Push current model / language / vocabulary settings into the active
    /// engine. Idempotent — each branch only writes when the value actually
    /// differs, so unchanged settings don't churn the engine's `@Observable`
    /// watchers (`applyModelVariant` self-guards the same way).
    func syncEngineSettings() {
        defer { updateModelLifetime() }
        applyParakeetModel()
        switch settings.transcriptionEngine {
        case .whisperKit:
            let model = settings.whisperKitModelSelection
            whisperKit.applyModelVariant(model.variant, origin: model.origin)
            let next = settings.whisperLanguageOrNil
            if whisperKit.language != next { whisperKit.language = next }
            let nextVocab = settings.customVocabularyPath
            if whisperKit.customVocabularyPath != nextVocab { whisperKit.customVocabularyPath = nextVocab }
            let nextBookmark = settings.customVocabularyBookmark
            if whisperKit.customVocabularyBookmark != nextBookmark { whisperKit.customVocabularyBookmark = nextBookmark }
            let nextVocabularyPromptEnabled = settings.customVocabularyEnabled
            if whisperKit.vocabularyPromptEnabled != nextVocabularyPromptEnabled {
                whisperKit.vocabularyPromptEnabled = nextVocabularyPromptEnabled
            }

        case .parakeet:
            let vocabularyOn = settings.customVocabularyEnabled
            let nextVocab = vocabularyOn ? settings.customVocabularyPath : ""
            if parakeetEngine.customVocabularyPath != nextVocab { parakeetEngine.customVocabularyPath = nextVocab }
            let nextBookmark = vocabularyOn ? settings.customVocabularyBookmark : nil
            if parakeetEngine.customVocabularyBookmark != nextBookmark { parakeetEngine.customVocabularyBookmark = nextBookmark }
            let nextLang = settings.parakeetLanguageOrNil
            if parakeetEngine.language != nextLang { parakeetEngine.language = nextLang }

        case .cohere:
            // No vocabulary: Cohere has no hint or boosting API. Terminology
            // normalization runs after it in the pipeline like after any engine.
            cohereEngine.applyVariant(settings.cohereModel)
            let nextLang = settings.cohereLanguageOrNil
            if cohereEngine.language != nextLang { cohereEngine.language = nextLang }
        }
    }

    /// Hand the Parakeet checkpoint on only while nothing uses the engine. A
    /// two-track job decodes twice and captions decode once per chunk, so a
    /// switch between two decodes would mix checkpoints in one transcript, and a
    /// failed download of the new one would fail the job with a finished track
    /// thrown away. The observer runs this again once the work has ended.
    ///
    /// Runs whichever engine is selected, so Parakeet already has the choice
    /// when a switch to it lands during a job.
    private func applyParakeetModel() {
        let state = lifetimeState
        if !state.busy, !state.captionsDecoding, !state.awaitsRecordingJob {
            parakeetEngine.applyModelVersion(settings.parakeetModel)
        }
        // Compared with the last run: the engine takes a switch later when a
        // decode of its own is under way, and the observer reports that too.
        guard parakeetEngine.modelVersion != seenParakeetModel else { return }
        seenParakeetModel = parakeetEngine.modelVersion
        // The switch released the model the captions were warmed up with. Load
        // the new one now, or the next recording's first caption would download it.
        Task { [weak self] in await self?.reloadParakeetForCaptions() }
    }

    private func reloadParakeetForCaptions() async {
        await warmupQueue.run("ASR preload") { [self] in
            guard settings.transcriptionEngine == .parakeet, captionsUseEngine(), parakeetEngine.modelState != .loaded else { return }
            await parakeetEngine.loadModel()
        }
    }

    func activateModelLifetime(
        queue: @escaping () -> PipelineQueue?,
        isRecording: @escaping () -> Bool,
        captionsUseEngine: @escaping () -> Bool = { false },
        isCapturingForCaptions: @escaping () -> Bool = { false },
        awaitsRecordingJob: @escaping () -> Bool = { false },
    ) {
        queueProvider = queue
        self.isRecording = isRecording
        self.captionsUseEngine = captionsUseEngine
        self.isCapturingForCaptions = isCapturingForCaptions
        self.awaitsRecordingJob = awaitsRecordingJob
        syncEngineSettings()
        observeEngineSettings()
    }

    private func updateModelLifetime() {
        let current = lifetimeState
        let previous = previousLifetimeState
        previousLifetimeState = current
        guard let previous else { return }
        pendingIdlePreferenceChange = pendingIdlePreferenceChange || previous.unloadWhenIdle != current.unloadWhenIdle
        pendingInactiveRelease = pendingInactiveRelease || previous.engine != current.engine
        let priorQueueDrained = previous.queue?.lastDrainID != nil && previous.queue?.lastDrainID != previous.drainID
        pendingDrain = pendingDrain || priorQueueDrained || (current.drainID != nil && previous.drainID != current.drainID)
        guard !current.busy else { return }

        // A queue and a recording's captions can still use the previous engine.
        // Retire it only after their work (including the caption tail) finishes.
        // Off keeps it: the queue runs on its engine until it is rebuilt.
        if current.unloadWhenIdle,
           pendingInactiveRelease || previous.busy || pendingDrain || anyInactiveEngineModelHeld {
            for setting in TranscriptionEngineSetting.allCases where setting != current.engine {
                engine(for: setting).releaseModel()
            }
            pendingInactiveRelease = false
        }
        if current.unloadWhenIdle,
           previous.busy || pendingDrain || pendingIdlePreferenceChange || (previous.captionsUseEngine && !current.captionsUseEngine) {
            if !current.captionsUseEngine {
                engine(for: current.engine).releaseModel()
            }
            queueProvider()?.vad = nil
            if priorQueueDrained { previous.queue?.vad = nil }
        } else if !current.unloadWhenIdle, pendingIdlePreferenceChange {
            Task { [weak self] in await self?.preloadActiveModel(whenIdle: true) }
        }
        pendingIdlePreferenceChange = false
        pendingDrain = false
    }

    /// `withObservationTracking` is one-shot — re-arm after each fire so the
    /// controller reacts to every settings change, not just the first one.
    /// Same self-re-arming pattern the other concern controllers use.
    private func observeEngineSettings() {
        observationGeneration += 1
        let generation = observationGeneration
        withObservationTracking {
            _ = lifetimeState
            // A pre-switch caption warm-up may still be queued. If it loads the
            // retired engine later, release it too; never observe the active
            // model here, so an explicit Load Model remains effective.
            // A stale warm-up on the active engine keeps its load until the next drain.
            _ = anyInactiveEngineModelHeld
            _ = settings.transcriptionEngine
            _ = settings.whisperKitModel
            _ = settings.whisperKitCustomModelEnabled
            _ = settings.whisperKitCustomRepo
            _ = settings.whisperKitCustomVariant
            _ = settings.whisperKitCustomModelFolderPath
            _ = settings.whisperKitCustomModelFolderBookmark
            _ = settings.whisperLanguage
            _ = settings.customVocabularyPath
            _ = settings.customVocabularyBookmark
            _ = settings.customVocabularyEnabled
            _ = settings.parakeetLanguage
            _ = settings.parakeetModel
            _ = parakeetEngine.modelVersion
            _ = settings.cohereModel
            _ = settings.cohereLanguage
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, generation == self.observationGeneration else { return }
                self.syncEngineSettings()
                self.observeEngineSettings()
            }
        }
    }
}
