@testable import AudioTapLib
import Foundation
import XCTest

/// The engine a session tears down is held for a grace period and then
/// released off the main thread: `-[AVAudioEngine dealloc]` waits on the IO
/// unit's own queue, which a device change can leave stuck, and on main that
/// wait froze the whole app. No real engine here (CI has no input device);
/// a stand-in records the thread its last release ran on.
final class MicEngineSessionReleaseTests: XCTestCase {
    func testHeldEngineIsReleasedOffTheMainThread() {
        let released = expectation(description: "held object released")
        let releasedOnMain = handOff(after: 0.05, released)
        // Waiting spins the main run loop, so a release scheduled on main
        // would run here and be caught by the assertion below.
        wait(for: [released], timeout: 2)
        XCTAssertEqual(releasedOnMain.value, false, "the held engine must not be released on the main thread")
    }

    func testHeldEngineStaysAliveForTheGracePeriod() {
        let released = expectation(description: "held object released")
        let start = Date()
        _ = handOff(after: 0.3, released)
        wait(for: [released], timeout: 2)
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.3, "released before the grace period ended")
    }

    /// Hands a fresh probe to `holdThenRelease`; the caller's reference ends
    /// when this returns, so the hold is the last one.
    private func handOff(after delay: TimeInterval, _ released: XCTestExpectation) -> ThreadFlag {
        let probe = ReleaseProbe(released)
        MicEngineSession.holdThenRelease(probe, after: delay)
        return probe.releasedOnMain
    }

    private final class ReleaseProbe {
        let released: XCTestExpectation
        let releasedOnMain = ThreadFlag()

        init(_ released: XCTestExpectation) {
            self.released = released
        }

        deinit {
            releasedOnMain.value = Thread.isMainThread
            released.fulfill()
        }
    }

    private final class ThreadFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Bool?

        var value: Bool? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }
}
