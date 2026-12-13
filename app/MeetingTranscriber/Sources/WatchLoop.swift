import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "WatchLoop")

/// Native Swift watch loop that replaces the Python watcher.
///
/// Orchestrates: meeting detection → recording → enqueue to PipelineQueue.
@MainActor
@Observable
class WatchLoop {
    enum State: String {
        case idle
        case watching
        case recording
        case error
    }

    private(set) var state: State = .idle
    private(set) var currentMeeting: DetectedMeeting?
    private(set) var lastError: String?
    private(set) var detail: String = ""

    // Manual recording
    private(set) var manualRecordingInfo: ManualRecordingInfo?
    /// Exposed for read-only access — AppState's per-channel level monitor polls
    /// `appLevelDBFS` / `micLevelDBFS` here at ~10 Hz to drive the asymmetric-silence
    /// indicator. Setter stays private so the recording lifecycle flows through
    /// this class only.
    private(set) var activeRecorder: (any RecordingProvider)? {
        didSet {
            isMicMuted = activeRecorder?.isMicMuted ?? false
            canMuteMic = activeRecorder?.canMuteMic ?? false
            onMicMuteAvailabilityChange?()
        }
    }

    /// Mirrors of the recorder's state, which is not observable, reset by the `didSet`.
    var isMicMuted = false
    private(set) var canMuteMic = false
    var onMicMuteAvailabilityChange: (() -> Void)?
    /// The call whose recording the loop itself ended while muted; see `WatchLoop+MicMute.swift`.
    var mutedCallToContinue: MutedCall?

    private var manualRecordingTask: Task<Void, Never>?

    var isManualRecording: Bool {
        manualRecordingInfo != nil
    }

    // Dependencies
    let detector: any MeetingDetecting
    let recorderFactory: @MainActor () async -> any RecordingProvider
    var pipelineQueue: PipelineQueue?
    var permissionChecker: () async -> HealthCheckResult = { await PermissionHealthCheck.runLive() }

    // Settings
    let pollInterval: TimeInterval
    let endGracePeriod: TimeInterval
    let maxDuration: TimeInterval
    /// "No Microphone" and the mic picker (nil = system default), read at recording
    /// start: a loop lives as long as watching does, so snapshots went stale (issue #706).
    let noMic: () -> Bool
    let micDeviceUID: () -> String?
    /// The running recording's source, nil once it ended; see `activeRecordingSource`.
    private(set) var recordingSource: RecordingSource?
    /// Dynamic accessor — read at recording-start time so toggling the setting
    /// at runtime takes effect on the next recording without an app restart.
    let verboseDiagnostics: () -> Bool
    /// Dynamic accessor — when true, skip the post-processing pipeline and
    /// instead write a `<basename>_meta.json` sidecar next to the recording.
    let recordOnly: () -> Bool
    /// Dynamic accessor — destination for record-only output (WAVs + sidecar
    /// JSON). Returns a `(scope, writeDir)` pair so we can call
    /// `startAccessingSecurityScopedResource()` on the *bookmark-resolved
    /// parent* (the URL the user actually picked) while writing into a
    /// `recordings/` subfolder. Calling start-access on a child URL silently
    /// fails inside the App Store sandbox — see `RecordOnlyDestination`.
    let recordOnlyDestination: () -> RecordOnlyDestination
    /// Puts a copy of a record-only file in the destination (see
    /// `RecordOnlyWrite`). A seam so a test can see which thread it runs on
    /// (see `writeRecordOnlyOffMain`).
    let recordOnlyFileTransfer: RecordOnlyWrite.Transfer
    /// Surface user-facing failures (e.g. sidecar write errors) that don't
    /// transition state to `.error`. Defaults to a silent no-op for tests.
    let notifier: any AppNotifying

    /// Wall-clock source. Defaults to `Date()`; tests inject a `TestClock`
    /// so timing-sensitive paths become deterministic instead of racing
    /// against `Task.sleep`'s actual jitter on loaded CI runners.
    let nowProvider: () -> Date
    /// Sleep primitive. Defaults to `Task.sleep`; tests inject the
    /// matching `TestClock.sleep` so virtual time advances synchronously.
    let sleepProvider: (TimeInterval) async throws -> Void
    /// Process-alive probe. Defaults to `kill(pid, 0) == 0`; tests inject
    /// a closure with a deterministic answer so the
    /// `monitorManualRecording` switch arms can be exercised without
    /// spawning a real subprocess.
    let pidAliveCheck: (pid_t) -> Bool

