import CoreAudio
import Foundation
import os

/// What the microphone records in the capture event log (issue #1108). The
/// decision points call these, one line each, so the restart, progress and
/// timeline paths keep their shape.
extension MicCaptureHandler {
    /// The recording's capture event log (issue #1108), shared with the app channel.
    var eventLog: CaptureEventLog {
        events.log
    }

    /// Record `detail` at the track's current position.
    func recordEvent(_ detail: CaptureEventDetail) {
        recordEvent(detail, atTrackSeconds: muteSchedule.withLock { $0.timeline.position })
    }

    func recordEvent(_ detail: CaptureEventDetail, atTrackSeconds trackSeconds: Double) {
        eventLog.record(.mic, detail, trackSeconds: trackSeconds)
    }

    /// The system default input changed: record it with the device it is on
    /// now, read here because the listener does not say, on the main queue
    /// where the listener is delivered, and only when the log's guards allow
    /// it (see `CaptureEventLog`).
    func recordDefaultInputChange() {
        eventLog.recordDeviceChange(
            .mic, readingUID: inputListenerRegistrar.readDefaultInputUID,
            trackSeconds: muteSchedule.withLock { $0.timeline.position },
        )
    }

    /// A device change is launching a restart attempt.
    func recordRestart(stalled: Bool, fromConfigurationChange: Bool, reason given: CaptureRestartReason? = nil) {
        let reason: CaptureRestartReason = if let given {
            given
        } else if stalled {
            .revival
        } else if fromConfigurationChange {
            .configurationChange
        } else {
            .defaultInputChange
        }
        recordEvent(.restart(reason))
    }

    /// After an engine's `hardwareFormat`: a configured device the engine is
    /// not on. Only while the attempt for `generation` is still the current
    /// one: an attempt that comes back after a give-up or a stop is not what
    /// the recording runs on. Unlike `ensureAttemptIsCurrent` it does not
    /// throw; the attempt's own next check does that.
    func recordPinOutcome(of session: any MicEngineSessionProviding, generation: Int) {
        guard arbiter.withLock({ $0.phase == .attemptInFlight(generation: generation) }) else { return }
        let outcome = session.pinOutcome
        if let failure = outcome.failure {
            recordPinFailure(failure)
        } else if case .set = outcome {
            events.pinReport.withLock { $0.pinTook() }
        }
    }

    /// Record that the configured microphone is not in use, once per outage
    /// and reason (`MicPinReport`).
    /// `didNotOpen`: it was there and opening it failed.
    func recordPinFailure(_ failure: CapturePinFailure, didNotOpen: Bool = false) {
        guard let news = events.pinReport.withLock({ $0.report(failure, didNotOpen: didNotOpen) }) else { return }
        recordEvent(.pinnedDeviceUnavailable(news))
    }

    /// Silence written to keep the track aligned, when it is long enough to
    /// be a real gap rather than clock skew (`shouldLogGapFill`), so a steady
    /// skew does not fill the log.
    /// At the file's rate, a constant, so this reads nothing another queue
    /// writes (the stop may call it without the bridge's lock).
    func recordPadding(frames: Int, atTrackSeconds trackSeconds: Double) {
        let rate = speechSampleRate
        guard frames > 0, Self.shouldLogGapFill(frames: frames, sampleRate: rate) else { return }
        recordEvent(.silencePadding(seconds: Double(frames) / rate), atTrackSeconds: trackSeconds)
    }
}

extension MicCaptureHandler {
    /// `lostFrames` captured frames did not reach the file, or silence did not
    /// (`lostFrames` 0: it stays owed, and nothing captured is gone).
    func noteWriteFailure(_ failure: FrameWriteFailure, lostFrames: Int) {
        events.outages.noteLost(
            seconds: Double(lostFrames) / speechSampleRate,
            errorCode: Int32(truncatingIfNeeded: failure.code), cause: failure.description,
            atTrackSeconds: muteSchedule.withLock { $0.timeline.position },
        ) { TrackWriteFailure(freeBytes: outputURL.flatMap(startSeams.freeBytes)) }
    }

    func noteWritten(frames: Int) {
        guard events.outages.isOpen else { return }
        events.outages.noteWritten(
            seconds: Double(frames) / speechSampleRate,
            atTrackSeconds: muteSchedule.withLock { $0.timeline.position },
        )
    }
}

extension MicDevicePinOutcome {
    /// Why the configured device is not the one recording, nil when none was
    /// configured or the pin took. An accepted set that could not be read
    /// back is not a failure: the acceptance is the only evidence, and it
    /// says the device took (see `deviceToReport`).
    var failure: CapturePinFailure? {
        switch self {
        case .notRequested:
            nil

        case .unresolvedUID:
            .absent

        case let .set(_, requested, status, actual):
            if status != noErr {
                .refused
            } else if let actual, actual != requested {
                .notAdopted
            } else {
                nil
            }
        }
    }
}

/// The microphone's side of the log: the log, which pin failure was last told,
/// so an outage that lasts across restarts is told once, and whether the file
/// can be written, which is touched only under the write lock.
final class MicCaptureEvents: Sendable {
    let log: CaptureEventLog
    let pinReport = OSAllocatedUnfairLock(initialState: MicPinReport())
    let outages: TrackOutageLog

    init(log: CaptureEventLog) {
        self.log = log
        outages = TrackOutageLog(channel: .mic, eventLog: log)
    }
}

/// What is known of the configured microphone while the recording may not be
/// on it: whether a pin failure is news, that is the first of an outage or
/// another reason than the one told last, and whether to go back to it. A pin
/// that took ends the outage.
struct MicPinReport {
    private var last: CapturePinFailure?
    /// It was there and could not be opened, so finding it there says nothing.
    private var didNotOpen = false
    /// A look found it missing or not usable.
    private var wasGone = false

    /// The recording runs without the configured microphone.
    var isOutage: Bool {
        last != nil
    }

    /// The failure to record, or nil when it was told already.
    mutating func report(_ failure: CapturePinFailure, didNotOpen: Bool = false) -> CapturePinFailure? {
        self.didNotOpen = didNotOpen
        if didNotOpen { wasGone = false }
        guard failure != last else { return nil }
        last = failure
        return failure
    }

    mutating func pinTook() {
        self = Self()
    }

    /// A look at the configured microphone found it `ready` to be opened, or
    /// not. Whether to restart on it. One that did not open is tried again
    /// only after it was gone, because each try cuts a gap; so is one whose
    /// capture stalled, which it may have done on this very device.
    mutating func shouldReturn(ready: Bool, stalled: Bool) -> Bool {
        guard ready else {
            wasGone = true
            return false
        }
        guard wasGone || (!stalled && isOutage && !didNotOpen) else { return false }
        guard stalled || isOutage else { return false }
        wasGone = false
        return true
    }
}
