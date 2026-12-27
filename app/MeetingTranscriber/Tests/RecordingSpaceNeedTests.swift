@testable import Audio
import AudioTapLib
@testable import Core
@testable import MeetingTranscriber
import XCTest

/// The rates behind the disk space warning, measured on files the app writes.
final class RecordingSpaceNeedTests: XCTestCase {
    private static let seconds = 20
    private static let frames = 16000 * seconds

    private func bytes(_ url: URL?) throws -> Int64 {
        let path = try XCTUnwrap(url).path
        return try XCTUnwrap(FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64)
    }

    /// Bytes per second, within the few KB of a file's header.
    private func assertRate(_ total: Int64, _ expected: Int64, files: Int64 = 1, line: UInt = #line) {
        let extra = total - expected * Int64(Self.seconds)
        XCTAssertGreaterThanOrEqual(extra, 0, line: line)
        XCTAssertLessThanOrEqual(extra, files * 8192, line: line)
    }

    /// Both tracks as the capture leaves them, and what the stop makes of them.
    func testATwoTrackRecordingTakesWhatTheRatesSay() throws {
        let dir = try makeTempDirectory(prefix: "RecordingSpaceNeed")
        let samples = (0 ..< Self.frames).map { 0.1 * sin(Float($0) * 0.05) }
        let raw = dir.appendingPathComponent("20260101_120000" + RecordingFileSuffix.appRaw)
        try samples.withUnsafeBytes { Data($0) }.write(to: raw)
        let mic = dir.appendingPathComponent("20260101_120000" + RecordingFileSuffix.mic)
        try AudioMixer.saveWAV(samples: samples, sampleRate: 16000, url: mic)
        let rawBytes = try bytes(raw)
        let captured = try rawBytes + bytes(mic)

        let need = RecordingSpaceNeed(channels: .micAndApp, recordOnly: true)
        assertRate(captured, need.capture)

        let result = try DualSourceRecorder.buildRecording(
            from: AudioCaptureResult(
                appAudioFileURL: raw, micAudioFileURL: mic, actualSampleRate: 16000, actualChannels: 1, micDelay: 0,
            ),
            recordingsDir: dir, timestamp: "20260101_120000",
            recordingStartDate: .distantPast, recordingStopDate: .distantPast,
            format: CaptureFormat(requestedChannels: 1, requestedRate: 16000, targetRate: 16000),
        )
        let kept = try bytes(result.appPath) + bytes(result.micPath) + bytes(result.mixPath)
        assertRate(kept, need.inOutputFolder, files: 3)
        // The raw track was still there when the mix was written.
        assertRate(kept + rawBytes, need.onMac, files: 3)
    }

    func testAWorkingCopyTakesOneTrack() async throws {
        let dir = try makeTempDirectory(prefix: "RecordingSpaceNeed")
        let source = dir.appendingPathComponent("a.wav")
        let copy = dir.appendingPathComponent("b.wav")
        try AudioMixer.saveWAV(samples: [Float](repeating: 0.1, count: Self.frames), sampleRate: 16000, url: source)
        try await AudioMixer.resampleFile(from: source, to: copy)
        try assertRate(bytes(copy), RecordingSpaceNeed.track)
    }

    func testTheProcessingCountsUnlessTheRecordingIsOnlyKept() {
        XCTAssertEqual(RecordingSpaceNeed(channels: .micAndApp, recordOnly: false).onMac, 192_000)
        XCTAssertEqual(RecordingSpaceNeed(channels: .micAndApp, recordOnly: true).onMac, 160_000)
        XCTAssertEqual(RecordingSpaceNeed(channels: .appOnly, recordOnly: false).onMac, 128_000)
        XCTAssertEqual(RecordingSpaceNeed(channels: .micOnly, recordOnly: false).onMac, 128_000)
        XCTAssertEqual(RecordingSpaceNeed(channels: .micOnly, recordOnly: true).onMac, 64000)
        XCTAssertEqual(RecordingSpaceNeed(channels: .micAndApp, recordOnly: false).inOutputFolder, 192_000)
        XCTAssertEqual(RecordingSpaceNeed(channels: .micOnly, recordOnly: false).inOutputFolder, 96000)
    }

    /// The files made at the stop are owed for every second recorded so far, so
    /// the same free space lasts less long the longer a recording has run.
    func testWhatIsRecordedAlreadyStillNeedsRoom() {
        let need = RecordingSpaceNeed(channels: .micAndApp, recordOnly: false)
        XCTAssertEqual(need.secondsLeft(onMac: 192_000 * 100, elapsed: 0), 100)
        // 96 KB of the 192 KB a second are written during the recording.
        XCTAssertEqual(need.secondsLeft(onMac: 192_000 * 100, elapsed: 100), 50)
        XCTAssertEqual(need.secondsLeft(onMac: 192_000 * 100, elapsed: 1000), 0)
        XCTAssertEqual(need.secondsLeft(inOutputFolder: 192_000 * 100, elapsed: 40), 60)
        XCTAssertEqual(need.secondsLeft(inOutputFolder: 0, elapsed: 40), 0)
    }
}
