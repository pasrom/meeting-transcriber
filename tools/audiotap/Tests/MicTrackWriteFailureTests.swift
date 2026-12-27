@testable import AudioTapLib
@preconcurrency import AVFoundation
import XCTest

/// What a failed write does to the microphone track (a full disk, say). The
/// device is scripted; the file is the recording's own, and its writes really
/// fail, because its descriptor is swapped for one that takes none.
@MainActor
final class MicTrackWriteFailureTests: XCTestCase {
    private var recording = MicRecordingFixture()
    private var recordedSeconds = 0.0
    private var breaker: FileBreaker?

    override func setUp() async throws {
        try await super.setUp()
        recording = MicRecordingFixture()
        recordedSeconds = 0
        try recording.handler.start()
        breaker = try FileBreaker(recording.url)
    }

    override func tearDown() async throws {
        breaker?.repair()
        breaker = nil
        recording.tearDown()
        try await super.tearDown()
    }

    /// Record `seconds` at `level`, and wait until the writer is done with
    /// them: the live sink gets each buffer after its write.
    private func record(_ seconds: Double, level: Float) {
        for _ in 0 ..< Int((seconds * 2).rounded()) {
            recording.capture(50, level: level, gate: recording.latestGate)
            recordedSeconds += 0.5
            // But for what a resampler holds back, up to 272 frames, and twice
            // that after a restart. Less than one block of 1600.
            let due = Int(recordedSeconds * 16000) - 600
            XCTAssertTrue(recording.wait { recording.sink.samples.count >= due }, "the writer got stuck: \(recording.sink.samples.count) of \(due)")
        }
    }

    private func breakTheFile() throws {
        try XCTUnwrap(breaker).breakIt()
    }

    private func repairTheFile() throws {
        try XCTUnwrap(breaker).repair()
    }

    /// The middle half of second `second`, clear of the resampler's edges.
    private func middle(of second: Int, in track: [Float]) -> ArraySlice<Float> {
        let range = (second * 16000 + 4000) ..< (second * 16000 + 12000)
        guard track.count >= range.upperBound else {
            XCTFail("the track ends before second \(second) does: \(track.count) samples")
            return []
        }
        return track[range]
    }

    private var events: [CaptureEventDetail] {
        recording.handler.eventLog.snapshot().events.map(\.detail)
    }

    private var outageKinds: [String] {
        events.map(\.kind).filter { ["writeFailed", "writeResumed", "silencePadding"].contains($0) }
    }

    // MARK: - The track

    func testLostAudioBecomesSilenceOfTheSameLengthAndStillReachesTheCaptions() throws {
        record(1, level: 0.25)
        try breakTheFile()
        record(2, level: 0.5)
        try repairTheFile()
        record(1, level: 0.75)
        recording.handler.stop()

        let track = try recording.track()
        XCTAssertEqual(track.count, 4 * 16000, accuracy: 300)
        XCTAssertTrue(middle(of: 0, in: track).allSatisfy { abs($0 - 0.25) < 0.01 })
        XCTAssertTrue(middle(of: 1, in: track).allSatisfy { $0 == 0 })
        XCTAssertTrue(middle(of: 2, in: track).allSatisfy { $0 == 0 })
        XCTAssertTrue(middle(of: 3, in: track).allSatisfy { abs($0 - 0.75) < 0.01 }, "back where it belongs")
        XCTAssertTrue(middle(of: 2, in: recording.sink.samples).allSatisfy { abs($0 - 0.5) < 0.01 })
    }

    /// Nothing captured for three seconds in the middle of the outage.
    func testAGapWhoseSilenceCannotBeWrittenKeepsItsLength() throws {
        record(1, level: 0.25)
        try breakTheFile()
        recording.clock.advance(3)
        record(1, level: 0.5)
        try repairTheFile()
        record(1, level: 0.75)
        recording.handler.stop()

        let track = try recording.track()
        XCTAssertEqual(track.count, 6 * 16000, accuracy: 300)
        XCTAssertTrue(middle(of: 4, in: track).allSatisfy { $0 == 0 })
        XCTAssertTrue(middle(of: 5, in: track).allSatisfy { abs($0 - 0.75) < 0.01 })
    }

