@testable import AudioTapLib
@preconcurrency import AVFoundation
import CoreAudio
import XCTest

final class MicChannelLevelProbeTests: XCTestCase {
    private func buffer(_ format: AVAudioFormat, levels: [Float], frames: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        for channel in 0 ..< Int(format.channelCount) {
            buffer.floatChannelData?[channel].update(repeating: levels[channel], count: Int(frames))
        }
        return buffer
    }

    func testReportsEachChannelOnceAfterItsWindow() throws {
        let format = try RawArrayFixture.discrete(3)
        let probe = MicChannelLevelProbe(channelCount: 3, sampleRate: 48000, seconds: 1)
        let chunk = try buffer(format, levels: [0.01, 0.1, 0.5], frames: 12000)

        for _ in 0 ..< 3 {
            XCTAssertTrue(probe.add(chunk).isEmpty, "not before a full second")
        }
        let levels = probe.add(chunk)
        XCTAssertEqual(levels.count, 3)
        guard levels.count == 3 else { return }
        XCTAssertEqual(levels[0], -40, accuracy: 0.01)
        XCTAssertEqual(levels[1], -20, accuracy: 0.01)
        XCTAssertEqual(levels[2], -6.02, accuracy: 0.01)
        XCTAssertTrue(probe.add(chunk).isEmpty, "once per session")
    }

    func testASilentChannelReadsAsTheFloorNotMinusInfinity() throws {
        let format = try RawArrayFixture.discrete(3)
        let probe = MicChannelLevelProbe(channelCount: 3, sampleRate: 48000, seconds: 0.1)
        let levels = try probe.add(buffer(format, levels: [0, 0.1, 0.1], frames: 4800))
        XCTAssertEqual(levels.first, -120)
    }

    /// Buffers with fewer channels than the probe was sized for (an install
    /// format that differs from the tap format) report only what they carried.
    func testAChannelNoBufferCarriedIsLeftOutRatherThanShownAtTheFloor() throws {
        let probe = MicChannelLevelProbe(channelCount: 3, sampleRate: 48000, seconds: 0.1)
        let mono = try RawArrayFixture.plain(channels: 1)
        let levels = try probe.add(buffer(mono, levels: [0.1], frames: 4800))
        XCTAssertEqual(levels.count, 1)
        XCTAssertEqual(levels.first ?? 0, -20, accuracy: 0.01)
    }

    /// A tap that delivers one interleaved buffer: every channel is read from
    /// its own stride of the single pointer, not past the pointer array.
    func testAnInterleavedBufferIsReadChannelByChannel() throws {
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 3))
        let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: 48000, interleaved: true, channelLayout: layout,
        )
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
        buffer.frameLength = 4800
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        for frame in 0 ..< 4800 {
            samples[frame * 3] = 0.001
            samples[frame * 3 + 1] = 0.01
            samples[frame * 3 + 2] = 0.1
        }
        let probe = MicChannelLevelProbe(channelCount: 3, sampleRate: 48000, seconds: 0.1)
        let levels = probe.add(buffer)
        XCTAssertEqual(levels.count, 3)
        guard levels.count == 3 else { return }
        XCTAssertEqual(levels[0], -60, accuracy: 0.01)
        XCTAssertEqual(levels[1], -40, accuracy: 0.01)
        XCTAssertEqual(levels[2], -20, accuracy: 0.01)
    }

    /// An Int16 tap still completes its window and reports, so a session on
    /// such a format still latches the raw-array state.
    func testAnInt16BufferStillCompletesTheWindow() throws {
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 3))
        let format = AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: 48000, interleaved: false, channelLayout: layout,
        )
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
        buffer.frameLength = 4800
        for channel in 0 ..< 3 {
            buffer.int16ChannelData?[channel].update(repeating: 3277, count: 4800)
        }
        let probe = MicChannelLevelProbe(channelCount: 3, sampleRate: 48000, seconds: 0.1)
        let levels = probe.add(buffer)
        XCTAssertEqual(levels.count, 3)
        XCTAssertEqual(levels.first ?? 0, -20, accuracy: 0.01)
    }

    // MARK: - Log lines

    func testTheChannelZeroLineNamesLayoutRateTransportAndTheDetector() throws {
        let line = try micChannelZeroLogLine(
            format: RawArrayFixture.discrete(3), device: RawArrayFixture.builtInMic, rawArray: true, boost: true,
        )
        XCTAssertEqual(
            line,
            "Mic channel 0 path: layout=0x930003 channels=3 rate=48000 transport=Built-In rawArray=yes boost=yes",
        )
    }

    /// A field log has to tell a boosted track from one written as it arrived.
    func testTheChannelZeroLineSaysWhetherTheTrackIsBoosted() throws {
        let line = try micChannelZeroLogLine(
            format: RawArrayFixture.discrete(3), device: RawArrayFixture.builtInMic, rawArray: true, boost: false,
        )
        XCTAssertTrue(line.hasSuffix("rawArray=yes boost=no"), line)
    }

    func testTheChannelZeroLineSaysWhatItCouldNotRead() throws {
        let noTransport = MicInputDevice(
            uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone", transportType: nil, inputVolume: nil,
        )
        let line = try micChannelZeroLogLine(format: RawArrayFixture.discrete(4), device: noTransport, rawArray: false, boost: false)
        XCTAssertTrue(line.contains("transport=? rawArray=no boost=no"), line)
        XCTAssertFalse(line.contains("BuiltInMicrophoneDevice"), "no device UID in an unconditional line")
        XCTAssertFalse(line.contains("MacBook"), "no device name either")
    }

    func testTheLevelsLineCarriesEveryChannelAndTheInputVolume() {
        XCTAssertEqual(
            micChannelLevelsLogLine(levels: [-83.64, -80.3, -78.1], inputVolume: 0.75),
            "Mic raw channel levels after 3 s: ch0=-83.6 ch1=-80.3 ch2=-78.1 dBFS inputVolume=0.75",
        )
        XCTAssertTrue(
            micChannelLevelsLogLine(levels: [-60], inputVolume: nil).hasSuffix("inputVolume=?"),
        )
    }
}
