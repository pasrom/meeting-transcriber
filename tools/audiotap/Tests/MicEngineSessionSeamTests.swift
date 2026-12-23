@testable import AudioTapLib
@preconcurrency import AVFoundation
import XCTest

/// Pins that `MicCaptureHandler` drives its engine through `MicEngineSessionProviding`
/// and touches no `AVAudioEngine` itself.
///
/// This matters beyond tidiness: every call that can wedge (issue #588) now lives
/// behind this seam, so a test can substitute a session that never reaches audio
/// hardware. That is not optional, it is the only way these paths are testable at
/// all: the CI runner has no input device, and reading `AVAudioEngine.inputNode`
/// there raises an uncatchable NSException.
final class MicEngineSessionSeamTests: XCTestCase {
    /// Records what the handler asked of its session, in order.
    private final class FakeSession: MicEngineSessionProviding {
        enum Call: Equatable {
            case hardwareFormat(deviceUID: String?)
            case installTap(sampleRate: Double)
            case start
            case teardown
        }

        private(set) var calls: [Call] = []
        /// False like every stand-in; one test opts in to reach the listener.
        var followsSystemDefaultInput = false
        var onConfigurationChange: (@Sendable () -> Void)?
        /// Local bookkeeping, not a protocol requirement: nothing in production
        /// asks a session whether its tap is attached.
        private(set) var tapInstalled = false
        // 44.1 kHz stereo, the format a built-in mic reports after a Bluetooth
        // device goes away (measured in the incident). Force-unwrapped because a
        // standard format at a valid rate cannot fail, and a fake that cannot be
        // built is a broken test either way.
        // swiftlint:disable:next force_unwrapping
        var format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        var hardwareFormatError: (any Error)?

        /// What the engine's own input unit would report. The read counter is
        /// the point: the diagnostics must ask the session, because only it
        /// knows which device the unit ended up bound to.
        var reportedInputDevice: MicInputDevice?
        private(set) var boundInputDeviceReads = 0

        var boundInputDevice: MicInputDevice? {
            boundInputDeviceReads += 1
            return reportedInputDevice
        }

        func hardwareFormat(deviceUID: String?) throws -> AVAudioFormat {
            calls.append(.hardwareFormat(deviceUID: deviceUID))
            if let hardwareFormatError { throw hardwareFormatError }
            return format
        }

        /// The handler's real tap block, so a test can drive audio through the
        /// production write path after the fact.
        var tapBlock: AVAudioNodeTapBlock?

        func installTap(format: AVAudioFormat, block: @escaping AVAudioNodeTapBlock) {
            calls.append(.installTap(sampleRate: format.sampleRate))
            tapBlock = block
            tapInstalled = true
        }

        func start() {
            calls.append(.start)
        }

        func teardown() {
            calls.append(.teardown)
            tapInstalled = false
        }
    }

    /// Records what the handler registers instead of registering it with
    /// CoreAudio, so no host device change reaches a test.
    private final class ListenerRecorder: @unchecked Sendable {
        enum Call: Equatable { case add, remove }
        private(set) var calls: [Call] = []
        /// Kept after the removal: a change can be on its way by then.
        private(set) var listener: (@Sendable () -> Void)?

        var registrar: DefaultInputListenerRegistrar {
            DefaultInputListenerRegistrar { listener in
                self.calls.append(.add)
                self.listener = listener
                return { self.calls.append(.remove) }
            }
        }
    }

    private func makeHandler(
        _ session: FakeSession, debugLogging: Bool = false, listeners: ListenerRecorder = ListenerRecorder(),
    ) -> (MicCaptureHandler, URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("seam-\(UUID().uuidString).wav")
        let handler = MicCaptureHandler(
            outputURL: url, debugLogging: debugLogging, sessionFactory: { session },
            inputListenerRegistrar: listeners.registrar,
        )
        return (handler, url)
    }

    func testStartDrivesTheSessionInOrder() throws {
        let session = FakeSession()
        let (handler, url) = makeHandler(session)
        defer { try? FileManager.default.removeItem(at: url) }

        try handler.start()

        XCTAssertEqual(session.calls, [
            .hardwareFormat(deviceUID: nil),
            .installTap(sampleRate: 44100),
            .start,
        ])
        handler.stop()
    }

