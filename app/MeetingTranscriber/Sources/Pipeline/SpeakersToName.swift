import Core
import Foundation
import SpeechProcessing

/// What a recording whose voices need names says about them: who spoke when and
/// what was said. For a program that was there too and knows who spoke at a given
/// time of day.
///
/// The data as they are, taken on the main actor. A long meeting has thousands of
/// segments, so whoever sends them sorts and converts them elsewhere.
package struct SpeakersToName: Sendable {
    package let jobID: UUID
    /// The naming data the labels belong to, see `SpeakerNamingData.revision`.
    package let revision: UUID
    package let title: MeetingTitle
    /// The recorded app, as in `FinishedRecording`.
    package let appName: String
    package let capture: CaptureWindow
    /// The time of day at which the times of `turns` and `segments` begin.
    package let start: Date
    /// The voices, as the naming window keys them. Another voice can have the same
    /// label after a re-run.
    package let labels: [String]
    /// When the diarizer heard each voice, also those in no row of the window.
    package let turns: [PipelineQueue.SpeakerNamingData.Segment]
    /// The transcript, nil when the app has none to give. Its speakers can be names
    /// the app recognised, which go to nobody: what counts is `voice`.
    package let segments: [TimestampedSegment]? // swiftlint:disable:this discouraged_optional_collection

    /// Nil when there is no voice to name, or when the app does not know at which
    /// time of day the recording begins (`CaptureWindow.timelineStartedAt`): the
    /// times are all that the other side can go by.
    package init?(job: PipelineJob, data: PipelineQueue.SpeakerNamingData) {
        guard let capture = job.capture, let start = capture.timelineStartedAt, !data.mapping.isEmpty else { return nil }
        jobID = data.jobID
        revision = data.revision
        title = MeetingTitle(text: job.meetingTitle, origin: job.titleOrigin ?? .placeholder)
        appName = job.appName
        self.capture = capture
        self.start = start
        labels = data.mapping.keys.sorted()
        turns = data.segments
        segments = data.transcript?.segments
    }
}
