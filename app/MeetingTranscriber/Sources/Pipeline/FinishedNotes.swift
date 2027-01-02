import Core
import Foundation

/// The time in which this app recorded, from the recorder's own clock: right
/// after the capture started until it was told to stop. Not when the meeting
/// took place; somebody can start late or leave the recording running.
package struct CaptureWindow: Codable, Equatable, Sendable {
    package let startedAt: Date
    /// Never before `startedAt`: `RecordingResult` holds that rule.
    package let endedAt: Date
    /// The time of day of second 0 in the transcript and the diarization
    /// (`RecordingResult.timelineStartDate`). Nil when that is not known, and
    /// for a job saved by a version that did not keep it. Can lie shortly before
    /// `startedAt`, which is taken when the capture had started.
    package let timelineStartedAt: Date?

    package init(startedAt: Date, endedAt: Date, timelineStartedAt: Date? = nil) {
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.timelineStartedAt = timelineStartedAt
    }
}

/// What a finished job says about the transcript it made, for a consumer
/// outside the app. At least one of `path` and `text` is there.
package struct FinishedTranscript: Equatable, Sendable {
    package let jobID: UUID
    package let title: MeetingTitle
    package let capture: CaptureWindow?
    /// Nil when the job does not keep the file, or it is gone.
    package let path: URL?
    /// As it was when its names were settled, whatever became of the file since.
    /// Nil for a file the app must not copy, see `PipelineQueue.copySource`.
    package let text: String?

    package init(jobID: UUID, title: MeetingTitle, capture: CaptureWindow?, path: URL?, text: String?) {
        self.jobID = jobID
        self.title = title
        self.capture = capture
        self.path = path
        self.text = text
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
