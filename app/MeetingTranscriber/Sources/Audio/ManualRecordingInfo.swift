import Core
import Foundation

/// Info about a manually started recording session, as opposed to one a
/// detector started.
package struct ManualRecordingInfo: Equatable {
    /// The process being recorded, or nil for a microphone-only recording,
    /// which targets no process at all. Also what the monitor watches: with no
    /// PID there is nothing that can exit, so only the duration cap ends it.
    package let pid: pid_t?
    package let appName: String
    /// `.placeholder` when the title is the app's or the microphone's name
    /// rather than one the user typed.
    package let meetingTitle: MeetingTitle

    package init(pid: pid_t?, appName: String, meetingTitle: MeetingTitle) {
        self.pid = pid
        self.appName = appName
        self.meetingTitle = meetingTitle
    }

    package var title: String {
        meetingTitle.text
    }
}

package extension ManualRecordingInfo {
    /// Identity for a microphone-only recording (issue #633). There is no app
    /// to name and no window title to read, and the recording's file stem
    /// already carries the timestamp, so one fixed pair stays unambiguous
    /// across sessions. Named constants rather than literals because the job,
    /// the record-only sidecar and the tests all have to agree on them.
    static let microphoneAppName = "Microphone"
    static let microphoneTitle = "Microphone Recording"
}
