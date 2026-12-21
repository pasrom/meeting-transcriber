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
    /// The stretches of the mic track the user muted, in seconds of that track.
    package internal(set) var micMuteIntervals: [MicMuteInterval] = []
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