    /// Suppresses re-prompting after a browser-meeting decline (issue #503).
    /// Internal so the consent gate can live in `WatchLoop+Consent.swift`.
    var consentPolicy: BrowserConsentPolicy
    let denyListStore: any ConsentDenyListStoring

    /// The app whose consent prompt is currently parked, nil when no question
    /// is open. The answer is awaited in `consentTask` rather than inline, so
    /// this is what keeps a second prompt from going out on every poll while
    /// the first one waits. Internal (not `private(set)`) because
    /// `WatchLoop+Consent.swift` owns the transitions.
    var pendingConsentApp: String?

    /// A meeting the user approved, waiting for the loop to pick it up.
    /// Recordings start in the loop and nowhere else, so an answer arriving
    /// out of band parks here instead of starting one from the consent task.
    var approvedConsentMeeting: DetectedMeeting?

    /// The task awaiting the parked answer. Held so `stop()` can let go of it.
    var consentTask: Task<Void, Never>?

    /// Forget the open question. Not a decline: `WatchLoop+Consent` decides
    /// what an answer (or the lack of one) means.
    func clearConsentState() {
        pendingConsentApp = nil
        approvedConsentMeeting = nil
        consentTask = nil
    }

    private var watchTask: Task<Void, Never>?

    /// Where the watch task and a manual stop run, so a quit can wait for
    /// them (see `UnfinishedWork`). Shared with the other loops of one
    /// `WatchingController`.
    let unfinishedWork: UnfinishedWork

    /// The manual stop in flight, which a second stop joins.
    private var manualStop: Task<Void, Never>?

    /// Hook called when state changes (for UI updates, notifications, etc.)
    var onStateChange: ((State, State, PhaseChangeCause) -> Void)?

    init(
        detector: any MeetingDetecting = WatchLoop.defaultDetector(),
        recorderFactory: @MainActor @escaping () async -> any RecordingProvider = { DualSourceRecorder() },
        pipelineQueue: PipelineQueue? = nil,
        pollInterval: TimeInterval = 3.0,
        endGracePeriod: TimeInterval = 15.0,
        maxDuration: TimeInterval = 14400,
        noMic: @escaping () -> Bool = { false },
        micDeviceUID: @escaping () -> String? = { nil },
        verboseDiagnostics: @escaping () -> Bool = { false },
        recordOnly: @escaping () -> Bool = { false },
        recordOnlyDestination: @escaping () -> RecordOnlyDestination = {
            .unscoped(AppPaths.recordingsDir)
        },
        recordOnlyFileTransfer: @escaping RecordOnlyWrite.Transfer = RecordOnlyWrite.linkOrCopy,
        notifier: any AppNotifying = SilentNotifier(),
        nowProvider: @escaping () -> Date = Date.init,
        sleepProvider: @escaping (TimeInterval) async throws -> Void = { interval in
            try await Task.sleep(for: .seconds(interval))
        },
        pidAliveCheck: @escaping (pid_t) -> Bool = { kill($0, 0) == 0 },
        consentPolicy: BrowserConsentPolicy = BrowserConsentPolicy(),
        denyListStore: any ConsentDenyListStoring = InMemoryConsentDenyListStore(),
        unfinishedWork: UnfinishedWork = UnfinishedWork(),
    ) {
        self.unfinishedWork = unfinishedWork
        self.detector = detector
        self.recorderFactory = recorderFactory
        self.pipelineQueue = pipelineQueue
        self.pollInterval = pollInterval
        self.endGracePeriod = endGracePeriod
        self.maxDuration = maxDuration
        self.noMic = noMic
        self.micDeviceUID = micDeviceUID
        self.verboseDiagnostics = verboseDiagnostics
        self.recordOnly = recordOnly
        self.recordOnlyDestination = recordOnlyDestination
        self.recordOnlyFileTransfer = recordOnlyFileTransfer
        self.notifier = notifier
        self.nowProvider = nowProvider
        self.sleepProvider = sleepProvider
        self.pidAliveCheck = pidAliveCheck
        self.consentPolicy = consentPolicy
        self.denyListStore = denyListStore
    }

