@testable import AudioTapLib
import Darwin
import XCTest

/// What a failed write does to the app track (a full disk, say). The buffers go
/// through the capture's own write path into a real file; only `write()` is
/// replaced, by one that fails on request and passes everything else on.
@available(macOS 14.2, *)
final class AppTrackWriteFailureTests: XCTestCase {
    /// `write()` as a disk that can fill up.
    private final class Disk {
        /// How many bytes still fit, nil for no limit.
        var room: Int?
        var errorCode = ENOSPC

        func write(_ fd: Int32, _ data: UnsafeRawPointer, _ count: Int) -> Int {
            guard let left = room else { return Darwin.write(fd, data, count) }
            guard left > 0 else {
                errno = errorCode
                return -1
            }
            let taken = Darwin.write(fd, data, min(left, count))
            room = left - max(taken, 0)
            return taken
        }
    }

    private let disk = Disk()
    private let start = mach_absolute_time()

    /// `fd` is what the stop finishes; the buffers name their file themselves.
    private func makeCapture(finishing fd: Int32? = nil) -> AppAudioCapture {
        let capture = AppAudioCapture(pids: [], outputFileDescriptor: fd)
        capture.trackWriter.writeBytes = disk.write
        return capture
    }

    private func openTrack() -> Int32 {
        let path = NSTemporaryDirectory() + "write_failure_\(UUID().uuidString).f32"
        let fd = open(path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0, "couldn't open temp file")
        addTeardownBlock {
            close(fd)
            unlink(path)
        }
        return fd
    }

    /// One second of a constant level, presented `second` seconds into the
    /// recording. 16 kHz mono in, so what goes in is what is written.
    private func deliver(_ level: Float, atSecond second: Int, to capture: AppAudioCapture, _ fd: Int32) {
        capture.resampleForwardAndWrite(
            fd: fd, interleaved: [Float](repeating: level, count: 16000),
            inputRate: 16000, inputChannels: 1, times: AppBufferTimes(stamped: start + secondsToMachTicks(Double(second)), arrived: mach_absolute_time()),
        )
    }

    private func samples(in fd: Int32) -> [Float] {
        let size = Int(lseek(fd, 0, SEEK_END))
        XCTAssertEqual(size % MemoryLayout<Float>.size, 0, "whole samples only")
        var floats = [Float](repeating: .nan, count: size / MemoryLayout<Float>.size)
        XCTAssertEqual(pread(fd, &floats, size, 0), size)
        return floats
    }

    /// The middle of second `second`, clear of the resampler's edges.
    private func middle(of second: Int, in track: [Float]) -> ArraySlice<Float> {
        let range = (second * 16000 + 4000) ..< (second * 16000 + 12000)
        guard track.count >= range.upperBound else {
            XCTFail("the track ends before second \(second) does: \(track.count) samples")
            return []
        }
        return track[range]
    }

    func testAudioLostToAFullDiskBecomesSilenceOfTheSameLength() {
        let (capture, fd) = (makeCapture(), openTrack())

        deliver(0.25, atSecond: 0, to: capture, fd)
        disk.room = 0
        deliver(0.5, atSecond: 1, to: capture, fd)
        deliver(0.5, atSecond: 2, to: capture, fd)
        disk.room = nil
        deliver(0.75, atSecond: 3, to: capture, fd)

        let track = samples(in: fd)
        XCTAssertEqual(track.count, 4 * 16000, accuracy: 300)
        XCTAssertTrue(middle(of: 0, in: track).allSatisfy { abs($0 - 0.25) < 0.01 })
        XCTAssertTrue(middle(of: 1, in: track).allSatisfy { $0 == 0 })
        XCTAssertTrue(middle(of: 2, in: track).allSatisfy { $0 == 0 })
        XCTAssertTrue(middle(of: 3, in: track).allSatisfy { abs($0 - 0.75) < 0.01 }, "back where it belongs")
    }

    /// The disk fills up in the middle of a sample.
    func testAWriteCutInsideASampleDoesNotShiftWhatFollows() {
        let (capture, fd) = (makeCapture(), openTrack())

        disk.room = 32002
        deliver(0.5, atSecond: 0, to: capture, fd)
        disk.room = nil
        deliver(0.75, atSecond: 1, to: capture, fd)

        let track = samples(in: fd)
        XCTAssertTrue(track[4000 ..< 8000].allSatisfy { abs($0 - 0.5) < 0.01 }, "written before the disk was full")
        XCTAssertTrue(track[8001 ..< 15000].allSatisfy { $0 == 0 })
        XCTAssertTrue(middle(of: 1, in: track).allSatisfy { abs($0 - 0.75) < 0.01 }, "not noise")
    }

    /// The track has no header; only its length says how long it is.
    func testATrackThatFailsUntilTheStopHasItsFullLength() {
        let fd = openTrack()
        let capture = makeCapture(finishing: fd)

        deliver(0.25, atSecond: 0, to: capture, fd)
        disk.room = 0
        deliver(0.5, atSecond: 1, to: capture, fd)
        deliver(0.5, atSecond: 2, to: capture, fd)
        capture.stop()

        let track = samples(in: fd)
        XCTAssertEqual(track.count, 3 * 16000, accuracy: 300)
        XCTAssertTrue(middle(of: 0, in: track).allSatisfy { abs($0 - 0.25) < 0.01 })
        XCTAssertTrue(middle(of: 2, in: track).allSatisfy { $0 == 0 })
    }

