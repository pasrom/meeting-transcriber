// swiftlint:disable file_length - at the 600-line cap before `import SpeechProcessing` was
// added for the module cut; splitting the file is a move, which belongs in a change of its own.
import Audio
import Core
import Foundation
import Observation
import os
import SpeechProcessing

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "LiveTranscription")

// MARK: - LiveTranscriptionCoordinator

/// Owns the live-transcription controller lifecycle: lazy creation against the
/// active engine, the pre-warm + re-arm observer, and installing the per-channel
/// live sinks onto a recorder.
///
/// Extracted from `AppState` as a concern-specific controller (see the AppState
/// god-class split). `AppState` keeps the shared `LiveCaptionsState` (read by the
/// caption-overlay window + RPC snapshot) and injects it here; the coordinator
/// only owns the streaming `LiveTranscriptionController` and its warm-up.
///
/// The active engine + the `isRecording` probe are supplied via
/// `beginPrewarm(engineProvider:isRecording:)` (called from `AppState.init` after
/// stored-property init, where the `[weak self]` closures are valid) rather than captured at construction — so the coordinator
/// never holds an AppState back-reference. `liveEnabled` / `engineSupportsLive` /
/// `engineLanguage` / `verboseDiagnostics` / `echoCancellationEnabled` are settings-backed closures.
///
/// `@Observable` for `captionsUseEngine`, which the engine lifetime observer
/// reads, and `warmup`, which Settings and the menu show. It also uses `withObservationTracking` internally to watch the
/// settings keys.
@MainActor
@Observable
final class LiveTranscriptionCoordinator {
    private var controller: LiveTranscriptionController?

    /// Where the current controller's model warm-up stands; `.idle` without one.
    private(set) var warmup: LiveCaptionsWarmup = .idle

    /// Whether the current recording's captions are paused, false between recordings. While they
    /// wait for the last capture's (`deferReset`) no pause is applied yet, so this says whether
    /// `applyPause` will pause them once they begin: the menu and `/state` must not call
    /// captions running, or waiting to start, that nobody will see.
    var captionsPaused: Bool {
        pauseApplied || deferredRecording != nil && (recordingCaptionsStopped || LiveCaptionsGate.captionsPaused(
            overlayEnabled: overlayEnabled(), transcriptFileOpen: transcriptFileEnabled(),
        ))
    }

    /// The pause `applyPause` set on the controller.
    private var pauseApplied = false

    /// Whether the user stopped the current recording's captions from the menu; false between recordings.
    private(set) var recordingCaptionsStopped = false

    /// Whether a recording's captions run now. False once it stopped, while its last captions still
    /// decode: a stop pressed then would outlive the recording.
    var recordingCaptionsRunning: Bool {
        holdsRecording && !captionsPaused && !recordingCaptionsStopped
    }

    /// Whether the current recording's captions wait for the last capture's to finish decoding
    /// (`deferReset`), unless the user stopped them or `applyPause` will pause them then.
    var captionsWaiting: Bool {
        deferredRecording != nil && !captionsPaused
    }

    /// Whether a captioned recording runs, also before its deferred reset (`deferReset`).
    private var holdsRecording: Bool {
        isRecordingActive || deferredRecording != nil
    }

    /// Whether sinks are attached to a recording: set by `attachSinks`, cleared by `endRecordingPause()`.
    private var isRecordingActive = false

    /// Whether the prepared controller's captions run on the active engine.
    private(set) var captionsUseEngine = false

    /// Source of the currently-active engine. Set by `beginPrewarm`; nil before
    /// then (so `ensureController` safely no-ops if called early). Captures the
    /// owner weakly, so it returns nil once the owner is gone.
    private var engineProvider: (() -> (any TranscribingEngine)?)?

    /// Whether a recording is in progress, which binds the controller (`deferIfControllerIsBound`).
    /// Set by `beginPrewarm`; "not recording" until then.
    private var isRecording: () -> Bool = { false }

    /// Set when a settings change came while the controller was bound; the next idle work applies it.
    private(set) var needsRewarmWhenIdle = false

    /// Set by standalone captions while they are on ("Always"): they need the caption
    /// model, and caption recordings too, even with `liveEnabled` off.
    var standaloneRequested = false

    /// True while `attachSinks` is mid-flight (it awaits `prepareForNextRecording()` between reading the
    /// controller and installing its sinks). It binds the controller (`deferIfControllerIsBound`), or a fast
    /// manual stop→restart could leave the new recording feeding a controller the coordinator no longer owns.
    private(set) var attachInFlight = false