    nonisolated static var defaultOutputDir: URL {
        AppPaths.downloadsProtocolsDir
    }

    nonisolated static func defaultDetector() -> any MeetingDetecting {
        PowerAssertionDetector()
    }

    // MARK: - Start / Stop

    func start() {
        guard watchTask == nil else { return }

        mutedCallToContinue = nil
        returnToWatching()
        logger.info("Watch mode started (poll: \(self.pollInterval)s, grace: \(self.endGracePeriod)s)")

        watchTask = unfinishedWork.track { [weak self] in
            await self?.watchLoop()
        }
    }

    func stop() {
        watchTask?.cancel()
        watchTask = nil
        // Answer a parked prompt before the state goes idle: a question that
        // outlives the watching it was asked on behalf of would sit in
        // Notification Center offering to record with watching switched off.
        declineParkedConsent()
        cleanupManualRecording()
        update { next in
            next.phase = .idle
            next.currentMeeting = nil
            next.detail = ""
        }
        logger.info("Watch mode stopped")
    }

    /// Whether a quit has to wait for this loop: it is watching (and so may be
    /// recording, or about to), a manual recording is running, or a recording
    /// that stopped is still being mixed and enqueued, also after `stop()`
    /// (and also one of another loop that shares `unfinishedWork`).
    var hasWorkBeforeQuit: Bool {
        activeRecorder != nil || !unfinishedWork.isEmpty
    }

    /// Set by `finishForQuit`: a manual start still waiting for its recorder
    /// gives up instead of recording into the exit, and a stop that recorded
    /// nothing is not reported as a failure.
    var finishingForQuit = false

    /// Stop for a quit, returning once whatever was recording has been
    /// enqueued (or written record-only). `stop()` is not enough: it drops a
    /// manual recording unstopped, and the watch task finalizes an auto one
    /// after `stop()` has returned. Every stop does its file work off the main
    /// actor, so the quit's budget (a main-actor timer) can fire while the mix
    /// runs (see `TerminationFlush.recordingBudget` for what it does not
    /// bound). A mix the exit cuts off is re-mixed by the next launch's crash
    /// recovery, without the title, app and participants.
    func finishForQuit() async {
        finishingForQuit = true
        await stopManualRecording()
        stop()
        await unfinishedWork.waitForAll()
    }

    // MARK: - Manual Recording

    func startManualRecording(pid: pid_t, appName: String, title: String) async throws {
        try await startManualRecording(
            source: .forApp(pid: pid, noMic: noMic()),
            appName: appName,
            title: title,
        )
    }

    /// Record the microphone with no process tap, for a meeting that happens in
    /// the room rather than in an app (issue #633).
    ///
    /// Deliberately ignores `noMic`: that setting decides whether an *app*
    /// recording also takes the microphone, and honouring it here would turn
    /// this into a recording of nothing. Keeping the entry point out of reach
    /// while it is set is the menu's job, not this one's — a caller that got
    /// here asked for the microphone by name.
    func startMicrophoneRecording() async throws {
        try await startManualRecording(
            source: .micOnly,
            appName: ManualRecordingInfo.microphoneAppName,
            title: ManualRecordingInfo.microphoneTitle,
        )
    }

    private func startManualRecording(
        source: RecordingSource,
        appName: String,
        title: String,
    ) async throws {
        guard state != .recording else {
            logger.warning("Cannot start manual recording — already recording")
            return
        }
        // Read before the awaits, like the `noMic` behind `source`.
        let micDeviceUID = micDeviceUID()

        // Gate on what this path needs, not on overall health (see `blocksRecording`).
        let health = await permissionChecker()
        if let refusal = health.recordingRefusalReason(for: source) {
            throw RecorderError.permissionDenied(refusal)
        }

        // Stop auto-watch if active
        watchTask?.cancel()
        watchTask = nil
        // Same reason as in `stop()`: with the poll loop gone there is nothing
        // left to act on an answer, so the question must not stay open.
        declineParkedConsent()

        let recorder = await recorderFactory()
        // The quit may have begun while the recorder was being built.
        guard !finishingForQuit else { throw CancellationError() }
        try recorder.start(
            source: source, micDeviceUID: micDeviceUID,
            debugLogging: verboseDiagnostics(),
        )

        let pid = source.appPID
        recordingSource = source
        activeRecorder = recorder
        update { next in
            next.phase = .recording
            next.manualRecordingInfo = ManualRecordingInfo(pid: pid, appName: appName, title: title)
            next.detail = "Recording: \(title)"
        }

        manualRecordingTask = Task { [weak self] in
            guard let self else { return }
            await self.monitorManualRecording(pid: pid)
        }

        let target = pid.map { "PID \($0)" } ?? "no target process"
        logger.info("Manual recording started for \(appName) (\(target)): \(title, privacy: .private)")
    }

