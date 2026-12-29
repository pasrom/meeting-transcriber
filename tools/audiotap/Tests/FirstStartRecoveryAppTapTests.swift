@testable import AudioTapLib
@preconcurrency import AVFoundation
import os
import XCTest

/// The recovery of an overdue first start (issue #1092) against the app tap
/// that is installed when it wants to open the input. Opening it under a tap
/// that has not run its first cycle is what left that tap silent in issue
/// #693, so a buffer of a tap that was replaced since says nothing.
///
/// The app capture is the real one on taps that touch no HAL; `deliver` stands
/// in for the IOProc, which ends in the same call.
@available(macOS 14.2, *)
@MainActor
final class FirstStartRecoveryAppTapTests: XCTestCase {
    private struct Rig {
        let clock = ManualMainClock()
        let microphones = ScriptedSessionFactory()
        let taps = ScriptedAppAttempt()
        let built = OSAllocatedUnfairLock<[AppTapSession]>(initialState: [])
        let session: AudioCaptureSession
        let micURL: URL
        let mic: () -> MicCaptureHandler?

        @MainActor
        init() {
            let dir = FileManager.default.temporaryDirectory
            let stem = UUID().uuidString
            micURL = dir.appendingPathComponent("recovery-tap-\(stem)_mic.wav")
            let config = AudioCaptureConfiguration(
                pids: [1], appOutputURL: dir.appendingPathComponent("recovery-tap-\(stem)_app16k_raw.tmp"),
                micOutputURL: micURL, sampleRate: 48000, channels: 2,
            )
            taps.build = { [built] before in
                let hal = AppTapSessionHAL(
                    stopDevice: { _, _ in }, destroyIOProc: { _, _ in }, destroyAggregate: { _ in }, destroyTap: { _ in },
                )
                let tap = AppTapSession(tapID: AudioObjectID(before + 1), hal: hal) {}
                tap.attach(aggregateID: AudioObjectID(before + 101), resolvedSampleRate: 48000)
                built.withLock { $0.append(tap) }
                return tap
            }
            var latest: MicCaptureHandler?
            mic = { latest }
            let make: () -> any MicEngineSessionProviding = { [microphones] in microphones.make() }
            let makeHandler: (URL?, CaptureEventLog) -> MicCaptureHandler = { [microphones, clock] url, log in
                let handler = MicCaptureHandler(
                    outputURL: url, sessionFactory: make, scheduleOnMain: clock.scheduler, clock: clock.reading,
                    awaitFirstStart: { done, _ in
                        // Only the very first engine wedges.
                        guard microphones.sessions.count == 1, microphones.sessions[0].shouldWedge else {
                            done.wait()
                            return true
                        }
                        _ = XCTWaiter().wait(for: [microphones.sessions[0].entered], timeout: 5)
                        return false
                    }, eventLog: log,
                )
                latest = handler
                return handler
            }
            microphones.scriptFirst { $0.shouldWedge = true }
            session = AudioCaptureSession(
                config, appAttemptBody: { [taps] in try taps.run() }, micSessionFactory: nil,
                micHandlerFactory: makeHandler,
            )
        }
    }

    private var rigs: [Rig] = []

    override func setUp() {
        super.setUp()
        rigs = []
    }

    override func tearDown() {
        for rig in rigs {
            rig.microphones.sessions.forEach { $0.release() }
            rig.taps.release()
            try? FileManager.default.removeItem(at: rig.micURL)
        }
        rigs = []
        super.tearDown()
    }

    private func makeStartedRig() throws -> (Rig, AppAudioCapture, MicCaptureHandler) {
        let rig = Rig()
        rigs.append(rig)
        try rig.session.start()
        let app = try XCTUnwrap(rig.session.appCapture)
        app.deviceChangeCoordinator = OutputDeviceChangeCoordinator(initialRestartDelay: 0.01)
        return try (rig, app, XCTUnwrap(rig.mic()))
    }