    private let captions: LiveCaptionsState
    private let liveEnabled: () -> Bool
    private let engineSupportsLive: () -> Bool
    private let engineLanguage: () -> String?
    private let verboseDiagnostics: () -> Bool
    private let echoCancellationEnabled: () -> Bool
    /// Read at each recording start: whether to write that recording's live transcript file.
    private let transcriptFileEnabled: () -> Bool
    /// Whether the caption bar may show; with it hidden and no transcript file open,
    /// nothing reads the captions, so the recording's caption audio is paused.
    private let overlayEnabled: () -> Bool
    private let transcriptDirectory: URL
    /// Whether a recorder `attachSinks` prepared for is running, read once its start ran.
    /// Async so a test can hold the answer: when a failed start is noticed, relative to the
    /// next recording's reset, is otherwise the scheduler's choice. The app answers at once.
    private let recorderStarted: @MainActor (DualSourceRecorder) async -> Bool
    /// Transcript ends and stop-time flushes still running, shared by every controller
    /// built here; a quit waits for them (`WatchingController.finishForQuit`).
    let transcriptEnds = LiveTranscriptEnds()
    private let makeController: ControllerFactory

    /// Hands standalone captions' capture over to a recording before its sinks
    /// attach, so the two never feed the captions at once. Passed the
    /// recording's `recordingGeneration`.
    var yieldStandaloneCapture: (@MainActor (Int) async -> Void)?
    /// Called once a recording's captions ended, with its `recordingGeneration`, so
    /// standalone captions resume only when the recording they yielded to ended,
    /// not an earlier one whose flush finished late.
    var recordingCaptionsEnded: (@MainActor (Int) -> Void)?
    /// Called when a settings change is deferred while the controller is bound (`deferIfControllerIsBound`).
    /// A recording ends on its own and queued resets drain; standalone captions restart to apply it.
    var settingsChangeDeferred: (@MainActor () -> Void)?
    /// Counts `attachSinks` calls: which recording a yield or an end belongs to.
    private(set) var recordingGeneration = 0
    /// Whether the latest recording got caption sinks, until its captions end.
    private(set) var recordingHasCaptions = false
    /// Caption work a recording's start did not wait for: its reset behind the last
    /// capture's flush, and what must follow that reset.
    private let deferredResets = SerialWorkQueue()
    /// The recording whose deferred reset turns its captions on, until it ends.
    private var deferredRecording: Int? {
        didSet { captions.setWaiting(deferredRecording != nil) }
    }

    /// Shared serial warm-up queue. The controller's `prepare()` (the heavy
    /// Nemotron / WeSpeaker load) runs through it so it doesn't compile
    /// concurrently with the ASR engine preload. Defaulted so tests get an
    /// isolated queue.
    private let warmupQueue: ModelWarmupQueue

    /// Shared by every controller this coordinator builds; see
    /// `LiveTranscriptionController.downloadStreamingModels()`.
    private let modelDownloads = KeyedSerialGate()

    /// Builds the streaming controller for the (optional) active engine. The
    /// engine is nil when a language-driven streaming backend (German/English)
    /// applies with a non-streaming active engine — those sessions don't need it.
    /// Injectable so tests can supply a controller with mock collaborators (no
    /// model load); the default builds the real one. Takes `captions` +
    /// `engineLanguage` + `verboseDiagnostics` as parameters (rather than
    /// capturing `self`) so the default can be a `static` function with no
    /// init-ordering dependency.
    typealias ControllerFactory = @MainActor (
        (any StreamingTranscribingEngine)?, LiveCaptionsState, String?, @escaping () -> Bool,
    ) -> LiveTranscriptionController

