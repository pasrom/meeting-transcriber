@testable import AudioTapLib
@preconcurrency import AVFoundation
import XCTest

/// What `AudioCaptureSession` makes of a microphone whose first start did not
/// return in time (issue #778). With an app track the recording goes on
/// without the microphone, and the session says why, because the usual
/// reading of a missing microphone ("check the device") is the wrong advice
/// for a call into the audio system that never came back. Without an app
/// track the microphone is the recording, so the timeout is thrown.
///
/// The handler is the real one, on a session that wedges and a wait that
/// gives up at once, so these do not spend the real deadline.
@available(macOS 14.2, *)
@MainActor
final class AudioCaptureSessionFirstStartTimeoutTests: XCTestCase {
    private var engines: [ScriptedMicSession] = []
    private var urls: [URL] = []
    private var handler: MicCaptureHandler?

    override func setUp() {
        super.setUp()
        engines = []
        urls = []
        handler = nil
    }

    override func tearDown() {
        for engine in engines {
            engine.release()
        }
        for url in urls {
            try? FileManager.default.removeItem(at: url)
        }
        super.tearDown()
    }

    /// `waitsForTheStart: false` gives up at once, which with a wedging engine
    /// is a timed-out start without spending the deadline.
    private func makeSession(
        withAppTrack: Bool,
        engine: ScriptedMicSession,
        waitsForTheStart: Bool = false,
        safeInput: ScriptedMicSession? = nil,
        clock: ManualMainClock = ManualMainClock(),
    ) -> AudioCaptureSession {
        engines.append(engine)
        let stem = UUID().uuidString
        let dir = FileManager.default.temporaryDirectory
        let micURL = dir.appendingPathComponent("first-start-\(stem)_mic.wav")
        let appURL = dir.appendingPathComponent("first-start-\(stem)_app16k_raw.tmp")
        urls += [micURL, appURL]
        let makeEngine: () -> any MicEngineSessionProviding = { engine }
        let giveUpAtOnce: @Sendable (DispatchGroup, TimeInterval) -> Bool = { _, _ in
            if safeInput != nil {
                XCTAssertEqual(XCTWaiter.wait(for: [engine.entered], timeout: 1), .completed)
            }
            return false
        }
        let waitForTheStart: @Sendable (DispatchGroup, TimeInterval) -> Bool = { done, _ in
            done.wait()
            return true
        }
        let safeFactory: (() -> any MicEngineSessionProviding)? = safeInput.map { input in { input } }
        let makeHandler: (URL) -> MicCaptureHandler = { outputURL in
            let handler = MicCaptureHandler(
                outputURL: outputURL, sessionFactory: makeEngine,
                safeInputFactory: safeFactory, scheduleOnMain: clock.scheduler, clock: clock.reading,
                awaitFirstStart: waitsForTheStart ? waitForTheStart : giveUpAtOnce,
            )
            self.handler = handler
            return handler
        }
        let config = AudioCaptureConfiguration(
            pids: [1], appOutputURL: withAppTrack ? appURL : nil, micOutputURL: micURL,
            sampleRate: 48000, channels: 2, micDeviceUID: safeInput == nil ? nil : "selected-microphone",
        )
        return AudioCaptureSession(
            config, appAttemptBody: { nil }, micSessionFactory: nil, micHandlerFactory: makeHandler,
        )
    }

    func testATimedOutFirstStartContinuesWithTheAppTrackAndSaysWhy() throws {
        let engine = ScriptedMicSession()
        engine.shouldWedge = true
        let session = makeSession(withAppTrack: true, engine: engine)

        XCTAssertNoThrow(try session.start(), "the app track is still worth recording")

        XCTAssertTrue(session.micCaptureStartTimedOut)
        XCTAssertTrue(session.micCaptureGaveUp, "the microphone is gone for this recording")
        XCTAssertNil(session.stop().micAudioFileURL)
    }

    func testATimedOutFirstStartWithoutAnAppTrackIsThrown() {
        let engine = ScriptedMicSession()
        engine.shouldWedge = true
        let session = makeSession(withAppTrack: false, engine: engine)

        XCTAssertThrowsError(try session.start()) { error in
            guard case .firstStartTimedOut = error as? MicCaptureError else {
                return XCTFail("expected firstStartTimedOut, got \(error)")
            }
        }
    }