    /// Stop the manual recording and return once it is enqueued (or written
    /// record-only), or once a stop already in flight has done that. The
    /// recording stays `.recording` until then. The stop runs in a task of
    /// its own, so a caller that is cancelled or stops waiting does not cut
    /// it short, and a quit that comes meanwhile waits for it.
    func stopManualRecording() async {
        if let (recorder, info) = takeManualRecording() {
            manualStop = unfinishedWork.track { [weak self] in
                guard let self else { return }
                do {
                    try await stopAndEnqueue(recorder, title: info.title, appName: info.appName, trigger: .manual)
                    finishManualRecording(failure: nil)
                } catch {
                    finishManualRecording(failure: error)
                }
                manualStop = nil
            }
        }
        await manualStop?.value
    }

    /// Clears the bookkeeping before the recorder stops, so the level poll
    /// and a second stop find no recorder that is half stopped.
    private func takeManualRecording() -> (any RecordingProvider, ManualRecordingInfo)? {
        guard let recorder = activeRecorder, let info = manualRecordingInfo else { return nil }
        manualRecordingTask?.cancel()
        manualRecordingTask = nil
        activeRecorder = nil
        return (recorder, info)
    }

    /// `failure` is what the stop threw, nil when it produced a recording.
    private func finishManualRecording(failure: (any Error)?) {
        var failureMessage: String?
        if let failure {
            logger.error("Failed to stop manual recording: \(failure.localizedDescription, privacy: .public)")
            if !isNothingRecordedAtQuit(failure) { failureMessage = failure.localizedDescription }
        }

        update { next in
            next.phase = .idle
            next.manualRecordingInfo = nil
            next.detail = ""
            if let failureMessage { next.lastError = failureMessage }
        }
    }

    private func cleanupManualRecording() {
        manualRecordingTask?.cancel()
        manualRecordingTask = nil
        activeRecorder = nil
        update { next in next.manualRecordingInfo = nil }
    }

    // MARK: - Watch Loop

    private func watchLoop() async {
        while !Task.isCancelled {
            dropMutedCallIfItEnded()
            // A prompt answered since the last poll comes first: the answer
            // arrives out of band, but recordings only ever start here.
            // Re-checked because the answer may have landed while another
            // meeting was recording, which blocks this loop for its duration —
            // by now the approved call can be long over.
            if let approved = takeApprovedConsentMeeting(), detector.isMeetingActive(approved) {
                if await runMeeting(approved) { return }
            } else if let meeting = detector.checkOnce() {
                // Browser meetings (issue #503) ask before recording; native
                // meetings skip this (flag false). See WatchLoop+Consent.swift.
                // Asking does NOT block this loop — that is the whole point:
                // an unanswered prompt used to stop `checkOnce()` from running
                // for a full minute, so a Teams or Zoom call starting in that
                // window went unrecorded.
                if requestConsentIfNeeded(for: meeting) {
                    try? await sleepProvider(pollInterval)
                    continue
                }
                if await runMeeting(meeting) { return }
            }

            try? await sleepProvider(pollInterval)
        }
    }

