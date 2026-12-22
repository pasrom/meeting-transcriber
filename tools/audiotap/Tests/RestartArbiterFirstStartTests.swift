@testable import AudioTapLib
import XCTest

/// The first start of a microphone capture, as the arbiter sees it (issue #778).
///
/// The first engine is brought up by the same call that wedges a restart
/// (issue #588), so it runs as an attempt too: off the main queue, with a
/// generation and under `attemptTimeout`. What differs is what a failure
/// means. `start()` is still waiting for it and throws it to its caller, so a
/// first start that comes back with an error is not retried, and it leaves
/// nothing outstanding behind it.
final class RestartArbiterFirstStartTests: XCTestCase {
    func testAFirstStartIsLaunchedAsAnAttempt() {
        var arbiter = RestartArbiter()
        XCTAssertEqual(arbiter.handle(.firstStartRequested), .launchAttempt(generation: 1))
        XCTAssertEqual(arbiter.phase, .attemptInFlight(generation: 1))
        XCTAssertFalse(arbiter.isCapturing, "no buffer may be written before the start is adopted")
        XCTAssertTrue(arbiter.mayCreateOutputFile, "the first start creates the recording's file")
    }

    func testASuccessfulFirstStartIsAdoptedIntoCapturing() {
        var arbiter = RestartArbiter()
        _ = arbiter.handle(.firstStartRequested)
        XCTAssertEqual(arbiter.handle(.attemptReturned(generation: 1, succeeded: true)), .commit)
        XCTAssertEqual(arbiter.handle(.commitReady(generation: 1)), .adopt)
        XCTAssertEqual(arbiter.phase, .capturing)
    }

    /// The caller is told and owns what is left; a backoff here would be a
    /// retry nobody schedules, and a phase that claims one is outstanding.
    func testAFailedFirstStartReturnsToIdleWithoutARetry() {
        var arbiter = RestartArbiter()
        _ = arbiter.handle(.firstStartRequested)
        XCTAssertEqual(arbiter.handle(.attemptReturned(generation: 1, succeeded: false)), .startFailed)
        XCTAssertEqual(arbiter.phase, .idle)
        XCTAssertEqual(arbiter.handle(.stopRequested), .teardown, "nothing holds the engine after a returned failure")
    }

    /// The case the deadline exists for. Overdue rather than given up at once
    /// (issue #1092): sealed like a give-up, since the call may hold the
    /// engine, but a return within the window may still recover.
    func testAFirstStartThatMissesItsDeadlineIsOverdueAndSealed() {
        var arbiter = RestartArbiter()
        _ = arbiter.handle(.firstStartRequested)
        XCTAssertEqual(arbiter.handle(.attemptTimedOut(generation: 1)), .giveUp, "start() throws either way")
        XCTAssertEqual(arbiter.phase, .firstStartOverdue(generation: 1))
        XCTAssertFalse(arbiter.mayCreateOutputFile, "a late return must not create the recording's file")
        XCTAssertFalse(arbiter.isCapturing)
        XCTAssertEqual(arbiter.handle(.deviceChanged), .ignore, "nothing may launch while the call is out")
        XCTAssertEqual(arbiter.handle(.stopRequested), .sealAndSkipEngine, "the wedged call may hold the engine")
    }

    /// One that never comes back is given up at the end of its window, and a
    /// return after that is only discarded.
    func testAnOverdueFirstStartThatStaysOutGivesUpAtTheEndOfItsWindow() {
        var arbiter = RestartArbiter()
        _ = arbiter.handle(.firstStartRequested)
        _ = arbiter.handle(.attemptTimedOut(generation: 1))
        XCTAssertEqual(arbiter.handle(.lateReturnWindowElapsed(generation: 1)), .giveUp)
        XCTAssertEqual(arbiter.phase, .gaveUp)
        XCTAssertEqual(arbiter.handle(.attemptReturned(generation: 1, succeeded: true)), .rejectStale)
        XCTAssertEqual(arbiter.handle(.recoveryDue), .ignore)
        XCTAssertEqual(arbiter.handle(.stopRequested), .sealAndSkipEngine)
    }

    /// It came back, so nothing is stuck: discard it and recover with a new
    /// attempt, which is a restart from then on (issue #1092). Whether the
    /// late attempt succeeded does not matter; most report being superseded.
    func testAnOverdueFirstStartThatComesBackRecoversWithANewAttempt() {
        for succeeded in [true, false] {
            var arbiter = RestartArbiter()
            _ = arbiter.handle(.firstStartRequested)
            _ = arbiter.handle(.attemptTimedOut(generation: 1))
            XCTAssertEqual(arbiter.handle(.attemptReturned(generation: 1, succeeded: succeeded)), .rejectStaleAndRecover)
            XCTAssertEqual(arbiter.phase, .recoveryPending)
            XCTAssertFalse(arbiter.mayCreateOutputFile, "nothing is out to create it")
            XCTAssertEqual(arbiter.handle(.lateReturnWindowElapsed(generation: 1)), .ignore, "it came back in time")
            XCTAssertEqual(arbiter.handle(.recoveryDue), .launchAttempt(generation: 2))
            XCTAssertTrue(arbiter.mayCreateOutputFile, "the recovery creates the track's file")
            XCTAssertEqual(arbiter.handle(.attemptReturned(generation: 2, succeeded: true)), .commit)
            XCTAssertEqual(arbiter.handle(.commitReady(generation: 2)), .adopt)
            XCTAssertEqual(arbiter.phase, .capturing)
        }
    }

