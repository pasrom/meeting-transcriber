import Audio
import Automation
import Core
import Detection
import Foundation
import os.log
import Pipeline

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "WatchingController")

/// Meeting watching that a manual recording took the place of, and what the
/// loop that brings it back has to know from the one before.
struct WatchingToRestore {
    /// The loop that was watching. It has ended, but still follows the calls the
    /// user has answered about; nil when watching had not begun yet.
    var stoppedLoop: WatchLoop?
    /// The browser calls that count as declined since the user stopped a recording.
    var declinedCalls = WatchLoop.AnsweredCalls()
    /// The calls still running when the user stopped a recording.
    var callsLeftAlone: [CallLeftAlone] = []
}

/// What the menu offers about watching during a manual recording, when neither
/// Start Watching nor Stop Watching could do what it says.
struct WatchingAfterRecording {
    /// Whether watching starts once the recording has ended.
    let isOn: Bool
    /// Changes that.
    let onChoose: () -> Void
}

/// Putting watching back after a manual recording, which stops the watch loop
/// to take its place.
///
/// `watchingToRestore` is the whole memory of it: set when the start ends an
/// active watching (or a watch start still under way) or when the user asks for
/// watching meanwhile, cleared when the user asks for watching to stay off, and
/// taken by the loop that brings it back.
@MainActor
extension WatchingController {
    /// Whether watching comes back by itself after the manual recording that
    /// is running or starting now.
    var resumesWatching: Bool {
        isManualRecording && !isWatching && watchingToRestore != nil
    }

    /// The menu's watch item while a manual recording has the place of watching,
    /// nil otherwise. Between the click on a recording and its taking over the
    /// loop, watching still runs and can be stopped as usual.
    var afterRecording: WatchingAfterRecording? {
        guard isManualRecording, !isWatching else { return nil }
        return resumesWatching
            ? WatchingAfterRecording(isOn: true) { [weak self] in self?.keepWatchingOff() }
            : WatchingAfterRecording(isOn: false) { [weak self] in self?.startWatchingAfterRecording() }
    }

    /// The menu's way to switch watching off while a recording has its place.
    func keepWatchingOff() {
        guard !isManualRecording else {
            watchingToRestore = nil
            return
        }
        // The recording ended while the menu was open, so watching is back or on
        // its way. Until it can be stopped, the new loop has to know which calls
        // to leave alone. A call it records by now is not cut off.
        Task {
            guard await joinStart(), isWatching, !isRecording else { return }
            toggleWatching()
        }
    }

    /// The menu's way to switch watching on while a recording has its place,
    /// whether it was off before or was switched off meanwhile. It starts afresh
    /// then, as after Stop Watching: without the answers of an earlier loop. The
    /// calls that ran when the user stopped the recording are left alone all the
    /// same, since it can still be mixing, or have ended with the menu open.
    func startWatchingAfterRecording() {
        guard !isWatching, watchingToRestore == nil else { return }
        watchingToRestore = callsAtStop ?? WatchingToRestore()
        if !isManualRecording { toggleWatching() }
    }

    /// The start by itself shortly after launch. With a manual recording already
    /// there it waits for the end of that, or the setting would do nothing for
    /// as long as the app runs.
    func startWatchingAtLaunch() {
        if afterRecording?.isOn == false {
            logger.info("Automatic start: a manual recording is running, watching starts after it")
            startWatchingAfterRecording()
        } else if !isWatching {
            toggleWatching(userInitiated: false)
        }
    }

    /// Called with the result of every manual start, once `manualStartTask` is
    /// cleared, since a watch start gives way to a manual one, and with no
    /// suspension in between, so nothing else can start first.
    ///
    /// A start that captured nothing puts watching back at once: one refused
    /// recording must not switch meeting detection off until somebody notices.
    /// The microphone's answer is known by now, so this start reports it no
    /// second time.
    func restoreWatching(after result: ManualRecordingStartResult) async {
        if result == .started, isManualRecording {
            // It runs, so `manualRecordingEnded` puts watching back. The calls
            // of an earlier stop are none of this recording's; a stop that is
            // already under way has set its own.
            if watchLoop?.activeRecorder != nil { watchingToRestore?.callsLeftAlone = [] }
            return
        }
        guard watchingToRestore != nil, !isQuitting else { return }
        await startWatching()
    }

    /// Put watching back after a manual recording, whether the user stopped
    /// it, it ended by itself or it was lost. Called as the loop leaves
    /// `.recording`, once the recording is enqueued. The start waits for that
    /// stop to finish, like any other.
    func manualRecordingEnded() {
        // Ended before its start was through: `restoreWatching(after:)` is next.
        guard manualStartTask == nil, watchingToRestore != nil, !isQuitting else { return }
        toggleWatching(userInitiated: false)
    }

    /// The user is stopping the manual recording: the calls running now are
    /// not to be recorded as soon as watching is back. A browser meeting counts
    /// as declined instead, which passes after a while: a browser looks the same
    /// for all its pages, so one left open would hide the next meeting for good.
    /// Noted with watching off too: the user can still ask for it.
    func leaveRunningCallsAlone() {
        guard isManualRecording, watchLoop?.activeRecorder != nil else { return }
        let detector = makeDetector()
        let calls = detector.runningCalls()
        var stopped = WatchingToRestore()
        stopped.callsLeftAlone = calls.filter { !$0.meeting.pattern.requiresRecordingConsent }
        for call in calls where call.meeting.pattern.requiresRecordingConsent {
            stopped.declinedCalls.decline(call, foundBy: detector, at: Date())
        }
        callsAtStop = stopped
        guard let waiting = watchingToRestore else { return }
        watchingToRestore?.callsLeftAlone = stopped.callsLeftAlone
        watchingToRestore?.declinedCalls = waiting.declinedCalls.updated(with: stopped.declinedCalls)
    }

    /// What a new watch loop starts out knowing, handed over once. The answers
    /// are returned, since the loop takes them with its start.
    func handOverWatchingToRestore(to loop: WatchLoop) -> WatchLoop.AnsweredCalls {
        defer { watchingToRestore = nil }
        loop.callsLeftAlone = watchingToRestore?.callsLeftAlone ?? []
        let answered = watchingToRestore?.stoppedLoop?.answeredCalls ?? WatchLoop.AnsweredCalls()
        return answered.updated(with: watchingToRestore?.declinedCalls ?? WatchLoop.AnsweredCalls())
    }
}