    /// Record one meeting to completion and return to watching. True means the
    /// loop was cancelled mid-recording and must exit.
    private func runMeeting(_ meeting: DetectedMeeting) async -> Bool {
        var endReason = MeetingEndReason.ended
        do {
            endReason = try await handleMeeting(meeting)
        } catch {
            if error is CancellationError || isNothingRecordedAtQuit(error) { return true }
            let msg = "Recording error: \(error.localizedDescription)"
            logger.error("\(msg, privacy: .public)")
            update { next in
                next.phase = .error
                next.lastError = error.localizedDescription
                next.detail = "Recording error: \(error.localizedDescription)"
            }
            try? await sleepProvider(10)
        }

        // After a split the next call is already live. Neither the cooldown
        // nor a reset applies: the app's confirmation count still stands
        // from the detection that started this recording, so this poll
        // confirms the new call at once instead of `confirmationCount` polls
        // later, which would cut its first seconds.
        if endReason == .replacedByNewCall {
            if !Task.isCancelled, let next = detector.checkOnce() {
                // Leave `.recording` first, as every other recording start
                // does, so `onStateChange` fires for the next call. Both
                // transitions run in one main-actor stretch, so no UI
                // renders the gap. Marked as a split so the handler skips
                // what only a real stop does (see `PhaseChangeCause`).
                returnToWatching(cause: .callSplit)
                return await runMeeting(next)
            }
            detector.reset()
        } else {
            detector.reset(appName: meeting.pattern.appName)
        }

        if !Task.isCancelled { returnToWatching() }
        return false
    }

    private func returnToWatching(cause: PhaseChangeCause = .regular) {
        update(cause: cause) { next in
            next.phase = .watching
            next.currentMeeting = nil
            next.detail = "Polling for meetings..."
        }
    }

    // MARK: - Meeting Handling

    @discardableResult
    func handleMeeting(_ meeting: DetectedMeeting) async throws -> MeetingEndReason {
        let teamsMuteSync = meeting.pattern.appName == "Microsoft Teams"
        let title = teamsMuteSync ? TeamsMeetingContext.fallbackTitle : Self.cleanTitle(meeting.windowTitle)

        // --- Recording ---
        let source = RecordingSource.forApp(pid: meeting.windowPID, noMic: noMic())
        let micDeviceUID = micDeviceUID()
        recordingSource = source
        update { next in
            next.phase = .recording
            next.currentMeeting = meeting
            next.detail = "Recording: \(title)"
        }

        let recorder = await recorderFactory()
        // A quit or a stop that came while the recorder was being built: a
        // recording started now would end at once, empty, as an error.
        try Task.checkCancellation()
        if teamsMuteSync || continuesMutedCall(meeting) {
            recorder.muteMicFromStart()
        }
        try recorder.start(
            source: source,
            micDeviceUID: micDeviceUID,
            debugLogging: verboseDiagnostics(),
        )
        // Only now: a start that failed leaves the carry for the retry.
        mutedCallToContinue = nil
        activeRecorder = recorder
        defer { activeRecorder = nil }

        let captionCapture = teamsMuteSync && UserDefaults.standard.bool(forKey: "teamsCaptureLiveCaptions")
            ? TeamsCaptionCapture() : nil
        let captureCaptions = captionCapture != nil
        // Missing preference preserves the V6 fail-closed microphone policy.
        let recordTeamsMic = (UserDefaults.standard.object(forKey: "TeamsRecordUnmutedMic") as? Bool) ?? true
        let teamsContext = teamsMuteSync ? TeamsMeetingContext() : nil
        if teamsMuteSync {
            TeamsAutoCaptions.begin(pid: meeting.windowPID)
        }

        defer {
            if teamsMuteSync {
                TeamsAutoCaptions.end()
            }
        }

        let teamsMuteTask: Task<Void, Never>? = teamsMuteSync ? Task { [weak self] in
            while !Task.isCancelled {
                let pid = meeting.windowPID
                let snapshot = await Task.detached(priority: .utility) {
                    TeamsMuteReader.readSnapshot(pid: pid, captureCaptions: captureCaptions)
                }.value

                guard !Task.isCancelled,
                      let self,
                      let activeRecorder = self.activeRecorder else { return }

                let desiredMute = !recordTeamsMic || (snapshot.muted ?? true)

                if self.canMuteMic && self.isMicMuted != desiredMute {
                    activeRecorder.setMicMuted(desiredMute)
                    self.isMicMuted = activeRecorder.isMicMuted
                    logger.info("Teams mute sync: muted=\(desiredMute)")
                }
                captionCapture?.observe(snapshot.captions)
                if let verifiedTitle = teamsContext?.observe(snapshot) {
                    self.update { next in
                        next.detail = "Recording: \(Self.cleanTitle(verifiedTitle))"
                    }
                }

                do {
                    try await Task.sleep(for: .milliseconds(500))
                } catch {
                    return
                }
            }
        } : nil

        defer { teamsMuteTask?.cancel() }

        // V6: never walk arbitrary Teams navigation lists for participant names.
        // Use only current-session caption speakers as naming suggestions.

        // Wait for meeting to end. If the watch task is cancelled mid-recording
        // — the user clicked Stop Watching, or started a manual recording, both
        // of which call `stop()` → `watchTask.cancel()` — treat it like a
        // natural meeting end: fall through and finalize the recording rather
        // than letting `CancellationError` discard it. The original bug lost
        // the entire recording here (no WAV finalization, no PipelineJob, no
        // naming dialog) because the cancellation propagated past `stop()` and
        // `enqueueRecording()`. The stop and enqueue below run in a task of
        // their own, which the cancellation of this one does not reach, and
        // this task waits for it, so they still run to completion.
        var endReason = MeetingEndReason.ended
        do {
            endReason = try await waitForMeetingEnd(meeting)
        } catch is CancellationError {
            logger.info("Watch cancelled mid-recording — finalizing in-flight recording")
        }

        teamsMuteTask?.cancel()
        if teamsMuteSync {
            TeamsAutoCaptions.end()
            recorder.setMicMuted(true)
            isMicMuted = recorder.isMicMuted
        }

        // Read before the stop, which clears the mute, and handed on before
        // it too: a stop that finds no audio throws, but the call goes on.
        mutedCallToContinue = recorder.isMicMuted ? mutedCallIfItGoesOn(meeting, endReason: endReason) : nil

        // The level poll skips a tick without a recorder, and a stopped one has
        // no channels left to report on while its tracks are mixed.
        activeRecorder = nil
        // On a split the next call starts only once this one is enqueued, so
        // the queue keeps the order the calls happened in.
        let appName = meeting.pattern.appName
        let finalTitle = teamsContext?.verifiedTitle.map { Self.cleanTitle($0) } ?? title
        let participants = teamsContext?.participantSuggestions ?? []
        let diagnostics = teamsContext?.finish()
        let teamsCaptions = captionCapture?.finish(diagnostics: diagnostics)
        try await Task {
            try await stopAndEnqueue(
                recorder, title: finalTitle, appName: appName, trigger: .auto, participants: participants, teamsCaptions: teamsCaptions,
            )
        }.value
        return endReason
    }