    init(
        captions: LiveCaptionsState,
        liveEnabled: @escaping () -> Bool,
        engineSupportsLive: @escaping () -> Bool,
        engineLanguage: @escaping () -> String? = { nil },
        verboseDiagnostics: @escaping () -> Bool,
        echoCancellationEnabled: @escaping () -> Bool = { false },
        transcriptFileEnabled: @escaping () -> Bool = { false },
        transcriptDirectory: URL = AppPaths.liveTranscriptsDir,
        overlayEnabled: @escaping () -> Bool = { true },
        recorderStarted: @escaping @MainActor (DualSourceRecorder) async -> Bool = LiveTranscriptionCoordinator.isRunning,
        makeController: @escaping ControllerFactory = LiveTranscriptionCoordinator.makeDefaultController,
        warmupQueue: ModelWarmupQueue = ModelWarmupQueue(),
    ) {
        self.captions = captions
        self.liveEnabled = liveEnabled
        self.engineSupportsLive = engineSupportsLive
        self.engineLanguage = engineLanguage
        self.verboseDiagnostics = verboseDiagnostics
        self.echoCancellationEnabled = echoCancellationEnabled
        self.transcriptFileEnabled = transcriptFileEnabled
        self.overlayEnabled = overlayEnabled
        self.transcriptDirectory = transcriptDirectory
        self.recorderStarted = recorderStarted
        self.makeController = makeController
        self.warmupQueue = warmupQueue
    }

    /// The real controller, whose `prepare()` loads the speaker-matcher, VAD and
    /// streaming-ASR CoreML models. Not private: `AppState.init` defaults its
    /// `liveControllerFactory` to it.
    static func makeDefaultController(
        engine: (any StreamingTranscribingEngine)?,
        captions: LiveCaptionsState,
        engineLanguage: String?,
        verboseDiagnostics: @escaping () -> Bool,
    ) -> LiveTranscriptionController {
        // `verboseDiagnostics` passed labeled (not trailing): with two
        // closure-typed trailing-eligible params (`eouSessionFactory` +
        // `verboseDiagnostics`) a bare trailing closure is ambiguous, so name it.
        let verbose: () -> Bool = { verboseDiagnostics() }
        let controller = LiveTranscriptionController(
            engine: engine,
            vad: FluidVAD(threshold: 0.5),
            captions: captions,
            engineLanguage: engineLanguage,
            verboseDiagnostics: verbose,
        )
        controller.streamingModelDownload = LiveTranscriptionController.downloadStreamingModel
        return controller
    }

    /// Whether live captions are eligible to run at all, per the shared gate:
    /// captions during recordings or always (standalone captions, which caption
    /// recordings too). The language-driven streaming backends (German/English)
    /// bypass the engine-support requirement because their sessions are
    /// engine-independent.
    private var modelWanted: Bool {
        LiveCaptionsGate.captionsAvailable(
            liveEnabled: liveEnabled() || standaloneRequested,
            engineLanguage: engineLanguage(),
            engineSupportsLive: engineSupportsLive(),
        )
    }

    /// Wire the active-engine source, then do the initial pre-warm + arm the
    /// re-warm observer. Called once from `AppState.init`.
    ///
    /// Combined into a single entry point (rather than separate prewarm + observe
    /// calls in the AppState init body) to keep that init's type-check under the
    /// 300 ms budget — the compiler's constraint solver slows with every method
    /// call inside a long initializer.
    func beginPrewarm(
        engineProvider: @escaping () -> (any TranscribingEngine)?,
        isRecording: @escaping () -> Bool = { false },
    ) {
        self.engineProvider = engineProvider
        self.isRecording = isRecording
        prewarmAndObserve()
        observeOverlay()
    }

    /// Install mic + app live sinks onto `recorder` when captions are eligible.
    /// No-op otherwise — the recorder records normally with no live overlay.
    /// Called by `AppState`'s recorder factory on each recording start.
    ///
    /// The recorder starts once this returns, so it never waits for a decode: what the
    /// last capture (a recording or standalone captions) left to decode took 30 s and
    /// more on a CPU-only machine, all missing from the recording, and a decode that
    /// hangs would keep it from ever starting. The reset that needs that decode done
    /// is deferred instead (`deferReset`).
    func attachSinks(to recorder: DualSourceRecorder) async {
        recordingGeneration += 1
        let generation = recordingGeneration
        await yieldStandaloneCapture?(generation)
        // Overtaken during that wait: the captions are the next recording's. This recorder will
        // not start: the watch loop checks for its cancellation once the recorder is built, and
        // manual starts run one after another.
        let sinks = generation == recordingGeneration ? await prepareSinks(forRecording: true) : nil
        if generation == recordingGeneration { recordingHasCaptions = sinks != nil }
        guard let sinks else {
            // No captions, but standalone captions still yielded and wait for an end.
            Task { @MainActor [weak self] in
                guard let self, await !self.recorderStarted(recorder) else { return }
                self.recordingCaptionsEnded?(generation)
            }
            return
        }
        recorder.micLiveSink = sinks.mic
        recorder.appLiveSink = sinks.app
        // A recorder whose start throws never reaches `.recording`, so no stop-time
        // flush would end the file just opened, which holds only `start`. Removed, so a
        // start that keeps failing leaves no file per retry. The start runs right after
        // this returns, in the same main-actor turn, so this task sees its outcome.
        // Standalone captions yielded to this recording, so they resume.
        let controller = controller
        Task { @MainActor [weak self] in
            guard let self, await !self.recorderStarted(recorder) else { return }
            // Only this start's own: the current file can be the last capture's, or already the
            // next one's. A deferred reset that has not run opens none once the pause ended.
            if let file = sinks.transcript.file { controller?.discardTranscriptFile(file) }
            if generation == self.recordingGeneration {
                self.recordingHasCaptions = false
                self.endRecordingPause()
            }
            self.recordingCaptionsEnded?(generation)
        }
    }

