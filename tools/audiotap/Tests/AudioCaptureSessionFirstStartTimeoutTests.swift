@testable import AudioTapLib
@preconcurrency import AVFoundation
import os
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

    override func setUp() {
        super.setUp()
        engines = []
        urls = []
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
    ) -> AudioCaptureSession {
        engines.append(engine)
        let stem = UUID().uuidString
        let dir = FileManager.default.temporaryDirectory
        let micURL = dir.appendingPathComponent("first-start-\(stem)_mic.wav")
        let appURL = dir.appendingPathComponent("first-start-\(stem)_app16k_raw.tmp")
        urls += [micURL, appURL]
        let makeEngine: () -> any MicEngineSessionProviding = { engine }
        let giveUpAtOnce: @Sendable (DispatchGroup, TimeInterval) -> Bool = { _, _ in false }
        let waitForTheStart: @Sendable (DispatchGroup, TimeInterval) -> Bool = { done, _ in
            done.wait()
            return true
        }
        let makeHandler: (URL?, CaptureEventLog) -> MicCaptureHandler = { outputURL, eventLog in
            MicCaptureHandler(
                outputURL: outputURL, sessionFactory: makeEngine,
                awaitFirstStart: waitsForTheStart ? waitForTheStart : giveUpAtOnce, eventLog: eventLog,
            )
        }
        let config = AudioCaptureConfiguration(
            pids: [1], appOutputURL: withAppTrack ? appURL : nil, micOutputURL: micURL,
            sampleRate: 48000, channels: 2,
        )
        return AudioCaptureSession(
            config, appAttemptBody: { nil }, micSessionFactory: nil, micHandlerFactory: makeHandler,
        )
    }

    /// Kept rather than given up at once (issue #1092): it may still come
    /// back and recover, so nothing reports it lost yet. A recording that
    /// ends before it does has no microphone track.
    func testATimedOutFirstStartContinuesWithTheAppTrackAndSaysWhy() throws {
        let engine = ScriptedMicSession()
        engine.shouldWedge = true
        let session = makeSession(withAppTrack: true, engine: engine)

        XCTAssertNoThrow(try session.start(), "the app track is still worth recording")

        XCTAssertTrue(session.micCaptureStartTimedOut)
        XCTAssertFalse(session.micCaptureGaveUp, "not lost while it may still recover")
        XCTAssertTrue(session.hasOpenMic, "kept for the recovery")
        XCTAssertNil(session.stop().micAudioFileURL, "it never recovered, so there is no track")
    }

    /// A session whose microphone handler builds fresh scripted sessions on a
    /// manual clock; the first wedges and its deadline passes once it is in.
    private func makeRecoveringSession(
        clock: ManualMainClock,
        appHasDelivered: (() -> Bool)? = { true },
        liveOnlySink: LiveAudioSink? = nil,
    ) -> (AudioCaptureSession, ScriptedSessionFactory, URL, () -> MicCaptureHandler?) {
        let factory = ScriptedSessionFactory()
        let stem = UUID().uuidString
        let dir = FileManager.default.temporaryDirectory
        let micURL = dir.appendingPathComponent("first-start-\(stem)_mic.wav")
        let appURL = dir.appendingPathComponent("first-start-\(stem)_app16k_raw.tmp")
        urls += [micURL, appURL]
        var built: MicCaptureHandler?
        let make: () -> any MicEngineSessionProviding = { factory.make() }
        let onceWedged: @Sendable (DispatchGroup, TimeInterval) -> Bool = { _, _ in
            _ = XCTWaiter().wait(for: [factory.sessions[0].entered], timeout: 5)
            return false
        }
        let makeHandler: (URL?, CaptureEventLog) -> MicCaptureHandler = { outputURL, eventLog in
            let handler = MicCaptureHandler(
                outputURL: outputURL, liveSink: liveOnlySink, sessionFactory: make,
                scheduleOnMain: clock.scheduler, clock: clock.reading,
                awaitFirstStart: onceWedged, eventLog: eventLog,
            )
            factory.sessions[0].shouldWedge = true
            built = handler
            return handler
        }
        let config = AudioCaptureConfiguration(
            pids: [1], appOutputURL: liveOnlySink == nil ? appURL : nil,
            micOutputURL: liveOnlySink == nil ? micURL : nil, sampleRate: 48000, channels: 2,
            appLiveSink: liveOnlySink, micLiveSink: liveOnlySink,
            liveOnlyChannels: liveOnlySink == nil ? [] : [.app, .mic],
        )
        let session = AudioCaptureSession(
            config, appAttemptBody: { nil }, micSessionFactory: nil, micHandlerFactory: makeHandler,
            appHasDelivered: appHasDelivered,
        )
        return (session, factory, micURL, { built })
    }

    /// The first start comes back after its deadline and the microphone
    /// recovers: the recording has a microphone track, aligned at the
    /// capture's start, and nothing was reported lost.
    func testAFirstStartThatComesBackRecoversTheMicrophoneTrack() throws {
        let clock = ManualMainClock()
        let (session, factory, micURL, handler) = makeRecoveringSession(clock: clock)
        defer { factory.sessions.forEach { $0.release() } }

        XCTAssertNoThrow(try session.start())
        let mic = try XCTUnwrap(handler())
        factory.sessions[0].release()
        settle(mic)
        settle(mic)
        XCTAssertTrue(mic.isRecording, "the microphone must recover")
        factory.sessions[1].deliver()

        XCTAssertFalse(session.micCaptureGaveUp)
        XCTAssertFalse(session.micCaptureStartTimedOut, "recovered, so a later give-up is not this one")
        let result = session.stop()
        XCTAssertEqual(result.micAudioFileURL, micURL)
        XCTAssertEqual(mic.firstFrameTime, mic.captureStartTicks, "the track starts at the capture's start")
        let events = session.captureEvents.events.map(\.detail)
        let decisions = events.filter { if case .silencePadding = $0 { false } else { true } }
        XCTAssertEqual(decisions, [.restart(.firstStartRecovery), .engineStart(sampleRate: 48000)])
        XCTAssertFalse(events.contains(.giveUp))
    }

    /// It never comes back: given up once the window has passed, and no track.
    func testAFirstStartThatNeverComesBackIsGivenUpAfterItsWindow() throws {
        let clock = ManualMainClock()
        let (session, factory, micURL, _) = makeRecoveringSession(clock: clock)
        defer { factory.sessions.forEach { $0.release() } }

        XCTAssertNoThrow(try session.start())
        XCTAssertFalse(session.micCaptureGaveUp)
        clock.advance(by: MicCaptureHandler.firstStartLateReturnWindow)

        XCTAssertTrue(session.micCaptureGaveUp)
        XCTAssertTrue(session.micCaptureStartTimedOut, "told as the first start's timeout")
        XCTAssertNil(session.stop().micAudioFileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: micURL.path))
    }

    /// The recovery waits for the app track's first buffer (issue #693).
    func testTheRecoveryWaitsForTheAppTracksFirstBuffer() throws {
        let clock = ManualMainClock()
        let delivered = OSAllocatedUnfairLock(initialState: false)
        let (session, factory, _, handler) = makeRecoveringSession(clock: clock) { delivered.withLock { $0 } }
        defer { factory.sessions.forEach { $0.release() } }

        XCTAssertNoThrow(try session.start())
        let mic = try XCTUnwrap(handler())
        factory.sessions[0].release()
        settle(mic)
        settle(mic)
        XCTAssertEqual(factory.sessions.count, 1, "no microphone opens before the app track delivers")

        delivered.withLock { $0 = true }
        clock.advance(by: MicCaptureHandler.recoveryGatePollInterval)
        settle(mic)
        XCTAssertTrue(mic.isRecording)
        _ = session.stop()
    }

    /// An app tap that never delivers: the microphone is reported lost, as
    /// the first start's timeout, and the recording has no track for it.
    func testARecoveryThatWaitsInVainForTheAppTrackIsReportedAsGivenUp() throws {
        let clock = ManualMainClock()
        let (session, factory, micURL, handler) = makeRecoveringSession(clock: clock) { false }
        defer { factory.sessions.forEach { $0.release() } }

        XCTAssertNoThrow(try session.start())
        let mic = try XCTUnwrap(handler())
        factory.sessions[0].release()
        settle(mic)
        XCTAssertFalse(session.micCaptureGaveUp, "the app track may still deliver")
        clock.advance(by: MicCaptureHandler.recoveryGateTimeout + MicCaptureHandler.recoveryGatePollInterval)

        XCTAssertTrue(session.micCaptureGaveUp)
        XCTAssertTrue(session.micCaptureStartTimedOut, "told as the first start's timeout")
        XCTAssertEqual(factory.sessions.count, 1)
        XCTAssertNil(session.stop().micAudioFileURL)
        XCTAssertEqual(session.captureEvents.events.map(\.detail), [.giveUp])
        XCTAssertFalse(FileManager.default.fileExists(atPath: micURL.path))
    }

    /// Every recovery attempt creates or finds the track's file and then
    /// fails, until the retries run out. The result reports no microphone,
    /// so the file goes with the stop.
    func testAFailedRecoveryLeavesNoMicrophoneFile() throws {
        let clock = ManualMainClock()
        let (session, factory, micURL, handler) = makeRecoveringSession(clock: clock)
        defer { factory.sessions.forEach { $0.release() } }
        let failing: @Sendable (ScriptedMicSession) -> Void = { $0.throwsOnInstallTap = true }
        factory.script(Array(repeating: failing, count: CaptureRestartRetryPolicy.maxAttempts + 1))

        XCTAssertNoThrow(try session.start())
        let mic = try XCTUnwrap(handler())
        factory.sessions[0].release()
        settle(mic)
        settle(mic)
        clock.advance(by: 20) { settle(mic) }

        XCTAssertTrue(session.micCaptureGaveUp)
        XCTAssertTrue(session.micCaptureStartTimedOut, "it never came back, so this is still why")
        XCTAssertTrue(FileManager.default.fileExists(atPath: micURL.path), "precondition: an attempt created it")
        XCTAssertNil(session.stop().micAudioFileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: micURL.path))
    }

    /// The microphone counts as open while it may recover, so a mute in that
    /// time is taken and covers the recovered track from its start.
    func testAMuteWhileTheMicrophoneIsOutCoversTheRecoveredTrack() throws {
        let clock = ManualMainClock()
        let (session, factory, _, handler) = makeRecoveringSession(clock: clock)
        defer { factory.sessions.forEach { $0.release() } }

        XCTAssertNoThrow(try session.start())
        XCTAssertNotNil(session.setMicMuted(true))
        let mic = try XCTUnwrap(handler())
        factory.sessions[0].release()
        settle(mic)
        settle(mic)
        factory.sessions[1].deliver()

        let muted = session.stop().micMuteIntervals
        XCTAssertEqual(muted.count, 1)
        XCTAssertLessThan(try XCTUnwrap(muted.first).start, 0.5, "the moment between start and mute")
    }

    /// Live captions alone write no files; the microphone recovers for them
    /// just the same, next to an app channel that writes none either.
    func testALiveOnlyMicrophoneRecoversToo() throws {
        let clock = ManualMainClock()
        let received = OSAllocatedUnfairLock(initialState: 0)
        let sink: LiveAudioSink = { _ in received.withLock { $0 += 1 } }
        let (session, factory, _, handler) = makeRecoveringSession(clock: clock, liveOnlySink: sink)
        defer { factory.sessions.forEach { $0.release() } }

        XCTAssertNoThrow(try session.start())
        XCTAssertFalse(session.micCaptureGaveUp)
        let mic = try XCTUnwrap(handler())
        factory.sessions[0].release()
        settle(mic)
        settle(mic)
        XCTAssertTrue(mic.isRecording)
        factory.sessions[1].deliver()

        XCTAssertEqual(received.withLock { $0 }, 1)
        XCTAssertNil(session.stop().micAudioFileURL)
    }

    /// The give-up lands in the recording's event log when it happens, at
    /// the end of the window for a late return, not at the deadline.
    func testATimedOutFirstStartIsRecordedAsAMicrophoneGiveUp() throws {
        let clock = ManualMainClock()
        let (session, factory, _, _) = makeRecoveringSession(clock: clock)
        defer { factory.sessions.forEach { $0.release() } }

        try session.start()
        XCTAssertEqual(session.captureEvents.events.map(\.detail), [], "not lost while it may still recover")
        clock.advance(by: MicCaptureHandler.firstStartLateReturnWindow)
        _ = session.stop()

        let events = session.captureEvents.events
        XCTAssertEqual(events.map(\.detail), [.giveUp])
        XCTAssertEqual(events.map(\.channel), [.mic])
        XCTAssertEqual(events.map(\.trackSeconds), [0], "nothing was written")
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
}
