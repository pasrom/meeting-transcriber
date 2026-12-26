import Core
import CoreGraphics
import Foundation

/// Represents a detected active meeting.
package struct DetectedMeeting: Equatable {
    package let pattern: AppMeetingPattern
    package let windowTitle: String
    package let ownerName: String
    package let windowPID: pid_t
    let detectedAt: Date
    /// `.meeting` only when a meeting-window pattern vouches for `windowTitle`
    /// and no other window title matches it too. `.placeholder` for the
    /// detector's "<App> Call" stand-in, and for a real window title nothing
    /// vouches for: the matcher's fallback (any window of the app that is not
    /// idle) or one of several titles that all match.
    package let titleOrigin: MeetingTitleOrigin

    init(
        pattern: AppMeetingPattern,
        windowTitle: String,
        ownerName: String,
        windowPID: pid_t,
        detectedAt: Date = Date(),
        titleOrigin: MeetingTitleOrigin = .placeholder,
    ) {
        self.pattern = pattern
        self.windowTitle = windowTitle
        self.ownerName = ownerName
        self.windowPID = windowPID
        self.detectedAt = detectedAt
        self.titleOrigin = titleOrigin
    }

    /// A meeting a detector found, with the window title its matcher picked,
    /// or nil when it found no usable one: the meeting is then named by the
    /// "<App> Call" placeholder for `placeholderAppName`, marked as made up.
    init(
        pattern: AppMeetingPattern,
        selection: MeetingTitle?,
        placeholderAppName: String,
        ownerName: String,
        windowPID: pid_t,
    ) {
        self.init(
            pattern: pattern,
            windowTitle: selection?.text ?? PowerAssertionDetector.placeholderTitle(appName: placeholderAppName),
            ownerName: ownerName,
            windowPID: windowPID,
            titleOrigin: selection?.origin ?? .placeholder,
        )
    }
}

/// What a detector knows about which call a meeting app is in.
package enum ActiveCalls: Equatable {
    /// The detector cannot tell one call of an app from the next.
    case unidentified
    /// IDs of the calls active right now; empty when the app is in none.
    case ids(Set<String>)
}

/// Protocol for meeting detection strategies.
package protocol MeetingDetecting {
    /// Single poll: check for active meetings. Returns a meeting after confirmation threshold.
    func checkOnce() -> DetectedMeeting?

    /// Check if a previously detected meeting is still active.
    func isMeetingActive(_ meeting: DetectedMeeting) -> Bool

    /// The calls currently keeping `meeting` active, so the watch loop can
    /// end a recording when the app moves on to another call (issue #765).
    func activeCalls(_ meeting: DetectedMeeting) -> ActiveCalls

    /// Reset confirmation counters and start cooldown for the given app.
    func reset(appName: String?)

    /// Leave the apps this is true for out of `checkOnce()`'s result, so its one
    /// meeting per poll goes to a call the loop can act on. Replaces the previous
    /// condition and resets nothing: their polls still count, and
    /// `isMeetingActive` still answers for them.
    func holdBack(where isHeldBack: @escaping (AppMeetingPattern) -> Bool)
}

package extension MeetingDetecting {
    func activeCalls(_: DetectedMeeting) -> ActiveCalls {
        .unidentified
    }

    // Spelled as the requirement is; without `@escaping` the analyzer does not
    // see that this implements it and calls it unused.
    // swiftlint:disable:next unneeded_escaping
    func holdBack(where _: @escaping (AppMeetingPattern) -> Bool) {}

    func reset() {
        reset(appName: nil)
    }
}