    /// A stood-in session keeps the handler deaf to the host's default-input
    /// changes, which would otherwise restart it under the test's feet.
    func testAStoodInHandlerDoesNotListenForInputDeviceChanges() throws {
        let session = FakeSession()
        let listeners = ListenerRecorder()
        let (handler, url) = makeHandler(session, listeners: listeners)
        defer { try? FileManager.default.removeItem(at: url) }

        try handler.start()
        handler.stop()

        XCTAssertEqual(listeners.calls, [], "no listener was registered or removed")
    }

    /// The listener's own registration and removal, which no stand-in reaches
    /// any more. Recorded rather than registered with CoreAudio, so the host's
    /// device changes stay out of this test too.
    @MainActor
    func testAFollowingSessionRegistersTheListenerAndStopRemovesIt() throws {
        let session = FakeSession()
        session.followsSystemDefaultInput = true
        let listeners = ListenerRecorder()
        let (handler, url) = makeHandler(session, listeners: listeners)
        defer { try? FileManager.default.removeItem(at: url) }

        try handler.start()
        XCTAssertEqual(listeners.calls, [.add], "start() registered one listener")
        XCTAssertNotNil(handler.removeDeviceChangeListener)

        handler.stop()
        XCTAssertEqual(listeners.calls, [.add, .remove], "stop() removed it")
        XCTAssertNil(handler.removeDeviceChangeListener)

        let callsAtStop = session.calls
        listeners.listener?()
        settleEvents()
        XCTAssertEqual(session.calls, callsAtStop, "a change on its way at the stop starts nothing")
    }

    /// The real registrar reaches CoreAudio. Its listener does nothing, so a
    /// device change on the host while it is registered reaches no handler.
    func testTheSystemRegistrarRegistersWithCoreAudio() {
        let remove = DefaultInputListenerRegistrar.system.add {}
        XCTAssertNotNil(remove)
        remove?()
    }

    /// Both public ways to build a microphone handler must keep listening.
    ///
    /// Pinned: the session's public init injects neither a handler factory
    /// (which `startMicCapture` would prefer over `makeMicCapture`) nor a
    /// session factory; `makeMicCapture` without a session factory builds a
    /// handler that listens; so does the handler's own public init.
    ///
    /// Not pinned: that `startMicCapture` hands these values to
    /// `makeMicCapture`, and that `start()` then registers with CoreAudio.
    /// Both need a real input to reach, so the gate `start()` consults is
    /// what is asserted.
    @available(macOS 14.2, *)
    func testThePublicInitsBuildHandlersThatListenForInputDeviceChanges() {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("seam-\(UUID().uuidString).wav")
        let configuration = AudioCaptureConfiguration(
            pids: [], appOutputURL: nil, micOutputURL: url, sampleRate: 48000, channels: 2,
        )
        let session = AudioCaptureSession(configuration)
        XCTAssertNil(session.micHandlerFactory, "the session's public init injects no handler")
        XCTAssertNil(session.micSessionFactory, "the session's public init injects no session")
        let sessionHandler = AudioCaptureSession.makeMicCapture(
            configuration, outputURL: url, sessionFactory: session.micSessionFactory, eventLog: CaptureEventLog(),
        )
        XCTAssertTrue(sessionHandler.listensForInputDeviceChanges, "the session's handler")

        let directHandler = MicCaptureHandler(outputURL: url)
        XCTAssertTrue(directHandler.listensForInputDeviceChanges, "a handler built through its public init")
    }

    func testSelectedDeviceIsPassedToTheSession() throws {
        let session = FakeSession()
        let (handler, url) = makeHandler(session)
        defer { try? FileManager.default.removeItem(at: url) }

        try handler.start(deviceUID: "SomeDeviceUID")

        XCTAssertEqual(session.calls.first, .hardwareFormat(deviceUID: "SomeDeviceUID"))
        handler.stop()
    }

    func testStopTearsTheSessionDown() throws {
        let session = FakeSession()
        let (handler, url) = makeHandler(session)
        defer { try? FileManager.default.removeItem(at: url) }

        try handler.start()
        handler.stop()

        XCTAssertEqual(session.calls.last, .teardown)
    }

    func testAFailingHardwareFormatIsPropagatedAndNothingElseRuns() throws {
        // The wedge point's error path: whatever comes back from the engine must
        // reach the caller, and the tap must not be installed on a half-built
        // session.
        let session = FakeSession()
        session.hardwareFormatError = MicCaptureError.noInputDevice
        let (handler, url) = makeHandler(session)
        defer { try? FileManager.default.removeItem(at: url) }

        XCTAssertThrowsError(try handler.start())
        XCTAssertEqual(session.calls, [.hardwareFormat(deviceUID: nil)])
        XCTAssertFalse(session.tapInstalled)
    }