    /// A restart gap while the disk is full.
    func testAGapDuringAnOutageKeepsItsLength() {
        let (capture, fd) = (makeCapture(), openTrack())

        deliver(0.25, atSecond: 0, to: capture, fd)
        disk.room = 0
        deliver(0.5, atSecond: 3, to: capture, fd)
        disk.room = nil
        deliver(0.75, atSecond: 4, to: capture, fd)

        let track = samples(in: fd)
        XCTAssertEqual(track.count, 5 * 16000, accuracy: 300)
        XCTAssertTrue(middle(of: 4, in: track).allSatisfy { abs($0 - 0.75) < 0.01 })
    }

    // MARK: - The event log

    private func deliver(seconds: Range<Int>, to capture: AppAudioCapture, _ fd: Int32) {
        for second in seconds {
            deliver(0.5, atSecond: second, to: capture, fd)
        }
    }

    /// One event for the outage however many buffers it costs, and one when it
    /// is over, with the length that was lost.
    func testAnOutageIsRecordedOnceAndSoIsItsEnd() {
        let (capture, fd) = (makeCapture(), openTrack())
        let settled = Int(TrackOutageLog.settledSeconds)

        deliver(seconds: 0 ..< 2, to: capture, fd)
        disk.room = 0
        deliver(seconds: 2 ..< 6, to: capture, fd)
        XCTAssertEqual(capture.eventLog.snapshot().events.map(\.detail), [.writeFailed(errorCode: ENOSPC)])

        disk.room = nil
        deliver(seconds: 6 ..< 6 + settled + 2, to: capture, fd)

        let events = capture.eventLog.snapshot().events
        XCTAssertEqual(events.map(\.channel), [.app, .app])
        XCTAssertEqual(events.map(\.detail.kind), ["writeFailed", "writeResumed"])
        guard case let .writeResumed(lost)? = events.last?.detail else {
            XCTFail("no end of the outage")
            return
        }
        XCTAssertEqual(lost, 4, accuracy: 0.05)
    }

    /// A disk that hovers around full fails and works in turns.
    func testAFailureSoonAfterAnotherIsTheSameOutage() {
        let (capture, fd) = (makeCapture(), openTrack())

        for second in 0 ..< 20 {
            disk.room = second.isMultiple(of: 2) ? 0 : nil
            deliver(0.5, atSecond: second, to: capture, fd)
        }

        XCTAssertEqual(capture.eventLog.snapshot().events.map(\.detail.kind), ["writeFailed"])
    }

    /// A long gap is skipped, which says nothing about the disk.
    func testTheSilenceOfAGapDoesNotEndAnOutage() {
        let (capture, fd) = (makeCapture(), openTrack())
        let gap = Int(TrackOutageLog.settledSeconds) + 5

        disk.room = 0
        deliver(0.5, atSecond: 0, to: capture, fd)
        disk.room = nil
        deliver(0.5, atSecond: gap, to: capture, fd)

        XCTAssertEqual(capture.eventLog.snapshot().events.map(\.detail.kind), ["writeFailed"])
    }

    func testAnOutageAfterOneThatEndedIsRecordedAgain() {
        let (capture, fd) = (makeCapture(), openTrack())
        let settled = Int(TrackOutageLog.settledSeconds)

        disk.room = 0
        deliver(seconds: 0 ..< 1, to: capture, fd)
        disk.room = nil
        deliver(seconds: 1 ..< settled + 3, to: capture, fd)
        disk.room = 0
        disk.errorCode = EIO
        deliver(seconds: settled + 3 ..< settled + 4, to: capture, fd)

        XCTAssertEqual(
            capture.eventLog.snapshot().events.map(\.detail.kind), ["writeFailed", "writeResumed", "writeFailed"],
        )
        XCTAssertEqual(capture.eventLog.snapshot().events.last?.detail, .writeFailed(errorCode: EIO))
    }

    // MARK: - What the session reports

    /// A used-up quota is one too: freeing space helps either way.
    func testOnlyMissingSpaceIsAFullDisk() {
        XCTAssertEqual(TrackWriteFailure(errorCode: ENOSPC), .diskFull)
        XCTAssertEqual(TrackWriteFailure(errorCode: EDQUOT), .diskFull)
        for code in [EIO, EBADF, 0] {
            XCTAssertEqual(TrackWriteFailure(errorCode: code), .other)
        }
    }

    /// What the user can do something about wins over what came first.
    func testAFullDiskReplacesAnEarlierErrorAndStays() {
        let (capture, fd) = (makeCapture(), openTrack())
        disk.room = 0
        for (second, step) in [(EIO, TrackWriteFailure.other), (ENOSPC, .diskFull), (EIO, .diskFull)].enumerated() {
            disk.errorCode = step.0
            deliver(0.5, atSecond: second, to: capture, fd)
            XCTAssertEqual(capture.trackWriter.outages.failure, step.1)
        }
    }

    /// The session answers from its own capture, during the recording, and
    /// keeps the answer once writing works again.
    func testTheSessionReportsTheFailureWhileItRecords() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("write-failure-\(UUID().uuidString).tmp")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        let session = AudioCaptureSession(
            AudioCaptureConfiguration(pids: [1], appOutputURL: url, micOutputURL: nil, sampleRate: 48000, channels: 2),
            appAttemptBody: { nil }, micSessionFactory: nil,
        )
        try session.start()
        defer { _ = session.stop() }
        let capture = try XCTUnwrap(session.appCapture)
        let fd = try XCTUnwrap(capture.outputFileDescriptor)
        capture.trackWriter.writeBytes = disk.write

        deliver(0.5, atSecond: 0, to: capture, fd)
        XCTAssertNil(session.appWriteFailure)
        disk.room = 0
        deliver(0.5, atSecond: 1, to: capture, fd)
        XCTAssertEqual(session.appWriteFailure, .diskFull)
        disk.room = nil
        deliver(seconds: 2 ..< 15, to: capture, fd)
        XCTAssertEqual(session.appWriteFailure, .diskFull)
    }
}
