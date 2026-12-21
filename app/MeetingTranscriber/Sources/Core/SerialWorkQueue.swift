import Foundation

/// Main-actor work run one job after another, for what must not interleave with a
/// job still waiting. `LiveTranscriptionCoordinator` queues a recording's caption reset
/// here, and what must follow it.
@MainActor
package final class SerialWorkQueue {
    package init() {}

    private var tail: Task<Void, Never>?
    private var count = 0

    /// Whether no job is queued or running.
    package var isEmpty: Bool {
        tail == nil
    }

    /// Queues `body` after every job queued so far; returns its task.
    @discardableResult
    package func enqueue(_ body: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = tail
        count += 1
        let job = count
        let task = Task { @MainActor [weak self] in
            await previous?.value
            await body()
            if let self, self.count == job { self.tail = nil }
        }
        tail = task
        return task
    }

    /// Runs `body` now when nothing is queued, else after the queued jobs, as one.
    package func afterQueued(_ body: @escaping @MainActor () -> Void) {
        guard isEmpty else {
            enqueue { body() }
            return
        }
        body()
    }

    /// When something is queued, schedules `body` to run once the queue drained, also
    /// of what was queued while waiting: from a task, not as a job. Returns whether it
    /// did; with nothing queued, `body` does not run.
    package func scheduleOnceDrained(_ body: @escaping @MainActor () -> Void) -> Bool {
        guard !isEmpty else { return false }
        Task { @MainActor [weak self] in
            await self?.drained()
            body()
        }
        return true
    }

    /// Returns once nothing is queued, also what was queued while waiting.
    package func drained() async {
        while let tail {
            await tail.value
        }
    }
}
