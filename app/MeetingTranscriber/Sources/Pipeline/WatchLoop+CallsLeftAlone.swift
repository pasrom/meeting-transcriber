import Core
import Detection
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "WatchLoop")

/// The calls that were running when the user stopped a manual recording (see
/// `CallLeftAlone`). A next call of the same app is recorded as usual.
extension WatchLoop {
    /// Forget the calls that have ended. Runs on every poll, also while another
    /// app's meeting is recorded, or a call could end and the next one begin
    /// unseen and be left alone in its place.
    func followCallsLeftAlone() {
        guard !callsLeftAlone.isEmpty else { return }
        let now = nowProvider()
        callsLeftAlone = callsLeftAlone.compactMap { call in
            var call = call
            let calls = detector.activeCalls(call.meeting)
            let decision = WatchLoopEndPolicy.step(
                config: WatchLoopEndConfig(maxDuration: .infinity, endGracePeriod: endGracePeriod),
                now: now, startTime: now, graceStart: call.graceStart,
                meetingActive: detector.isMeetingActive(call.meeting),
                callIDsSeen: call.callIDsSeen, currentCalls: calls,
            )
            guard case let .continuePolling(graceStart) = decision else {
                logger.info("The call left alone in \(call.meeting.pattern.appName, privacy: .public) is over")
                return nil
            }
            call.graceStart = graceStart
            if case let .ids(ids) = calls { call.callIDsSeen.formUnion(ids) }
            return call
        }
    }

    /// Whether `meeting` is a call the user stopped recording. It goes back
    /// into the detector's cooldown, so another app's call gets its turn.
    func leavesAlone(_ meeting: DetectedMeeting) -> Bool {
        guard callsLeftAlone.contains(where: { $0.meeting.pattern == meeting.pattern }) else { return false }
        detector.reset(appName: meeting.pattern.appName)
        return true
    }
}
