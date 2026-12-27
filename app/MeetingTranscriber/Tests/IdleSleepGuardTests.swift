@testable import Core
@testable import Detection
@testable import MeetingTranscriber
import Observation
import XCTest

/// The guard against the Mac's own list of power assertions, which is where
/// macOS decides from and where the app's meeting detection looks for calls.
@MainActor
final class IdleSleepGuardTests: XCTestCase {
    private typealias Assertions = [[String: Any]]

    /// This process's assertions, as the detector reads them.
    private func ownAssertions() -> Assertions {
        PowerAssertionDetector.systemAssertions()[getpid()] ?? []
    }

    /// The types of the assertions held under the guard's name. Compared with
    /// what was there before, since an `AppState` of an earlier test may still
    /// hold one in this process.
    private func guardAssertionTypes() -> [String] {
        ownAssertions()
            .filter { $0["AssertName"] as? String == IdleSleepGuard.reason }
            .compactMap { $0["AssertType"] as? String }
    }

    func testMacOSIsAskedToStayAwakeExactlyWhileThereIsWork() async {
        let before = guardAssertionTypes()
        let work = Work()
        let sleepGuard = IdleSleepGuard()
        defer { sleepGuard.stop() }
        sleepGuard.activate { work.isRunning ? .whileProgressing : .sleepAllowed }
        XCTAssertEqual(guardAssertionTypes(), before)

        // Twice, since an observation fires once and has to be armed again.
        for _ in 0 ..< 2 {
            work.isRunning = true
            await waitFor(sleepGuard.isHolding, timeout: regressionCeiling)
            // Idle system sleep and nothing else: the display may turn off.
            XCTAssertEqual(guardAssertionTypes(), before + [PowerAssertionFixture.systemSleep])

            work.isRunning = false
            await waitFor(!sleepGuard.isHolding, timeout: regressionCeiling)
            XCTAssertEqual(guardAssertionTypes(), before)
        }
    }

    /// Work that stopped changing lets go, and the next change takes it back.
    func testWorkWithoutAChangeLetsGoAtTheLimitUntilTheNextChange() async {
        var limits: [(waited: Duration, end: MainActorGate)] = []
        let work = Work()
        work.isRunning = true
        let sleepGuard = IdleSleepGuard { duration in
            let end = MainActorGate()
            limits.append((duration, end))
            await end.wait()
        }
        defer { sleepGuard.stop() }
        sleepGuard.activate {
            _ = work.steps
            return work.isRunning ? .whileProgressing : .sleepAllowed
        }
        await waitFor(limits.count == 1, timeout: regressionCeiling)
        XCTAssertEqual(limits.first?.waited, .seconds(12 * 60 * 60))

        // A change starts the limit anew: the first one passing means nothing.
        work.steps += 1
        await waitFor(limits.count == 2, timeout: regressionCeiling)
        limits.first?.end.open()
        await yieldRepeatedly()
        XCTAssertTrue(sleepGuard.isHolding, "a limit from before the change let go")

        limits.last?.end.open()
        await waitFor(!sleepGuard.isHolding, timeout: regressionCeiling)
        XCTAssertFalse(sleepGuard.isHolding, "stuck work kept the Mac awake")

        work.steps += 1
        await waitFor(sleepGuard.isHolding, timeout: regressionCeiling)
        XCTAssertTrue(sleepGuard.isHolding, "the next change did not take it back")
        await waitFor(limits.count == 3, timeout: regressionCeiling)
        limits.last?.end.open()
    }

    /// The limit passes at once here, so only having none can keep the hold.
    func testANeedWithoutALimitIsHeldThroughIt() async {
        let sleepGuard = IdleSleepGuard { _ in }
        defer { sleepGuard.stop() }
        sleepGuard.activate { .always }
        await yieldRepeatedly()
        XCTAssertTrue(sleepGuard.isHolding)

        sleepGuard.activate { .whileProgressing }
        await waitFor(!sleepGuard.isHolding, timeout: regressionCeiling)
        XCTAssertFalse(sleepGuard.isHolding, "precondition: this limit passes at once")
    }

    private func yieldRepeatedly() async {
        for _ in 0 ..< 20 {
            await Task.yield()
        }
    }

    func testStopLetsGoWhileThereIsStillWork() {
        let before = guardAssertionTypes()
        let sleepGuard = IdleSleepGuard()
        sleepGuard.activate { .always }
        XCTAssertEqual(guardAssertionTypes(), before + [PowerAssertionFixture.systemSleep])

        sleepGuard.stop()

        XCTAssertFalse(sleepGuard.isHolding)
        XCTAssertEqual(guardAssertionTypes(), before)
    }

    /// The detector watches every process for a WebRTC assertion, this app
    /// included, so its own activity must neither start a recording nor be
    /// reported as a call that was missed.
    func testTheAppsOwnActivityIsNotTakenForACall() {
        let sleepGuard = IdleSleepGuard()
        defer { sleepGuard.stop() }
        sleepGuard.activate { .always }
        let own = ownAssertions()
        XCTAssertFalse(own.isEmpty, "precondition: the activity is in the list the detector reads")

        XCTAssertNil(detect(own))

        // The counter-check: under a call's name the same activity is one.
        let renamed = own.map { $0.merging(["AssertName": PowerAssertionFixture.webRTC]) { _, new in new } }
        XCTAssertNotNil(detect(renamed))
    }

    /// Held by any app the detector knows, the activity's name says no call.
    func testTheReasonCarriesNoCallKeyword() {
        for pattern in PowerAssertionDetector.defaultPatterns {
            XCTAssertFalse(pattern.matchesKeyword(in: IdleSleepGuard.reason), pattern.appName)
        }
    }

    private func detect(_ assertions: Assertions) -> DetectedMeeting? {
        let detector = PowerAssertionDetector(confirmationCount: 1)
        detector.assertionProvider = { [getpid(): assertions] }
        detector.windowListProvider = { [] }
        let meeting = detector.checkOnce()
        if meeting == nil { XCTAssertEqual(detector.lastUnmatchedKeys, []) }
        return meeting
    }
}

@Observable
@MainActor
private final class Work {
    var isRunning = false
    var steps = 0
}