    /// The bound on the recovery: a failure that comes back is retried like a
    /// restart's, not thrown as a first start's, and one that misses its own
    /// deadline gives up for good, its late return discarded.
    func testARecoveryIsBoundedLikeARestart() {
        var arbiter = RestartArbiter()
        _ = arbiter.handle(.firstStartRequested)
        _ = arbiter.handle(.attemptTimedOut(generation: 1))
        _ = arbiter.handle(.attemptReturned(generation: 1, succeeded: false))
        _ = arbiter.handle(.recoveryDue)
        XCTAssertEqual(arbiter.handle(.attemptReturned(generation: 2, succeeded: false)), .retry)
        XCTAssertEqual(arbiter.handle(.retryDue), .launchAttempt(generation: 3))
        XCTAssertEqual(arbiter.handle(.attemptTimedOut(generation: 3)), .giveUp)
        XCTAssertEqual(arbiter.phase, .gaveUp)
        XCTAssertEqual(arbiter.handle(.attemptReturned(generation: 3, succeeded: true)), .rejectStale)
        XCTAssertEqual(arbiter.phase, .gaveUp)
    }

    /// The recovery's wait for the app track ran out: given up for good, and
    /// an app track that delivers after that launches nothing.
    func testARecoveryThatWaitedItsWholeBoundGivesUp() {
        var arbiter = RestartArbiter()
        _ = arbiter.handle(.firstStartRequested)
        XCTAssertEqual(arbiter.handle(.recoveryWaitElapsed), .ignore, "only a pending recovery waits")
        _ = arbiter.handle(.attemptTimedOut(generation: 1))
        _ = arbiter.handle(.attemptReturned(generation: 1, succeeded: true))
        XCTAssertEqual(arbiter.handle(.recoveryWaitElapsed), .giveUp)
        XCTAssertEqual(arbiter.phase, .gaveUp)
        XCTAssertFalse(arbiter.mayCreateOutputFile)
        XCTAssertEqual(arbiter.handle(.recoveryDue), .ignore)
    }

    /// The same for a retry of the recovery, which waits in its backoff.
    func testARetryThatWaitedItsWholeBoundGivesUp() {
        var arbiter = RestartArbiter()
        _ = arbiter.handle(.firstStartRequested)
        _ = arbiter.handle(.attemptTimedOut(generation: 1))
        _ = arbiter.handle(.attemptReturned(generation: 1, succeeded: true))
        _ = arbiter.handle(.recoveryDue)
        _ = arbiter.handle(.attemptReturned(generation: 2, succeeded: false))
        XCTAssertEqual(arbiter.handle(.recoveryWaitElapsed), .giveUp)
        XCTAssertEqual(arbiter.phase, .gaveUp)
        XCTAssertEqual(arbiter.handle(.retryDue), .ignore)
    }

    /// Once launched, the recovery is an attempt under its own deadline.
    func testAWaitThatEndsAfterTheRecoveryLaunchedIsIgnored() {
        var arbiter = RestartArbiter()
        _ = arbiter.handle(.firstStartRequested)
        _ = arbiter.handle(.attemptTimedOut(generation: 1))
        _ = arbiter.handle(.attemptReturned(generation: 1, succeeded: true))
        _ = arbiter.handle(.recoveryDue)
        XCTAssertEqual(arbiter.handle(.recoveryWaitElapsed), .ignore)
        XCTAssertEqual(arbiter.phase, .attemptInFlight(generation: 2))
    }

    /// A stop while the recovery waits has no engine to release.
    func testAStopBeforeTheRecoveryLaunchesHasNothingToRelease() {
        var arbiter = RestartArbiter()
        _ = arbiter.handle(.firstStartRequested)
        _ = arbiter.handle(.attemptTimedOut(generation: 1))
        _ = arbiter.handle(.attemptReturned(generation: 1, succeeded: true))
        XCTAssertEqual(arbiter.handle(.stopRequested), .nothingToRelease)
        XCTAssertEqual(arbiter.handle(.recoveryDue), .ignore)
    }

    /// The deadline and the return can cross: the attempt reports back just
    /// before the waiting thread acts on its timeout. The return wins.
    func testATimeoutAfterTheFirstStartReturnedIsIgnored() {
        var arbiter = RestartArbiter()
        _ = arbiter.handle(.firstStartRequested)
        _ = arbiter.handle(.attemptReturned(generation: 1, succeeded: true))
        XCTAssertEqual(arbiter.handle(.attemptTimedOut(generation: 1)), .ignore)
        XCTAssertEqual(arbiter.handle(.commitReady(generation: 1)), .adopt)
    }

    /// Being a first start must end at the adoption, or the first restart
    /// that fails after it would be treated as a failed first start and
    /// dropped instead of retried.
    func testARestartAfterAnAdoptedFirstStartStillRetries() {
        var arbiter = RestartArbiter()
        _ = arbiter.handle(.firstStartRequested)
        _ = arbiter.handle(.attemptReturned(generation: 1, succeeded: true))
        _ = arbiter.handle(.commitReady(generation: 1))
        XCTAssertEqual(arbiter.handle(.deviceChanged), .launchAttempt(generation: 2))
        XCTAssertEqual(arbiter.handle(.attemptReturned(generation: 2, succeeded: false)), .retry)
        XCTAssertEqual(arbiter.phase, .backingOff)
    }

    func testASecondFirstStartIsIgnored() {
        var arbiter = RestartArbiter()
        _ = arbiter.handle(.firstStartRequested)
        XCTAssertEqual(arbiter.handle(.firstStartRequested), .ignore)
        XCTAssertEqual(arbiter.phase, .attemptInFlight(generation: 1))
    }
}
