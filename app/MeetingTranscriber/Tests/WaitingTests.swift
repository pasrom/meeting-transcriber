import XCTest

@MainActor
final class WaitingTests: XCTestCase {
    /// Strict: these two fail when the wait ends without a failure.
    func testAWaitThatRunsOutFailsTheTest() async {
        XCTExpectFailure("the condition never holds")
        await waitFor(false, timeout: .milliseconds(10))
    }

    func testAnAsyncWaitThatRunsOutFailsTheTest() async {
        XCTExpectFailure("the condition never holds")
        await waitFor({ await Task { false }.value }, timeout: .milliseconds(10))
    }

    func testAWaitEndsQuietlyWhenItsConditionHolds() async {
        var looks = 0
        await waitFor({ looks += 1; return looks == 3 }, timeout: .seconds(5))
        XCTAssertEqual(looks, 3)
        // Already true when the time is up is not a timeout.
        await waitFor(true, timeout: .zero)
    }

    func testAnAllowedWindowMayPass() async {
        let start = ContinuousClock.now
        await allowTime(.milliseconds(20)) { false }
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - start, .milliseconds(20))
    }
}
