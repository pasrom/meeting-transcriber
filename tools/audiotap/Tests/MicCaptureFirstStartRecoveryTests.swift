@testable import AudioTapLib
@preconcurrency import AVFoundation
import CoreAudio
import os
import XCTest

/// Recovery of a first start that missed its deadline and then came back
/// (issue #1092). In the field report the call came back 1.1 s after the
/// deadline and the microphone was lost for the whole 70-minute recording.
///
/// Each session is built fresh by a `ScriptedSessionFactory`, so the engine
/// that missed its deadline and the one the recovery brings up are told apart.
final class MicCaptureFirstStartRecoveryTests: XCTestCase {
    private var urls: [URL] = []
    private var factories: [ScriptedSessionFactory] = []

    override func setUp() {
        super.setUp()
        urls = []
        factories = []
    }

    override func tearDown() {
        for factory in factories {
            for session in factory.sessions {
                session.release()
            }
        }
        for url in urls {
            try? FileManager.default.removeItem(at: url)
        }
        factories = []
        urls = []
        super.tearDown()
    }

    /// A handler whose first session wedges and whose deadline passes once it
    /// is inside the wedging call.
    private func makeHandler(
        clock: ManualMainClock,
        reading: (@Sendable () -> TimeInterval)? = nil,
        registrar: DefaultInputListenerRegistrar = .system,
    ) -> (MicCaptureHandler, ScriptedSessionFactory, URL) {
        let factory = ScriptedSessionFactory()
        factories.append(factory)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("first-start-recovery-\(UUID().uuidString).wav")
        urls.append(url)
        let make: () -> any MicEngineSessionProviding = { factory.make() }
        let onceWedged: @Sendable (DispatchGroup, TimeInterval) -> Bool = { _, _ in
            let entered = factory.sessions[0].entered
            _ = XCTWaiter().wait(for: [entered], timeout: 5)
            return false
        }
        let handler = MicCaptureHandler(
            outputURL: url, sessionFactory: make,
            scheduleOnMain: clock.scheduler, clock: reading ?? clock.reading,
            awaitFirstStart: onceWedged, inputListenerRegistrar: registrar,
        )
        factory.sessions[0].shouldWedge = true
        return (handler, factory, url)
    }

    /// Release the wedged first start and let it come back, release its
    /// engine and launch the recovery, and let that be adopted.
    private func letTheFirstStartComeBack(_ handler: MicCaptureHandler, _ factory: ScriptedSessionFactory) {
        factory.sessions[0].release()
        settle(handler)
        settle(handler)
    }

    func testAFirstStartThatTimesOutAndReturnsRecoversOnAFreshSession() throws {
        let clock = ManualMainClock()
        let (handler, factory, _) = makeHandler(clock: clock)
        var gaveUp = 0
        handler.onGiveUp = { gaveUp += 1 }

        XCTAssertThrowsError(try handler.start())
        XCTAssertFalse(handler.isRecording)
        letTheFirstStartComeBack(handler, factory)

        XCTAssertTrue(handler.isRecording, "the recovery must be adopted")
        XCTAssertTrue(handler.recoveredFirstStart)
        XCTAssertEqual(factory.sessions.count, 2, "one recovery, on a fresh session")
        let late = factory.sessions[0]
        XCTAssertEqual(late.starts, 0, "the engine that missed its deadline must never open the input")
        XCTAssertEqual(late.teardowns, 1, "and is released")
        XCTAssertEqual(factory.sessions[1].starts, 1)
        XCTAssertNotNil(handler.configChangeObserver, "a recovered capture is watched like any other")
        XCTAssertEqual(gaveUp, 0, "a recovered microphone was never lost")
        handler.stop()
    }

