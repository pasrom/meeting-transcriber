@testable import AudioTapLib
import CoreAudio
import Darwin
import os
import XCTest

/// The app track across a pause in which the tap delivered nothing, longer than
/// what a time stamp alone is trusted for: a join sound, a long quiet lobby,
/// then speech. The buffers go through the capture's own write path into a real
/// file. The pause is only in the times they carry.
@available(macOS 14.2, *)
final class AppTrackLongPauseTests: XCTestCase {
    private let pause = TimelineAnchor.maxGapSeconds + 60
    /// Seconds since boot on the capture's clock: made up, so that the tests do
    /// not depend on how long this machine has been up.
    private let start: TimeInterval = 5000
    private let clock = OSAllocatedUnfairLock<TimeInterval>(initialState: 0)

    private func makeCapture(finishing fd: Int32? = nil) -> AppAudioCapture {
        let now: @Sendable () -> TimeInterval = { [clock] in clock.withLock { $0 } }
        return AppAudioCapture(pids: [], outputFileDescriptor: fd, attemptBody: { nil }, clockOverride: now)
    }

    private func openTrack() -> Int32 {
        let path = NSTemporaryDirectory() + "long_pause_\(UUID().uuidString).f32"
        let fd = open(path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0, "couldn't open temp file")
        addTeardownBlock {
            close(fd)
            unlink(path)
        }
        return fd
    }

    /// One second of a constant level, 16 kHz mono, so what goes in is written.
    private func deliver(
        _ level: Float, stamped: TimeInterval, arrived: TimeInterval, to capture: AppAudioCapture, _ fd: Int32,
    ) {
        clock.withLock { $0 = arrived }
        capture.resampleForwardAndWrite(
            fd: fd, interleaved: [Float](repeating: level, count: 16000),
            inputRate: 16000, inputChannels: 1, hostTicks: secondsToMachTicks(stamped),
        )
    }

    private func seconds(in fd: Int32) -> Double {
        Double(lseek(fd, 0, SEEK_END)) / Double(MemoryLayout<Float>.size) / 16000
    }

    /// The sample `second` into the track.
    private func sample(at second: Double, in fd: Int32) -> Float {
        var value = Float.nan
        pread(fd, &value, MemoryLayout<Float>.size, off_t(second * 16000) * off_t(MemoryLayout<Float>.size))
        return value
    }

    func testWhatFollowsALongPauseIsWhereItBelongsAndThePauseIsNotWritten() {
        let capture = makeCapture()
        let fd = openTrack()
        var bytesWritten = 0
        capture.trackWriter.writeBytes = { fd, data, count in
            bytesWritten += count
            return Darwin.write(fd, data, count)
        }
        let resumed = start + pause

        deliver(0.25, stamped: start, arrived: start, to: capture, fd)
        deliver(0.75, stamped: resumed, arrived: resumed, to: capture, fd)

        XCTAssertEqual(seconds(in: fd), pause + 1, accuracy: 0.05)
        XCTAssertEqual(sample(at: 0.5, in: fd), 0.25, accuracy: 0.01)
        XCTAssertEqual(sample(at: pause / 2, in: fd), 0)
        XCTAssertEqual(sample(at: pause + 0.5, in: fd), 0.75, accuracy: 0.01)
        XCTAssertLessThanOrEqual(bytesWritten, 2 * 16000 * MemoryLayout<Float>.size, "the pause is skipped, not written")
    }

    func testAStampThatJumpsWithoutTimePassingAddsNothing() {
        let capture = makeCapture()
        let fd = openTrack()

        deliver(0.25, stamped: start, arrived: start, to: capture, fd)
        deliver(0.75, stamped: start + pause, arrived: start + 1, to: capture, fd)

        XCTAssertEqual(seconds(in: fd), 2, accuracy: 0.05)
    }

    /// The disk is full when the sound comes back, and until the stop.
    func testAPauseThatEndsOnAFullDiskKeepsItsLength() {
        let fd = openTrack()
        let capture = makeCapture(finishing: fd)
        let resumed = start + pause

        deliver(0.25, stamped: start, arrived: start, to: capture, fd)
        capture.trackWriter.writeBytes = { _, _, _ in
            errno = ENOSPC
            return -1
        }
        deliver(0.75, stamped: resumed, arrived: resumed, to: capture, fd)
        capture.stop()

        XCTAssertEqual(seconds(in: fd), pause + 1, accuracy: 0.05)
    }

    func testOnlyALongPauseGetsALogLine() {
        XCTAssertNil(AppAudioCapture.longPauseLine(silentFrames: 9 * 16000))
        XCTAssertEqual(
            AppAudioCapture.longPauseLine(silentFrames: 660 * 16000),
            "App audio: nothing arrived for 660.0 s, kept as silence so that the track stays aligned",
        )
    }
}
