@testable import AudioTapLib
@preconcurrency import AVFoundation
import XCTest

/// The handler deciding the raw-array state from the format and the device its
/// session reports, and setting it only once audio in that state arrived
/// (issue #1090).
final class MicRawArrayHandlerTests: XCTestCase {
    private var url = URL(fileURLWithPath: "/")

    override func setUp() {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mic_raw_array_\(UUID().uuidString).wav")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: url)
    }

    private func start(
        _ format: AVAudioFormat, device: MicInputDevice?, boost: Bool = true, liveSink: LiveAudioSink? = nil,
    ) throws -> (MicCaptureHandler, MicTapSession) {
        let session = MicTapSession(format: format)
        session.reportedInputDevice = device
        let makeSession: () -> any MicEngineSessionProviding = { session }
        let handler = MicCaptureHandler(
            outputURL: url, liveSink: liveSink, boostsQuietBuiltInMic: boost, sessionFactory: makeSession,
        )
        try handler.start()
        return (handler, session)
    }

    private func writtenLevelDBFS() throws -> Double {
        try writtenTrackLevelDBFS(url)
    }

    func testTheBuiltInMicArraySetsTheStateOnceItsAudioArrived() throws {
        let (handler, session) = try start(RawArrayFixture.discrete(3), device: RawArrayFixture.builtInMic)
        defer { handler.stop() }
        XCTAssertFalse(handler.enteredRawArrayState, "an engine that came up but delivered nothing")

        try session.deliver(levels: [0.001, 0.01, 0.1], seconds: MicChannelLevelProbe.window - 0.5)
        XCTAssertFalse(handler.enteredRawArrayState, "not before the report window")

        try session.deliver(levels: [0.001, 0.01, 0.1], seconds: 1)
        XCTAssertTrue(handler.enteredRawArrayState)
    }

    /// The live reading follows the adopted session, not its audio: what
    /// `/state` shows while the call is on.
    func testTheLiveReadingFollowsTheAdoptedSessionFromItsStart() throws {
        let (array, _) = try start(RawArrayFixture.discrete(3), device: RawArrayFixture.builtInMic)
        XCTAssertTrue(array.isOnRawArray)
        array.stop()
        try? FileManager.default.removeItem(at: url)

        let (mono, _) = try start(RawArrayFixture.plain(channels: 1), device: RawArrayFixture.builtInMic)
        XCTAssertFalse(mono.isOnRawArray)
        mono.stop()
    }

    func testTheSameShapeOnAUSBDeviceDoesNot() throws {
        let (handler, session) = try start(RawArrayFixture.discrete(3), device: RawArrayFixture.usbMic)
        defer { handler.stop() }
        try session.deliver(levels: [0.1], seconds: RawArrayFixture.pastTheWindow)
        XCTAssertFalse(handler.enteredRawArrayState)
    }

    /// Takes the same channel-0 path, so it pays the one device read the
    /// channel-0 line needs for the transport, and is still not the array.
    func testAVirtualSixteenChannelDeviceDoesNot() throws {
        let (handler, session) = try start(RawArrayFixture.discrete(16), device: RawArrayFixture.virtualDevice)
        defer { handler.stop() }
        try session.deliver(levels: [0.1], seconds: RawArrayFixture.pastTheWindow)
        XCTAssertFalse(handler.enteredRawArrayState)
        XCTAssertEqual(session.boundInputDeviceReads, 1)
    }

    /// Mono and plain stereo cannot be the array, so a start on them must not
    /// pay for the device read the detector needs.
    func testMonoAndStereoStartsNeitherSetTheStateNorReadTheDevice() throws {
        for format in try [RawArrayFixture.plain(channels: 1), RawArrayFixture.plain(channels: 2)] {
            let (handler, session) = try start(format, device: RawArrayFixture.builtInMic)
            try session.deliver(levels: [0.1], seconds: RawArrayFixture.pastTheWindow)
            handler.stop()
            try? FileManager.default.removeItem(at: url)
            XCTAssertFalse(handler.enteredRawArrayState)
            XCTAssertEqual(session.boundInputDeviceReads, 0, "\(format.channelCount)ch read the device")
        }
    }

    // MARK: - The makeup gain (issue #1090)

    /// Channel 0 at -100 dBFS, below the 16-bit step: written as it is, the
    /// file holds exact zeros. The gain lifts it in float, before the write.
    func testASubSixteenBitArrayReachesTheFileAndTheLiveSinkAtAUsableLevel() throws {
        let live = LiveSinkLog()
        // A typed local, not a trailing closure: SwiftFormat restyles a
        // labelled closure argument into a trailing one.
        let sink: LiveAudioSink = { live.append($0.samples) }
        let (handler, session) = try start(RawArrayFixture.discrete(3), device: RawArrayFixture.builtInMic, liveSink: sink)
        try session.deliver(levels: [0.000_01, 0.000_02, 0.000_02], seconds: 2)
        handler.stop()

        let expected = -100 + Double(MicRawArrayGain.initialGainDB)
        XCTAssertEqual(try writtenLevelDBFS(), expected, accuracy: 1, "the WAV")
        XCTAssertEqual(rmsDBFS(live.samples.dropFirst(1600)), expected, accuracy: 1, "the live sink")
    }

    /// What the meter, the channel-health checks and `/state` read is the
    /// level of the track, not of the raw element below it.
    func testThePublishedLevelIsTheBoostedOne() throws {
        let (handler, session) = try start(RawArrayFixture.discrete(3), device: RawArrayFixture.builtInMic)
        defer { handler.stop() }
        try session.deliver(levels: [0.001], seconds: 1)
        XCTAssertEqual(handler.currentLevelDBFS, -60 + Double(MicRawArrayGain.initialGainDB), accuracy: 1)
    }

