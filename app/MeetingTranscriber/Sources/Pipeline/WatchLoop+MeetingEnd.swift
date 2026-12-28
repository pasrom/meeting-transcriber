import Core
import Detection
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "WatchLoop")

/// How `WatchLoop.waitForMeetingEnd` finished.
enum MeetingEndReason: Equatable {
    /// The meeting ended, or watching was stopped.
    case ended
    /// The recording hit the max duration while the meeting may go on.
    case maxDurationReached
    /// The app moved on to a different call, which is already live.
    case replacedByNewCall
    /// Nothing was recorded: the call was over, or no longer covered by a yes,
    /// once the recorder was ready.
    case neverStarted
}

/// Why `WatchLoop.onStateChange` fired.
package enum PhaseChangeCause: Equatable {
    case regular
    /// Leaving `.recording` for a call split: the next call's recording starts
    /// in the same main-actor stretch, so this is not a real stop.
    case callSplit
}

/// Meeting-end detection for auto-detected meetings, split out of `WatchLoop`
/// to keep its body under the length cap. The decisions themselves live in
/// `WatchLoopEndPolicy`; this is the poll loop around them.
extension WatchLoop {
    /// Whether `meeting` is live on this poll, and in which calls.
    /// By default the loop's own detector says so.
    func presence(
        of meeting: DetectedMeeting, judgedBy judge: (any MeetingDetecting)? = nil,
    ) -> (active: Bool, calls: ActiveCalls) {
        let detector = judge ?? detector
        let calls = detector.activeCalls(meeting)
        // A live call already proves the meeting active, which spares a second
        // assertion snapshot that could disagree with the first.
        if case let .ids(ids) = calls, !ids.isEmpty { return (true, calls) }
        return (detector.isMeetingActive(meeting), calls)
    }

    /// When a call of `meeting` is over, for whoever follows one.
    func endConfig(for meeting: DetectedMeeting, maxDuration: TimeInterval = .infinity) -> WatchLoopEndConfig {
        WatchLoopEndConfig(maxDuration: maxDuration, endGracePeriod: meeting.pattern.endGap(gracePeriod: endGracePeriod))
    }

    /// Whether a native app has a call to record or ask about. The wait for a
    /// browser past the grace period makes way for it: the loop records one
    /// meeting at a time, and that call would lose its beginning. A browser or
    /// an unknown process does not count: neither is a sure sign of a call.
    private func isNativeCallWaiting() -> Bool {
        guard let meeting = findMeeting(), !meeting.pattern.alwaysAsks else { return false }
        return !leavesAlone(meeting)
    }

    /// `callIDsSeen` are the calls known to be this meeting's before the first
    /// poll: a call that took its place while the recorder started is then told
    /// apart from it.
    @discardableResult
    func waitForMeetingEnd(_ meeting: DetectedMeeting, callIDsSeen: Set<String> = []) async throws -> MeetingEndReason {
        var graceStart: Date?
        var callIDsSeen = callIDsSeen
        let startTime = nowProvider()
        let config = endConfig(for: meeting, maxDuration: maxDuration)

        defer { isCallMissing = false }
        while !Task.isCancelled {
            followCallsLeftAlone()
            let (meetingActive, currentCalls) = presence(of: meeting)
            let now = nowProvider()
            let decision = WatchLoopEndPolicy.step(
                config: config,
                now: now,
                startTime: startTime,
                graceStart: graceStart,
                meetingActive: meetingActive,
                callIDsSeen: callIDsSeen,
                currentCalls: currentCalls,
            )
            switch decision {
            case .stopMaxDurationExceeded:
                logger.info("Max recording duration reached (\(Int(self.maxDuration))s)")
                return .maxDurationReached

            case .stopGraceExpired:
                logger.info("Meeting inactive for \(config.endGracePeriod)s — ending recording")
                return .ended

            case .stopNewCall:
                logger.info("\(meeting.pattern.appName, privacy: .public) moved on to a new call — ending this recording")
                return .replacedByNewCall

            case let .continuePolling(newGraceStart):
                if graceStart == nil, newGraceStart != nil {
                    logger.info("Meeting inactive — grace period started")
                } else if graceStart != nil, newGraceStart == nil {
                    logger.info("Meeting active again — grace period cleared")
                }
                graceStart = newGraceStart
                isCallMissing = newGraceStart.map { now.timeIntervalSince($0) >= endGracePeriod } ?? false
                if isCallMissing, isNativeCallWaiting() {
                    logger.info("\(meeting.pattern.appName, privacy: .public) is out of sight and another app has a call — ending recording")
                    return .ended
                }
                if case let .ids(ids) = currentCalls { callIDsSeen.formUnion(ids) }
            }
            try await sleepProvider(pollInterval)
        }
        return .ended
    }
}