    /// `start()` threw before it listened for a change of the default input,
    /// so the recovery has to: without it the recovered microphone would stay
    /// on a device the user switched away from.
    func testARecoveredCaptureFollowsAChangeOfTheDefaultInput() throws {
        let clock = ManualMainClock()
        let installed = OSAllocatedUnfairLock<AudioObjectPropertyListenerBlock?>(uncheckedState: nil)
        let registrar = DefaultInputListenerRegistrar(
            add: { listener in
                installed.withLockUnchecked { $0 = listener }
                return noErr
            },
            remove: { _ in installed.withLockUnchecked { $0 = nil } },
            readDefaultInputUID: { nil },
        )
        let (handler, factory, _) = makeHandler(clock: clock, registrar: registrar)
        factory.sessions[0].followsSystemDefaultInput = true
        factory.script([{ $0.followsSystemDefaultInput = true }])

        XCTAssertThrowsError(try handler.start())
        XCTAssertNil(installed.withLockUnchecked { $0 }, "a start that timed out listens for nothing yet")
        letTheFirstStartComeBack(handler, factory)
        let listener = try XCTUnwrap(installed.withLockUnchecked { $0 }, "a recovered capture must listen")
        var address = AudioObjectPropertyAddress()
        listener(1, &address)
        settle(handler)

        XCTAssertEqual(factory.sessions.count, 3, "the change restarts the recovered capture")
        XCTAssertTrue(handler.isRecording)
        handler.stop()
        XCTAssertNil(installed.withLockUnchecked { $0 })
    }

    /// The progress watch counts the time without audio from the recovery's
    /// launch. Counted from nothing, the whole budget would be spent at the
    /// first check, and a recovered engine that needs one rebuild would be
    /// released instead.
    func testARecoveredCaptureThatStaysSilentIsRebuiltBeforeItIsReleased() throws {
        let clock = ManualMainClock()
        let (handler, factory, _) = makeHandler(clock: clock)
        var stalls = 0
        handler.onStall = { _ in stalls += 1 }

        XCTAssertThrowsError(try handler.start())
        letTheFirstStartComeBack(handler, factory)
        XCTAssertTrue(handler.isRecording)
        clock.advance(by: MicCaptureProgressPolicy.firstBufferDeadline)
        settle(handler)

        XCTAssertEqual(stalls, 0)
        XCTAssertEqual(factory.sessions.count, 3, "one rebuild after the first deadline")
        XCTAssertTrue(handler.isRecording)
        handler.stop()
    }

    /// The missed time is silence at the start of the file, so the track
    /// begins where `firstFrameTime` says: the capture's start. Anchored at
    /// its first buffer instead, it would sit early by the whole wait.
    func testARecoveredTrackBeginsWithTheWaitAsSilence() throws {
        let clock = ManualMainClock()
        let (handler, factory, url) = makeHandler(clock: clock)

        XCTAssertThrowsError(try handler.start())
        let wait: TimeInterval = 0.5
        Thread.sleep(forTimeInterval: wait)
        letTheFirstStartComeBack(handler, factory)
        XCTAssertTrue(handler.isRecording)
        let presented = mach_absolute_time()
        factory.sessions[1].deliver(hostTime: presented)
        handler.stop()

        XCTAssertEqual(handler.firstFrameTime, handler.captureStartTicks, "the track's reported start is the capture's start")
        let file = try AVAudioFile(forReading: url)
        let seconds = Double(file.length) / file.processingFormat.sampleRate
        let waited = machTicksToSeconds(presented) - machTicksToSeconds(handler.captureStartTicks)
        XCTAssertGreaterThanOrEqual(waited, wait, "precondition")
        let buffer = 480.0 / 48000
        XCTAssertEqual(seconds, waited + buffer, accuracy: buffer, "the wait, once, and the buffer after it")
    }

