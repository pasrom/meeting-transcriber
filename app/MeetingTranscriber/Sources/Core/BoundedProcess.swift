import Foundation
import os

/// A subprocess run with a time limit. `run(timeout:onStop:)` starts it and
/// returns only once it has exited: by itself, after being stopped at the
/// limit, or after being stopped because the calling task was cancelled.
///
/// Stopping sends SIGTERM and, if the process is still running after the
/// grace period, SIGKILL, both to the process group the child leads, so
/// what it started in that group is stopped with it.
package final class BoundedProcess: Sendable {
    package enum Outcome: Equatable {
        case exited(Int32)
        case timedOut
    }

    package static let defaultTerminationGrace: TimeInterval = 1

    /// `timeout` in seconds for messages and logs: "300" for a whole number
    /// of seconds, "0.2" otherwise.
    package static func label(for timeout: TimeInterval) -> String {
        timeout == timeout.rounded() ? String(format: "%.0f", timeout) : String(format: "%.1f", timeout)
    }

    private struct State {
        var exited = false
        var stopped = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let process: any ChildProcess
    private let terminationGrace: TimeInterval
    private let clock: any Clock<Duration>
    private let state = OSAllocatedUnfairLock(initialState: State())

    /// `process` has not been started: `run` does that. Its limit is measured on
    /// `clock`: the suspending clock, so time asleep does not count, or one
    /// a test moves itself so the limit passes at a point of its choosing.
    package init(
        _ process: any ChildProcess,
        terminationGrace: TimeInterval = defaultTerminationGrace,
        clock: any Clock<Duration> = SuspendingClock(),
    ) {
        self.process = process
        self.terminationGrace = terminationGrace
        self.clock = clock
    }

    /// Starts the process and waits for it to exit. `onStart` runs once it has
    /// been started, and not when it cannot be. At `timeout` on the
    /// clock given at init, or when the calling task is cancelled, the
    /// process is stopped and `onStop` runs. The wait itself ignores
    /// cancellation: it lasts until the process is gone.
    ///
    /// Returns `.timedOut` whenever the process was still running at the
    /// limit, even if it then exits with status 0: what a stopped process
    /// produced may be incomplete. Throws `CancellationError` when
    /// cancelled, and whatever `ChildProcess.start` throws when the process
    /// cannot be started. A process that survives SIGKILL (stuck in
    /// uninterruptible I/O) keeps the wait from ending.
    package func run(
        timeout: TimeInterval, onStart: () -> Void = {}, onStop: @escaping @Sendable () -> Void = {},
    ) async throws -> Outcome {
        try Task.checkCancellation()
        try process.start { [state] in
            let waiters = state.withLock { current in
                current.exited = true
                defer { current.waiters = [] }
                return current.waiters
            }
            for waiter in waiters {
                waiter.resume()
            }
        }
        onStart()
        let stopRun: @Sendable () -> Void = { [self] in
            if stop() { onStop() }
        }
        let timer = Task.detached { [clock] in
            do {
                try await clock.sleep(for: .seconds(timeout))
            } catch {
                return
            }
            stopRun()
        }
        defer { timer.cancel() }
        await withTaskCancellationHandler {
            await waitForExit()
        } onCancel: {
            stopRun()
        }
        try Task.checkCancellation()
        return state.withLock { $0.stopped } ? .timedOut : .exited(process.terminationStatus)
    }

    private func waitForExit() async {
        await withCheckedContinuation { continuation in
            let exited = state.withLock { current in
                if !current.exited { current.waiters.append(continuation) }
                return current.exited
            }
            if exited { continuation.resume() }
        }
    }

    /// Sends SIGTERM to the process group, and SIGKILL after the grace
    /// period, each only while no exit is recorded, so neither is meant for
    /// a later process given the same pid. The lock only decides; signals go
    /// out after it is released, so a pid could still be reused between the
    /// two, as it could between the process being reaped and `whenExited`
    /// running. Returns whether it signalled; a second call
    /// does nothing.
    private func stop() -> Bool {
        let pid = process.processIdentifier
        let signals = state.withLock { current in
            guard !current.exited, !current.stopped else { return false }
            current.stopped = true
            return true
        }
        guard signals else { return false }
        Self.signalGroup(of: pid, SIGTERM)
        let state = state
        DispatchQueue.global().asyncAfter(deadline: .now() + terminationGrace) {
            if state.withLock({ !$0.exited }) { Self.signalGroup(of: pid, SIGKILL) }
        }
        return true
    }

    /// The child is started as the leader of a process group of its own;
    /// signal that group, or just the pid if it leads none.
    private static func signalGroup(of pid: pid_t, _ signal: Int32) {
        if getpgid(pid) == pid {
            killpg(pid, signal)
        } else {
            kill(pid, signal)
        }
    }
}