    /// Waits for any queued resets and any in-flight stop-time flush to finish.
    /// Called by standalone captions before preparing its sinks, with its
    /// `awaitingFlush` flag set, so a recording taking over during that wait
    /// does not block on the backlog.
    func waitForCaptionBacklog() async {
        await deferredResets.drained()
        await controller?.pendingFlush?.value
    }

    /// Prepare the controller for a new capture and return its sinks, or nil when
    /// captions are not eligible. Shared by recordings and standalone captions.
    /// A recording gets its sinks at once while the last capture's captions still
    /// flush, and its own start once the reset after that flush is done.
    func prepareSinks(forRecording: Bool) async -> LiveCaptionSinks? {
        // Standalone captions were just asked for, off any meeting edge, so they
        // may build the controller themselves.
        if !forRecording {
            prewarmIfEligible()
            await deferredResets.drained()
        }
        // Existing-only: never cold-build the controller here. A cold build kicks
        // a heavy CoreML model load (Nemotron ~584 MB) from the recorder-start
        // path, landing the compile on the meeting edge and saturating the ANE /
        // compiler daemons system-wide. The controller is warmed at launch/idle
        // via `prewarmIfEligible()`; if its models are still loading its object
        // already exists (built synchronously in `ensureController` before the
        // async `prepare()`), so sinks attach and captions light up when the load
        // finishes. If it was never warmed, this recording gets no captions and
        // they come online at the next idle prewarm.
        guard modelWanted, let controller else {
            // A call split into a recording without captions runs no `prepareForNextRecording()`:
            // this flush writes the last call's tail and ends its file.
            if forRecording {
                if let controller { flushOpenCapture(of: controller) }
                endRecordingPause()
            }
            return nil
        }
        if forRecording {
            flushOpenCapture(of: controller)
            if controller.isFlushing || !deferredResets.isEmpty { return deferReset(of: controller) }
        }
        attachInFlight = true
        defer { attachInFlight = false }
        let generation = recordingGeneration
        let transcript = OpenedTranscript()
        // Queued although nothing is ahead of it: a recording attaching meanwhile (watching
        // stopped during this start, then a manual one) queues behind it, not into it.
        await deferredResets.enqueue {
            await controller.prepareForNextRecording()
            transcript.file = controller.transcriptFile
        }.value
        if forRecording {
            // After the reset, which opens this recording's transcript file.
            if generation == recordingGeneration {
                isRecordingActive = true
                applyPause()
            }
        } else {
            // A recording's pause outlives it on the controller; standalone captions have
            // no pause of their own, so their capture must not inherit it.
            controller.setPaused(false)
        }
        return LiveCaptionSinks(mic: controller.micSink, app: controller.appSink, transcript: transcript)
    }

    /// Starts the flush of a capture that ended without one: a call split, or a
    /// recorder that failed to start. It closes the feeds in this actor turn, so the
    /// new recording's audio cannot reach the last one's pipelines or transcript.
    private func flushOpenCapture(of controller: LiveTranscriptionController) {
        guard controller.isCaptureOpen else { return }
        let flush = controller.beginFlush()
        // As for a stop: a quit waits for the last lines and `end` of an open transcript.
        if controller.transcriptFile != nil { transcriptEnds.track { await flush.value } }
    }

