@testable import AudioTapLib
import CoreAudio
import os
import XCTest

/// Whatever macOS fails because the call audio process is in the tap must not
/// cost the recording (issue #1148): a start that throws takes the microphone's
/// track with it. The whole attempt runs, as `start()` and every restart run
/// it, on scripted HAL calls, so no tap or device is opened.
@available(macOS 14.2, *)
final class ProcessTapFallbackTests: XCTestCase {
    private enum Stage: CaseIterable {
        case tap, aggregate, ioProc, start
    }

    private static let ownPID: pid_t = 1
    private static let own = TappedProcess(pid: ownPID, audioObjectID: 10)
    private static let daemon = TappedProcess(pid: 9, audioObjectID: 90)
    private static let daemonID = "com.example.daemon"

    /// Stands in for the HAL. Taps, aggregates and registrations are numbered
    /// by attempt, so a leaked or doubly released one shows.
    private final class FakeHAL: Sendable {
        struct State {
            /// The object IDs each tap was asked for.
            var requests: [[AudioObjectID]] = []
            var released: [String] = []
            /// How many more failing builds there are; nil for no end.
            var failuresLeft: Int?
            /// The capture's clock, and what each failing build adds to it.
            var now: TimeInterval = 0
            var failureTakes: TimeInterval = 0
            /// How often the call audio process was looked up.
            var lookups = 0
        }

        let state = OSAllocatedUnfairLock(initialState: State())
        private let failing: Stage
        private let culprit: AudioObjectID

        /// Fails `failing` for every tap that includes `culprit`, or for the
        /// next `failures` of them.
        init(failing: Stage, with culprit: AudioObjectID, failures: Int? = nil) {
            self.failing = failing
            self.culprit = culprit
            state.withLock { $0.failuresLeft = failures }
        }

        /// Asked once per stage of a build.
        private func status(at stage: Stage) -> OSStatus {
            state.withLock { state in
                guard stage == failing, state.requests.last?.contains(culprit) == true, state.failuresLeft != 0
                else { return noErr }
                state.failuresLeft = state.failuresLeft.map { $0 - 1 }
                state.now += state.failureTakes
                return -77
            }
        }

        private var attempt: UInt32 {
            state.withLock { UInt32($0.requests.count) }
        }

        private func release(_ what: String) {
            state.withLock { $0.released.append(what) }
        }

        private static let ioProc: AudioDeviceIOProc = { _, _, _, _, _, _, _ in noErr }

        var hal: AppTapBuildHAL {
            AppTapBuildHAL(
                translate: { $0 == ProcessTapFallbackTests.ownPID ? ProcessTapFallbackTests.own.audioObjectID : nil },
                createTap: { [self] description, tapID in
                    let processes = description.processes
                    state.withLock { $0.requests.append(processes) }
                    let status = status(at: .tap)
                    guard status == noErr else { return status }
                    tapID.pointee = 100 + attempt
                    return noErr
                },
                createAggregate: { [self] _, aggregateID in
                    let status = status(at: .aggregate)
                    guard status == noErr else { return status }
                    aggregateID.pointee = 200 + attempt
                    return noErr
                },
                createIOProc: { [self] procID, _, _, _ in
                    let status = status(at: .ioProc)
                    guard status == noErr else { return status }
                    procID.pointee = Self.ioProc
                    return noErr
                },
                startDevice: { [self] _, _ in status(at: .start) },
                rateQueries: { _ in DeviceRateQueries(nominal: { 0 }, stream: { 0 }) },
                measuredRate: { _ in 0 },
                logLayout: { _, _ in },
                release: AppTapSessionHAL(
                    stopDevice: { [self] id, _ in release("stop \(id)") },
                    destroyIOProc: { [self] id, _ in release("ioProc \(id)") },
                    destroyAggregate: { [self] id in release("aggregate \(id)") },
                    destroyTap: { [self] id in release("tap \(id)") },
                ),
            )
        }
    }

    private func capture(on fake: FakeHAL, pids: [pid_t] = [ownPID], daemonRuns: Bool = true) -> AppAudioCapture {
        let lookup = CallAudioProcessLookup(bundleIDs: [Self.daemonID]) {
            fake.state.withLock { $0.lookups += 1 }
            return daemonRuns
                ? [AudioProcessObject(objectID: Self.daemon.audioObjectID, pid: Self.daemon.pid, bundleID: Self.daemonID)]
                : []
        }
        let diagnostics = SilentTrackDiagnostics(
            probe: { _, _ in SilentTrackDiagnostics.ProbeSnapshot(processes: [], device: nil) },
            sink: { _, _ in },
        )
        addTeardownBlock { diagnostics.cancelNoBufferProbes() }
        return AppAudioCapture(
            pids: pids, outputFileDescriptor: nil, attemptBody: nil, callAudio: CallAudioProcessWatch(lookup: lookup) { _ in {} },
            buildHAL: fake.hal, silentTrackDiagnostics: diagnostics,
            clockOverride: { fake.state.withLock { $0.now } }, readDefaultOutputUID: { "output" },
            followsDefaultOutput: false,
        )
    }

