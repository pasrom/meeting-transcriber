@testable import AudioTapLib
@preconcurrency import AVFoundation
import CoreAudio
import XCTest

/// The format a device read directly is handed on as, and with it how its
/// channels end up in the mono track.
final class MicInputFormatTests: XCTestCase {
    private func stream(channels: UInt32, flags: AudioFormatFlags = kAudioFormatFlagsNativeFloatPacked) -> AudioStreamBasicDescription {
        AudioStreamBasicDescription(
            mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM, mFormatFlags: flags, mBytesPerPacket: 4 * channels,
            mFramesPerPacket: 1, mBytesPerFrame: 4 * channels, mChannelsPerFrame: channels, mBitsPerChannel: 32,
            mReserved: 0,
        )
    }

    private func configuration(_ streams: [AudioStreamBasicDescription]) -> MicEngineConfiguration {
        MicInputFormat.configuration(deviceID: 1, sampleRate: 48000, streams: streams)
    }

    func testTheChannelsOfAllStreamsCount() {
        XCTAssertEqual(configuration([stream(channels: 2), stream(channels: 1)]).channelCount, 3)
        XCTAssertEqual(configuration([]).channelCount, 0)
    }

    func testOneStreamThatIsNotFloatSpoilsTheDevice() {
        XCTAssertTrue(MicInputFormat.isFloat(configuration([stream(channels: 2)])))
        XCTAssertFalse(MicInputFormat.isFloat(configuration([
            stream(channels: 1), stream(channels: 1, flags: kAudioFormatFlagIsSignedInteger), stream(channels: 1),
        ])))
    }

    func testMonoAndPlainStereoCarryNoLayout() throws {
        XCTAssertNil(MicInputFormat.tapFormat(sampleRate: 48000, channelCount: 1, layoutTag: kAudioChannelLayoutTag_Mono)?.channelLayout)
        for tag in [nil, kAudioChannelLayoutTag_Stereo, kAudioChannelLayoutTag_UseChannelDescriptions] {
            let format = try XCTUnwrap(MicInputFormat.tapFormat(sampleRate: 48000, channelCount: 2, layoutTag: tag))
            XCTAssertNil(MicChannelMap.downmixMap(for: format), "both channels go into the track")
        }
    }

    func testTwoChannelsThatAreNoStereoPairAreNotAveraged() throws {
        let format = try XCTUnwrap(MicInputFormat.tapFormat(
            sampleRate: 48000, channelCount: 2, layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 2,
        ))
        XCTAssertEqual(MicChannelMap.downmixMap(for: format), [0])
    }

    /// The layout the raw array was measured to report.
    func testMoreChannelsAreNumberedOnes() throws {
        let format = try XCTUnwrap(MicInputFormat.tapFormat(sampleRate: 48000, channelCount: 3, layoutTag: nil))
        XCTAssertEqual(format.channelLayout?.layoutTag, 0x930003)
    }

    /// What the layouts are for: the converter writes silence, without an
    /// error, for a layout it cannot fold.
    func testEveryChannelCountIsAudibleInTheTrack() throws {
        for channels: UInt32 in [1, 2, 3, 4, 8, 16] {
            let format = try XCTUnwrap(MicInputFormat.tapFormat(sampleRate: 48000, channelCount: channels, layoutTag: nil))
            let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800))
            input.frameLength = 4800
            for channel in 0 ..< Int(channels) {
                input.floatChannelData?[channel].update(repeating: 0.5, count: 4800)
            }
            let converter = try XCTUnwrap(MicConverterFactory.make(tapFormat: format, fileSampleRate: 16000)).converter
            let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: 2000))
            var error: NSError?
            let feed = FeedOnce(buffer: input)
            converter.convert(to: output, error: &error) { _, status in feed.next(status) }
            XCTAssertNil(error)
            XCTAssertEqual(output.floatChannelData?[0][800] ?? 0, 0.5, accuracy: 0.05, "\(channels) channels")
        }
    }

    func testAFormatNoDeviceCanHaveIsNil() {
        XCTAssertNil(MicInputFormat.tapFormat(sampleRate: 0, channelCount: 1, layoutTag: nil))
        XCTAssertNil(MicInputFormat.tapFormat(sampleRate: 48000, channelCount: 0, layoutTag: nil))
        XCTAssertNil(MicInputFormat.tapFormat(sampleRate: 48000, channelCount: 100_000, layoutTag: nil))
        for rate in [Double.nan, .infinity, -48000, 1e12] {
            XCTAssertNil(MicInputFormat.tapFormat(sampleRate: rate, channelCount: 1, layoutTag: nil), "\(rate)")
        }
    }

    /// Reads properties only, of the host's own default input: nothing is
    /// opened. That the real reads describe a device the session would take.
    func testTheHostsDefaultInputReadsAsAFormat() throws {
        let hal = MicInputHAL.system
        guard let device = hal.defaultInputDevice() else { throw XCTSkip("this host has no input device") }
        let configuration = try XCTUnwrap(hal.configuration(device))
        XCTAssertTrue(MicInputFormat.isFloat(configuration))
        XCTAssertNotNil(MicInputFormat.tapFormat(
            sampleRate: configuration.sampleRate, channelCount: configuration.channelCount,
            layoutTag: hal.inputLayoutTag(device),
        ))
        XCTAssertTrue(hal.isAlive(device))
    }

    func testADeviceThatDoesNotExistAnswersNothing() {
        let hal = MicInputHAL.system
        XCTAssertNil(hal.configuration(kAudioObjectUnknown))
        XCTAssertFalse(hal.isAlive(kAudioObjectUnknown))
        XCTAssertEqual(hal.outputStreamCount(kAudioObjectUnknown), 0)
    }
}
