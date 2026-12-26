import AppKit
import XCTest

@MainActor
extension XCTestCase {
    /// Spins the main loop in event-tracking mode from a run-loop callback, the
    /// way AppKit enters menu tracking, until `condition` holds or `seconds`
    /// pass, and returns whether it held.
    ///
    /// Not from the test's own main-actor job: a nested loop inside an actor job
    /// holds the actor, so no other main-actor task could run. And not from a
    /// libdispatch main-queue block either: libdispatch does not drain the main
    /// queue again from inside one of its own blocks, so the same tasks would
    /// starve.
    /// The condition is read before the callback returns: once the loop is back
    /// in default mode an overdue default-mode timer would fire at once and make
    /// a timer that stood still during tracking look as if it had ticked.
    /// It leaves as soon as the condition holds, so a loaded runner gets time and
    /// something that never ticks costs the full wait only when the test is about
    /// to fail.
    func spinMainLoopInEventTrackingMode(
        upTo seconds: TimeInterval = 6, until condition: @escaping @MainActor () -> Bool,
    ) async -> Bool {
        // AppKit is what makes event-tracking mode one of the main loop's common
        // modes, so without an application this would measure a loop the running
        // app never has (a test failed alone and passed after another one had
        // touched it).
        _ = NSApplication.shared
        return await withCheckedContinuation { continuation in
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue) {
                // `run` returns after one handled source, or at once when the
                // mode has none, so it is driven until the deadline.
                let deadline = Date(timeIntervalSinceNow: seconds)
                while Date() < deadline, !MainActor.assumeIsolated(condition) {
                    if !RunLoop.main.run(mode: .eventTracking, before: deadline) {
                        Thread.sleep(forTimeInterval: 0.01)
                    }
                }
                continuation.resume(returning: MainActor.assumeIsolated(condition))
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }
}
