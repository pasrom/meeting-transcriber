@testable import AudioTapLib
@preconcurrency import AVFoundation
import CoreAudio
import XCTest

/// The devices and formats the raw-array tests share.
enum RawArrayFixture {
    static let builtInMic = MicInputDevice(
        uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone",
        transportType: kAudioDeviceTransportTypeBuiltIn, inputVolume: nil,
    )
    static let usbMic = MicInputDevice(
        uid: "usb-mic", name: "USB Mic", transportType: kAudioDeviceTransportTypeUSB, inputVolume: nil,
    )
    static let virtualDevice = MicInputDevice(
        uid: "virtual-16ch", name: "Virtual 16ch", transportType: kAudioDeviceTransportTypeVirtual, inputVolume: nil,
    )

    // swiftlint:disable:next force_unwrapping
    static let mono = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!

    /// Seconds of audio that complete the probe's report window.
    static let pastTheWindow = MicChannelLevelProbe.window + 0.2

    static func tagged(_ tag: AudioChannelLayoutTag) throws -> AVAudioFormat {
        let layout = try XCTUnwrap(AVAudioChannelLayout(layoutTag: tag))
        return AVAudioFormat(standardFormatWithSampleRate: 48000, channelLayout: layout)
    }

    static func discrete(_ channels: UInt32) throws -> AVAudioFormat {
        try tagged(kAudioChannelLayoutTag_DiscreteInOrder | channels)
    }

    static func plain(channels: AVAudioChannelCount) throws -> AVAudioFormat {
        try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: channels))
    }
}

final class MicRawArrayDetectorTests: XCTestCase {
    private func matches(_ format: AVAudioFormat, _ device: MicInputDevice?) -> Bool {
        MicRawArrayDetector.matches(format: format, device: device)
    }

    func testTheBuiltInMicInItsVoiceProcessingLayoutMatches() throws {
        XCTAssertTrue(try matches(RawArrayFixture.discrete(3), RawArrayFixture.builtInMic))
    }

    /// The measured tag is one way the state shows up, not the definition:
    /// any 3ch built-in input that takes the channel-0 path is a raw element.
    /// (A 3ch format with no layout at all cannot be built: `AVAudioFormat`
    /// refuses one, so that case is left to `MicChannelMap`'s own rule.)
    func testAnyThreeChannelBuiltInInputOnTheChannelZeroPathMatches() throws {
        let builtIn = RawArrayFixture.builtInMic
        XCTAssertTrue(try matches(RawArrayFixture.tagged(kAudioChannelLayoutTag_Unknown | 3), builtIn), "unknown")
        XCTAssertTrue(try matches(RawArrayFixture.tagged(kAudioChannelLayoutTag_MPEG_3_0_A), builtIn), "named 3ch")
    }

    func testTheSameShapeOnAnotherDeviceDoesNot() throws {
        let array = try RawArrayFixture.discrete(3)
        XCTAssertFalse(matches(array, RawArrayFixture.usbMic))
        XCTAssertFalse(matches(array, RawArrayFixture.virtualDevice))
        XCTAssertFalse(matches(array, nil), "an unidentified device")
        let noTransport = MicInputDevice(
            uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone", transportType: nil, inputVolume: nil,
        )
        XCTAssertFalse(matches(array, noTransport), "a transport CoreAudio declined")
    }

    func testOtherChannelCountsOfTheBuiltInMicDoNot() throws {
        let builtIn = RawArrayFixture.builtInMic
        XCTAssertFalse(try matches(RawArrayFixture.plain(channels: 1), builtIn))
        XCTAssertFalse(try matches(RawArrayFixture.plain(channels: 2), builtIn))
        XCTAssertFalse(try matches(RawArrayFixture.tagged(kAudioChannelLayoutTag_MidSide), builtIn), "2ch, channel-0 path")
        XCTAssertFalse(try matches(RawArrayFixture.discrete(4), builtIn))
    }
}
