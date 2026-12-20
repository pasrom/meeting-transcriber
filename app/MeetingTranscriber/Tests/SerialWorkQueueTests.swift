@testable import Core
@testable import MeetingTranscriber
import XCTest

@MainActor
final class SerialWorkQueueTests: XCTestCase {
    func testJobsRunInOrderAndTheQueueEmptiesAfterTheLast() async {
        let queue = SerialWorkQueue()
        var log: [Int] = []
        var release: CheckedContinuation<Void, Never>?
        queue.enqueue {
            await withCheckedContinuation { release = $0 }
            log.append(1)
        }
        let last = queue.enqueue { log.append(2) }
        await waitFor(release != nil)
        XCTAssertFalse(queue.isEmpty)
        XCTAssertEqual(log, [], "the second job waits for the first")

        release?.resume()
        await last.value
        XCTAssertEqual(log, [1, 2])
        XCTAssertTrue(queue.isEmpty)
    }

    func testAfterQueuedRunsAtOnceOnlyWhenNothingIsQueued() async {
        let queue = SerialWorkQueue()
        var ran = false
        queue.afterQueued { ran = true }
        XCTAssertTrue(ran, "nothing queued: runs in the caller's turn")

        var release: CheckedContinuation<Void, Never>?
        queue.enqueue { await withCheckedContinuation { release = $0 } }
        ran = false
        queue.afterQueued { ran = true }
        await waitFor(release != nil)
        XCTAssertFalse(ran, "waits for the job queued before it")
        release?.resume()
        await queue.drained()
        XCTAssertTrue(ran)
    }

    func testDrainedAlsoWaitsForJobsQueuedWhileWaiting() async {
        let queue = SerialWorkQueue()
        var log: [Int] = []
        queue.enqueue {
            log.append(1)
            queue.enqueue { log.append(2) }
        }
        await queue.drained()
        XCTAssertEqual(log, [1, 2])
        XCTAssertTrue(queue.isEmpty)
    }
}