    /// The input fell silent for that long and no restart announced it. The
    /// app track keeps such a gap; here it would be written in one piece while
    /// the input's ring fills up, so it is left out.
    func testALongGapNobodyAnnouncedIsNotWritten() throws {
        record(1, level: 0.25)
        recording.clock.advance(TimelineAnchor.maxGapSeconds + 10)
        record(1, level: 0.75)
        recording.handler.stop()

        XCTAssertEqual(try Double(recording.track().count) / 16000, 2, accuracy: 0.05)
        XCTAssertEqual(outageKinds, [])
    }

    /// Longer than a gap may be that nothing but a timestamp speaks for.
    func testAnOutageOfAnyLengthIsMadeUpFor() throws {
        let long = TimelineAnchor.maxGapSeconds + 10
        record(1, level: 0.25)
        try breakTheFile()
        record(1, level: 0.5)
        recording.clock.advance(long)
        record(1, level: 0.5)
        try repairTheFile()
        record(1, level: 0.75)
        recording.handler.stop()

        XCTAssertEqual(try Double(recording.track().count) / 16000, long + 4, accuracy: 0.02)
    }

    /// The muted stretch is told in seconds of the track, and both of its ends
    /// fall into what was lost.
    func testAMuteDuringAnOutageIsWhereItWasMade() throws {
        record(1, level: 0.25)
        try breakTheFile()
        record(0.5, level: 0.5)
        recording.handler.setMuted(true)
        record(1, level: 0.5)
        recording.handler.setMuted(false)
        record(1, level: 0.5)
        try repairTheFile()
        record(1, level: 0.75)
        recording.handler.stop()

        let muted = try XCTUnwrap(recording.handler.muteIntervals.first)
        XCTAssertEqual(recording.handler.muteIntervals.count, 1)
        XCTAssertEqual(muted.start, 1.5, accuracy: 0.03)
        XCTAssertEqual(muted.end, 2.5 + MicMuteSchedule.unmuteMargin, accuracy: 0.03)
        XCTAssertTrue(
            recording.sink.samples[(16000 * 7 / 4) ..< (16000 * 9 / 4)].allSatisfy { $0 == 0 },
            "muted speech reached the live captions",
        )
    }

    /// The silence a revival writes ahead of its input fails, too.
    func testABridgeThatCannotBeWrittenIsMadeUpForLater() throws {
        record(1, level: 0.25)
        recording.handler.stallSilentCapture()
        recording.clock.advance(5)
        try breakTheFile()
        recording.handler.handleDeviceChange()
        XCTAssertTrue(recording.wait { recording.handler.isRecording })
        XCTAssertEqual(outageKinds, ["writeFailed"])
        try repairTheFile()
        record(1, level: 0.75)
        recording.handler.stop()

        let track = try recording.track()
        XCTAssertEqual(track.count, 7 * 16000, accuracy: 300)
        XCTAssertTrue(middle(of: 6, in: track).allSatisfy { abs($0 - 0.75) < 0.01 })
    }

    // MARK: - The event log

    /// One event for the outage however many buffers it costs, one when it is
    /// over, and none for the silence that stands for it.
    func testAnOutageIsRecordedOnceAndSoIsItsEnd() throws {
        record(1, level: 0.25)
        try breakTheFile()
        record(2, level: 0.5)
        XCTAssertEqual(outageKinds, ["writeFailed"])
        try repairTheFile()
        record(TrackOutageLog.settledSeconds + 1, level: 0.75)

        XCTAssertEqual(outageKinds, ["writeFailed", "writeResumed"])
        guard case let .writeResumed(lost)? = events.last else {
            XCTFail("no end of the outage")
            return
        }
        XCTAssertEqual(lost, 2, accuracy: 0.05)
    }

