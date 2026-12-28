import XCTest

@MainActor
extension XCTestCase {
    /// Yields repeatedly until `condition()` is true, and fails the test when
    /// `timeout` elapses first: a wait for something that never comes otherwise
    /// costs its whole limit on every run and stays green.
    /// Needed for tests that await operations spawning a `Task { @MainActor in … }`
    /// (e.g. AppState's `withObservationTracking` re-arm, AVCaptureDevice
    /// permission prompts): a single `Task.yield()` isn't always enough to
    /// drain the runloop before the assertion fires.
    func waitFor(
        _ condition: @autoclosure () -> Bool,
        timeout: Duration = .seconds(5),
        file: StaticString = #filePath,
        line: UInt = #line,
    ) async {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("still not true after \(timeout)", file: file, line: line)
                return
            }
            await Task.yield()
        }
    }

    /// Async-condition overload for conditions that must `await` (e.g. reading
    /// actor-isolated test-double state). Polls with a short sleep instead of
    /// a bare yield so the awaited actor gets real scheduling windows.
    func waitFor(
        _ condition: () async -> Bool,
        timeout: Duration = .seconds(5),
        file: StaticString = #filePath,
        line: UInt = #line,
    ) async {
        let deadline = ContinuousClock.now + timeout
        while await !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("still not true after \(timeout)", file: file, line: line)
                return
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// Gives something that must not happen `window` to happen all the same.
    /// Ends early when it does; the caller asserts afterwards that it did not.
    func allowTime(_ window: Duration, for mishap: () async -> Bool) async {
        let deadline = ContinuousClock.now + window
        while await !mishap(), ContinuousClock.now < deadline {
            await Task.yield()
        }
    }
}
