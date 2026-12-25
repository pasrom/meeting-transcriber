import Core
import Foundation

/// A recording the app itself ended and that is safe, for a consumer outside
/// the app.
package struct FinishedRecording: Equatable, Sendable {
    /// The way it really took, not what the settings say.
    package enum Outcome: Equatable, Sendable {
        /// In the queue. Its files are in the staging folder, which the job is
        /// about to empty, so they are not named here.
        case queued(jobID: UUID)
        case recordOnly(RecordOnlyOutput)
    }

    package let title: MeetingTitle
    /// The app or the microphone that was recorded, as the app displays it.
    package let appName: String
    package let capture: CaptureWindow
    package let outcome: Outcome

    package init(title: MeetingTitle, appName: String, capture: CaptureWindow, outcome: Outcome) {
        self.title = title
        self.appName = appName
        self.capture = capture
        self.outcome = outcome
    }
}
