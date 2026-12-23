// swiftlint:disable single_test_class
@testable import AudioTapLib
@preconcurrency import AVFoundation
import XCTest

final class MicMuteTimelineTests: XCTestCase {
    func testClosedIntervalSpansTheWrittenTrack() {
        var timeline = MicMuteTimeline()
        timeline.advance(to: 2)
        timeline.setMuted(true)
        timeline.advance(to: 5)
        timeline.setMuted(false)
        XCTAssertEqual(timeline.closed, [MicMuteInterval(start: 2, end: 5)])
        XCTAssertFalse(timeline.isMuted)
    }

    func testRepeatedMuteKeepsTheFirstStart() {
        var timeline = MicMuteTimeline()
        timeline.setMuted(true)
        timeline.advance(to: 3)
        timeline.setMuted(true)
        XCTAssertEqual(timeline.openSince, 0)
    }

    func testToggleWithNothingWrittenRecordsNoInterval() {
        var timeline = MicMuteTimeline()
        timeline.setMuted(true)
        timeline.setMuted(false)
        XCTAssertTrue(timeline.closed.isEmpty)
    }

    func testOpenIntervalClosesAtTheGivenEnd() {
        var timeline = MicMuteTimeline()
        timeline.advance(to: 1)
        timeline.setMuted(true)
        XCTAssertEqual(timeline.intervals(endingAt: 9), [MicMuteInterval(start: 1, end: 9)])
    }

    func testOpenIntervalSurvivesEncoding() throws {
        var timeline = MicMuteTimeline()
        timeline.advance(to: 4)
        timeline.setMuted(true)
        let decoded = try JSONDecoder().decode(
            MicMuteTimeline.self, from: JSONEncoder().encode(timeline),
        )
        XCTAssertEqual(decoded, timeline)
    }
}

/// Drives real buffers through the production tap block, so what is asserted is
/// what reaches the file and the live captions.
final class MicCaptureHandlerMuteTests: XCTestCase {
    private var url = URL(fileURLWithPath: "/")
    private var clock = ManualHostClock()

    override func setUp() {
        clock = ManualHostClock()
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mic_mute_\(UUID().uuidString).wav")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: url)
    }

    private func loud(_ format: AVAudioFormat, frames: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        for channel in 0 ..< Int(format.channelCount) {
            for frame in 0 ..< Int(frames) {
                buffer.floatChannelData?[channel][frame] = frame.isMultiple(of: 2) ? 0.5 : -0.5
            }
        }
        return buffer
    }

