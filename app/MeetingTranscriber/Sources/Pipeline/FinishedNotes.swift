import Core
import Foundation

/// The time in which this app recorded, from the recorder's own clock: right
/// after the capture started until it was told to stop. Not when the meeting
/// took place; somebody can start late or leave the recording running.
package struct CaptureWindow: Codable, Equatable, Sendable {
    package let startedAt: Date
    /// Never before `startedAt`: `RecordingResult` holds that rule.
    package let endedAt: Date

    package init(startedAt: Date, endedAt: Date) {
        self.startedAt = startedAt
        self.endedAt = endedAt
    }
}

/// What a finished job says about the meeting notes it saved, for a consumer
/// outside the app.
package struct FinishedNotes: Equatable, Sendable {
    package let jobID: UUID
    package let title: MeetingTitle
    package let capture: CaptureWindow?
    package let notesPath: URL
    /// Nil when the job does not keep a transcript file.
    package let transcriptPath: URL?
    /// Where a copy of the notes for somebody else may be read, the path
    /// without links. Nil for a file the app must not copy, since it may read
    /// more than whoever gets the copy: see `PipelineQueue.copySource`.
    package let notesSource: URL?
    /// The same for the transcript.
    package let transcriptSource: URL?

    package init(
        jobID: UUID, title: MeetingTitle, capture: CaptureWindow?, notesPath: URL, transcriptPath: URL?,
        notesSource: URL? = nil, transcriptSource: URL? = nil,
    ) {
        self.jobID = jobID
        self.title = title
        self.capture = capture
        self.notesPath = notesPath
        self.transcriptPath = transcriptPath
        self.notesSource = notesSource
        self.transcriptSource = transcriptSource
    }
}