    // MARK: - Helpers

    /// Single funnel through which every observable-field mutation flows.
    /// Build the next snapshot, hand it to `apply` to commit only the
    /// fields that actually changed, and let `apply` fire `onStateChange`
    /// on a phase transition. Co-located mutations stay coherent
    /// (a phase-change-plus-detail-update is one funnel call, not two
    /// separate property writes that consumers could observe mid-flight).
    /// Internal so the extensions in `WatchLoop+*.swift` write through it too.
    func update(cause: PhaseChangeCause = .regular, _ transform: (inout WatchLoopState) -> Void) {
        var next = snapshot
        transform(&next)
        apply(next, cause: cause)
    }

    /// Commit a new snapshot field-wise. Each `if old != new { old = new }`
    /// guard avoids gratuitous `@Observable` invalidations for fields the
    /// transform left alone; emit `onStateChange` if the phase moved.
    private func apply(_ next: WatchLoopState, cause: PhaseChangeCause) {
        let oldPhase = state
        if state != next.phase { state = next.phase }
        if currentMeeting != next.currentMeeting { currentMeeting = next.currentMeeting }
        if lastError != next.lastError { lastError = next.lastError }
        if detail != next.detail { detail = next.detail }
        if manualRecordingInfo != next.manualRecordingInfo {
            manualRecordingInfo = next.manualRecordingInfo
        }
        if oldPhase == .recording, next.phase != .recording { recordingSource = nil }
        if oldPhase != next.phase {
            onStateChange?(oldPhase, next.phase, cause)
        }
    }
}