    private func make(
        rate: Double, sink: LiveSinkLog? = nil,
    ) throws -> (MicCaptureHandler, MicTapSession) {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1))
        let session = MicTapSession(format: format)
        var liveSink: LiveAudioSink?
        if let sink {
            liveSink = { buffer in sink.append(buffer.samples) }
        }
        let handler = MicCaptureHandler(
            outputURL: url, liveSink: liveSink, sessionFactory: { session }, // swiftlint:disable:this trailing_closure
        )
        let clock = clock
        handler.startSeams.hostTicks = { clock.ticks }
        try handler.start()
        return (handler, session)
    }

    /// The last `seconds`, as a device delivers them: after they passed.
    private func capture(_ session: MicTapSession, seconds: Double = 0.1) throws {
        let start = clock.ticks
        clock.advance(seconds)
        let frames = AVAudioFrameCount(seconds * session.format.sampleRate)
        try session.tapBlock?(loud(session.format, frames: frames), AVAudioTime(hostTime: start))
    }

    private func writtenSamples() throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(
            pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length),
        ))
        try file.read(into: buffer)
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }

    /// Silent from the mute to the margin after it, and that is what the
    /// timeline says, to the sample.
    func testMutedAudioKeepsTheTrackLengthButCarriesNoSignal() throws {
        let (handler, session) = try make(rate: speechSampleRate)
        try capture(session)
        handler.setMuted(true)
        try capture(session)
        handler.setMuted(false)
        try capture(session, seconds: 0.4)
        let muted = try XCTUnwrap(handler.muteIntervals.first)
        XCTAssertEqual(handler.muteIntervals.count, 1)
        handler.stop()

        let samples = try writtenSamples()
        XCTAssertGreaterThanOrEqual(samples.count, 9600)
        XCTAssertEqual(muted.start, 0.1, accuracy: 0.001)
        XCTAssertEqual(muted.end - muted.start, 0.1 + MicMuteSchedule.unmuteMargin, accuracy: 0.001)
        let silent = Int((muted.start * speechSampleRate).rounded()) ..< Int((muted.end * speechSampleRate).rounded())
        XCTAssertTrue(samples[silent].allSatisfy { $0 == 0 })
        XCTAssertTrue(samples[..<silent.lowerBound].allSatisfy { $0 != 0 })
        XCTAssertNotEqual(samples[silent.upperBound], 0)
    }

    /// Speech from a mute that waited behind a slow write until the mute was
    /// lifted, and does not say when it was said: silence for all of it, as
    /// the timeline says too, and what comes next is heard.
    func testAudioThatCannotSayWhenItWasSaidIsNotTakenForNew() throws {
        for stamp in [AVAudioTime(sampleTime: 0, atRate: speechSampleRate), AVAudioTime(hostTime: 1)] {
            let sink = LiveSinkLog()
            let (handler, session) = try make(rate: speechSampleRate, sink: sink)
            defer { handler.stop() }
            handler.setMuted(true)
            clock.advance(0.1)
            handler.setMuted(false)
            clock.advance(1)
            try session.tapBlock?(loud(session.format, frames: 1600), stamp)
            XCTAssertEqual(sink.samples.count, 1600)
            XCTAssertTrue(sink.samples.allSatisfy { $0 == 0 }, "\(stamp)")
            XCTAssertEqual(handler.muteIntervals.map(\.end), [0.1], "\(stamp)")
            clock.advance(0.1)
            try session.tapBlock?(loud(session.format, frames: 1600), stamp)
            XCTAssertNotEqual(sink.samples.last, 0, "\(stamp)")
        }
    }

    /// Nothing is captured after it was delivered. Believed, the stamp would
    /// put this past the end of the mute, which still has its margin to run.
    func testAStampFromTheFutureCountsAsJustCaptured() throws {
        let sink = LiveSinkLog()
        let (handler, session) = try make(rate: speechSampleRate, sink: sink)
        defer { handler.stop() }
        let future = AVAudioTime(hostTime: .max / 2)
        handler.setMuted(true)
        clock.advance(0.1)
        handler.setMuted(false)
        clock.advance(MicMuteSchedule.unmuteMargin / 2)
        try session.tapBlock?(loud(session.format, frames: 1600), future)
        XCTAssertTrue(sink.samples.allSatisfy { $0 == 0 })
        clock.advance(MicMuteSchedule.unmuteMargin)
        try session.tapBlock?(loud(session.format, frames: 1600), future)
        XCTAssertNotEqual(sink.samples.last, 0)
    }

    func testMuteSilencesAudioThatNeedsResampling() throws {
        let (handler, session) = try make(rate: 48000)
        handler.setMuted(true)
        try capture(session)
        handler.stop()

        let samples = try writtenSamples()
        XCTAssertFalse(samples.isEmpty)
        XCTAssertTrue(samples.allSatisfy { $0 == 0 })
    }

    func testLiveCaptionsReceiveSilenceNotMutedSpeech() throws {
        let sink = LiveSinkLog()
        let (handler, session) = try make(rate: speechSampleRate, sink: sink)
        handler.setMuted(true)
        try capture(session)
        handler.stop()

        XCTAssertEqual(sink.samples.count, 1600, "silence, so the open caption can finish")
        XCTAssertTrue(sink.samples.allSatisfy { $0 == 0 })
    }

    func testHealthChecksStillSeeTheRealLevelWhileMuted() throws {
        let (handler, session) = try make(rate: speechSampleRate)
        handler.setMuted(true)
        try capture(session)

        XCTAssertGreaterThan(handler.currentLevelDBFS, -20)
        XCTAssertNotNil(handler.currentSignalAges.secondsSinceLastEnergy)
        handler.stop()
    }

    func testMuteStillOpenAtStopRunsToTheEndOfTheTrack() throws {
        let (handler, session) = try make(rate: speechSampleRate)
        try capture(session)
        handler.setMuted(true)
        try capture(session)
        handler.stop()

        let interval = try XCTUnwrap(handler.muteIntervals.first)
        XCTAssertEqual(interval.end, try Double(writtenSamples().count) / speechSampleRate, accuracy: 0.001)
    }
}
