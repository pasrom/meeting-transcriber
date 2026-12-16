@testable import AudioTapLib
import XCTest

/// Stands in for one app-tap attempt, the work `AppAudioCapture` runs on its
/// restart queue: it can throw, or block the way a wedged HAL call does until
/// released, and otherwise hands back whatever `build` makes (nothing by
/// default).
@available(macOS 14.2, *)
final class ScriptedAppAttempt: @unchecked Sendable {
    private let gate = DispatchSemaphore(value: 0)
    private let countLock = NSLock()
    private var storedStarts = 0

    var shouldWedge = false
    /// Throw instead, so a retry budget runs out rather than a deadline.
    var shouldFail = false
    /// Throw this many times more, then come up.
    var failuresLeft = 0
    let entered = XCTestExpectation(description: "attempt entered the wedging call")
    /// What an attempt that neither throws nor stays wedged builds, given how
    /// many attempts ran before it.
    var build: @Sendable (_ attemptsBefore: Int) -> AppTapSession? = { _ in nil }

    var starts: Int {
        countLock.withLock { storedStarts }
    }

    func release() {
        gate.signal()
    }

    func run() throws -> AppTapSession? {
        let before = countLock.withLock {
            storedStarts += 1
            return storedStarts - 1
        }
        let failsNow = countLock.withLock {
            defer { failuresLeft = max(failuresLeft - 1, 0) }
            return failuresLeft > 0
        }
        if shouldFail || failsNow { throw MicCaptureError.noInputDevice }
        if shouldWedge {
            entered.fulfill()
            gate.wait()
        }
        return build(before)
    }
}
