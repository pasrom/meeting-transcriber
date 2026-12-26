import AppKit
import Audio
import AudioTapLib
import Core
import Foundation
import Observation
import os
import Pipeline

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "StandaloneCaptions")

/// Live captions without a recording: a capture that feeds the
/// caption pipeline only, writing no audio and queueing no job.
///
/// The source is one chosen app (`AppSettings.standaloneCaptionsAppBundleID`),
/// with or without the microphone; with no app chosen, captions refuse to start
/// even when the microphone toggle is on. A recording takes the capture over: the
/// coordinator calls `yieldToRecording()` before it attaches the recording's
/// sinks, and `recordingEnded()` once that recording's captions ended, and the
/// capture comes back if the toggle is still on. The toggle is not remembered
/// across launches.
///
/// Every change runs through `reconcile()`, one pass at a time, which brings the
/// capture in line with the toggle, the recording and whether anything reads the
/// captions (`hasReader`), so a quick off-on or a recording start during a start
/// cannot leave two captures or a stray one.
@MainActor
@Observable
final class StandaloneCaptionsController {
    /// Capturable configuration inputs that require restarting an active session when changed.
    struct CaptureInputs: Equatable {
        let bundleID: String
        let includeMic: Bool
        let micDeviceUID: String?
    }

    /// The user's toggle. Stays on while a recording holds the capture.
    private(set) var isEnabled = false
    /// Whether this controller's own capture is running.
    private(set) var isCapturing = false
    /// True from a stop until its caption flush finished, so the engine stays loaded.
    private(set) var isFlushing = false
    /// Set while `applyState` waits for a stopped capture's flush: no device is open,
    /// and every later pass rechecks `wantsCapture` before opening one.
    private var awaitingFlush = false
    /// Counts flushes, so only the latest one clears `isFlushing`.
    private var flushCount = 0
    /// Why the toggle went off on its own or refused; cleared at the next toggle,
    /// or when its cause (no app chosen, no captions) ends.
    var lastFailure: Failure?
    /// Set when the capture has heard only zeros (grant hint, #524) or when the
    /// microphone gave up / entered raw-array mode.
    private(set) var silenceHint: String?
    @ObservationIgnored var appSilenceHint: String?
    @ObservationIgnored var micHealthHint: String?

    nonisolated static let unavailableMessage = "This transcription engine and language have no live captions."
    nonisolated static let noAppChosenMessage = "No app chosen. Pick one in Settings \u{203A} Captions."
    nonisolated static let notReadyMessage = "The caption models are not loaded yet. Try again in a moment."
    nonisolated static let turnedOffMessage = "Live captions stopped: this transcription engine and language have none."
    nonisolated static let micDeniedMessage =
        "Microphone permission denied. Allow access in System Settings \u{203A} "
            + "Privacy & Security \u{203A} Microphone, or turn off Include microphone."
    nonisolated static let appGaveUpMessage =
        "Live captions stopped: app audio capture stopped responding after device changes."
    nonisolated static let micGaveUpMessage =
        "Microphone capture stopped after device changes; continuing with app audio."
    nonisolated static let micStartTimedOutMessage =
        "Microphone did not start in time; continuing with app audio."
    nonisolated static let micRawArrayMessage =
        "Built-in microphone is in raw multi-channel mode; your voice may sound quiet."
    nonisolated static let silenceMessage =
        "No sound heard yet. If audio is playing, allow this app under System Settings \u{203A} "
            + "Privacy & Security \u{203A} Screen & System Audio Recording."
    nonisolated static let quittingMessage = "The app is quitting."
    nonisolated static let downloadMessage =
        "Live captions need a one-time 0.6 GB download. Turn them on in Settings \u{203A} Captions."

    let settings: AppSettings
    let coordinator: LiveTranscriptionCoordinator
    private let isRecording: () -> Bool
    let captionsAvailable: () -> Bool
    private let needsModelDownload: () -> Bool
    private let makeCaptureSession: CaptureSessionFactory
    private let resolveAppPIDs: @MainActor (String) -> ChromiumHelperFilter.Selection
    private let ensureMicAccess: @MainActor () async -> Bool
    let notifier: any AppNotifying