    /// The silence is written before the recovery's engine starts, so its
    /// first buffer does not write up to 25 s of it in its callback.
    func testTheWaitIsInTheFileBeforeTheRecoveredEngineDelivers() throws {
        let clock = ManualMainClock()
        let (handler, factory, _) = makeHandler(clock: clock)

        XCTAssertThrowsError(try handler.start())
        let wait: TimeInterval = 0.5
        Thread.sleep(forTimeInterval: wait)
        letTheFirstStartComeBack(handler, factory)
        XCTAssertTrue(handler.isRecording)

        // No buffer was delivered yet, so all of this came from the attempt.
        let events = handler.eventLog.snapshot().events.map(\.detail)
        XCTAssertEqual(events.first, .restart(.firstStartRecovery))
        XCTAssertEqual(events.last, .engineStart(sampleRate: 48000))
        let silences = events.compactMap { if case let .silencePadding(seconds) = $0 { seconds } else { nil } }
        XCTAssertEqual(events.count, 3)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(silences.first), wait)
        handler.stop()
    }

    /// One that never comes back stays given up, and says so once its window
    /// has passed; nothing is reported lost before that.
    func testAFirstStartThatNeverReturnsRecoversNothing() throws {
        let clock = ManualMainClock()
        let (handler, factory, _) = makeHandler(clock: clock)
        var gaveUp = 0
        handler.onGiveUp = { gaveUp += 1 }

        XCTAssertThrowsError(try handler.start())
        XCTAssertEqual(gaveUp, 0, "it may still come back")
        clock.advance(by: MicCaptureHandler.firstStartLateReturnWindow)
        XCTAssertEqual(gaveUp, 1)

        letTheFirstStartComeBack(handler, factory)
        XCTAssertEqual(factory.sessions.count, 1, "a return after the window recovers nothing")
        XCTAssertEqual(factory.sessions[0].starts, 0)
        XCTAssertFalse(handler.isRecording)
        handler.stop()
    }

    func testAStopBeforeTheReturnRecoversNothing() throws {
        let clock = ManualMainClock()
        let (handler, factory, _) = makeHandler(clock: clock)

        XCTAssertThrowsError(try handler.start())
        handler.stop()
        letTheFirstStartComeBack(handler, factory)

        XCTAssertEqual(factory.sessions.count, 1)
        XCTAssertEqual(factory.sessions[0].starts, 0)
        XCTAssertFalse(handler.isRecording)
    }

    /// The recovery waits for its gate, the app track's first buffer in
    /// production (issue #693), and a stop while it waits ends it.
    func testTheRecoveryWaitsForItsGate() throws {
        let clock = ManualMainClock()
        let (handler, factory, _) = makeHandler(clock: clock)
        let open = OSAllocatedUnfairLock(initialState: false)
        handler.firstStartRecovery.mayLaunch = { open.withLock { $0 } }

        XCTAssertThrowsError(try handler.start())
        letTheFirstStartComeBack(handler, factory)
        XCTAssertEqual(factory.sessions.count, 1, "no attempt before the gate opens")
        clock.advance(by: 1)
        XCTAssertEqual(factory.sessions.count, 1)

        open.withLock { $0 = true }
        clock.advance(by: MicCaptureHandler.recoveryGatePollInterval)
        settle(handler)
        XCTAssertTrue(handler.isRecording)
        XCTAssertEqual(factory.sessions.count, 2)
        handler.stop()
    }

    func testAStopWhileTheRecoveryWaitsForItsGateEndsIt() throws {
        let clock = ManualMainClock()
        let (handler, factory, _) = makeHandler(clock: clock)
        handler.firstStartRecovery.mayLaunch = { false }

        XCTAssertThrowsError(try handler.start())
        letTheFirstStartComeBack(handler, factory)
        handler.stop()
        // Past the late-return window too: its timer was armed when the start
        // timed out and is still on the clock, where it does nothing.
        clock.advance(by: MicCaptureHandler.firstStartLateReturnWindow)

        XCTAssertEqual(factory.sessions.count, 1, "a stopped recording opens no microphone")
        XCTAssertEqual(clock.pendingCount, 0, "the gate's poll ends with the stop")
    }

    /// A gate that never opens, an app tap that never delivers: the wait
    /// ends in a give-up, once, and a gate that opens later opens nothing.
    func testARecoveryWhoseGateNeverOpensIsGivenUp() throws {
        let clock = ManualMainClock()
        let (handler, factory, _) = makeHandler(clock: clock)
        let open = OSAllocatedUnfairLock(initialState: false)
        handler.firstStartRecovery.mayLaunch = { open.withLock { $0 } }
        var gaveUp = 0
        handler.onGiveUp = { gaveUp += 1 }

        XCTAssertThrowsError(try handler.start())
        letTheFirstStartComeBack(handler, factory)
        clock.advance(by: MicCaptureHandler.recoveryGateTimeout - MicCaptureHandler.recoveryGatePollInterval)
        XCTAssertEqual(gaveUp, 0, "the app track may still deliver")
        clock.advance(by: 2 * MicCaptureHandler.recoveryGatePollInterval)
        XCTAssertEqual(gaveUp, 1, "a wait without a bound would never report the microphone lost")
        XCTAssertFalse(handler.firstStartMayRecover)
        XCTAssertEqual(handler.eventLog.snapshot().events.map(\.detail), [.giveUp])

        open.withLock { $0 = true }
        clock.advance(by: 60)
        settle(handler)
        XCTAssertEqual(factory.sessions.count, 1, "given up for good")
        XCTAssertEqual(clock.pendingCount, 0, "the poll ends with the give-up")
        XCTAssertEqual(gaveUp, 1)
        handler.stop()
    }

    /// A main queue held up past the bound, by a slow tap start say, finds
    /// both the bound passed and the gate open: the microphone is wanted, so
    /// the open gate wins.
    func testAGateThatOpenedWhileTheMainQueueWasHeldUpStillRecovers() throws {
        let held = OSAllocatedUnfairLock<TimeInterval>(initialState: 0)
        let clock = ManualMainClock()
        let reading: @Sendable () -> TimeInterval = { clock.now + held.withLock { $0 } }
        let (handler, factory, _) = makeHandler(clock: clock, reading: reading)
        let open = OSAllocatedUnfairLock(initialState: false)
        handler.firstStartRecovery.mayLaunch = { open.withLock { $0 } }
        var gaveUp = 0
        handler.onGiveUp = { gaveUp += 1 }

        XCTAssertThrowsError(try handler.start())
        letTheFirstStartComeBack(handler, factory)
        open.withLock { $0 = true }
        held.withLock { $0 = MicCaptureHandler.recoveryGateTimeout + 1 }
        clock.advance(by: MicCaptureHandler.recoveryGatePollInterval)
        settle(handler)

        XCTAssertTrue(handler.isRecording)
        XCTAssertEqual(gaveUp, 0)
        handler.stop()
    }

    /// The recovered track begins at the capture's start and the app track
    /// at its own first buffer. The recorder aligns the two for up to 30 s
    /// (`AudioMixer.maxMicDelay` in the app, not readable from here), so the
    /// longest wait that still recovers has to stay under it.
    func testTheLongestWaitStaysWithinWhatTheRecorderAligns() {
        let longest = RestartArbiter.attemptTimeout + MicCaptureHandler.firstStartReportGrace
            + MicCaptureHandler.firstStartLateReturnWindow + MicCaptureHandler.recoveryGateTimeout
        XCTAssertLessThan(longest, 30)
    }

    /// The late attempt got as far as creating the track's file. It removes
    /// it before the recovery starts, so the recovery's file is its own: the
    /// other way round the late attempt would delete the recovered track.
    func testALateAttemptsFileIsGoneBeforeTheRecoveryCreatesItsOwn() throws {
        let clock = ManualMainClock()
        let (handler, factory, url) = makeHandler(clock: clock)
        factory.sessions[0].shouldWedge = false
        factory.sessions[0].shouldWedgeInInstallTap = true
        let existedAtFileStep = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        handler.startSeams.beforeOutputFile = {
            existedAtFileStep.withLock { $0.append(FileManager.default.fileExists(atPath: url.path)) }
        }

        XCTAssertThrowsError(try handler.start())
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "precondition: the first attempt created it")
        letTheFirstStartComeBack(handler, factory)
        XCTAssertTrue(handler.isRecording)
        factory.sessions[1].deliver()
        handler.stop()

        XCTAssertEqual(existedAtFileStep.withLock { $0 }, [false, false])
        XCTAssertGreaterThan(try AVAudioFile(forReading: url).length, 0, "the recovered track is there")
    }

    /// The recovery was allowed to create the track's file, and the recording
    /// was stopped before it did. The file it creates afterwards belongs to
    /// no recording, so the attempt removes it.
    func testAFileTheRecoveryCreatesAfterAStopIsRemoved() throws {
        let clock = ManualMainClock()
        let (handler, factory, url) = makeHandler(clock: clock)
        let parked = DispatchSemaphore(value: 0)
        let proceed = DispatchSemaphore(value: 0)
        handler.startSeams.beforeOutputFile = {
            parked.signal()
            _ = proceed.wait(timeout: .now() + 5)
        }

        XCTAssertThrowsError(try handler.start())
        factory.sessions[0].release()
        settle(handler)
        XCTAssertEqual(parked.wait(timeout: .now() + 5), .success, "the recovery is at its file step")
        handler.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "precondition: not created before the stop")
        proceed.signal()
        settle(handler)

        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertNil(handler.outputFile, "nor kept open")
        XCTAssertEqual(factory.sessions[1].starts, 0, "and the input stays closed")
        XCTAssertEqual(factory.sessions[1].teardowns, 1)
    }

    /// Restricting the new file to its owner fails once and the attempt is
    /// retried. The retry must not find the unrestricted file already open.
    func testARetryAfterFailedPermissionsRecordsIntoAnOwnerOnlyFile() throws {
        let clock = ManualMainClock()
        let (handler, factory, url) = makeHandler(clock: clock)
        let production = handler.startSeams.restrictToOwner
        let calls = OSAllocatedUnfairLock(initialState: 0)
        handler.startSeams.restrictToOwner = { url in
            let isFirst = calls.withLock { count in
                count += 1
                return count == 1
            }
            if isFirst { throw CocoaError(.fileWriteNoPermission) }
            try production(url)
        }

        XCTAssertThrowsError(try handler.start())
        letTheFirstStartComeBack(handler, factory)
        XCTAssertFalse(handler.isRecording, "precondition: the first recovery attempt failed")
        XCTAssertNil(handler.outputFile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "no unrestricted file stays behind")

        clock.advance(by: CaptureRestartRetryPolicy.baseBackoff)
        settle(handler)
        XCTAssertTrue(handler.isRecording, "the retry must come up")
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        handler.stop()
    }

    /// The bound: a recovery that misses its own deadline gives the
    /// microphone up for good, and its late return recovers nothing more.
    func testARecoveryThatMissesItsDeadlineIsTheLastAttempt() throws {
        let clock = ManualMainClock()
        let (handler, factory, _) = makeHandler(clock: clock)
        factory.script([{ $0.shouldWedge = true }])
        var gaveUp = 0
        handler.onGiveUp = { gaveUp += 1 }

        XCTAssertThrowsError(try handler.start())
        factory.sessions[0].release()
        settle(handler)
        settle(handler, drainingRestartQueue: false)
        waitForSessions(factory, count: 2)
        // Arms the recovery's deadline on the clock.
        settle(handler, drainingRestartQueue: false)
        clock.advance(by: RestartArbiter.attemptTimeout)
        XCTAssertEqual(gaveUp, 1)

        factory.sessions[1].release()
        settle(handler)
        settle(handler)
        XCTAssertEqual(factory.sessions.count, 2, "no second recovery")
        XCTAssertFalse(handler.isRecording)
        handler.stop()
    }
}
