@testable import AudioTapLib
import Darwin
import XCTest

/// Where the app file begins on the host clock, as the capture's own write path
/// has it. No tap: the buffers are made up, and so are their times.
@available(macOS 14.2, *)
final class AppTrackStartTests: XCTestCase {
    private let capture = AppAudioCapture(pids: [], outputFileDescriptor: nil, attemptBody: { nil }, clockOverride: { 5000 })

    private func openTrack() -> Int32 {
        let path = NSTemporaryDirectory() + "track_start_\(UUID().uuidString).f32"
        let fd = open(path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0, "couldn't open temp file")
        addTeardownBlock {
            close(fd)
            unlink(path)
        }
        return fd
    }

    private func deliver(stamped: TimeInterval, to fd: Int32, samples: Int = 16000) {
        capture.resampleForwardAndWrite(
            fd: fd, interleaved: [Float](repeating: 0.5, count: samples), inputRate: 16000, inputChannels: 1,
            times: AppBufferTimes(stamped: secondsToMachTicks(stamped), arrived: secondsToMachTicks(stamped + 0.1)),
        )
    }

    /// What was lost before the first sample in the file is no part of it.
    func testTheFileBeginsWithTheFirstBufferThatReachedIt() throws {
        let fd = openTrack()
        XCTAssertNil(capture.trackWriter.fileStartSeconds)
        deliver(stamped: 5000, to: fd, samples: 0)
        XCTAssertNil(capture.trackWriter.fileStartSeconds)

        deliver(stamped: 5030, to: fd)
        deliver(stamped: 5031, to: fd)

        XCTAssertEqual(try XCTUnwrap(capture.trackWriter.fileStartSeconds), 5030, accuracy: 0.001)
    }

    /// Through what a stopped session reads off its app capture.
    func testTheResultSaysWhenTheAppFileBegins() throws {
        let fd = openTrack()
        capture.firstFrameTicks.withLock { $0 = secondsToMachTicks(5030.1) }
        deliver(stamped: 5030, to: fd)
        let date = Date(timeIntervalSince1970: 1_777_000_000)
        let time = RecordedTime(
            start: ClockReading(date: date, ticks: secondsToMachTicks(5000)),
            end: ClockReading(date: date.addingTimeInterval(60), ticks: secondsToMachTicks(5060)),
        )
        let config = AudioCaptureConfiguration(
            pids: [], appOutputURL: URL(fileURLWithPath: "/tmp/app.tmp"), micOutputURL: nil, sampleRate: 48000, channels: 2,
        )

        let result = AudioCaptureResult.read(config, app: capture, mic: nil, micRecorded: false, time: time)

        XCTAssertEqual(try XCTUnwrap(result.appStartDate).timeIntervalSince(date), 30, accuracy: 0.001)
    }

    /// What follows a gap that could not be skipped is early by the gap.
    func testATrackThatShiftedHasNoStart() {
        var ends: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&ends), 0)
        defer { ends.forEach { close($0) } }
        capture.trackWriter.writeBytes = { _, _, count in count }

        // Nothing can be skipped in a pipe.
        deliver(stamped: 5000, to: ends[1])
        XCTAssertNotNil(capture.trackWriter.fileStartSeconds)
        deliver(stamped: 5060, to: ends[1])

        XCTAssertNil(capture.trackWriter.fileStartSeconds)
    }
}