    /// Three seconds without a buffer while the file takes nothing: a gap of
    /// the input, which the outage says nothing about.
    func testAGapOfTheInputDuringAnOutageIsRecordedOnce() throws {
        record(1, level: 0.25)
        try breakTheFile()
        record(0.5, level: 0.5)
        recording.clock.advance(3)
        record(0.5, level: 0.5)
        try repairTheFile()
        record(1, level: 0.75)

        let paddings = recording.handler.eventLog.snapshot().events.filter { $0.detail.kind == "silencePadding" }
        XCTAssertEqual(paddings.count, 1)
        guard case let .silencePadding(seconds)? = paddings.first?.detail else { return }
        XCTAssertEqual(seconds, 3, accuracy: 0.05)
        XCTAssertEqual(paddings.first?.trackSeconds ?? 0, 1.5, accuracy: 0.05, "where it is in the track")
    }

    /// A revival writes ahead of its input both what the outage left out, two
    /// seconds, and the five that nothing was captured. Only those are a gap.
    func testARevivalAfterAnOutageRecordsOnlyTheGapOfTheInput() throws {
        record(1, level: 0.25)
        try breakTheFile()
        record(2, level: 0.5)
        try repairTheFile()
        recording.handler.stallSilentCapture()
        recording.clock.advance(5)
        recording.handler.handleDeviceChange()
        XCTAssertTrue(recording.wait { recording.handler.isRecording })
        XCTAssertGreaterThan(recording.handler.muteSchedule.withLock { $0.timeline.position }, 7.9, "written by the restart")
        record(1, level: 0.75)

        let paddings = recording.handler.eventLog.snapshot().events.filter { $0.detail.kind == "silencePadding" }
        XCTAssertEqual(paddings.count, 1)
        guard case let .silencePadding(seconds)? = paddings.first?.detail else { return }
        XCTAssertEqual(seconds, 5, accuracy: 0.05)
        XCTAssertEqual(paddings.first?.trackSeconds ?? 0, 3, accuracy: 0.05, "where it is in the track")
    }

    // MARK: - What the session reports

    /// The session answers from its own microphone during the recording, and
    /// keeps the answer once writing works again. The error names no cause, so
    /// the space left on the volume does.
    @available(macOS 14.2, *)
    func testTheSessionReportsTheFailureWhileItRecords() throws {
        for (free, expected) in [(Int64(0), TrackWriteFailure.diskFull), (1_000_000_000_000, .other), (nil, .other)] {
            let recording = MicRecordingFixture()
            defer { recording.tearDown() }
            let freeBytes: @Sendable (URL) -> Int64? = { _ in free }
            recording.handler.startSeams.freeBytes = freeBytes
            let handler = recording.handler
            let makeHandler: (URL?, CaptureEventLog) -> MicCaptureHandler = { _, _ in handler }
            let session = AudioCaptureSession(
                AudioCaptureConfiguration(
                    pids: [], appOutputURL: nil, micOutputURL: recording.url, sampleRate: 48000, channels: 2,
                ),
                appAttemptBody: nil, micSessionFactory: nil, micHandlerFactory: makeHandler,
            )
            try session.start()
            defer { _ = session.stop() }
            let breaker = try FileBreaker(recording.url)
            recording.capture(50, level: 0.5)
            XCTAssertTrue(recording.wait { recording.sink.samples.count > 7000 })
            XCTAssertNil(session.micWriteFailure)
            breaker.breakIt()
            recording.capture(50, level: 0.5)
            XCTAssertTrue(recording.wait { recording.sink.samples.count > 15000 })
            XCTAssertEqual(session.micWriteFailure, expected)
            breaker.repair()
            recording.capture(50, level: 0.5)
            XCTAssertTrue(recording.wait { recording.sink.samples.count > 23000 })
            XCTAssertEqual(session.micWriteFailure, expected)
        }
    }

    func testTheSilenceOfAGapDoesNotEndAnOutage() throws {
        record(1, level: 0.25)
        try breakTheFile()
        record(1, level: 0.5)
        try repairTheFile()
        recording.clock.advance(TrackOutageLog.settledSeconds + 5)
        record(1, level: 0.75)

        XCTAssertEqual(outageKinds, ["writeFailed", "silencePadding"])
    }
}
