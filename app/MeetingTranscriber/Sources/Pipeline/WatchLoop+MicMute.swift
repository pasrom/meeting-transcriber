import Audio
import Detection
import Foundation

extension WatchLoop {
    package func toggleMicMute() {
        setMicMuted(!isMicMuted)
    }

    /// Skip repeated requests so `DualSourceRecorder` does not rewrite
    /// the mute log every time a client reasserts the same state.
    package func setMicMuted(_ muted: Bool) {
        guard let activeRecorder, canMuteMic, muted != isMicMuted else { return }

        activeRecorder.setMicMuted(muted)
        isMicMuted = activeRecorder.isMicMuted
    }

    // When a mute carries into the next recording, and why only then: see
    // "Mic mute during a recording" in docs/architecture/recording.md.

    /// A call whose recording ended muted, with the calls the detector saw
    /// in it at that moment.
    struct MutedCall {
        let meeting: DetectedMeeting
        let calls: ActiveCalls
    }

    /// The call a muted recording hands its mute to, nil when the meeting
    /// ended it. Not for a browser meeting: its next recording waits for a
    /// fresh answer, and a browser identity covers every tab. A native app set
    /// to ask first carries it like any other, also while its next call waits
    /// for an answer, unless another recording starts in between.
    func mutedCallIfItGoesOn(_ meeting: DetectedMeeting, endReason: MeetingEndReason) -> MutedCall? {
        guard endReason != .ended, !meeting.pattern.requiresRecordingConsent else { return nil }

        return MutedCall(meeting: meeting, calls: detector.activeCalls(meeting))
    }

    /// Whether `meeting` continues the call that ended muted. Only the loop's
    /// very next recording can: the caller clears the carry once it started.
    func continuesMutedCall(_ meeting: DetectedMeeting) -> Bool {
        mutedCallToContinue?.meeting.pattern.isSameApp(as: meeting.pattern) == true
    }

    /// Forget the muted call once it is gone between two recordings: none of
    /// its call IDs is live any more or, where the detector cannot tell calls
    /// apart or saw no call ID when the recording ended, the app has no meeting
    /// at all. A split needs no such check: no poll comes in between.
    func dropMutedCallIfItEnded() {
        guard let muted = mutedCallToContinue else { return }

        let goesOn = if case let .ids(then) = muted.calls, !then.isEmpty,
                        case let .ids(now) = detector.activeCalls(muted.meeting) {
            !then.isDisjoint(with: now)
        } else {
            detector.isMeetingActive(muted.meeting)
        }
        if !goesOn { mutedCallToContinue = nil }
    }
}
