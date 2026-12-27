import Audio
import Detection
import Foundation
import Pipeline

/// The `/v1/record` control surface: microphone recording as an idempotent
/// resource a remote caller can drive, alongside the watch control in
/// `WatchingController` proper.
///
/// Its own file because that one sits at the line cap; the handful of members it
/// reaches into (`settings`, `watchLoop`, `manualStartTask`, `joinStarts`,
/// `joinManualStart`, `beginManualRecording`, `stopManualRecording`,
/// `startWatching`) are internal rather than private for exactly that.
///
/// The whole surface is about one recording shape, `RecordingSource.micOnly`.
/// Everything else the loop can be doing — an app-picker recording, an
/// auto-detected meeting — is somebody else's recording here: a start refuses
/// rather than clobbering it, and a stop leaves it alone rather than ending a
/// meeting the caller never asked about.
@MainActor
extension WatchingController {
    /// Whether a microphone-only recording is in progress.
    ///
    /// Derived from `activeRecordingSource`, the loop's own answer to "what is
    /// being captured", rather than from a flag this file would have to keep in
    /// step. It reads nil until the loop is actually recording, which is why
    /// every caller below settles the in-flight starts first.
    var isRecordingMicrophoneOnly: Bool {
        watchLoop?.activeRecordingSource == .micOnly
    }

    /// Whether something other than a microphone recording owns the loop.
    ///
    /// Both halves of that matter. It is what makes a start a 409 instead of a
    /// clobbered recording (#624), and it is what keeps a microphone recording
    /// that is *already running* out of the way of a request to start one — that
    /// is not a conflict, it is the requested end state.
    var isRecordingOtherThanMicrophone: Bool {
        guard let source = watchLoop?.activeRecordingSource else { return false }
        return source != .micOnly
    }

    /// Whether a manual start is registered but has not produced a recording
    /// yet. Deliberately not "some manual recording exists": an app recording
    /// that is already running is reported by `isRecordingOtherThanMicrophone`,
    /// and calling that pending would tell a key to wait for something that is
    /// never going to become its recording.
    var isManualStartPending: Bool {
        manualStartTask != nil
    }

    /// Apply a record action, resolving `.toggle` against settled state.
    ///
    /// The join leads, for the reason `applyWatchAction` gives: deciding against
    /// a mid-launch snapshot would read "nothing is recording" for a recording
    /// that is seconds from running, and start a second one.
    @discardableResult
    func applyRecordAction(_ action: RecordAction) async -> RecordControlOutcome {
        guard let timeLeft = await joinStarts() else { return .failed }
        switch action {
        case .start: return await applyRecordStart(within: timeLeft)

        case .stop: return await applyRecordStop()

        case .toggle:
            return isRecordingMicrophoneOnly ? await applyRecordStop() : await applyRecordStart(within: timeLeft)
        }
    }

    /// Idempotent start. Awaits the start it launched — mic gate, queue, loop
    /// construction, the permission gate inside `WatchLoop` — so the caller
    /// reports the settled result rather than a snapshot taken mid-launch, and
    /// so a refusal reaches it as a refusal instead of as a silent no-op.
    private func applyRecordStart(within timeLeft: Duration) async -> RecordControlOutcome {
        if isRecordingMicrophoneOnly { return .unchanged }
        if isRecordingOtherThanMicrophone { return .blocked }
        if settings.noMic { return .refused }
        // nil means an ownership guard refused between the check above and here.
        guard let start = beginManualRecording(.microphone) else { return .blocked }
        // Bound the start we just launched, not only the ones we found running.
        // Without this the endpoint has no deadline at all in the one case the
        // docs name for its 503: an unanswered microphone prompt.
        guard await joinManualStart(within: timeLeft) else { return .failed }
        switch await start.value {
        // Trust the result rather than re-reading the state: a stop that landed
        // between the task finishing and this line would turn a recording that
        // started, and was then deliberately ended, into "did not settle".
        case .started: return .changed
        case .blockedByActiveRecording: return .blocked
        case .permissionRefused: return .refused
        case .failed: return .failed
        }
    }

    /// Put meeting watching back after a manual start that captured nothing,
    /// whoever asked for it.
    ///
    /// The start stops an active auto loop before it knows whether it can
    /// record. Left at that, one refused recording switches meeting detection
    /// off until somebody notices, and the refusal does not mention it. The
    /// microphone's answer is known by now, so this start reports it no second
    /// time, and a browser meeting the user has just declined is not asked about
    /// again.
    ///
    /// Called once `manualStartTask` is cleared, since a watch start gives way
    /// to a manual one, and with no suspension in between, so nothing else can
    /// start first.
    func restoreWatching(after result: ManualRecordingStartResult) async {
        guard result != .started, watchingToRestore != nil, !isQuitting else {
            watchingToRestore = nil
            return
        }
        await startWatching()
    }

    /// What a new watch loop starts out knowing about browser prompts: the
    /// answers of the loop it replaces after a refused recording, once.
    func takeConsentPolicyToRestore() -> BrowserConsentPolicy {
        defer { watchingToRestore = nil }
        return watchingToRestore ?? BrowserConsentPolicy()
    }

    /// Idempotent stop, and only of a microphone recording.
    ///
    /// Anything else running reports `.unchanged` rather than `.blocked`: no
    /// microphone recording is in progress, so the requested end state already
    /// holds and there is nothing to refuse. Same asymmetry `stopWatching`
    /// documents, and the same reason — a stop that reached across and ended
    /// somebody else's meeting would be far worse than a 200 that did nothing.
    private func applyRecordStop() async -> RecordControlOutcome {
        guard isRecordingMicrophoneOnly else { return .unchanged }
        let loop = watchLoop
        let errorBeforeStop = loop?.lastError
        await stopManualRecording()
        if isRecordingMicrophoneOnly { return .failed }
        // A stop whose recorder threw is not a success, however idle the loop
        // looks afterwards: `WatchLoop.stopManualRecording` skips the enqueue on
        // a throw, so there is no job, no transcript and no protocol, and this
        // controller has already dropped the loop that knows why. Answering 200
        // there tells the caller their recording is safe when it is gone.
        if let errorAfterStop = loop?.lastError, errorAfterStop != errorBeforeStop {
            return .failed
        }
        return .changed
    }

    /// Whether a manual start may take over the loop it found, given what that
    /// loop is doing. False while it is recording: taking it over stops it, and
    /// a recording in progress is not something a later start may end.
    ///
    /// A pure function over the phase rather than an inline comparison, because
    /// the guard it backs only fires in a race that no test can schedule
    /// reliably — this is the layer that can be pinned.
    static func mayTakeOverLoop(in state: WatchLoop.State) -> Bool {
        state != .recording
    }
}
