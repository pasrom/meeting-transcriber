@testable import MeetingTranscriber
import Observation
import os
@testable import Pipeline
import XCTest

@MainActor
final class MenuBarIconAnimatorTests: XCTestCase {
    /// A static badge must not wake the app: the menu-bar icon sits on one for
    /// most of the app's life, and a tick that changes nothing still costs a
    /// wake-up every 0.4 s.
    func testAStaticBadgeNeverSleeps() async {
        for badge in BadgeKind.allCases where !badge.isAnimated {
            let sleeper = ManualSleeper()
            let animator = MenuBarIconAnimator(sleep: sleeper.sleep)
            var ended = false
            let task = Task {
                await animator.run(badge: badge)
                ended = true
            }

            await waitFor { ended || sleeper.isAsleep }

            XCTAssertTrue(ended, "\(badge) keeps running")
            XCTAssertEqual(sleeper.requested, [], "\(badge) asked for a wake-up")
            XCTAssertEqual(animator.frame, 0, "\(badge) is not animated")
            task.cancel()
            sleeper.wake()
        }
    }

    func testAnAnimatedBadgeAdvancesOneFramePerSleepAndWraps() async {
        for badge in BadgeKind.allCases where badge.isAnimated {
            let sleeper = ManualSleeper(passing: MenuBarIcon.frameCount + 2)
            let animator = MenuBarIconAnimator(sleep: sleeper.sleep)
            let task = Task { await animator.run(badge: badge) }

            await waitFor { sleeper.isAsleep }

            XCTAssertEqual(animator.frame, 2, "\(badge)")
            // One more than passed: the one it is held in.
            XCTAssertEqual(
                sleeper.requested,
                Array(repeating: .milliseconds(400), count: MenuBarIcon.frameCount + 3),
                "\(badge)",
            )
            task.cancel()
            sleeper.wake()
        }
    }

    /// The sleep returns here although the task was cancelled, as a real one
    /// does when it was already over by then.
    func testNoFrameAfterCancelling() async {
        let sleeper = ManualSleeper(passing: 1)
        let animator = MenuBarIconAnimator(sleep: sleeper.sleep)
        var ended = false
        let task = Task {
            await animator.run(badge: .recording)
            ended = true
        }
        await waitFor { sleeper.isAsleep }
        XCTAssertEqual(animator.frame, 1, "the animation never ran")

        task.cancel()
        sleeper.wake()
        // Not `await task.value`: a run that ignores the cancellation would
        // hang the test instead of failing it.
        await waitFor { ended || sleeper.isAsleep }

        XCTAssertTrue(ended, "the animation went on after it was cancelled")
        XCTAssertEqual(animator.frame, 1)
    }

    /// A label that is rebuilt or shown twice runs the animation twice for a
    /// while. The icon keeps its speed, and it goes on whichever run ends first.
    func testTwoRunsAdvanceTheFrameOnceAndTheOtherTakesOver() async {
        for endsFirst in 0 ... 1 {
            let sleeper = ManualSleeper()
            let animator = MenuBarIconAnimator(sleep: sleeper.sleep)
            let tasks = (0 ... 1).map { _ in Task { await animator.run(badge: .recording) } }
            await waitFor { sleeper.sleeping == 2 }

            for expected in 1 ... 3 {
                sleeper.wake()
                await waitFor { sleeper.sleeping == 2 }
                XCTAssertEqual(animator.frame, expected, "two runs for one icon")
            }

            tasks[endsFirst].cancel()
            sleeper.wake()
            await waitFor { sleeper.isAsleep }
            let frame = animator.frame
            sleeper.wake()
            await waitFor { animator.frame != frame }

            XCTAssertEqual(animator.frame, frame + 1, "the icon stands still after run \(endsFirst) ended")
            tasks.forEach { $0.cancel() }
            sleeper.wake()
        }
    }

    /// Native menu tracking runs the main loop in event-tracking mode, where a
    /// `.default` timer stands still. Two frames, so one of the sleeps also
    /// began there.
    func testFramesAdvanceWhileTheMainLoopRunsInEventTrackingMode() async {
        let animator = MenuBarIconAnimator()
        let task = Task { await animator.run(badge: .recording) }
        defer { task.cancel() }

        let advanced = await spinMainLoopInEventTrackingMode { animator.frame >= 2 }

        XCTAssertTrue(advanced, "The icon stood still while only event-tracking mode ran")
    }

    /// The frame has to change inside a Swift task, not in a closure the run
    /// loop calls: only the second kind faulted in the measurement that
    /// `MenuBarIconAnimator` describes (issue #451). The fault itself needs a
    /// process whose concurrency runtime is already damaged, so it cannot be
    /// shown here.
    func testTheFrameChangesInsideATask() async {
        let changedInTask = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        let animator = MenuBarIconAnimator()
        withObservationTracking {
            _ = animator.frame
        } onChange: {
            // Called synchronously by whatever changes the frame.
            let inTask = withUnsafeCurrentTask { $0 != nil }
            changedInTask.withLock { $0.append(inTask) }
        }
        let task = Task { await animator.run(badge: .recording) }
        defer { task.cancel() }

        await waitFor { changedInTask.withLock { !$0.isEmpty } }

        XCTAssertEqual(changedInTask.withLock { $0 }, [true])
    }
}

/// Lets the first sleeps pass at once and holds every later one until `wake()`,
/// so a run that should have ended is held too and cannot hang a test.
@MainActor
final class ManualSleeper {
    private(set) var requested: [Duration] = []
    private var passing: Int
    private var held: [CheckedContinuation<Void, Never>] = []

    /// How many runs are held in a sleep.
    var sleeping: Int {
        held.count
    }

    var isAsleep: Bool {
        !held.isEmpty
    }

    init(passing: Int = 0) {
        self.passing = passing
    }

    func sleep(_ duration: Duration) async {
        requested.append(duration)
        if passing > 0 {
            passing -= 1
            await Task.yield()
        } else {
            await withCheckedContinuation { held.append($0) }
        }
    }

    func wake() {
        let woken = held
        held = []
        woken.forEach { $0.resume() }
    }
}
