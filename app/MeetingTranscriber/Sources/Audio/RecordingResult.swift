import AudioTapLib
import Foundation

/// Result of a recording session.
package struct RecordingResult {
    package let mixPath: URL
    package let appPath: URL?
    package let micPath: URL?
    package let micDelay: TimeInterval
    /// Wall-clock time recording started, captured directly in `start()`.
    /// Not derived from `systemUptime` (which doesn't advance during sleep, so
    /// a meeting spanning a sleep would skew the anchor): this is exact.
    package let recordingStartDate: Date
    /// Wall-clock time the capture was stopped, before the tracks are read back
    /// and mixed. Never before `recordingStartDate`: a clock stepped back during
    /// the recording (NTP correcting a fast one) would otherwise hand a consumer
    /// of the sidecar a negative duration.
    package let recordingStopDate: Date
    /// The time of day of second 0 on the timeline that the mix, the transcript
    /// and the diarization share, see `TimelineStart`. Not `recordingStartDate`:
    /// a track begins with its first buffer, which for an app that plays nothing
    /// can be minutes later. The microphone's can also come before it, by the
    /// time the rest of the capture took to start. Nil when that is not known.
    package let timelineStartDate: Date?
    /// The stretches of the mic track the user muted, in seconds of that track.
    package internal(set) var micMuteIntervals: [MicMuteInterval]

    package init(
        mixPath: URL,
        appPath: URL?,
        micPath: URL?,
        micDelay: TimeInterval,
        recordingStartDate: Date,
        recordingStopDate: Date,
        timelineStartDate: Date? = nil,
        micMuteIntervals: [MicMuteInterval] = [],
    ) {
        self.mixPath = mixPath
        self.appPath = appPath
        self.micPath = micPath
        self.micDelay = micDelay
        self.recordingStartDate = recordingStartDate
        self.recordingStopDate = max(recordingStopDate, recordingStartDate)
        self.timelineStartDate = timelineStartDate
        self.micMuteIntervals = micMuteIntervals
    }
}

/// The format `buildRecording` should expect the app track to arrive in, passed
/// explicitly so the processing logic stays free of instance state (and
/// unit-testable). `requested*` describe the file the capture session is
/// expected to produce (16 kHz mono since `AppAudioCapture` resamples in the
/// IOProc), so a logged mismatch flags the unexpected fallback/legacy path, not
/// routine device renegotiation. `targetRate` is the rate we resample/mix to.
struct CaptureFormat {
    let requestedChannels: Int
    let requestedRate: Int
    let targetRate: Int
}
