import Observation
import Pipeline

/// Advances the menu bar icon's animation frame, also while a menu is open.
///
/// Rule: tick from a task that sleeps, never from a main-actor closure the run
/// loop calls directly (`onReceive` or `sink` on a timer, or a timer block with
/// `MainActor.assumeIsolated`).
///
/// Why: menu tracking runs the main loop in event-tracking mode. A `.default`
/// timer stands still there, and with a `.common` one the app crashed in the
/// runtime's executor check of such a closure (issue #451). In a separate
/// program on macOS 27.3 an Objective-C exception swallowed after unwinding
/// through a Swift job gave the same fault; ticks inside a task did not fault.
///
/// Not known: the cause in #451. That fault came outside tracking, so it does
/// not explain why the `.default` mode helped. The other candidate is a bug in
/// the runtime itself, as suspected in the report swiftlang/swift#89197.
@MainActor
@Observable
final class MenuBarIconAnimator {
    typealias Sleep = @MainActor (Duration) async throws -> Void

    static let interval: Duration = .milliseconds(400)

    private(set) var frame = 0
    private let sleep: Sleep
    @ObservationIgnored private var runCount = 0
    /// The run that advances the frame.
    @ObservationIgnored private var leadingRun: Int?

    /// The tolerance lets the system combine the wake-up with others.
    init(sleep: @escaping Sleep = { try await Task.sleep(for: $0, tolerance: .milliseconds(40)) }) {
        self.sleep = sleep
    }

    /// Advances one frame per `interval` until the task is cancelled. Returns at
    /// once for a static badge: the icon shows one for most of the app's life,
    /// and waking up for it would change nothing.
    ///
    /// Of several runs at once (a label that is rebuilt, or shown twice) one
    /// advances the frame, or the icon would run at a multiple of its speed. The
    /// others wait and take over when it ends, whichever ends first.
    func run(badge: BadgeKind) async {
        guard badge.isAnimated else { return }
        runCount += 1
        let run = runCount
        defer { if leadingRun == run { leadingRun = nil } }
        while true {
            // Throws only when cancelled, and may return normally even then.
            try? await sleep(Self.interval)
            guard !Task.isCancelled else { return }
            if leadingRun == nil { leadingRun = run }
            if leadingRun == run { frame = MenuBarIcon.nextFrame(frame, badge: badge) }
        }
    }
}
