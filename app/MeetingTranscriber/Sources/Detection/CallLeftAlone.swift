import Foundation

/// A call the user stopped recording while it goes on. The watch loop does not
/// record it again until it has ended, by the rule that ends a recording:
/// inactive for the grace period, or replaced by a call with another ID.
package struct CallLeftAlone {
    package let meeting: DetectedMeeting
    package var callIDsSeen: Set<String>
    package var graceStart: Date?
}

package extension MeetingDetecting {
    /// The calls running right now, for a detector made for this question: it
    /// is polled without a pause until it has nothing new to report. Each find
    /// goes into the cooldown so that the next poll can report another app's.
    func runningCalls() -> [CallLeftAlone] {
        var calls: [CallLeftAlone] = []
        var emptyPolls = 0
        // More than any detector's confirmation count.
        while emptyPolls < 5 {
            guard let meeting = checkOnce() else {
                emptyPolls += 1
                continue
            }
            guard !calls.contains(where: { $0.meeting.pattern == meeting.pattern }) else { break }
            emptyPolls = 0
            var ids: Set<String> = []
            if case let .ids(current) = activeCalls(meeting) { ids = current }
            calls.append(CallLeftAlone(meeting: meeting, callIDsSeen: ids))
            reset(appName: meeting.pattern.appName)
        }
        return calls
    }
}