    func testWithTheBoostOffTheArrayIsWrittenAsItArrives() throws {
        let (handler, session) = try start(
            RawArrayFixture.discrete(3), device: RawArrayFixture.builtInMic, boost: false,
        )
        try session.deliver(levels: [0.001], seconds: 2)
        XCTAssertEqual(handler.currentLevelDBFS, -60, accuracy: 1)
        handler.stop()
        XCTAssertEqual(try writtenLevelDBFS(), -60, accuracy: 1)
    }

    /// Only the built-in array is lifted: the same channel-0 path on a USB
    /// or virtual device, and plain mono or stereo, record at their own level.
    func testEveryOtherInputIsWrittenAsItArrives() throws {
        let cases: [(AVAudioFormat, MicInputDevice)] = try [
            (RawArrayFixture.discrete(3), RawArrayFixture.usbMic),
            (RawArrayFixture.discrete(16), RawArrayFixture.virtualDevice),
            (RawArrayFixture.plain(channels: 1), RawArrayFixture.builtInMic),
            (RawArrayFixture.plain(channels: 2), RawArrayFixture.builtInMic),
        ]
        for (format, device) in cases {
            let (handler, session) = try start(format, device: device)
            try session.deliver(levels: [0.001], seconds: 2)
            handler.stop()
            XCTAssertEqual(try writtenLevelDBFS(), -60, accuracy: 1, "\(format.channelCount)ch \(device.uid ?? "?")")
            try? FileManager.default.removeItem(at: url)
        }
    }

    // MARK: - boostRawArray guards

    private func monoTrack(frames: Int, value: Float) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(max(frames, 1))))
        buffer.frameLength = AVAudioFrameCount(frames)
        if let samples = buffer.floatChannelData?[0] {
            for index in 0 ..< frames {
                samples[index] = value
            }
        }
        return buffer
    }

    private func tapBuffer(_ format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160))
        buffer.frameLength = 160
        return buffer
    }

    /// A gain moved away from its start value by quiet bursts over a floor.
    private func adaptedGain() -> MicRawArrayGain {
        let gain = MicRawArrayGain(sampleRate: 16000)
        var samples = [Float](repeating: 0, count: 1600)
        for block in 0 ..< 60 {
            let amplitude: Float = block.isMultiple(of: 2) ? 0.003 : 0.00003
            for index in samples.indices {
                samples[index] = index.isMultiple(of: 2) ? amplitude : -amplitude
            }
            samples.withUnsafeMutableBufferPointer { buffer in
                if let base = buffer.baseAddress {
                    gain.process(base, count: buffer.count, holding: false)
                }
            }
        }
        return gain
    }

    /// A buffer without the array's three channels is not touched, and the
    /// gain starts over, so a later array stretch does not inherit it.
    func testABufferWithoutThreeChannelsIsLeftAloneAndResetsTheGain() throws {
        let (handler, _) = try start(RawArrayFixture.discrete(3), device: RawArrayFixture.builtInMic)
        defer { handler.stop() }
        let gain = adaptedGain()
        XCTAssertNotEqual(gain.gainDB, MicRawArrayGain.initialGainDB, accuracy: 0.5, "precondition: the gain moved")
        let track = try monoTrack(frames: 160, value: 0.001)

        let boosted = try handler.boostRawArray(track, from: tapBuffer(RawArrayFixture.mono), with: gain, isMuted: false)

        XCTAssertFalse(boosted, "the caller must publish the raw level")
        XCTAssertEqual(track.floatChannelData?[0][0], 0.001, "the track passes through")
        XCTAssertEqual(gain.gainDB, MicRawArrayGain.initialGainDB)
    }

    /// The reset also withdraws what the gain had earned, so the session's
    /// end does not keep a gain the reset discarded.
    func testTheResetOfABufferWithoutThreeChannelsWithdrawsTheEarnedGain() throws {
        let (handler, _) = try start(RawArrayFixture.discrete(3), device: RawArrayFixture.builtInMic)
        defer { handler.stop() }
        let gain = MicRawArrayGain(sampleRate: 16000)
        var samples = [Float](repeating: 0, count: 16000)
        deliverBursts(seconds: 25) { level, seconds in
            let count = Int(seconds * 16000)
            for index in 0 ..< count {
                samples[index] = level
            }
            samples.withUnsafeMutableBufferPointer { buffer in
                // swiftlint:disable:next force_unwrapping
                gain.process(buffer.baseAddress!, count: count, holding: false)
            }
        }
        gain.publishEarned()
        XCTAssertNotNil(gain.publishedEarnedGainDB, "precondition: earned and published")

        _ = try handler.boostRawArray(monoTrack(frames: 160, value: 0.001), from: tapBuffer(RawArrayFixture.mono), with: gain, isMuted: false)

        XCTAssertNil(gain.publishedEarnedGainDB)
    }

    /// An empty array buffer publishes nothing boosted; the caller publishes
    /// the raw level instead.
    func testAnEmptyArrayBufferIsNotReportedAsBoosted() throws {
        let (handler, _) = try start(RawArrayFixture.discrete(3), device: RawArrayFixture.builtInMic)
        defer { handler.stop() }
        let boosted = try handler.boostRawArray(
            monoTrack(frames: 0, value: 0), from: tapBuffer(RawArrayFixture.discrete(3)),
            with: MicRawArrayGain(sampleRate: 16000), isMuted: false,
        )
        XCTAssertFalse(boosted)
    }
}
