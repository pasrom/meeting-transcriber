@testable import AudioTapLib
@preconcurrency import AVFoundation
import XCTest

/// Who writes the track, and when: one writer at a time across restarts, all
/// that was captured by the time a stop returns.
@MainActor
final class MicRecordingWriterTests: XCTestCase {
    private typealias Device = ScriptedInputHAL

    private var recording = MicRecordingFixture()

    override func setUp() async throws {
        try await super.setUp()
        recording = MicRecordingFixture()
    }

    override func tearDown() async throws {
        recording.tearDown()
        try await super.tearDown()
    }

    /// Start, and hold the writer inside its first block.
    private func startWithTheWriterHeld(deviceUID: String? = nil, rate: Double = 48000) throws {
        try recording.handler.start(deviceUID: deviceUID)
        recording.sink.hold()
        recording.capture(10, level: 0.25, rate: rate)
        XCTAssertEqual(recording.sink.entered.wait(timeout: .now() + 5), .success)
    }

    // MARK: - One writer

    /// The old input's block hangs in its write for longer than a teardown
    /// waits, and the new input has audio to write: same file, same anchor,
    /// same level.
    func testARestartNeverPutsASecondWriterOnTheTrack() throws {
        try startWithTheWriterHeld()
        recording.handler.handleDeviceChange()
        let starts = { self.recording.device.calls.filter { $0 == .start(Device.builtIn) }.count }
        if recording.wait(1, until: { starts() == 2 && self.recording.handler.isRecording }) {
            recording.capture(20, level: 0.25, gate: 1)
            Thread.sleep(forTimeInterval: 0.3)
        }
        XCTAssertEqual(recording.sink.mostInside, 1)

        recording.sink.release()
        XCTAssertTrue(recording.wait { starts() == 2 && self.recording.handler.isRecording }, "the track is not given up")
        recording.capture(20, level: 0.5, gate: 1)
        recording.handler.stop()
        XCTAssertEqual(recording.sink.mostInside, 1)
        XCTAssertEqual(try recording.track().max() ?? 0, 0.5, accuracy: 0.1, "the new input is in the file")
    }

    /// The volume never answers again: no input is opened for it, and the user
    /// is told instead of the restart waiting for good.
    func testAWriteThatNeverEndsEndsTheTrackAndSaysSo() throws {
        recording.handler.bridgeGate.restartWait = 0.05
        let gaveUp = TestCounter()
        recording.handler.onGiveUp = { gaveUp.increment() }
        try startWithTheWriterHeld()
        recording.handler.handleDeviceChange()
        XCTAssertTrue(recording.wait { gaveUp.total == 1 })
        XCTAssertEqual(recording.latestGate, 0)
    }

    /// The capture had stalled already, so it goes back to that: told as a
    /// stall, and the track is kept for when the volume and an input come back.
    func testAWriteThatHangsThroughARevivalStallsAndKeepsTheTrack() throws {
        recording.handler.bridgeGate.restartWait = 0.05
        let stalls = TestCounter()
        let gaveUp = TestCounter()
        recording.handler.onStall = { _ in stalls.increment() }
        recording.handler.onGiveUp = { gaveUp.increment() }
        try startWithTheWriterHeld()
        recording.handler.stallSilentCapture()
        recording.handler.handleDeviceChange()
        recording.handler.progress.lastKnownDeliveryAt -= MicCaptureProgressPolicy.maxSecondsWithoutAudio
        XCTAssertTrue(recording.wait { stalls.total == 2 })
        XCTAssertEqual(gaveUp.total, 0)

        recording.sink.release()
        recording.handler.handleDeviceChange()
        XCTAssertTrue(recording.wait { self.recording.handler.isRecording })
        recording.capture(20, level: 0.5, gate: recording.latestGate)
        recording.handler.stop()
        XCTAssertEqual(try recording.track().max() ?? 0, 0.5, accuracy: 0.1, "the new input is in the file")
    }

    /// A stall because of the write, ended by a change of the input. The first
    /// attempts still find the write hanging; the one that gets through has
    /// the whole wait to bridge, longer than a gap may be otherwise.
    func testARevivalThatFoundTheWriteHangingStillBridgesTheStall() throws {
        recording.handler.bridgeGate.restartWait = 0.05
        try startWithTheWriterHeld()
        recording.handler.stallSilentCapture()
        let stalled = TimelineAnchor.maxGapSeconds + 10
        recording.clock.advance(stalled)
        recording.handler.handleDeviceChange()
        XCTAssertTrue(recording.wait { self.recording.handler.restartRetryCount > 0 })
        recording.sink.release()
        XCTAssertTrue(recording.wait { self.recording.handler.isRecording })
        recording.capture(20, level: 0.25, gate: recording.latestGate)
        recording.handler.stop()
        XCTAssertEqual(try Double(recording.track().count) / 16000, stalled, accuracy: 1)
    }

    // MARK: - Stop

    /// Nine callbacks do not fill a block of 100 ms.
    func testAStopWritesWhatHadNotFilledABlock() throws {
        try recording.handler.start()
        recording.capture(9, level: 0.25)
        recording.handler.stop()
        XCTAssertEqual(try Double(recording.track().count), 1440, accuracy: 100, "but for what the resampler holds back")
    }

    func testAStopWritesWhatIsWaitingInTheRing() throws {
        try startWithTheWriterHeld()
        recording.capture(100, level: 0.25)
        let sink = recording.sink
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { sink.release() }
        recording.handler.stop()
        XCTAssertGreaterThan(try recording.track().count, 17400)
    }

    /// The other half: a volume that does not answer costs the tail, not a
    /// frozen app, and nothing lands in a file that was handed on.
    func testAStopGivesUpOnAStuckWriteAndNothingLandsAfterIt() throws {
        try startWithTheWriterHeld()
        recording.capture(100, level: 0.25)
        let started = Date()
        recording.handler.stop()
        // 3 s by its bounds; the write itself would never end.
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)

        let atStop = try FileManager.default.attributesOfItem(atPath: recording.url.path)[.size] as? Int
        recording.sink.release()
        _ = recording.wait(0.5) { false }
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: recording.url.path)[.size] as? Int, atStop)
    }
}
