@testable import Audio
import AudioTapLib
import Foundation

extension DualSourceRecorder {
    /// `buildRecording` for the tests of the file work, which do not look at
    /// the stop date: a recording of one minute.
    nonisolated static func buildRecording(
        from captureResult: AudioCaptureResult,
        recordingsDir: URL,
        timestamp: String,
        recordingStartDate: Date,
        format: CaptureFormat,
    ) throws -> RecordingResult {
        try buildRecording(
            from: captureResult, recordingsDir: recordingsDir, timestamp: timestamp,
            recordingStartDate: recordingStartDate, recordingStopDate: recordingStartDate.addingTimeInterval(60),
            format: format,
        )
    }
}