    // MARK: - Which microphone the diagnostics name (issue #724)

    /// The debug line used to resolve `kAudioHardwarePropertyDefaultInputDevice`
    /// itself, so it reported the system default no matter which device the
    /// engine had been pointed at. With a device pinned it therefore named a
    /// microphone that was not recording, which is what made the field report
    /// unreadable. The identity has to come from the session, which is the only
    /// thing that knows whether a pin took.
    ///
    /// What this proves and what it does not: the handler asks the session.
    /// That the device then reaches the emitted text is proved separately, on
    /// `micInputDeviceLogLine` in `MicDeviceDiagnosticsTests`. The one line
    /// joining them, passing this value into that function, is covered by
    /// neither, because os_log output is not readable from in-process xctest.
    func testTheDebugDiagnosticsAskTheSessionWhichDeviceIsBound() throws {
        let session = FakeSession()
        session.reportedInputDevice = MicInputDevice(
            uid: "BuiltInMicrophoneDevice", name: "MacBook Pro Microphone", transportType: nil, inputVolume: nil,
        )
        let (handler, url) = makeHandler(session, debugLogging: true)
        defer { try? FileManager.default.removeItem(at: url) }

        try handler.start()
        handler.stop()

        XCTAssertEqual(
            session.boundInputDeviceReads, 1,
            "the diagnostics must read the bound device off the session, once per start",
        )
    }

    /// The read costs a CoreAudio round trip on the real session, and the
    /// toggle exists so nothing is spent when it is off.
    func testNoDeviceIsReadWhenDebugLoggingIsOff() throws {
        let session = FakeSession()
        let (handler, url) = makeHandler(session)
        defer { try? FileManager.default.removeItem(at: url) }

        try handler.start()
        handler.stop()

        XCTAssertEqual(session.boundInputDeviceReads, 0)
    }

    // MARK: - Whose audio goes into the track

    /// The block of an input that was replaced can still be on its way when
    /// the next one captures (issue #589). It is from before the gap that was
    /// bridged by then, so written now it would push everything after it late.
    func testOnlyTheInputInUseWritesTheTrack() throws {
        let replaced = FakeSession()
        replaced.format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
        let current = FakeSession()
        current.format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2))

        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("converter-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        var sessions = [replaced, current]
        let handler = MicCaptureHandler(outputURL: url) { sessions.removeFirst() }
        try handler.start()
        guard case let .launchAttempt(generation) = handler.arbiter.withLock({ $0.handle(.deviceChanged) }) else {
            XCTFail("the attempt must be launched")
            return
        }
        _ = try handler.startEngine(deviceUID: nil, on: current, generation: generation)
        _ = handler.arbiter.withLock { $0.handle(.attemptReturned(generation: generation, succeeded: true)) }
        _ = handler.arbiter.withLock { $0.handle(.commitReady(generation: generation)) }

        try deliver(4096, to: replaced)
        XCTAssertEqual(handler.outputFile?.length, 0)
        try deliver(4096, to: current)
        XCTAssertGreaterThan(handler.outputFile?.length ?? 0, 1000)
        handler.stop()
    }

    /// An input that did not finish within the stop's bound still has audio.
    func testABlockAfterTheStopReachesNobody() throws {
        let session = FakeSession()
        session.format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1))
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("after-stop-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = StallingSink()
        let receive: LiveAudioSink = { sink.receive($0) }
        let makeSession: () -> any MicEngineSessionProviding = { session }
        let handler = MicCaptureHandler(outputURL: url, liveSink: receive, sessionFactory: makeSession)
        try handler.start()
        try deliver(4096, to: session)
        let heard = sink.samples.count
        XCTAssertGreaterThan(heard, 0)

        handler.stop()
        try deliver(4096, to: session)
        XCTAssertEqual(sink.samples.count, heard)
    }

    private func deliver(_ frames: AVAudioFrameCount, to session: FakeSession) throws {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: session.format, frameCapacity: frames))
        buffer.frameLength = frames
        try XCTUnwrap(session.tapBlock)(buffer, AVAudioTime(hostTime: mach_absolute_time()))
    }
}
