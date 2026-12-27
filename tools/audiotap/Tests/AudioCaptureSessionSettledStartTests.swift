@testable import AudioTapLib
@preconcurrency import AVFoundation
import CoreAudio
import os
import XCTest

/// `AudioCaptureSession.start()` with a Bluetooth headset (issue #693): when
/// the app tap is built, and that nobody else waits for it. The microphone,
/// the tap and the output device are all stand-ins.
@available(macOS 14.2, *)
@MainActor
final class AudioCaptureSessionSettledStartTests: XCTestCase {
    /// The default output as a test scripts it.
    private final class FakeOutput: Sendable {
        private struct State {
            var reading: OutputRouteReading
            var reads = 0
            var readsOnMain = 0
        }

        private let state: OSAllocatedUnfairLock<State>
        /// Holds every read off the main queue, as a stuck audio server would.
        let wedged = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)

        init(rate: Int, transport: UInt32) {
            state = OSAllocatedUnfairLock(initialState: State(reading: OutputRouteReading(
                deviceID: 7, transport: transport, nominalRate: rate, streamRate: rate,
            )))
        }

        var reads: Int {
            state.withLock { $0.reads }
        }

        var readsOnMain: Int {
            state.withLock { $0.readsOnMain }
        }

        func setRate(_ rate: Int) {
            state.withLock { ($0.reading.nominalRate, $0.reading.streamRate) = (rate, rate) }
        }

