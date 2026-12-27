@testable import AudioTapLib
import XCTest

/// The first app tap after the wait for a Bluetooth output (issue #693), as
/// the arbiter sees it: a restart's attempt that may miss its deadline once.
final class RestartArbiterSettledStartTests: XCTestCase {
    private func launched() -> RestartArbiter {
        var arbiter = RestartArbiter()
        _ = arbiter.handle(.startSucceeded)
        XCTAssertEqual(arbiter.handle(.settledStartDue), .launchAttempt(generation: 1))
        return arbiter
    }

    /// Whatever the late attempt says, a new one follows, and that one has the
    /// deadline of any restart.
    func testALateFirstTapLeadsToOneMoreAttempt() {
        for succeeded in [true, false] {
            var arbiter = launched()
            XCTAssertEqual(arbiter.handle(.attemptTimedOut(generation: 1)), .awaitLateReturn)
            XCTAssertFalse(arbiter.mayReadDeviceState, "the attempt is still in the audio server")
            XCTAssertEqual(arbiter.handle(.deviceChanged), .ignore, "nothing may launch beside it")
            XCTAssertEqual(arbiter.handle(.attemptReturned(generation: 1, succeeded: succeeded)), .retry)
            XCTAssertEqual(arbiter.handle(.lateReturnWindowElapsed(generation: 1)), .ignore, "it came back")
            XCTAssertEqual(arbiter.handle(.retryDue), .launchAttempt(generation: 2))
            XCTAssertEqual(arbiter.handle(.lateReturnWindowElapsed(generation: 1)), .ignore, "that window was another attempt's")
            XCTAssertEqual(arbiter.handle(.lateReturnWindowElapsed(generation: 2)), .ignore, "that one is not late")
            XCTAssertEqual(arbiter.handle(.attemptTimedOut(generation: 2)), .giveUp, "once only")
        }
    }

    func testAFirstTapThatStaysOutIsGivenUpForGood() {
        var arbiter = launched()
        _ = arbiter.handle(.attemptTimedOut(generation: 1))
        XCTAssertEqual(arbiter.handle(.lateReturnWindowElapsed(generation: 1)), .giveUp)
        XCTAssertFalse(arbiter.mayReadDeviceState)
        XCTAssertEqual(arbiter.handle(.attemptReturned(generation: 1, succeeded: true)), .rejectStale)
    }

    func testAStopWhileTheFirstTapIsLateDiscardsIt() {
        var arbiter = launched()
        _ = arbiter.handle(.attemptTimedOut(generation: 1))
        XCTAssertEqual(arbiter.handle(.stopRequested), .sealAndSkipEngine)
        XCTAssertEqual(arbiter.handle(.lateReturnWindowElapsed(generation: 1)), .ignore)
        XCTAssertEqual(arbiter.handle(.attemptReturned(generation: 1, succeeded: true)), .rejectStale)
    }

    /// An error first and the question on the second attempt is as likely.
    func testAnAttemptAfterAnErrorMayStillBeLate() {
        var arbiter = launched()
        XCTAssertEqual(arbiter.handle(.attemptReturned(generation: 1, succeeded: false)), .retry)
        _ = arbiter.handle(.retryDue)
        XCTAssertEqual(arbiter.handle(.attemptTimedOut(generation: 2)), .awaitLateReturn)
    }

    /// A tap that came up needed no answer, so later restarts get no more time.
    func testARestartAfterTheFirstTapKeepsItsDeadline() {
        var arbiter = launched()
        _ = arbiter.handle(.attemptReturned(generation: 1, succeeded: true))
        _ = arbiter.handle(.commitReady(generation: 1))
        _ = arbiter.handle(.retryDue)
        XCTAssertEqual(arbiter.handle(.attemptTimedOut(generation: 2)), .giveUp)
    }
}
