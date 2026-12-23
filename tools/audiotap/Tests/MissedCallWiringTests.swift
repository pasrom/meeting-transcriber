@testable import AudioTapLib
import CoreAudio
import os
import XCTest

/// The missed-call check wired into a real `AppAudioCapture` (issue #1148): the
/// probes `startCapture` arms ask it, with the opt-in watchdog off as on, and
/// the session's flag carries its answer until a buffer arrives. The probes are
/// armed and fired by hand, as in `SilentTrackWatchdogNoFirstBufferWiringTests`.
@available(macOS 14.2, *)
final class MissedCallWiringTests: XCTestCase {
    private typealias StandIns = SilentTrackWatchdogWiringTests

    private let app = TappedProcess(pid: 1, audioObjectID: 11)
    private let clock = ProbeClock()
    private let ages = OSAllocatedUnfairLock(initialState: ChannelSignalAges.unknown)
    /// How often the process list was walked.
    private let walks = OSAllocatedUnfairLock(initialState: 0)
    private let callRuns = OSAllocatedUnfairLock(initialState: true)

    private let daemonID = "com.example.daemon"

    /// Another process runs both while `callRuns`: an app's, or the daemon
    /// that carries the recorded app's own calls.
    private func makeCapture(watchdog: Bool = false, callIsOwnDaemon: Bool = false) -> AppAudioCapture {
        let call = AudioProcessObject(objectID: 90, pid: 9, bundleID: callIsOwnDaemon ? daemonID : "com.example.caller")
        var activity = CallActivityProbe()
        activity.objectIDs = { [walks, callRuns] in
            walks.withLock { $0 += 1 }
            return callRuns.withLock { $0 } ? [90] : []
        }
        activity.process = { _ in call }
        activity.isRunningInput = { .value($0 == 90) }
        activity.isRunningOutput = { .value($0 == 90) }
        activity.executablePath = { $0 == 9 ? "/Applications/Caller.app/Contents/MacOS/Caller" : nil }
        activity.responsiblePID = \.self
        let lookup = CallAudioProcessLookup(bundleIDs: [daemonID]) { [] }
        let state = StandIns.ProcessState()
        state.running = false
        let readAges: @Sendable () -> ChannelSignalAges = { [ages] in ages.withLock { $0 } }
        return AppAudioCapture(
            pids: [1], outputFileDescriptor: nil, attemptBody: { nil },
            callAudio: CallAudioProcessWatch(lookup: lookup),
            missedCall: MissedCallWatch(probe: activity),
            silentTrackDiagnostics: SilentTrackDiagnostics(
                probe: state.probe, sink: { _, _ in }, delayedWork: { [clock] in clock.arm($0, $1) },
            ),
            silentTrackWatchdog: watchdog,
            signalAgesOverride: readAges,
        )
    }

    /// Fires every armed probe, one after the other: they share the
    /// diagnostics' one-read-at-a-time guard, which skips an overlapping one.
    private func fireProbes(of capture: AppAudioCapture) {
        for item in clock.items {
            fire(item, of: capture)
        }
    }

    private func fire(_ item: DispatchWorkItem, of capture: AppAudioCapture) {
        do {
            item.perform()
            let done = expectation(description: "the probe's work is over")
            // Behind the probe on the same serial queue.
            func ask() {
                if !capture.silentTrackDiagnostics.probeAsync([], aggregateID: 0, reason: "", reportToSink: false, then: { _ in done.fulfill() }) {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { ask() }
                }
            }
            ask()
            wait(for: [done], timeout: 5)
        }
    }

