@testable import MeetingTranscriber
@testable import Pipeline
import ViewInspector
import XCTest

@MainActor
final class AnimatedMenuBarIconTests: XCTestCase {
    func testTheIconsTaskRunsTheAnimationAndTheImageShowsItsFrame() async throws {
        let sleeper = ManualSleeper(passing: 2)
        let animator = MenuBarIconAnimator(sleep: sleeper.sleep)
        let icon = makeIcon(badge: .recording, animator: animator)
        let task = Task { try await icon.inspect().find(ViewType.Image.self).callTask(id: BadgeKind.recording) }

        // The end of the task is not awaited: the animator's own test checks it.
        defer {
            task.cancel()
            sleeper.wake()
        }

        await waitFor { sleeper.isAsleep }

        XCTAssertEqual(animator.frame, 2)
        // Without an overlay the images are cached, one instance per frame.
        XCTAssertIdentical(
            try icon.inspect().find(ViewType.Image.self).actualImage().nsImage(),
            MenuBarIcon.image(badge: .recording, animationFrame: 2),
        )
    }

    /// The task has to run the icon's own badge, not only be keyed on it.
    func testAStaticBadgesTaskAsksForNoWakeUp() async {
        let sleeper = ManualSleeper()
        let icon = makeIcon(badge: .inactive, animator: MenuBarIconAnimator(sleep: sleeper.sleep))
        var ended = false
        let task = Task {
            try await icon.inspect().find(ViewType.Image.self).callTask(id: BadgeKind.inactive)
            ended = true
        }
        defer {
            task.cancel()
            sleeper.wake()
        }

        await waitFor { ended || sleeper.isAsleep }

        XCTAssertTrue(ended, "the task of a static icon keeps running")
        XCTAssertEqual(sleeper.requested, [])
    }

    private func makeIcon(badge: BadgeKind, animator: MenuBarIconAnimator) -> AnimatedMenuBarIcon {
        AnimatedMenuBarIcon(
            badge: badge,
            permissionOverlay: false,
            recordOnlyOverlay: false,
            micSilentOverlay: false,
            appSilentOverlay: false,
            micMutedOverlay: false,
            animator: animator,
        )
    }
}