    /// Returns `controller`'s sinks before its reset, which runs once the flush in
    /// flight ended, unless the recording is over by then. Until then the feeds accept
    /// nothing, so the recording's first captions are lost, but none of its audio.
    private func deferReset(of controller: LiveTranscriptionController) -> LiveCaptionSinks {
        // A call split from a captioned recording ends that one's pause here.
        endRecordingPause()
        let generation = recordingGeneration
        let transcript = OpenedTranscript()
        deferredRecording = generation
        logger.notice("Recording starts while live captions finish decoding; its captions follow")
        deferredResets.enqueue { [weak self] in
            // Waited for here, not in the reset: that opens the transcript file, and the
            // recording can end during the wait.
            await controller.pendingFlush?.value
            let isCurrent = { self?.deferredRecording == generation && self?.controller === controller }
            guard isCurrent() else { return }
            await controller.prepareForNextRecording()
            guard let self, isCurrent() else {
                controller.discardTranscriptFile()
                return
            }
            transcript.file = controller.transcriptFile
            self.deferredRecording = nil
            self.isRecordingActive = true
            self.applyPause()
        }
        return LiveCaptionSinks(mic: controller.micSink, app: controller.appSink, transcript: transcript)
    }

    /// Removes the live transcript a capture that failed to start just opened.
    func discardTranscriptFile() {
        controller?.discardTranscriptFile()
    }

    /// `recorderStarted` in production: whether the recorder's start went through.
    static func isRunning(_ recorder: DualSourceRecorder) -> Bool {
        recorder.isRecording
    }

    /// Whether a recording's live transcript is open, so its stop-time flush will end it.
    var hasOpenTranscriptFile: Bool {
        controller?.transcriptFile != nil
    }

    /// Writes `end` at once to every live transcript still open or still waiting for
    /// its events. Called right before the process exits, after a quit had its budget.
    func endTranscriptsNow() {
        transcriptEnds.endAllNow()
        controller?.endTranscriptFileNow()
    }

    /// Flush the live controller's pending tail utterance when recording stops.
    /// No-op when no controller is active (live transcription off / unsupported
    /// engine / never warmed). Called at STOP time — before any `prepareForNextRecording()` that
    /// clears caption state on the next recording — so the user sees the final
    /// caption of the last utterance. Idempotent: a second call after the
    /// pipelines already flushed finds nothing pending and emits nothing. Also
    /// applies any re-warm deferred by a mid-recording settings change (see
    /// `handleSettingsChange`), now that we are idle.
    func flush() async {
        await flush(endingRecording: recordingGeneration)
    }

    /// `flush()` for the recording `generation`, read when that recording stopped:
    /// the next one may have attached by the time this flush ends.
    func flush(endingRecording generation: Int) async {
        guard generation == recordingGeneration else {
            // The next recording's attach began this one's flush (`flushOpenCapture`). Another
            // here would close the feeds that by now belong to the next one.
            await controller?.pendingFlush?.value
            applyIdleWork()
            recordingCaptionsEnded?(generation)
            return
        }
        endRecordingPause()
        await finishCaptions()
        if generation == recordingGeneration { recordingHasCaptions = false }
        recordingCaptionsEnded?(generation)
    }

    /// `flush()` without telling standalone captions.
    func finishCaptions() async {
        await beginFinishingCaptions().value
    }

    /// Starts `finishCaptions()` in this actor turn: the flush is published before
    /// this returns, so the captions of a recording attaching next wait for it before
    /// reusing the feeds; the recording itself does not. What standalone captions' own stop runs.
    func beginFinishingCaptions() -> Task<Void, Never> {
        // After a deferred reset, so the flush finds the feeds it bound.
        let flush = deferredResets.isEmpty
            ? controller?.beginFlush()
            : deferredResets.enqueue { [weak self] in await self?.controller?.beginFlush().value }
        return Task { @MainActor [weak self] in
            await flush?.value
            self?.applyIdleWork()
        }
    }

    /// Once nothing binds the controller (`deferIfControllerIsBound`), applies a re-warm deferred while something
    /// did, and drops a controller nothing may use any more (standalone captions off, recordings uncaptioned).
    func applyIdleWork() {
        guard !deferIfControllerIsBound() else { return }
        if needsRewarmWhenIdle {
            needsRewarmWhenIdle = false
            dropController()
            prewarmIfEligible()
        } else if controller != nil, !modelWanted {
            dropController()
        }
    }

    /// Eagerly load the VAD + engine models when the toggle is on (or already on
    /// at launch with a streaming engine) so the first utterance after the
    /// recorder starts doesn't pay the cold-load cost, then arm the settings
    /// observer.
    private func prewarmAndObserve() {
        prewarmIfEligible()
        observeSettings()
    }

