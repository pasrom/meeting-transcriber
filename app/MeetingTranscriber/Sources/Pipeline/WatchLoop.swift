import Audio
import Core
import Detection
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "WatchLoop")

/// Native Swift watch loop that replaces the Python watcher.
///
/// Orchestrates: meeting detection → recording → enqueue to PipelineQueue.
@MainActor
@Observable
package class WatchLoop {
    package enum State: String {
        case idle
        case watching
        case recording
        case error
    }

    package private(set) var state: State = .idle
    package private(set) var currentMeeting: DetectedMeeting?
    package private(set) var lastError: String?
    package private(set) var detail: String = ""

    // Manual recording
    package private(set) var manualRecordingInfo: ManualRecordingInfo?
    /// Exposed for read-only access — AppState's per-channel level monitor polls
    /// `appLevelDBFS` / `micLevelDBFS` here at ~10 Hz to drive the asymmetric-silence
    /// indicator. Setter stays private so the recording lifecycle flows through
    /// this class only.
    package private(set) var activeRecorder: (any RecordingProvider)? {
        didSet {
            isMicMuted = activeRecorder?.isMicMuted ?? false
            canMuteMic = activeRecorder?.canMuteMic ?? false
            onMicMuteAvailabilityChange?()
        }
    }

    /// Mirrors of the recorder's state, which is not observable, reset by the `didSet`.
    package internal(set) var isMicMuted = false
    package private(set) var canMuteMic = false
    package var onMicMuteAvailabilityChange: (() -> Void)?
    /// Called by `stopAndEnqueue` once the recorder's stop returned or threw;
    /// the level poll no longer sees that recorder by then.
    package var onRecorderStopped: ((any RecordingProvider) -> Void)?
    /// Called by `stopAndEnqueue` once a recording is safe: queued, or its
    /// record-only sidecar committed. The loop waits for nothing behind it.
    package var onRecordingFinished: ((FinishedRecording) -> Void)?
    /// The call whose recording the loop itself ended while muted; see `WatchLoop+MicMute.swift`.
    var mutedCallToContinue: MutedCall?

    private var manualRecordingTask: Task<Void, Never>?
    /// The limit of the manual recording that runs, nil without one.
    package internal(set) var manualRecordingLimit: ManualRecordingLimit?

    // Dependencies
    let detector: any MeetingDetecting
    let recorderFactory: @MainActor () async -> any RecordingProvider
    package var pipelineQueue: PipelineQueue?
    package var permissionChecker: () async -> HealthCheckResult = { await PermissionHealthCheck.runLive() }
    var readParticipants = { (pid: pid_t) in ParticipantReader.readParticipants(pid: pid) }

    // Settings
    let pollInterval: TimeInterval
    let endGracePeriod: TimeInterval
    let maxDuration: TimeInterval
    /// "No microphone" and the mic picker (nil = system default), read at recording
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
    let recordOnlyDestination: @MainActor () async -> RecordOnlyDestination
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
    /// Process-alive probe. Defaults to `isRunning`; tests inject
    /// a closure with a deterministic answer so the
    /// `monitorManualRecording` switch arms can be exercised without
    /// spawning a real subprocess.
    let pidAliveCheck: (pid_t) -> Bool

    /// Suppresses re-prompting after a browser-meeting decline (issue #503).
    /// The consent gate in `WatchLoop+Consent.swift` sets it; a loop's owner
    /// hands the answers on to its successor.
    package var consentPolicy: BrowserConsentPolicy
    package var callsLeftAlone: [CallLeftAlone] = [] // see WatchLoop+CallsLeftAlone.swift
    let denyListStore: any ConsentDenyListStoring

    /// The question whose consent prompt is currently parked, nil when none
    /// is open. The answer is awaited in `consentTask` rather than inline, so
    /// this is what keeps a second prompt from going out on every poll while
    /// the first one waits. Internal (not `private(set)`) because
    /// `WatchLoop+Consent.swift` owns the transitions.
    package internal(set) var pendingQuestion: ConsentQuestion?

    /// A browser meeting the user approved, waiting for the loop to pick it up.
    /// Recordings start in the loop and nowhere else, so an answer arriving
    /// out of band parks here instead of starting one from the consent task.
    /// A native call's yes stays with the call, in `consentCalls`.
    var approvedConsentMeeting: DetectedMeeting?

    /// The task awaiting the parked answer. Held so `stop()` can let go of it.
    var consentTask: Task<Void, Never>?

    /// Native calls asked about and not recording yet, by app identity; see
    /// `WatchLoop+CallConsent.swift`.
    var consentCalls: [String: ConsentCall] = [:]

    /// Follows them while the loop does not poll, see
    /// `followConsentCallsWhileBusy`.
    var consentFollower: Task<Void, Never>?

    /// Forget the open question. Not a decline: `WatchLoop+Consent` decides
    /// what an answer (or the lack of one) means.
    func clearConsentState() {
        pendingQuestion = nil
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
    package var onStateChange: ((State, State, PhaseChangeCause) -> Void)?

    package init(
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
        recordOnlyDestination: @escaping @MainActor () async -> RecordOnlyDestination = {
            .unscoped(AppPaths.recordingsDir)
        },
        recordOnlyFileTransfer: @escaping RecordOnlyWrite.Transfer = RecordOnlyWrite.linkOrCopy,
        notifier: any AppNotifying = SilentNotifier(),
        nowProvider: @escaping () -> Date = Date.init,
        sleepProvider: @escaping (TimeInterval) async throws -> Void = { interval in
            try await Task.sleep(for: .seconds(interval))
        },
        pidAliveCheck: @escaping (pid_t) -> Bool = WatchLoop.isRunning,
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

    package func start() {
        guard watchTask == nil else { return }

        mutedCallToContinue = nil
        // Nor does an answer carry over from an earlier session.
        approvedConsentMeeting = nil
        consentCalls = [:]
        returnToWatching()
        logger.info("Watch mode started (poll: \(self.pollInterval)s, grace: \(self.endGracePeriod)s)")

        watchTask = unfinishedWork.track { [weak self] in
            await self?.watchLoop()
        }
    }

    package func stop() {
        watchTask?.cancel()
        watchTask = nil
        // Answer a parked prompt before the state goes idle: a question that
        // outlives the watching it was asked on behalf of would sit in
        // Notification Center offering to record with watching switched off.
        stopAsking()
        cleanupManualRecording()
        update { next in
            next.phase = .idle
            next.currentMeeting = nil
            next.detail = ""
        }
        logger.info("Watch mode stopped")
    }

    /// Set by `finishForQuit`: a manual start still waiting for its recorder
    /// gives up instead of recording into the exit, and a stop that recorded
    /// nothing is not reported as a failure.
    package var finishingForQuit = false

    // MARK: - Manual Recording

    /// `title` is what the user typed; with nothing typed the recording is
    /// named after the app, a name the app chose rather than the meeting's.
    package func startManualRecording(pid: pid_t, appName: String, title: String) async throws {
        let typed = !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        try await startManualRecording(
            source: .forApp(pid: pid, noMic: noMic()),
            appName: appName,
            title: MeetingTitle(text: typed ? title : appName, origin: typed ? .meeting : .placeholder),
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
    package func startMicrophoneRecording() async throws {
        try await startManualRecording(
            source: .micOnly,
            appName: ManualRecordingInfo.microphoneAppName,
            title: MeetingTitle(text: ManualRecordingInfo.microphoneTitle, origin: .placeholder),
        )
    }

    private func startManualRecording(
        source: RecordingSource,
        appName: String,
        title: MeetingTitle,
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
        stopAsking()

        let recorder = await recorderFactory()
        // The quit may have begun while the recorder was being built.
        guard !finishingForQuit else { throw CancellationError() }
        recorder.noteContext(RecordingContext(title: title, appName: appName, trigger: .manual, recordOnly: recordOnly()))
        try recorder.start(
            source: source, micDeviceUID: micDeviceUID,
            debugLogging: verboseDiagnostics(),
        )

        let pid = source.appPID
        recordingSource = source
        activeRecorder = recorder
        update { next in
            next.phase = .recording
            next.manualRecordingInfo = ManualRecordingInfo(pid: pid, appName: appName, meetingTitle: title)
            next.detail = "Recording: \(title.text)"
        }

        manualRecordingTask = Task { [weak self] in
            guard let self else { return }
            await self.monitorManualRecording(pid: pid)
        }

        let target = pid.map { "PID \($0)" } ?? "no target process"
        logger.info("Manual recording started for \(appName) (\(target)): \(title.text, privacy: .private)")
    }

    /// Stop the manual recording and return once it is enqueued (or written
    /// record-only), or once a stop already in flight has done that. The
    /// recording stays `.recording` until then. The stop runs in a task of
    /// its own, so a caller that is cancelled or stops waiting does not cut
    /// it short, and a quit that comes meanwhile waits for it.
    package func stopManualRecording() async {
        if let (recorder, info) = takeManualRecording() {
            manualStop = unfinishedWork.track { [weak self] in
                guard let self else { return }
                do {
                    try await stopAndEnqueue(
                        recorder, title: info.meetingTitle, appName: info.appName, trigger: .manual,
                    )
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
            logger.error("Failed to stop manual recording: \(failure.logText, privacy: .public)")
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
            followCallsLeftAlone()
            followConsentCalls()
            // A prompt answered since the last poll comes first: the answer
            // arrives out of band, but recordings only ever start here.
            // Re-checked because the answer may have landed while another
            // meeting was recording, which blocks this loop for its duration —
            // by now the approved call can be long over.
            if let approved = takeApprovedConsentMeeting(), detector.isMeetingActive(approved) {
                if await runMeeting(approved, approved: true) { return }
            } else if let approved = approvedCall() {
                if await runMeeting(approved, approved: true) { return }
            } else if let meeting = detector.checkOnce() {
                // Browser meetings (issue #503) and native apps set to ask first
                // wait for a yes. See WatchLoop+Consent.swift.
                // Asking does NOT block this loop — that is the whole point:
                // an unanswered prompt used to stop `checkOnce()` from running
                // for a full minute, so a Teams or Zoom call starting in that
                // window went unrecorded.
                if leavesAlone(meeting) || requestConsentIfNeeded(for: meeting) {
                    try? await sleepProvider(pollInterval)
                    continue
                }
                if await runMeeting(meeting) { return }
            }

            try? await sleepProvider(pollInterval)
        }
    }

    /// Record one meeting to completion and return to watching. True means the
    /// loop was cancelled mid-recording and must exit. `approved` says that the
    /// user said yes to this meeting; without it one that asks is not recorded,
    /// whichever way it got here.
    private func runMeeting(_ meeting: DetectedMeeting, approved: Bool = false) async -> Bool {
        guard approved || recordsWithoutAsking(meeting) else {
            logger.error("Not recording \(meeting.pattern.appName, privacy: .public): it asks first and nobody has said yes")
            return false
        }
        let consentFollower = followConsentCallsWhileBusy()
        defer { consentFollower?.cancel() }
        var endReason = MeetingEndReason.ended
        do {
            endReason = try await handleMeeting(meeting)
        } catch {
            if error is CancellationError || isNothingRecordedAtQuit(error) { return true }
            logger.error("Recording error: \(error.logText, privacy: .public)")
            update { next in
                next.phase = .error
                next.lastError = error.localizedDescription
                next.detail = "Recording error: \(error.localizedDescription)"
            }
            try? await sleepProvider(10)
        }

        if endReason == .neverStarted {
            // Its counts stand: a call that took its place is asked about at once.
            if !Task.isCancelled { returnToWatching() }
            return false
        }

        // After a split the next call is already live. Neither the cooldown
        // nor a reset applies: the app's confirmation count still stands
        // from the detection that started this recording, so this poll
        // confirms the new call at once instead of `confirmationCount` polls
        // later, which would cut its first seconds.
        if endReason == .replacedByNewCall {
            let next = Task.isCancelled ? nil : detector.checkOnce()
            // Only the same app's next call goes on here. With its app turned
            // off meanwhile, the poll can report another app's.
            if let next, next.pattern == meeting.pattern, recordsWithoutAsking(next) {
                // Leave `.recording` first, as every other recording start
                // does, so `onStateChange` fires for the next call. Both
                // transitions run in one main-actor stretch, so no UI
                // renders the gap. Marked as a split so the handler skips
                // what only a real stop does (see `PhaseChangeCause`).
                returnToWatching(cause: .callSplit)
                consentFollower?.cancel()
                return await runMeeting(next)
            }
            // Any other call goes through the next poll, which asks where it has
            // to, and keeps its count until then.
            if next == nil { detector.reset() }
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
        let title = Self.cleanTitle(meeting.windowTitle)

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
        // Nor may it start on an answer about a call that is over by now.
        guard mayStillRecord(meeting) else { return .neverStarted }
        let appName = meeting.pattern.appName
        let meetingTitle = MeetingTitle(text: title, origin: meeting.titleOrigin)
        var context = RecordingContext(title: meetingTitle, appName: appName, trigger: .auto, recordOnly: recordOnly())
        recorder.noteContext(context)
        if continuesMutedCall(meeting) { recorder.muteMicFromStart() }
        try recorder.start(
            source: source,
            micDeviceUID: micDeviceUID,
            debugLogging: verboseDiagnostics(),
        )
        // Only now: a start that failed leaves the carry for the retry.
        mutedCallToContinue = nil
        activeRecorder = recorder
        defer { activeRecorder = nil }
        let approvedCallIDs = takeStartedCall(meeting)

        if appName == "Microsoft Teams",
           let names = readParticipants(meeting.windowPID),
           !names.isEmpty {
            logger.info("Detected \(names.count) participants")
            context.participants = names
            recorder.noteContext(context)
        }

        // Wait for meeting to end. If the watch task is cancelled mid-recording
        // — the user clicked Stop Watching, or started a manual recording, both
        // of which call `stop()` → `watchTask.cancel()` — treat it like a
        // natural meeting end: fall through and finalize the recording rather
        // than letting `CancellationError` discard it, with no finished WAV and
        // no job. The stop and enqueue below run in a task of
        // their own, which the cancellation of this one does not reach, and
        // this task waits for it, so they still run to completion.
        var endReason = MeetingEndReason.ended
        do {
            endReason = try await waitForMeetingEnd(meeting, callIDsSeen: approvedCallIDs)
        } catch is CancellationError {
            logger.info("Watch cancelled mid-recording — finalizing in-flight recording")
        }

        // Read before the stop, which clears the mute, and handed on before
        // it too: a stop that finds no audio throws, but the call goes on.
        mutedCallToContinue = recorder.isMicMuted ? mutedCallIfItGoesOn(meeting, endReason: endReason) : nil

        // The level poll skips a tick without a recorder, and a stopped one has
        // no channels left to report on while its tracks are mixed.
        activeRecorder = nil
        // On a split the next call starts only once this one is enqueued, so
        // the queue keeps the order the calls happened in.
        try await Task { [participants = context.participants] in
            try await stopAndEnqueue(
                recorder, title: meetingTitle, appName: appName, trigger: .auto, participants: participants,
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