    func testTheSecondReadingRaisesTheFlagWithTheWatchdogOffAsWellAsOn() {
        for watchdog in [false, true] {
            let capture = makeCapture(watchdog: watchdog)
            let before = clock.items.count
            capture.armNoBufferProbes([app], aggregateID: 8, schedule: .init(offsets: [5]))
            XCTAssertEqual(clock.items.count, before + 1)
            fireProbes(of: capture)
            XCTAssertEqual(capture.untappedCalls.count, 0, "one reading is not enough")

            capture.armNoBufferProbes([app], aggregateID: 8, schedule: .init(offsets: [5, 10]))
            fireProbes(of: capture)
            XCTAssertEqual(capture.untappedCalls.count, 1, "watchdog \(watchdog)")
        }
    }

    /// The other call ends after the last scheduled probe, and the recorded app
    /// then joins its own with a tap that delivers nothing (issue #693): only
    /// the rereads can take the warning back, and "no buffers" waits for that.
    func testTheEvidenceIsReadOnAfterTheLastProbe() throws {
        let capture = makeCapture()
        capture.armNoBufferProbes([app], aggregateID: 8, schedule: .init(offsets: [5, 10]))
        fireProbes(of: capture)
        XCTAssertEqual(capture.untappedCalls.count, 1)
        XCTAssertEqual(clock.delays, [5, 10, 40])

        try fire(XCTUnwrap(clock.items.last), of: capture)
        XCTAssertEqual(capture.untappedCalls.count, 1, "still there")
        XCTAssertEqual(clock.delays, [5, 10, 40, 40])

        callRuns.withLock { $0 = false }
        try fire(XCTUnwrap(clock.items.last), of: capture)
        XCTAssertEqual(capture.untappedCalls.count, 1, "one reading without it is not enough")
        try fire(XCTUnwrap(clock.items.last), of: capture)

        XCTAssertEqual(capture.untappedCalls.count, 0)
        XCTAssertEqual(clock.delays.count, 6, "and read on, since it can come back")
    }

    /// A call that begins between the probes at 20 and 30 seconds: the next one
    /// is at two minutes, after the "no buffers" report at 90 seconds. The
    /// reread 40 seconds on is before it.
    func testACallFirstSeenByTheLastEarlyProbeIsReportedByAReread() throws {
        let capture = makeCapture()
        callRuns.withLock { $0 = false }
        capture.armNoBufferProbes([app], aggregateID: 8, schedule: .init(offsets: [20, 30]))
        let probes = clock.items
        fire(probes[0], of: capture)
        XCTAssertEqual(clock.delays, [20, 30], "nothing suspected, nothing read again")
        callRuns.withLock { $0 = true }
        fire(probes[1], of: capture)
        XCTAssertEqual(capture.untappedCalls.count, 0, "one reading is not enough")
        XCTAssertEqual(clock.delays, [20, 30, 40])

        try fire(XCTUnwrap(clock.items.last), of: capture)

        XCTAssertEqual(capture.untappedCalls.count, 1)
    }

    /// It was only a suspicion, and it is over: so are the rereads.
    func testASuspicionThatEndsEndsTheRereads() throws {
        let capture = makeCapture()
        capture.armNoBufferProbes([app], aggregateID: 8, schedule: .init(offsets: [30]))
        fireProbes(of: capture)
        callRuns.withLock { $0 = false }

        try fire(XCTUnwrap(clock.items.last), of: capture)

        XCTAssertEqual(capture.untappedCalls.count, 0)
        XCTAssertEqual(clock.delays, [30, 40])
    }

    /// Over at the next probe already, with the reread still armed: what it was
    /// armed for is gone, so it reads nothing.
    func testARereadThatIsNoLongerWantedReadsNothing() throws {
        let capture = makeCapture()
        capture.armNoBufferProbes([app], aggregateID: 8, schedule: .init(offsets: [5, 10]))
        let probes = clock.items
        fire(probes[0], of: capture)
        XCTAssertEqual(clock.delays, [5, 10, 40])
        callRuns.withLock { $0 = false }
        fire(probes[1], of: capture)
        let before = walks.withLock { $0 }

        try fire(XCTUnwrap(clock.items.dropFirst(2).first), of: capture)

        XCTAssertEqual(walks.withLock { $0 }, before)
        XCTAssertEqual(clock.delays, [5, 10, 40])
    }