    /// Stops or resumes the current recording's captions, for that recording only.
    func setRecordingCaptionsStopped(_ stopped: Bool) {
        recordingCaptionsStopped = stopped
        applyPause()
    }

    /// Pause the current controller's caption audio while an active recording
    /// has nothing displaying it (overlay hidden and no live transcript file)
    /// or the user stopped its captions.
    private func applyPause() {
        guard isRecordingActive, let controller else { return }
        let paused = recordingCaptionsStopped || LiveCaptionsGate.captionsPaused(
            overlayEnabled: overlayEnabled(), transcriptFileOpen: controller.transcriptFile != nil,
        )
        controller.setPaused(paused)
        guard paused != pauseApplied else { return }
        pauseApplied = paused
        let cause = recordingCaptionsStopped ? "stopped from the menu" : "overlay hidden, no transcript file"
        logger.notice("Live captions \(paused ? "paused: \(cause)" : "resumed", privacy: .public)")
    }

    /// Clears recording-scoped pause state when a recording ends, fails to
    /// start, or switches away without captions. The controller may stay paused
    /// while idle: the next `attachSinks` sets its pause before audio reaches it.
    private func endRecordingPause() {
        isRecordingActive = false
        pauseApplied = false
        recordingCaptionsStopped = false
        deferredRecording = nil
    }