    /// A capture as `start()` leaves it, without the host's device listener.
    /// Two retries, so three attempts per restart.
    private func startedCapture(on fake: FakeHAL) throws -> AppAudioCapture {
        let capture = capture(on: fake)
        // Typed local, not a trailing closure, which SwiftFormat mangles here.
        let fastRetry: @Sendable (Int) -> CaptureRestartRetryAction = { $0 < 2 ? .retry(afterSeconds: 0.01) : .giveUp }
        capture.deviceChangeCoordinator = OutputDeviceChangeCoordinator(initialRestartDelay: 0.01, decideRetry: fastRetry)
        try capture.install(XCTUnwrap(capture.performAttempt()))
        capture.isRunning = true
        _ = capture.restartArbiter.withLock { $0.handle(.startSucceeded) }
        addTeardownBlock { capture.stop() }
        return capture
    }

    /// One change of the output device, up to the tap adopted after it.
    private func restart(_ capture: AppAudioCapture, _ what: String) {
        capture.handleOutputDeviceChanged()
        XCTAssertNil(capture.tapSession, "precondition: the old tap is gone, \(what)")
        let adopted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in capture.tapSession != nil }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [adopted], timeout: 10), .completed, what)
    }

    func testAFailureAtAnyStageWithTheDaemonIsBuiltOnTheAppAlone() throws {
        let releasedByStage: [Stage: [String]] = [
            .tap: [],
            .aggregate: ["tap 101"],
            .ioProc: ["aggregate 201", "tap 101"],
            .start: ["stop 201", "ioProc 201", "aggregate 201", "tap 101"],
        ]
        for stage in Stage.allCases {
            let fake = FakeHAL(failing: stage, with: Self.daemon.audioObjectID)
            let session = try XCTUnwrap(capture(on: fake).performAttempt(), "\(stage)")
            let state = fake.state.withLock { $0 }
            XCTAssertEqual(state.requests, [[10, 90], [10]], "\(stage)")
            XCTAssertEqual(state.released, releasedByStage[stage], "\(stage): the failed one goes, the second stays")
            XCTAssertEqual(session.tapID, 102, "\(stage)")
            XCTAssertEqual(session.aggregateID, 202, "\(stage)")
            XCTAssertEqual(session.tappedProcesses, [Self.own], "\(stage): must not claim to record the daemon")
            XCTAssertEqual(session.refusedProcesses, [Self.daemon], "\(stage): or it causes rebuilds that only ask again")
        }
    }

    /// What the look for a missed change of the default output compares with.
    func testATapKnowsTheOutputItWasBuiltOn() throws {
        let session = try XCTUnwrap(capture(on: FakeHAL(failing: .tap, with: 0)).performAttempt())
        XCTAssertEqual(session.outputUID, "output")
    }

    /// Runs the check that follows a restart: once the lookup has run and the
    /// main queue heard its result. The second lookup shows that the first
    /// one's result is on the main queue, where it goes in the same block.
    private func deliverCallAudioLookup(of capture: AppAudioCapture, on fake: FakeHAL) {
        for _ in 0 ..< 2 {
            let before = fake.state.withLock { $0.lookups }
            capture.callAudio.check()
            let ran = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in fake.state.withLock { $0.lookups } > before }, object: nil,
            )
            XCTAssertEqual(XCTWaiter().wait(for: [ran], timeout: 10), .completed, "no lookup")
        }
        let delivered = expectation(description: "the main queue got to it")
        DispatchQueue.main.async { delivered.fulfill() }
        wait(for: [delivered], timeout: 10)
    }

    /// While macOS has refused the daemon since the start, a restart falls back
    /// at once, and the daemon it left out is not taken for one that appeared
    /// since: one more try, no rebuild.
    @MainActor
    func testARestartFallsBackOnceAndCausesNoRebuild() throws {
        for stage in Stage.allCases {
            let fake = FakeHAL(failing: stage, with: Self.daemon.audioObjectID)
            let capture = try startedCapture(on: fake)
            capture.followCallAudioProcesses()
            fake.state.withLock { $0.requests = [] }

            restart(capture, "\(stage)")
            deliverCallAudioLookup(of: capture, on: fake)

            XCTAssertEqual(capture.deviceChangeCoordinator.state, .idle, "\(stage): a rebuild was asked for")
            XCTAssertEqual(fake.state.withLock { $0.requests }, [[10, 90], [10]], "\(stage)")
            XCTAssertTrue(capture.isRunning, "\(stage)")
        }
    }

    /// The daemon was in this recording's tap, so macOS allows it: a restart
    /// that fails is a device that has not settled, and retries with it.
    @MainActor
    func testAPassingFailureOfARestartKeepsTheDaemon() throws {
        for stage in Stage.allCases {
            let fake = FakeHAL(failing: stage, with: Self.daemon.audioObjectID, failures: 0)
            let capture = try startedCapture(on: fake)
            fake.state.withLock { $0.failuresLeft = 2 }

            restart(capture, "\(stage)")

            XCTAssertEqual(fake.state.withLock { $0.requests }, Array(repeating: [10, 90], count: 4), "\(stage)")
            XCTAssertEqual(capture.tapSession?.tappedProcesses, [Self.own, Self.daemon], "\(stage)")
        }
    }

    /// The last attempt gives the daemon up rather than the app's track, even
    /// after a slow failure: no retry follows it.
    @MainActor
    func testALastingFailureOfARestartEndsOnTheAppAlone() throws {
        for stage in Stage.allCases {
            let fake = FakeHAL(failing: stage, with: Self.daemon.audioObjectID, failures: 0)
            let capture = try startedCapture(on: fake)
            fake.state.withLock { state in
                state.failuresLeft = nil
                state.failureTakes = 3
            }

            restart(capture, "\(stage)")

            XCTAssertEqual(
                fake.state.withLock { $0.requests }, Array(repeating: [10, 90], count: 4) + [[10]], "\(stage)",
            )
            XCTAssertEqual(capture.tapSession?.tappedProcesses, [Self.own], "\(stage)")
            XCTAssertTrue(capture.isRunning, "\(stage)")
        }
    }

    /// Both builds of an attempt share its deadline, and missing that ends the
    /// track for good, while a thrown error is retried.
    @MainActor
    func testASlowFailureLeavesTheSecondBuildToTheNextAttempt() throws {
        for (seconds, requests) in [(2.4, [[10, 90], [10]]), (2.6, [[10, 90], [10, 90]])] as [(TimeInterval, [[AudioObjectID]])] {
            // Refused at the start, so a restart may fall back at once.
            let fake = FakeHAL(failing: .start, with: Self.daemon.audioObjectID)
            let capture = try startedCapture(on: fake)
            fake.state.withLock { state in
                state.requests = []
                state.failuresLeft = 1
                state.failureTakes = seconds
            }

            restart(capture, "\(seconds) s")

            XCTAssertEqual(fake.state.withLock { $0.requests }, requests, "\(seconds) s")
        }
    }

    func testAnAttemptThatSucceedsIsMadeOnce() throws {
        let fake = FakeHAL(failing: .tap, with: 0)
        let session = try XCTUnwrap(capture(on: fake).performAttempt())
        XCTAssertEqual(fake.state.withLock { $0.requests }, [[10, 90]])
        XCTAssertEqual(session.tappedProcesses, [Self.own, Self.daemon])
        XCTAssertEqual(session.refusedProcesses, [])
    }

    /// Nothing to leave out, or nothing left: the failure is the answer.
    func testAFailureWithoutAFallbackIsThrownAtOnce() {
        for stage in Stage.allCases {
            let alone = FakeHAL(failing: stage, with: Self.own.audioObjectID)
            XCTAssertThrowsError(try capture(on: alone, daemonRuns: false).performAttempt(), "\(stage)")
            XCTAssertEqual(alone.state.withLock { $0.requests }, [[10]], "\(stage)")

            // The app itself has no process object.
            let onlyDaemon = FakeHAL(failing: stage, with: Self.daemon.audioObjectID)
            XCTAssertThrowsError(try capture(on: onlyDaemon, pids: [2]).performAttempt(), "\(stage)")
            XCTAssertEqual(onlyDaemon.state.withLock { $0.requests }, [[90]], "\(stage)")
        }
    }

    func testASecondFailureIsThrownAndLeavesNothingBehind() {
        for stage in Stage.allCases {
            let fake = FakeHAL(failing: stage, with: Self.own.audioObjectID)
            XCTAssertThrowsError(try capture(on: fake).performAttempt(), "\(stage)")
            let state = fake.state.withLock { $0 }
            XCTAssertEqual(state.requests, [[10, 90], [10]], "\(stage): one extra try, never more")
            let taps = state.released.filter { $0.hasPrefix("tap") }
            XCTAssertEqual(taps, stage == .tap ? [] : ["tap 101", "tap 102"], "\(stage)")
        }
    }
}