    /// Nearly every recording: nothing reported, nothing read again.
    func testWithoutAReportNothingIsReadAgain() {
        callRuns.withLock { $0 = false }
        let capture = makeCapture()
        capture.armNoBufferProbes([app], aggregateID: 8, schedule: .init(offsets: [5, 10]))
        fireProbes(of: capture)
        XCTAssertEqual(clock.delays, [5, 10])
    }

    func testTheFirstBufferCancelsTheReread() throws {
        let capture = makeCapture()
        capture.armNoBufferProbes([app], aggregateID: 8, schedule: .init(offsets: [5, 10]))
        fireProbes(of: capture)
        let before = walks.withLock { $0 }

        capture.silentTrackDiagnostics.cancelNoBufferProbes()
        XCTAssertTrue(try XCTUnwrap(clock.items.last).isCancelled)
        try fire(XCTUnwrap(clock.items.last), of: capture)

        XCTAssertEqual(walks.withLock { $0 }, before)
    }

    /// The daemon of a Phone recording that macOS refused in the tap, or that
    /// is not in it yet: "record that app instead" would name the app being
    /// recorded.
    func testTheRecordedAppsOwnDaemonIsNoOtherApp() {
        let capture = makeCapture(callIsOwnDaemon: true)
        capture.armNoBufferProbes([app], aggregateID: 8, schedule: .init(offsets: [5, 10]))
        fireProbes(of: capture)
        XCTAssertEqual(capture.untappedCalls.count, 0)
    }

    /// A tap rebuilt in the middle of a call is probed anew and may be silent,
    /// but the recording has the call.
    func testARecordingThatHasAudioIsNotAsked() {
        ages.withLock { $0 = ChannelSignalAges(secondsSinceLastBuffer: 40, secondsSinceLastEnergy: 40) }
        let capture = makeCapture()
        capture.armNoBufferProbes([app], aggregateID: 8, schedule: .init(offsets: [5, 10]))
        fireProbes(of: capture)
        XCTAssertEqual(walks.withLock { $0 }, 0)
        XCTAssertEqual(capture.untappedCalls.count, 0)
    }

    func testTheFirstBufferEndsIt() {
        let capture = makeCapture()
        capture.armNoBufferProbes([app], aggregateID: 8, schedule: .init(offsets: [5, 10]))
        fireProbes(of: capture)
        XCTAssertEqual(capture.untappedCalls.count, 1)

        ages.withLock { $0 = ChannelSignalAges(secondsSinceLastBuffer: 0, secondsSinceLastEnergy: nil) }

        XCTAssertEqual(capture.untappedCalls.count, 0)
    }

    /// The app reads the flag off the session. Lost there, the warning would
    /// exist in the log only.
    func testTheSessionPassesTheFlagOn() throws {
        let capture = makeCapture()
        let configuration = AudioCaptureConfiguration(
            pids: [1], appOutputURL: nil, micOutputURL: nil, sampleRate: 48000, channels: 2,
            appLiveSink: { _ in }, liveOnlyChannels: .app,
        )
        let makeCapture: (Int32?, CaptureEventLog) -> AppAudioCapture = { _, _ in capture }
        let session = AudioCaptureSession(
            configuration, appAttemptBody: nil, micSessionFactory: nil, appCaptureFactory: makeCapture,
        )
        XCTAssertEqual(session.appUntappedCalls, [])
        try session.start()
        defer { _ = session.stop() }
        capture.armNoBufferProbes([app], aggregateID: 8, schedule: .init(offsets: [5, 10]))
        fireProbes(of: capture)

        XCTAssertEqual(session.appUntappedCalls, [UntappedCall(appName: "Caller", bundleID: "com.example.caller")])
    }
}
