@testable import AudioTapLib
@preconcurrency import AVFoundation
import XCTest

/// The recorder's microphone on the input it ships with: the handler, the
/// session, the IO proc and the file are the real ones, only the device behind
/// the HAL calls is scripted.
@MainActor
final class MicInputRecordingTests: XCTestCase {
    private typealias Device = ScriptedInputHAL

    private var url = URL(fileURLWithPath: "/dev/null")

    override func setUp() async throws {
        try await super.setUp()
        url = FileManager.default.temporaryDirectory.appendingPathComponent("mic-input-\(UUID().uuidString).wav")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: url)
        try await super.tearDown()
    }

    private func makeHandler(_ device: ScriptedInputHAL) -> MicCaptureHandler {
        let makeSession: () -> any MicEngineSessionProviding = { device.makeSession() }
        let handler = MicCaptureHandler(
            outputURL: url, sessionFactory: makeSession, inputListenerRegistrar: ScriptedDefaultInput().registrar,
        )
        handler.startSeams.resolveDeviceID = device.hal.deviceForUID
        return handler
    }

    private func wait(_ timeout: TimeInterval = 10, until done: () -> Bool) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        while !done(), Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        return done()
    }

    // MARK: - Production wiring

    /// Every way the app and its tools get a microphone ends at the direct
    /// input. The engine stays compiled in for a comparison, which must not
    /// turn into recording through it.
    @available(macOS 14.2, *)
    func testTheRecorderUsesTheDirectInput() {
        XCTAssertTrue(MicCaptureHandler(outputURL: nil).session is MicInputSession)
        let handler = AudioCaptureSession.makeMicCapture(
            AudioCaptureConfiguration(
                pids: [], appOutputURL: nil, micOutputURL: nil, sampleRate: 48000, channels: 2,
            ), outputURL: nil,
            sessionFactory: nil, eventLog: CaptureEventLog(),
        )
        XCTAssertTrue(handler.session is MicInputSession)
    }

    // MARK: - A recording

    /// The file is read right after the stop, as the recorder does: nothing
    /// may still be writing it, and it holds what the device delivered.
    func testWhatTheDeviceDeliversIsInTheFileWhenTheStopReturns() throws {
        let device = ScriptedInputHAL()
        let handler = makeHandler(device)
        try handler.start(deviceUID: nil)
        let ticks = mach_absolute_time()
        for index in 0 ..< 50 {
            device.callBack(
                frames: 480, levels: [0.25], hostTime: ticks + AVAudioTime.hostTime(forSeconds: Double(index) * 0.01),
            )
        }
        XCTAssertTrue(wait { handler.currentLevelDBFS > -100 })
        // The last of the five blocks, not only the first.
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.3))
        handler.stop()

        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.processingFormat.sampleRate, 16000)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 16000))
        try file.read(into: buffer)
        XCTAssertEqual(Double(buffer.frameLength), 8000, accuracy: 100, "half a second at the file's rate")
        XCTAssertEqual(buffer.floatChannelData?[0][4000] ?? 0, 0.25, accuracy: 0.01)
    }

    /// The headset switched its profile: another rate, reported by the
    /// device's own listener, and a new input opened for it.
    func testARateChangeReopensTheInputAtTheNewRate() throws {
        let device = ScriptedInputHAL()
        let handler = makeHandler(device)
        try handler.start(deviceUID: "headset")
        defer { handler.stop() }

        device.set(\.sampleRate, of: Device.headset, to: 24000)
        device.raise(.configuration, on: Device.headset)

        let events = handler.events.log
        let reopened = CaptureEventDetail.engineStart(sampleRate: 24000)
        XCTAssertTrue(wait { events.snapshot().events.map(\.detail).contains(reopened) })
        // Not the progress watchdog, which would rebuild it 3 s later anyway.
        XCTAssertTrue(events.snapshot().events.map(\.detail).contains(.restart(.configurationChange)))
        XCTAssertTrue(wait { device.calls.contains(.destroyIOProc(Device.headset)) }, "the old one is given back")
    }

    /// The default input changed while the microphone was being opened: the
    /// call is recorded from the new one.
    func testADefaultThatChangesDuringTheFirstStartIsFollowed() throws {
        let device = ScriptedInputHAL()
        device.whileStarting { device.setDefaultInput(Device.headset) }
        let handler = makeHandler(device)
        try handler.start(deviceUID: nil)
        defer { handler.stop() }

        XCTAssertTrue(wait(2) { handler.session.boundInputDevice?.uid == "uid-\(Device.headset)" })
    }

    /// The pinned microphone is gone, so the call goes on being recorded from
    /// the system default (issue #1107).
    func testAPinnedMicrophoneThatVanishesIsReplacedByTheDefault() throws {
        let device = ScriptedInputHAL()
        let handler = makeHandler(device)
        try handler.start(deviceUID: "headset")
        defer { handler.stop() }

        device.disconnect(Device.headset)

        XCTAssertTrue(wait { device.calls.contains(.start(Device.builtIn)) })
        XCTAssertTrue(wait { handler.session.boundInputDevice?.uid == "uid-\(Device.builtIn)" })
        // Not the progress watchdog, which would get there 3 s later.
        XCTAssertTrue(handler.events.log.snapshot().events.map(\.detail).contains(.restart(.configurationChange)))
    }
}