    /// Re-apply the pause on each overlay toggle, kept apart from `observeSettings`,
    /// whose changes rebuild the controller.
    private func observeOverlay() {
        withObservationTracking {
            _ = overlayEnabled()
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.applyPause()
                self?.observeOverlay()
            }
        }
    }

    /// Arm a one-shot `withObservationTracking` watcher on the toggle + engine
    /// settings and route each change through `handleSettingsChange`.
    private func observeSettings() {
        withObservationTracking {
            // Touch the underlying settings via the gate closures so the change
            // tracker observes `liveTranscriptionEnabled` + `transcriptionEngine`
            // + the active engine's language.
            _ = liveEnabled()
            _ = engineSupportsLive()
            _ = engineLanguage()
        } onChange: { [weak self] in
            Task { @MainActor in self?.handleSettingsChange() }
        }
    }

    /// React to a toggle / engine / language change. While idle, drop the cached controller and rebuild
    /// against the new settings immediately. While the controller is bound (`deferIfControllerIsBound`), DEFER:
    /// keep the warm controller (so no CoreML recompile lands mid-recording and the overlay stays live on the
    /// current engine), re-arm the observer, and let the idle work rebuild it: after a recording's stop, or once
    /// the queued deferred resets drained. Either way the change takes effect on the next recording. An
    /// `attachSinks` in flight binds it because a manual start builds its recorder before the state says so;
    /// a queued reset binds it because the recording waiting for it would lose its captions.
    private func handleSettingsChange() {
        guard !deferIfControllerIsBound() else {
            needsRewarmWhenIdle = true
            observeSettings()
            settingsChangeDeferred?()
            return
        }
        dropController()
        prewarmAndObserve()
    }

    /// Whether the controller may not be dropped now: a recording, an `attachSinks` in flight or a queued
    /// deferred reset binds it, and a reset whose controller is gone leaves its recording without captions.
    /// A recording's stop runs the idle work again; for queued resets this schedules it for once they drained.
    private func deferIfControllerIsBound() -> Bool {
        if isRecording() || attachInFlight { return true }
        return deferredResets.scheduleOnceDrained { [weak self] in self?.applyIdleWork() }
    }

    /// Drop the controller and stop the rest of its warm-up, so a stale one does
    /// not hold the warm-up queue ahead of its successor's.
    private func dropController() {
        // A file of a dropped controller would otherwise stay open without `end`. A
        // stop-time flush already started ends it itself, after the tail finals it
        // still emits; ending it here would drop them.
        if controller?.pendingFlush == nil { controller?.endTranscriptFile() }
        controller?.cancelPrepare()
        endRecordingPause()
        controller = nil
        captionsUseEngine = false
        warmup = .idle
    }

    /// The `warmup` failure of a warm-up still loading at the queue's stall deadline,
    /// which counts from the load's start, not from the build like the Settings timer.
    static func stalledFailure(after deadline: Duration) -> String {
        let seconds = deadline.components.seconds
        let span = switch seconds {
        case 60: "1 minute"
        case let whole where whole > 60 && whole.isMultiple(of: 60): "\(whole / 60) minutes"
        default: "\(seconds) seconds"
        }
        return "Loading the caption models has not finished \(span) after it started."
    }

    private func prewarmIfEligible() {
        guard modelWanted else { return }
        _ = ensureController()
    }

    /// Lazily create + warm the controller against the active engine. Idempotent
    /// — `prepare()` dedupes concurrent `loadModel` calls.
    ///
    /// The language-driven streaming backends (German/English) are
    /// engine-independent, so the controller is built with a nil streaming engine
    /// when the active engine doesn't conform to `StreamingTranscribingEngine`.
    /// The re-transcribe path still requires a streaming engine: it returns nil
    /// otherwise, the static equivalent of the `supportsLiveTranscription` gate
    /// (callers already check `modelWanted`, so that nil only happens on a
    /// regression).
    private func ensureController() -> LiveTranscriptionController? {
        if let existing = controller { return existing }
        guard let engine = engineProvider?() else { return nil }
        let streamingEngine = engine as? any StreamingTranscribingEngine
        let language = engineLanguage()
        let strategy = LiveCaptionsGate.strategy(
            liveEnabled: liveEnabled() || standaloneRequested,
            engineLanguage: language,
            engineSupportsLive: engineSupportsLive(),
        )
        guard strategy != .none else { return nil }
        // Re-transcribe needs a streaming engine; the streaming backends don't.
        guard strategy != .reTranscribe || streamingEngine != nil else { return nil }
        let controller = makeController(streamingEngine, captions, language, verboseDiagnostics)
        controller.modelDownloads = modelDownloads
        controller.echoCancellationEnabled = echoCancellationEnabled
        controller.transcriptEnds = transcriptEnds
        self.controller = controller
        controller.transcriptFileFactory = { [transcriptFileEnabled, transcriptDirectory] in
            transcriptFileEnabled() ? LiveTranscriptFile.open(in: transcriptDirectory) : nil
        }
        let started = Date()
        warmup = .preparing(since: started)
        logger.notice("Live caption warm-up started (language: \(language ?? "auto", privacy: .public))")
        // Before prepare(), so a release cannot land while its engine load runs.
        captionsUseEngine = strategy == .reTranscribe
        // The fallback after a failed streaming load reaches the engine load later.
        controller.willLoadEngine = { [weak self, weak controller] in
            if let self, self.controller === controller { self.captionsUseEngine = true }
        }
        // Route `prepare()` through the shared warm-up queue (see `warmupQueue`).
        // Bind it locally; the fire-and-forget Task holds `self` only weakly.
        let queue = warmupQueue
        // Names the step a load that has not returned is in; the queue logs the stall itself.
        // The load keeps running, and its outcome still replaces the failure when it returns.
        let stalledFailure = Self.stalledFailure(after: queue.stallDeadline)
        let reportStall: @MainActor () -> Void = { [weak self, weak controller] in
            guard let controller else { return }
            logger.warning(
                "Live caption warm-up stalled in step: \(controller.prepareStep ?? "none, between steps", privacy: .public)",
            )
            // The queue no longer waits for this load, so a rebuilt controller does not
            // either: the retry hint under `.failed` is now true.
            guard let self, self.controller === controller else { return }
            self.warmup = .failed(stalledFailure)
        }
        Task { @MainActor [weak self] in
            // Before the queue, so its stall deadline does not count a first download.
            await controller.downloadStreamingModels()
            await queue.run("caption warm-up", onStall: reportStall) {
                await controller.prepare()
                // Counted from the build, so the download and the wait in the queue are included.
                let seconds = Date().timeIntervalSince(started)
                guard let self, self.controller === controller else {
                    logger.notice("Live caption warm-up dropped after \(seconds, format: .fixed(precision: 1), privacy: .public) s")
                    return
                }
                self.captionsUseEngine = controller.usesTranscriptionEngine
                // A CoreML load error can carry a model path under the home directory.
                self.warmup = controller.prepareFailure
                    .map { .failed(AppPaths.abbreviatingHome(in: $0)) } ?? .ready
                logger.notice(
                    "Live caption warm-up \(self.warmup.name, privacy: .public) after \(seconds, format: .fixed(precision: 1), privacy: .public) s",
                )
            }
        }
        return controller
    }
}