        func read() -> OutputRouteReading {
            let onMain = Thread.isMainThread
            if !onMain, wedged.withLock({ $0 }) { release.wait() }
            return state.withLock { current in
                current.reads += 1
                if onMain { current.readsOnMain += 1 }
                return current.reading
            }
        }
    }

    private struct Rig {
        let session: AudioCaptureSession
        let mic: ScriptedMicSession
        let taps: ScriptedAppAttempt
        let output: FakeOutput
        let appURL: URL
        let destroyed: OSAllocatedUnfairLock<Int>
    }

    private static let bluetooth = kAudioDeviceTransportTypeBluetooth
    private static let builtIn = kAudioDeviceTransportTypeBuiltIn
    /// The production proportions, ten times faster but for the bound, which a
    /// test that is not about it must not run into on a busy machine.
    private static let fast = OutputRouteSettle.Limits(callRate: 0.05, musicRate: 0.4, bound: 10, poll: 0.005)
    private var cleanUps: [() -> Void] = []

    override func setUp() {
        super.setUp()
        cleanUps = []
    }

    override func tearDown() {
        cleanUps.forEach { $0() }
        cleanUps = []
        super.tearDown()
    }

    private func makeRig(
        input: UInt32 = bluetooth, output transport: UInt32 = bluetooth, rate: Int = 44100,
        recordsApp: Bool = true, recordsMic: Bool = true, micOverdue: Bool = false,
        limits: OutputRouteSettle.Limits = fast,
    ) -> Rig {
        let dir = FileManager.default.temporaryDirectory
        let stem = UUID().uuidString
        let appURL = dir.appendingPathComponent("settled-start-\(stem)_app16k_raw.tmp")
        let micURL = dir.appendingPathComponent("settled-start-\(stem)_mic.wav")
        let mic = ScriptedMicSession()
        mic.reportedInputDevice = MicInputDevice(uid: nil, name: nil, transportType: input, inputVolume: nil)
        let output = FakeOutput(rate: rate, transport: transport)
        let taps = ScriptedAppAttempt()
        let destroyed = OSAllocatedUnfairLock(initialState: 0)
        taps.build = { before in
            let hal = AppTapSessionHAL(
                stopDevice: { _, _ in }, destroyIOProc: { _, _ in }, destroyAggregate: { _ in },
                destroyTap: { _ in destroyed.withLock { $0 += 1 } },
            )
            let tap = AppTapSession(tapID: AudioObjectID(before + 1), hal: hal) {}
            tap.attach(aggregateID: AudioObjectID(before + 101), resolvedSampleRate: 16000)
            return tap
        }
        let session = AudioCaptureSession(
            AudioCaptureConfiguration(
                pids: [1], appOutputURL: recordsApp ? appURL : nil, micOutputURL: recordsMic ? micURL : nil,
                sampleRate: 48000, channels: 2,
            ),
            appAttemptBody: nil,
            micSessionFactory: nil,
            micHandlerFactory: { url, log in
                MicCaptureHandler(
                    outputURL: url, sessionFactory: { mic },
                    awaitFirstStart: { done, _ in
                        if micOverdue { return false }
                        done.wait()
                        return true
                    }, eventLog: log,
                )
            },
            appCaptureFactory: { fd, log in
                AppAudioCapture(
                    pids: [1], outputFileDescriptor: fd, attemptBody: { try taps.run() }, eventLog: log,
                    outputRoute: OutputRouteSource(limits: limits) { output.read() },
                )
            },
        )
        mic.shouldWedge = micOverdue
        cleanUps.append {
            mic.release()
            taps.release()
            output.wedged.withLock { $0 = false }
            output.release.signal()
            _ = session.stop()
            try? FileManager.default.removeItem(at: appURL)
            try? FileManager.default.removeItem(at: micURL)
        }
        return Rig(session: session, mic: mic, taps: taps, output: output, appURL: appURL, destroyed: destroyed)
    }

    private func run(for seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func waitUntil(_ what: String, line: UInt = #line, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(10)
        while !condition(), Date() < deadline { run(for: 0.005) }
        XCTAssertTrue(condition(), "never came: \(what)", line: line)
    }

    /// The order: microphone, the headset's switch, tap. A block of the
    /// microphone in between changes nothing, since the first one can come
    /// before the switch.
    func testWithAHeadsetTheTapIsBuiltOnlyAfterTheOutputSwitched() {
        let rig = makeRig(limits: .init(callRate: 0.05, musicRate: 30, bound: 60, poll: 0.005))

        XCTAssertNoThrow(try rig.session.start())
        XCTAssertEqual(rig.mic.starts, 1, "the microphone is open")
        rig.mic.deliver()
        run(for: 0.3)
        XCTAssertEqual(rig.taps.starts, 0, "built while the output was still at its music rate")
        // A device change now is what the wait is for, not a second attempt.
        rig.session.appCapture?.handleOutputDeviceChanged()
        XCTAssertEqual(rig.session.appCapture?.isRunning, false, "callbacks let through before a tap is installed")

        rig.output.setRate(16000)
        waitUntil("the tap") { rig.session.appCapture?.tapSession != nil }
        XCTAssertEqual(rig.taps.starts, 1)
        XCTAssertEqual(rig.session.appCapture?.actualSampleRate, 16000)
        XCTAssertEqual(rig.session.appCapture?.isRunning, true)
        run(for: 0.7)
        XCTAssertEqual(rig.taps.starts, 1, "the change during the wait launched a restart of its own")
    }

    /// Neither a microphone without a block nor an output that never settles
    /// holds the app track up for longer than the bound.
    func testTheBoundBuildsTheTapAnyway() {
        let rig = makeRig(limits: .init(callRate: 0.05, musicRate: 30, bound: 0.3, poll: 0.005))

        XCTAssertNoThrow(try rig.session.start())

        waitUntil("the tap") { rig.taps.starts == 1 }
    }

    /// An output that is read but never settles ends the wait with what it
    /// read, which is what the log line is for.
    func testTheBoundReportsTheLastReading() throws {
        let output = FakeOutput(rate: 44100, transport: Self.bluetooth)
        let outcome = OSAllocatedUnfairLock<OutputRouteWait.Outcome?>(initialState: nil)
        let source = OutputRouteSource(limits: .init(callRate: 0.05, musicRate: 30, bound: 0.1, poll: 0.5)) { output.read() }
        let wait = OutputRouteWait(source) { result in outcome.withLock { $0 = result } }

        waitUntil("the end of the wait") { outcome.withLock { $0 } != nil }

        withExtendedLifetime(wait) {}
        let end = try XCTUnwrap(outcome.withLock { $0 })
        XCTAssertEqual(end.verdict, .timedOut)
        XCTAssertEqual(end.reading?.nominalRate, 44100)
    }

    /// The reads go to an audio server that may stop answering (issue #588).
    func testAReadThatNeverReturnsDoesNotHoldTheTapPastTheBound() {
        let rig = makeRig(limits: .init(callRate: 0.05, musicRate: 30, bound: 0.3, poll: 0.005))
        rig.output.wedged.withLock { $0 = true }

        XCTAssertNoThrow(try rig.session.start())

        waitUntil("the tap") { rig.taps.starts == 1 }
    }

    /// `start()` runs on the main thread, and so does the stop a user asks
    /// for: a wait inside `start()` would hold both.
    func testTheWaitIsNotOnTheMainThread() {
        let rig = makeRig(limits: .init(callRate: 0.05, musicRate: 30, bound: 60, poll: 0.005))

        XCTAssertNoThrow(try rig.session.start())
        waitUntil("the wait reading the output") { rig.output.reads > 5 }

        XCTAssertEqual(rig.output.readsOnMain, 1, "the one read that decides whether to wait")
    }

    /// A stop ends the wait itself: the output is not read any more. That no
    /// tap follows is the arbiter's doing as well, so it proves less.
    func testAStopEndsTheWait() {
        let rig = makeRig(limits: .init(callRate: 0.05, musicRate: 0.4, bound: 0.5, poll: 0.005))
        XCTAssertNoThrow(try rig.session.start())
        // Held past the stop, which lets go of it: its end would end the wait as well.
        let capture = rig.session.appCapture
        defer { withExtendedLifetime(capture) {} }

        let result = rig.session.stop()

        XCTAssertNotNil(result.micAudioFileURL)
        XCTAssertEqual(result.micDelay, 0, "no app track to be offset from")
        run(for: 0.05)
        let reads = rig.output.reads
        run(for: 1)
        XCTAssertEqual(rig.output.reads, reads, "the output was still being read after the stop")
        XCTAssertEqual(rig.taps.starts, 0, "a tap was built after the stop")
    }

    /// The attempt itself is running when the stop comes: what it builds is
    /// given back, not installed.
    func testAStopWhileTheTapIsBeingBuiltGivesItBack() {
        let rig = makeRig(rate: 16000)
        rig.taps.shouldWedge = true
        // Built inside `start()`, it would block this thread for good.
        DispatchQueue.global().asyncAfter(deadline: .now() + 8) { [taps = rig.taps] in taps.release() }
        XCTAssertNoThrow(try rig.session.start())
        wait(for: [rig.taps.entered], timeout: 10)

        _ = rig.session.stop()
        rig.taps.release()

        waitUntil("the tap given back") { rig.destroyed.withLock { $0 } == 1 }
    }

    /// `start()` has returned by the time the tap fails, so nothing throws:
    /// it is retried like a restart.
    func testATapThatFailsAfterTheWaitIsRetried() {
        let rig = makeRig(rate: 16000)
        rig.taps.failuresLeft = 1

        XCTAssertNoThrow(try rig.session.start())

        waitUntil("the tap") { rig.session.appCapture?.tapSession != nil }
        XCTAssertEqual(rig.taps.starts, 2)
        XCTAssertFalse(rig.session.appCaptureGaveUp)
    }

    func testATapThatKeepsFailingIsReportedAsLost() {
        let rig = makeRig(rate: 16000)
        rig.taps.shouldFail = true
        XCTAssertNoThrow(try rig.session.start())
        rig.session.appCapture?.deviceChangeCoordinator = {
            var coordinator = OutputDeviceChangeCoordinator { $0 < 1 ? .retry(afterSeconds: 0.01) : .giveUp }
            _ = coordinator.handle(.startDeferred)
            return coordinator
        }()

        waitUntil("the give-up") { rig.session.appCaptureGaveUp }
        XCTAssertEqual(rig.taps.starts, 2)
        XCTAssertEqual(rig.session.appCapture?.isRunning, false)
        XCTAssertEqual(
            rig.session.appCaptureStartFailure, .error(MicCaptureError.noInputDevice.localizedDescription),
            "what the attempt said, for the notice",
        )

        _ = rig.session.stop()
        rig.taps.shouldFail = false
        XCTAssertNoThrow(try rig.session.start())
        XCTAssertNil(rig.session.appCaptureStartFailure, "the last recording's")
    }

    /// The first tap may be waiting for the user to answer macOS. Slower than
    /// a restart's deadline is no reason to lose the track: what came back
    /// late is given back and one built anew takes its place.
    func testAFirstTapPastTheDeadlineIsReplacedOnceItComesBack() {
        let rig = makeRig(rate: 16000)
        rig.taps.shouldWedge = true
        XCTAssertNoThrow(try rig.session.start())
        wait(for: [rig.taps.entered], timeout: 10)
        run(for: RestartArbiter.attemptTimeout + 0.5)
        XCTAssertFalse(rig.session.appCaptureGaveUp, "given up at the deadline of a restart")

        rig.taps.shouldWedge = false
        rig.taps.release()

        waitUntil("the second tap") { rig.session.appCapture?.tapSession != nil }
        XCTAssertEqual(rig.taps.starts, 2)
        XCTAssertEqual(rig.destroyed.withLock { $0 }, 1, "the late one was kept beside it")
        XCTAssertEqual(rig.session.appCapture?.isRunning, true)
        XCTAssertNil(rig.session.appCapture?.startFailure)
    }

    /// One that never comes back is reported, as a start that got no answer.
    func testAFirstTapThatStaysOutIsReportedAsLost() {
        let rig = makeRig(rate: 16000)
        rig.taps.shouldWedge = true
        XCTAssertNoThrow(try rig.session.start())
        rig.session.appCapture?.lateFirstTapWindow = 0.2

        waitUntil("the give-up") { rig.session.appCaptureGaveUp }
        XCTAssertEqual(rig.session.appCaptureStartFailure, .noAnswer)
        rig.taps.release()
        waitUntil("the tap given back") { rig.destroyed.withLock { $0 } == 1 }
        XCTAssertNil(rig.session.appCapture?.tapSession)
    }

    /// Once a tap was up, a give-up is a restart's and has no start to blame.
    func testAGiveUpAfterTheFirstTapIsNotAFailedStart() {
        let rig = makeRig(rate: 16000)
        XCTAssertNoThrow(try rig.session.start())
        waitUntil("the tap") { rig.session.appCapture?.tapSession != nil }
        rig.taps.shouldFail = true
        rig.session.appCapture?.deviceChangeCoordinator = OutputDeviceChangeCoordinator(initialRestartDelay: 0.01) { _ in .giveUp }
        rig.session.appCapture?.handleOutputDeviceChanged()

        waitUntil("the give-up") { rig.session.appCaptureGaveUp }
        XCTAssertNil(rig.session.appCaptureStartFailure)
    }

    /// An app without any process to tap fails the start with a headset too.
    func testAnAppWithoutAProcessStillFailsTheStart() {
        let output = FakeOutput(rate: 44100, transport: Self.bluetooth)
        var hal = AppTapBuildHAL.real
        hal.translate = { _ in nil }
        let capture = AppAudioCapture(
            pids: [1], outputFileDescriptor: nil, attemptBody: nil, buildHAL: hal,
            outputRoute: OutputRouteSource(limits: Self.fast) { output.read() },
        )

        XCTAssertThrowsError(try capture.start { Self.bluetooth })
        XCTAssertNil(capture.outputRouteWait)
    }

    /// Everything that has no switch to wait for builds its tap inside
    /// `start()`, as before, and a failure still throws from there.
    func testWithoutAHeadsetOnBothSidesTheTapIsBuiltAtOnce() throws {
        for (input, output) in [
            (Self.builtIn, Self.builtIn), (Self.builtIn, Self.bluetooth), (Self.bluetooth, Self.builtIn),
        ] {
            let rig = makeRig(input: input, output: output)
            try rig.session.start()
            XCTAssertEqual(rig.taps.starts, 1, "\(transportTypeName(input)) in, \(transportTypeName(output)) out")
            XCTAssertNotNil(rig.session.appCapture?.tapSession)
            XCTAssertLessThanOrEqual(rig.output.reads, 1, "nothing polls")

            let failing = makeRig(input: input, output: output)
            failing.taps.shouldFail = true
            XCTAssertThrowsError(try failing.session.start())
        }
    }

    func testAnAppOnlyRecordingWaitsForNothing() throws {
        let rig = makeRig(recordsMic: false)
        try rig.session.start()
        XCTAssertEqual(rig.taps.starts, 1)
    }

    func testAMicrophoneThatDidNotOpenIsNotWaitedFor() throws {
        let rig = makeRig()
        rig.mic.shouldThrow = true
        try rig.session.start()
        XCTAssertEqual(rig.taps.starts, 1)
    }

    /// Its input is not open, and the session is stuck in the call that would
    /// open it (issue #1092).
    func testAnOverdueMicrophoneIsNotWaitedFor() throws {
        let rig = makeRig(micOverdue: true)
        try rig.session.start()
        XCTAssertTrue(rig.session.micCaptureStartTimedOut)
        XCTAssertEqual(rig.taps.starts, 1)
    }

    func testAMicrophoneOnlyRecordingReadsNoOutput() throws {
        let rig = makeRig(recordsApp: false)
        try rig.session.start()
        run(for: 0.05)
        XCTAssertEqual(rig.output.reads, 0)
        XCTAssertEqual(rig.taps.starts, 0)
    }

    /// Production waits: a capture on the real tap has a source, one on a
    /// stand-in has none and reads nothing of the host.
    func testOnlyARealTapReadsTheHostsOutput() {
        XCTAssertNotNil(AppAudioCapture(pids: [1], outputFileDescriptor: nil).outputRoute)
        XCTAssertNil(AppAudioCapture(pids: [1], outputFileDescriptor: nil) { nil }.outputRoute)
        XCTAssertEqual(OutputRouteSource.real.limits, OutputRouteSettle.Limits())
    }
}