    /// One buffer of the tap built as number `index`, off the main queue as
    /// its IOProc runs.
    private func deliver(_ index: Int, of rig: Rig, to app: AppAudioCapture) {
        let tap = rig.built.withLock { $0[index] }
        DispatchQueue(label: "test.ioproc").sync { app.noteBuffer(from: tap, arrivedAt: mach_absolute_time(), hasAudio: true) }
    }

    /// The default output changes, and the tap for the new one is installed.
    private func replaceTheTap(of rig: Rig, _ app: AppAudioCapture) {
        let before = rig.taps.starts
        app.handleOutputDeviceChanged()
        waitUntil { rig.taps.starts == before + 1 && app.isRunning }
    }

    private func waitUntil(_ condition: () -> Bool, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.005))
        }
        XCTAssertTrue(condition(), "timed out waiting", line: line)
    }

    private func poll(_ rig: Rig, _ mic: MicCaptureHandler) {
        rig.clock.advance(by: MicCaptureHandler.recoveryGatePollInterval)
        settle(mic)
    }

    /// The production gate asks the app capture the session started.
    func testTheRecoveryWaitsForTheSessionsOwnAppTap() throws {
        let (rig, app, mic) = try makeStartedRig()
        rig.microphones.sessions[0].release()
        settle(mic)
        settle(mic)
        rig.clock.advance(by: 1)
        settle(mic)
        XCTAssertEqual(rig.microphones.sessions.count, 1, "the app tap has delivered nothing yet")

        deliver(0, of: rig, to: app)
        poll(rig, mic)
        XCTAssertTrue(mic.isRecording)
        _ = rig.session.stop()
    }

    func testABufferOfAReplacedTapDoesNotOpenTheMicrophone() throws {
        let (rig, app, mic) = try makeStartedRig()
        deliver(0, of: rig, to: app)
        let firstFrame = app.appFirstFrameTime
        XCTAssertNotEqual(firstFrame, 0)
        replaceTheTap(of: rig, app)

        rig.microphones.sessions[0].release()
        settle(mic)
        settle(mic)
        XCTAssertEqual(rig.microphones.sessions.count, 1, "the tap in place has not run a cycle yet")
        // A callback of the old tap that was still on its way.
        deliver(0, of: rig, to: app)
        poll(rig, mic)
        XCTAssertEqual(rig.microphones.sessions.count, 1, "nor does a late buffer of the old one count for it")

        deliver(1, of: rig, to: app)
        poll(rig, mic)
        XCTAssertTrue(mic.isRecording)
        XCTAssertEqual(rig.microphones.sessions.count, 2)
        XCTAssertEqual(app.appFirstFrameTime, firstFrame, "the track still starts at the recording's first buffer")
        _ = rig.session.stop()
    }

    /// The recovery opened the input once and failed; the tap was replaced
    /// during the backoff, as a headset's profile switch does.
    func testARetryOfTheRecoveryWaitsForTheTapInPlaceToo() throws {
        let (rig, app, mic) = try makeStartedRig()
        rig.microphones.script([{ $0.throwsOnInstallTap = true }])
        deliver(0, of: rig, to: app)
        rig.microphones.sessions[0].release()
        settle(mic)
        settle(mic)
        XCTAssertEqual(rig.microphones.sessions.count, 2, "precondition: the recovery ran and failed")
        XCTAssertFalse(mic.isRecording)
        replaceTheTap(of: rig, app)

        rig.clock.advance(by: CaptureRestartRetryPolicy.baseBackoff + 1)
        settle(mic)
        XCTAssertEqual(rig.microphones.sessions.count, 2, "no retry under a tap that has not run a cycle")

        deliver(1, of: rig, to: app)
        poll(rig, mic)
        XCTAssertTrue(mic.isRecording)
        XCTAssertEqual(rig.microphones.sessions.count, 3)
        _ = rig.session.stop()
    }

    /// The retry's wait has the bound of the first one, counted afresh, and
    /// ends the same way.
    func testARetryThatWaitsInVainIsGivenUp() throws {
        let (rig, app, mic) = try makeStartedRig()
        rig.microphones.script([{ $0.throwsOnInstallTap = true }])
        rig.microphones.sessions[0].release()
        settle(mic)
        settle(mic)
        rig.clock.advance(by: MicCaptureHandler.recoveryGateTimeout - 5)
        deliver(0, of: rig, to: app)
        poll(rig, mic)
        XCTAssertEqual(rig.microphones.sessions.count, 2, "precondition: the recovery waited, ran and failed")
        replaceTheTap(of: rig, app)

        rig.clock.advance(by: CaptureRestartRetryPolicy.baseBackoff + MicCaptureHandler.recoveryGateTimeout - 1)
        XCTAssertFalse(rig.session.micCaptureGaveUp)
        rig.clock.advance(by: 2)
        XCTAssertTrue(rig.session.micCaptureGaveUp)
        XCTAssertEqual(rig.clock.pendingCount, 0)
        deliver(1, of: rig, to: app)
        rig.clock.advance(by: 60)
        settle(mic)
        XCTAssertEqual(rig.microphones.sessions.count, 2, "given up for good")
        XCTAssertNil(rig.session.stop().micAudioFileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.micURL.path))
    }

    /// The recovery made its file and hangs writing the silence it owes. No
    /// recording has that track, so nobody may be made to wait for it.
    func testAStopDuringTheRecoverysSilenceLeavesNothingUnfinished() throws {
        let (rig, app, mic) = try makeStartedRig()
        mic.bridgeGate.stopWait = 0.05
        let parked = TestFlag()
        let goOn = DispatchSemaphore(value: 0)
        defer { goOn.signal() }
        mic.bridgeGate.beforeChunk = {
            parked.set()
            _ = goOn.wait(timeout: .now() + 10)
        }
        Thread.sleep(forTimeInterval: 0.1)
        deliver(0, of: rig, to: app)
        rig.microphones.sessions[0].release()
        waitUntil { parked.isSet }

        let result = rig.session.stop()

        XCTAssertNil(result.micAudioFileURL)
        XCTAssertTrue(result.unfinishedTracks.isEmpty)
        XCTAssertFalse(UnfinishedTrack.includes(rig.micURL))
        XCTAssertFalse(FileManager.default.fileExists(atPath: rig.micURL.path))
    }

    func testAStopWhileTheRetryWaitsForTheTapEndsIt() throws {
        let (rig, app, mic) = try makeStartedRig()
        rig.microphones.script([{ $0.throwsOnInstallTap = true }])
        deliver(0, of: rig, to: app)
        rig.microphones.sessions[0].release()
        settle(mic)
        settle(mic)
        replaceTheTap(of: rig, app)
        rig.clock.advance(by: CaptureRestartRetryPolicy.baseBackoff + 1)
        _ = rig.session.stop()
        rig.clock.advance(by: 60)
        settle(mic)

        XCTAssertEqual(rig.microphones.sessions.count, 2)
        XCTAssertEqual(rig.clock.pendingCount, 0)
        XCTAssertFalse(rig.session.micCaptureGaveUp, "a stopped recording lost nothing")
    }

    /// Without an app tap left there is none to protect, and the microphone
    /// is all the recording can still get.
    func testAnAppTrackThatWasGivenUpNoLongerHoldsTheMicrophoneBack() throws {
        let (rig, app, mic) = try makeStartedRig()
        app.deviceChangeCoordinator = OutputDeviceChangeCoordinator(initialRestartDelay: 0.01) { _ in .giveUp }
        rig.taps.shouldFail = true
        app.handleOutputDeviceChanged()
        waitUntil { rig.session.appCaptureGaveUp }

        rig.microphones.sessions[0].release()
        settle(mic)
        settle(mic)
        XCTAssertTrue(mic.isRecording)
        _ = rig.session.stop()
    }

    /// Only the recovery waits: once the microphone records, a device change
    /// restarts it at once, whatever the app tap does.
    func testAnOrdinaryRestartAfterTheRecoveryWaitsForNoTap() throws {
        let (rig, app, mic) = try makeStartedRig()
        deliver(0, of: rig, to: app)
        rig.microphones.sessions[0].release()
        settle(mic)
        settle(mic)
        XCTAssertTrue(mic.isRecording)
        replaceTheTap(of: rig, app)

        rig.microphones.script([{ $0.throwsOnInstallTap = true }])
        mic.handleDeviceChange()
        settle(mic)
        XCTAssertEqual(rig.microphones.sessions.count, 3)
        rig.clock.advance(by: CaptureRestartRetryPolicy.baseBackoff)
        settle(mic)
        XCTAssertEqual(rig.microphones.sessions.count, 4, "nor does its retry")
        XCTAssertTrue(mic.isRecording)
        _ = rig.session.stop()
    }

    /// What the first recording learned about its microphone is not the
    /// second's: its start is on time, so its track counts, and nothing the
    /// first one reported is reported of it.
    func testASecondRecordingWithTheSameSessionKeepsItsMicrophoneTrack() throws {
        let (rig, app, mic) = try makeStartedRig()
        app.onGiveUp?()
        app.onSilentTrackWatchdogGaveUp?()
        mic.onDeliveryUnrecovered?()
        mic.onStall?(MicStallDetails())
        mic.onGiveUp?()
        XCTAssertTrue(rig.session.micCaptureStartTimedOut)
        XCTAssertTrue(rig.session.micCaptureGaveUp)
        XCTAssertTrue(rig.session.appCaptureGaveUp)
        XCTAssertTrue(rig.session.appSilentTrackWatchdogGaveUp)
        XCTAssertTrue(rig.session.micDeliveryUnrecovered)
        XCTAssertEqual(rig.session.micCaptureStall.count, 1)
        XCTAssertNil(rig.session.stop().micAudioFileURL, "precondition: the first recording had no microphone")
        rig.microphones.sessions[0].release()

        try rig.session.start()
        XCTAssertFalse(rig.session.micCaptureStartTimedOut)
        XCTAssertFalse(rig.session.micCaptureGaveUp)
        XCTAssertFalse(rig.session.appCaptureGaveUp)
        XCTAssertFalse(rig.session.appSilentTrackWatchdogGaveUp)
        XCTAssertFalse(rig.session.micDeliveryUnrecovered)
        XCTAssertEqual(rig.session.micCaptureStall, MicCaptureStall())
        try XCTUnwrap(rig.microphones.sessions.last).deliver()
        XCTAssertEqual(rig.session.stop().micAudioFileURL, rig.micURL)
        XCTAssertGreaterThan(try AVAudioFile(forReading: rig.micURL).length, 0)
    }

    /// The recovered track begins at the capture's start and the app track at
    /// its first buffer, so the delay is negative and exactly that long.
    func testTheRecoveredTracksDelayRunsFromTheCapturesStartToTheAppsFirstBuffer() throws {
        let (rig, app, mic) = try makeStartedRig()
        Thread.sleep(forTimeInterval: 0.3)
        deliver(0, of: rig, to: app)
        rig.microphones.sessions[0].release()
        settle(mic)
        settle(mic)
        XCTAssertNil(rig.session.measuredMicDelay, "only the app track has begun")
        try XCTUnwrap(rig.microphones.sessions.last).deliver()
        let whileRunning = rig.session.measuredMicDelay

        let expected = machTicksToSeconds(mic.captureStartTicks) - machTicksToSeconds(app.appFirstFrameTime)
        let result = rig.session.stop()
        XCTAssertLessThanOrEqual(expected, -0.3, "precondition: the microphone's track begins first")
        XCTAssertEqual(result.micDelay, expected, accuracy: 0.001)
        XCTAssertEqual(whileRunning, result.micDelay, "what a crash would have to go by")
    }
}
