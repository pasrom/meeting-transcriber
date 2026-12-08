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

    private func start(_ format: AVAudioFormat, device: MicInputDevice?) throws -> (MicCaptureHandler, MicTapSession) {
        let session = MicTapSession(format: format)
        session.reportedInputDevice = device
        let makeSession: () -> any MicEngineSessionProviding = { session }
        let handler = MicCaptureHandler(outputURL: url, sessionFactory: makeSession)
        try handler.start()
        return (handler, session)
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
}