    /// Control: a microphone that fails and says so is not reported as one
    /// that hung, nor as one that gave up, which is the silence path's job.
    func testAFailedFirstStartIsNotReportedAsATimeout() throws {
        let engine = ScriptedMicSession()
        engine.shouldThrow = true
        let session = makeSession(withAppTrack: true, engine: engine, waitsForTheStart: true)

        XCTAssertNoThrow(try session.start())

        XCTAssertFalse(session.micCaptureStartTimedOut)
        XCTAssertFalse(session.micCaptureGaveUp)
        _ = session.stop()
    }

    func testTimedOutPrimaryCannotWriteToRecoveredMicrophoneTrack() throws {
        let primary = ScriptedMicSession()
        primary.shouldWedgeInStart = true
        let input = ScriptedMicSession()
        let capture = makeSession(withAppTrack: true, engine: primary, safeInput: input)
        try capture.start()
        let handler = try XCTUnwrap(handler)
        defer { primary.release() }
        let staleTap = try XCTUnwrap(primary.tapBlock)
        settleFallback(handler)
        input.deliver(sample: 0.25)

        let stale = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: primary.format, frameCapacity: 480))
        stale.frameLength = 480
        stale.floatChannelData?[0].update(repeating: -0.5, count: 480)
        staleTap(stale, AVAudioTime(hostTime: mach_absolute_time()))
        primary.release()
        handler.restartQueue.sync {}

        let result = capture.stop()
        XCTAssertNotNil(result.appAudioFileURL)
        XCTAssertFalse(capture.micCaptureGaveUp)
        let audio = try AVAudioFile(forReading: XCTUnwrap(result.micAudioFileURL))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 1024))
        try audio.read(into: pcm)
        let samples = UnsafeBufferPointer(start: pcm.floatChannelData?[0], count: Int(pcm.frameLength))
        XCTAssertGreaterThan(samples.max() ?? 0, 0.1, "saved samples came from the fallback")
        XCTAssertGreaterThan(samples.min() ?? -1, -0.1, "late primary samples were not saved")
    }

    func testFallbackThatOpensButWritesNoFramesReportsChannelLoss() throws {
        let primary = ScriptedMicSession()
        primary.shouldWedge = true
        let clock = ManualMainClock()
        let capture = makeSession(withAppTrack: true, engine: primary, safeInput: ScriptedMicSession(), clock: clock)
        defer { primary.release() }
        try capture.start()
        try settleFallback(XCTUnwrap(handler))

        clock.advance(by: MicCaptureProgressPolicy.firstBufferDeadline)
        XCTAssertTrue(capture.micCaptureGaveUp)
        XCTAssertTrue(capture.micCaptureStartTimedOut)
        let result = capture.stop()
        XCTAssertNotNil(result.appAudioFileURL)
        XCTAssertNil(result.micAudioFileURL)
    }

    func testMidCallFallbackKeepsSamplesAlreadyWritten() throws {
        let primary = ScriptedMicSession()
        let input = ScriptedMicSession()
        let capture = makeSession(withAppTrack: true, engine: primary, waitsForTheStart: true, safeInput: input)
        try capture.start()
        let handler = try XCTUnwrap(handler)
        primary.deliver(sample: -0.25)
        guard case let .launchAttempt(generation) = handler.arbiter.withLock({ $0.handle(.deviceChanged) }) else {
            XCTFail("expected a restart while the primary input was running")
            return
        }
        handler.launchRestartAttempt(deviceUID: nil, generation: generation)
        settleFallback(handler)
        input.deliver(sample: 0.25)

        let result = capture.stop()
        let audio = try AVAudioFile(forReading: XCTUnwrap(result.micAudioFileURL))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: 4096))
        try audio.read(into: pcm)
        let samples = UnsafeBufferPointer(start: pcm.floatChannelData?[0], count: Int(pcm.frameLength))
        XCTAssertLessThan(samples.min() ?? 0, -0.1, "the original mic samples were preserved")
        XCTAssertGreaterThan(samples.max() ?? 0, 0.1, "the safe input continued the same track")
    }

    private func settleFallback(_ handler: MicCaptureHandler) {
        settle(handler, drainingRestartQueue: false)
        handler.safeInputQueue.sync {}
        settle(handler, drainingRestartQueue: false)
    }
}
