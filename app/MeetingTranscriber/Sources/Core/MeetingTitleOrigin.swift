// Where a job's title came from, decided where the title is made.
import Foundation

/// Whether a title is known to name the meeting.
///
/// Only a `.meeting` title is handed to the meeting-notes prompt
/// (`PipelineJob.promptTitle`). A title that may not name the meeting tells
/// the model nothing reliable and only invites it to reuse the title as the
/// notes' heading. The decision is taken where each title is created, never by
/// matching the text afterwards: the app's own titles ("<App> Call",
/// "Microphone Recording", a file name) can look like any title a user would
/// type.
package enum MeetingTitleOrigin: String, Codable {
    /// Read from the meeting's window, vouched for by the app's meeting-window
    /// pattern, or typed by the user.
    case meeting
    /// Not known to name the meeting. Made up by the app: the "<App> Call"
    /// placeholder, the name of the app or microphone recorded, a recovered
    /// recording's name, or the name of an imported, uploaded or picked file.
    /// Or a real title nothing vouches for: a window title the matcher only
    /// fell back to or could not tell from another matching one, and a
    /// re-imported recording's title, whose sidecar does not say where it came
    /// from.
    case placeholder

    /// A value a later build added decodes as `.placeholder`, so a snapshot
    /// stays readable and the unknown title stays out of the prompt.
    package init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: raw) ?? .placeholder
    }
}

/// A job's title and whether it is known to name the meeting: decided
/// together where the title is made and passed on as one value until the job
/// is created.
package struct MeetingTitle: Equatable, Sendable {
    package let text: String
    package let origin: MeetingTitleOrigin

    package init(text: String, origin: MeetingTitleOrigin) {
        self.text = text
        self.origin = origin
    }
}