    var session: (any AudioCapturing)?
    /// The `recordingGeneration` of the recording holding the capture, nil when none.
    private var yieldedTo: Int?
    private var work: Task<Void, Never>?
    /// Set when the running capture must stop and start again to pick up a change.
    private var needsRestart = false
    /// Inputs used by the currently running capture, nil when no capture is active.
    var activeCaptureInputs: CaptureInputs?
    /// Set by the quit's stop, so nothing turns them back on before the exit.
    var isQuitting = false
    private var terminationObserver: (any NSObjectProtocol)?
    /// Counts captures, so a silence check only judges the one it was started for.
    private var captureCount = 0
    /// Whether the current capture has carried a non-zero sample.
    private var heardSound: OSAllocatedUnfairLock<Bool>?
    /// How long only zeros may arrive before the grant hint shows (20 s by default):
    /// a guess, not measured, long enough for a quiet start, short enough to help.
    private let silenceHintDelay: Duration
    let healthCheckInterval: Duration
    var healthTask: Task<Void, Never>?
    var micRawArrayNoticed = false
    var micGaveUpNoticed = false
    private let beginFinishingCaptions: @MainActor () -> Task<Void, Never>
    /// How long a `/v1/captions` request waits for its change to apply.
    let applyTimeout: Duration

    /// `captionsAvailable` says whether the engine and language have a caption
    /// backend, `needsModelDownload` whether turning on would start the first-use
    /// model download, `resolveAppPIDs` the tap selection of the running app with
    /// that bundle ID, and `ensureMicAccess` checks/requests microphone permission.
    init(
        settings: AppSettings,
        coordinator: LiveTranscriptionCoordinator,
        isRecording: @escaping () -> Bool,
        captionsAvailable: @escaping () -> Bool,
        needsModelDownload: @escaping () -> Bool = { false },
        makeCaptureSession: @escaping CaptureSessionFactory = { LiveCaptureSession.make($0) },
        resolveAppPIDs: @escaping @MainActor (String) -> ChromiumHelperFilter.Selection = { bundleID in
            StandaloneCaptionsController.runningAppSelection(bundleID: bundleID)
        },
        ensureMicAccess: @escaping @MainActor () async -> Bool = Permissions.ensureMicrophoneAccess,
        notifier: any AppNotifying = SilentNotifier(),
        workspaceCenter: NotificationCenter = NSWorkspace.shared.notificationCenter,
        silenceHintDelay: Duration = .seconds(20),
        healthCheckInterval: Duration = .seconds(1),
        applyTimeout: Duration = WatchingController.defaultStartJoinTimeout,
        beginFinishingCaptions: (@MainActor () -> Task<Void, Never>)? = nil,
    ) {
        self.settings = settings
        self.coordinator = coordinator
        self.isRecording = isRecording
        self.captionsAvailable = captionsAvailable
        self.needsModelDownload = needsModelDownload
        self.makeCaptureSession = makeCaptureSession
        self.resolveAppPIDs = resolveAppPIDs
        self.ensureMicAccess = ensureMicAccess
        self.notifier = notifier
        self.beginFinishingCaptions = beginFinishingCaptions ?? coordinator.beginFinishingCaptions
        self.silenceHintDelay = silenceHintDelay
        self.healthCheckInterval = healthCheckInterval
        self.applyTimeout = applyTimeout
        coordinator.yieldStandaloneCapture = { [weak self] in await self?.yieldToRecording($0) ?? false }
        coordinator.recordingCaptionsEnded = { [weak self] in self?.recordingEnded($0) }
        coordinator.settingsChangeDeferred = { [weak self] in self?.restartIfCapturing() }
        observeAvailability()
        observeCaptureSettings()
        observeReaders()
        terminationObserver = workspaceCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main,
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundleID = app?.bundleIdentifier
            let name = app?.localizedName
            MainActor.assumeIsolated { self?.appTerminated(bundleID: bundleID, name: name) }
        }
    }

    /// Whether captions run on this controller's audio, or are still flushing it.
    var holdsCaptions: Bool {
        isCapturing || isFlushing
    }

    /// Whether the toggle is on with nothing to show or save the captions: no caption
    /// bar and no caption file. The capture waits for either, so no audio is tapped.
    /// Not before a running capture has stopped.
    var isPaused: Bool {
        isEnabled && yieldedTo == nil && !hasReader && !isCapturing
    }

    var hasReader: Bool {
        settings.liveCaptionsOverlayEnabled || settings.liveTranscriptFileEnabled
    }

    /// Whether the toggle is on while a recording supplies the audio.
    var isWaitingForRecording: Bool {
        isEnabled && yieldedTo != nil
    }

    /// Whether the recording it waits for is captioned; one that started with
    /// captions off is not, so captions only start after it.
    var recordingIsCaptioned: Bool {
        coordinator.recordingHasCaptions
    }

    var includesMic: Bool {
        settings.standaloneCaptionsIncludeMic && !settings.noMic
    }

    private var currentCaptureInputs: CaptureInputs? {
        guard let bundleID = settings.standaloneCaptionsAppBundleIDOrNil else { return nil }
        let includeMic = includesMic
        return CaptureInputs(
            bundleID: bundleID,
            includeMic: includeMic,
            micDeviceUID: includeMic ? settings.micDeviceUIDOrNil : nil,
        )
    }

    /// Why turning the toggle on is refused now, whatever the download consent.
    /// Settings checks it first, so a refused Always changes no other setting.
    var startRefusal: String? {
        if isQuitting { return Self.quittingMessage }
        if !captionsAvailable() { return Self.unavailableMessage }
        if settings.standaloneCaptionsAppBundleIDOrNil == nil { return Self.noAppChosenMessage }
        return nil
    }

    /// The menu and Settings toggle. Only Settings asks before the first-use model
    /// download, so the menu refuses until it has been agreed to there.
    func setEnabled(_ enabled: Bool, downloadConsented: Bool = false) {
        lastFailure = nil
        if enabled, let refusal = startRefusal {
            lastFailure = Failure(message: refusal, remedy: .change)
            return
        }
        if enabled, !downloadConsented, needsModelDownload() {
            lastFailure = Failure(message: Self.downloadMessage, remedy: .change)
            return
        }
        isEnabled = enabled
        coordinator.standaloneRequested = enabled
        // A toggle during a recording waits for it. A recording still starting holds
        // its lease from `yieldToRecording`, which only its end releases.
        if enabled, isRecording() { yieldedTo = coordinator.recordingGeneration }
        reconcile()
    }

    /// Stops the capture before a quit, so no audio device stays open.
    /// Returns the stop's work, so the caller can stop other work meanwhile.
    @discardableResult
    func stopForQuit() -> Task<Void, Never> {
        isQuitting = true
        isEnabled = false
        coordinator.standaloneRequested = false
        return reconcile()
    }

    /// Called by the coordinator before recording `generation` attaches its sinks.
    /// Also when off, so a stop still queued is done and a toggle on waits.
    /// Returns whether the caption flush of the stopped capture still runs, which
    /// the recording does not wait for.
    @discardableResult
    func yieldToRecording(_ generation: Int) async -> Bool {
        yieldedTo = generation
        let applied = reconcile()
        // The device is already stopped and the flush is the recording's to order.
        if !awaitingFlush { await applied.value }
        return isFlushing
    }

    /// Called by the coordinator once recording `generation`'s captions ended. An
    /// earlier recording's late end leaves the capture with the current one.
    func recordingEnded(_ generation: Int) {
        if yieldedTo == generation { yieldedTo = nil }
        reconcile()
    }

    /// Returns once every change asked for so far has been applied.
    func settled() async {
        while let current = work {
            await current.value
            if work == current { return }
        }
    }

    @discardableResult
    func reconcile() -> Task<Void, Never> {
        let previous = work
        let task = Task { [weak self] in
            await previous?.value
            await self?.applyState()
        }
        work = task
        return task
    }

    private var wantsCapture: Bool {
        isEnabled && yieldedTo == nil && !isRecording() && hasReader
    }

    /// Stops and starts the running capture, so a changed source, microphone or
    /// caption backend applies now instead of at the next toggle. The stop's flush
    /// is awaited, so a re-warm deferred while capturing runs before the start.
    func restartIfCapturing() {
        // Also while one starts: what it read may change before its device opens.
        guard isEnabled || session != nil else { return }
        needsRestart = true
        reconcile()
    }

    private func applyState() async {
        if let session, needsRestart || !wantsCapture {
            let flush = stopCapture(session)
            // A restart waits for the flush, so a deferred re-warm runs before it starts.
            // A recording taking over does not wait for it: its captions start after it;
            // with a transcript open a quit waits for it instead.
            if wantsCapture || yieldedTo == nil && !coordinator.hasOpenTranscriptFile {
                awaitingFlush = true
                await flush.value
                awaitingFlush = false
            }
        }
        needsRestart = false
        if wantsCapture, session == nil {
            await startCapture()
        } else if !isEnabled, session == nil, yieldedTo == nil {
            // With no capture open (paused, or its source gone) no stop's flush releases
            // the model. Not while yielded: a recording still starting may use it. A flush
            // in flight keeps it too: the idle work counts that as recording (`isRecording`).
            coordinator.applyIdleWork()
        }
    }

    private func stopCapture(_ session: any AudioCapturing) -> Task<Void, Never> {
        healthTask?.cancel()
        healthTask = nil
        _ = session.stop()
        self.session = nil
        activeCaptureInputs = nil
        micRawArrayNoticed = false
        micGaveUpNoticed = false
        isCapturing = false
        appSilenceHint = nil
        micHealthHint = nil
        silenceHint = nil
        logger.notice("Standalone live captions stopped")
        return flushCaptions()
    }

    private func startCapture() async {
        guard settings.standaloneCaptionsAppBundleIDOrNil != nil else {
            fail(Self.noAppChosenMessage, remedy: .change)
            coordinator.applyIdleWork()
            return
        }
        // The grant, not the request: a microphone switched off during a wait needs no
        // access, and one switched on again must not open on a refused one.
        var micAllowed = false
        if includesMic { micAllowed = await ensureMicAccess() }
        // Before the denial: the toggle or a recording may have changed while the dialog was open.
        guard wantsCapture else {
            coordinator.applyIdleWork()
            return
        }
        guard micAllowed || !includesMic else {
            fail(Self.micDeniedMessage, remedy: .change)
            coordinator.applyIdleWork()
            return
        }
        awaitingFlush = true
        await coordinator.waitForCaptionBacklog()
        awaitingFlush = false
        guard wantsCapture else {
            coordinator.applyIdleWork()
            return
        }
        let sinks = await coordinator.prepareSinks(forRecording: false)
        if sinks != nil, includesMic, !micAllowed { micAllowed = await ensureMicAccess() }
        // Before either failure: the toggle or a recording may have changed during the waits.
        guard wantsCapture else {
            coordinator.discardTranscriptFile()
            coordinator.applyIdleWork()
            return
        }
        guard let sinks else {
            failStart(Self.notReadyMessage, remedy: .retry)
            return
        }
        guard micAllowed || !includesMic else {
            failStart(Self.micDeniedMessage, remedy: .change)
            return
        }
        // Read after the last wait: a change during one found no capture to restart. A
        // microphone that is on here was allowed above; one that was off there had no
        // wait since in which to come on.
        guard let inputs = currentCaptureInputs else {
            failStart(Self.noAppChosenMessage, remedy: .change)
            return
        }
        let selection = resolveAppPIDs(inputs.bundleID)
        guard !selection.kept.isEmpty else {
            failStart("\(Self.appName(bundleID: inputs.bundleID)) is not running.", remedy: .change)
            return
        }

        openSession(
            bundleID: inputs.bundleID, selection: selection, sinks: sinks,
            includeMic: inputs.includeMic, micDeviceUID: inputs.micDeviceUID,
        )
    }

    private func openSession(
        bundleID: String,
        selection: ChromiumHelperFilter.Selection,
        sinks: LiveCaptionSinks,
        includeMic: Bool,
        micDeviceUID: String?,
    ) {
        let configuration = AudioCaptureConfiguration(
            pids: selection.kept, appOutputURL: nil, micOutputURL: nil,
            sampleRate: DualSourceRecorder.defaultRecordRate,
            channels: DualSourceRecorder.defaultAppChannels,
            droppedHelpers: selection.dropped,
            callAudioBundleIDs: selection.callAudioBundleIDs,
            micDeviceUID: micDeviceUID,
            debugLogging: settings.verboseDiagnostics,
            appLiveSink: watchForSound(sinks.app),
            micLiveSink: includeMic ? sinks.mic : nil,
            liveOnlyChannels: includeMic ? [.app, .mic] : .app,
        )
        do {
            let session = try makeCaptureSession(configuration)
            try session.start()
            self.session = session
            activeCaptureInputs = CaptureInputs(bundleID: bundleID, includeMic: includeMic, micDeviceUID: micDeviceUID)
            isCapturing = true
            checkForSilence(capture: captureCount)
            startHealthMonitor(for: session, includeMic: includeMic)
            logger.notice("Standalone live captions started (mic: \(includeMic, privacy: .public))")
        } catch {
            let failed = "Live captions could not start"
            failStart("\(failed): \(error.localizedDescription)", remedy: .retry, logged: "\(failed): \(error.logText)")
        }
    }

    /// A start that failed after preparing the captions: no capture will flush
    /// them, so the transcript goes and the model may unload.
    private func failStart(_ message: String, remedy: Failure.Remedy, logged: String? = nil) {
        coordinator.discardTranscriptFile()
        fail(message, remedy: remedy, logged: logged)
        coordinator.applyIdleWork()
    }

    func updateSilenceHint() {
        silenceHint = appSilenceHint ?? micHealthHint
    }

    /// Wraps the app sink to note the first non-zero sample of this capture. A tap
    /// macOS did not allow delivers only zeros, with no error (CLAUDE.md, #524).
    private func watchForSound(_ sink: @escaping LiveAudioSink) -> LiveAudioSink {
        captureCount += 1
        let capture = captureCount
        let heard = OSAllocatedUnfairLock(initialState: false)
        heardSound = heard
        return { [weak self] buffer in
            sink(buffer)
            guard !heard.withLock({ $0 }), buffer.samples.contains(where: { $0 != 0 }) else { return }
            heard.withLock { $0 = true }
            Task { @MainActor [weak self] in
                guard let self, self.captureCount == capture else { return }
                self.appSilenceHint = nil
                self.updateSilenceHint()
            }
        }
    }

    /// Shows `silenceMessage` when this capture still has heard nothing after a while.
    private func checkForSilence(capture: Int) {
        guard let heard = heardSound else { return }
        let delay = silenceHintDelay
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, self.captureCount == capture, self.isCapturing, !heard.withLock({ $0 }) else { return }
            self.appSilenceHint = Self.silenceMessage
            self.updateSilenceHint()
            logger.warning("Standalone live captions heard only silence so far")
        }
    }

    /// Commits the caption tail. With a live transcript open, held in
    /// `transcriptEnds` so a quit waits for its last lines and `end`.
    private func flushCaptions() -> Task<Void, Never> {
        isFlushing = true
        flushCount += 1
        let count = flushCount
        let tracked = coordinator.hasOpenTranscriptFile
        let finishing = beginFinishingCaptions()
        let flush = Task { @MainActor [weak self, coordinator] in
            await finishing.value
            // An earlier stop's flush ending late leaves a later one's flag set.
            if self?.flushCount == count { self?.isFlushing = false }
            // Now that this capture no longer counts as one: a deferred re-warm, or
            // dropping the model if nothing else captions.
            coordinator.applyIdleWork()
        }
        if tracked { coordinator.transcriptEnds.track { await flush.value } }
        return flush
    }

    /// Drops `failure` when it is one of `messages`, whose cause has ended.
    func clearFailure(ifAny messages: [String]) {
        if let failure, messages.contains(failure) { lastFailure = nil }
    }

    /// `logged` stands in for a message that quotes an error's own text.
    func fail(_ message: String, remedy: Failure.Remedy, logged: String? = nil) {
        logger.error("Standalone live captions: \(logged ?? message, privacy: .public)")
        lastFailure = Failure(message: message, remedy: remedy)
        isEnabled = false
        coordinator.standaloneRequested = false
    }

    /// The chosen app quit: its tap would hear silence, and a relaunch gets new
    /// PIDs, so the captions turn off with a reason, as when it was not running.
    private func appTerminated(bundleID: String?, name: String?) {
        guard isEnabled, let bundleID, bundleID == settings.standaloneCaptionsAppBundleID else { return }
        fail("\(name ?? Self.appName(bundleID: bundleID)) quit.", remedy: .change)
        reconcile()
    }

    /// Restarts the capture when what it captures changes, or turns captions off
    /// when the chosen app is cleared.
    private func observeCaptureSettings() {
        withObservationTracking {
            _ = settings.standaloneCaptionsAppBundleID
            _ = settings.standaloneCaptionsIncludeMic
            _ = settings.noMic
            _ = settings.micDeviceUIDOrNil
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.captureSettingsChanged()
                self?.observeCaptureSettings()
            }
        }
    }

    private func captureSettingsChanged() {
        if settings.standaloneCaptionsAppBundleIDOrNil == nil {
            guard isEnabled else { return }
            fail(Self.noAppChosenMessage, remedy: .change)
            reconcile()
            return
        }
        clearFailure(ifAny: [Self.noAppChosenMessage])
        if let active = activeCaptureInputs, active == currentCaptureInputs { return }
        restartIfCapturing()
    }
}
