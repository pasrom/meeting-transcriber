#if !APPSTORE
    import Core
    import Foundation
    import os

    private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "Hooks")

    /// Copies the files of one run under a limit, and reads what a ready-made
    /// hook is told, which waits while macOS asks about the Keychain.
    ///
    /// A read from a volume that stopped answering returns when it answers
    /// again, or never, and nothing can end it. So the copying has a thread to
    /// itself, off the pool the app's tasks share, and at the limit the run goes
    /// on without it. That thread stays in the read; when it comes back it finds
    /// that nobody waits and takes away what it made.
    final class HookCopying: Sendable {
        typealias Copy = @Sendable (HookWorkspace, [HookFileCopy], _ isAbandoned: () -> Bool) throws -> Void

        private struct State {
            var waiter: CheckedContinuation<Void, any Error>?
            var end: Result<Void, any Error>?
        }

        private let copies: [HookFileCopy]
        private let workspace: HookWorkspace
        private let copy: Copy
        private let state = OSAllocatedUnfairLock(initialState: State())

        init(_ copies: [HookFileCopy], into workspace: HookWorkspace, copy: @escaping Copy) {
            self.copies = copies
            self.workspace = workspace
            self.copy = copy
        }

        /// The limit passed before every copy was made.
        struct TimeoutError: Error {}

        /// Throws what `HookWorkspace.add` does, a `TimeoutError` at the limit and
        /// `CancellationError` as soon as the run is stopped.
        func run(timeout: TimeInterval, clock: any Clock<Duration>) async throws {
            // Stopped before it began: no thread then. It could finish, or fail
            // on a file, before the handler below ends the wait.
            try Task.checkCancellation()
            let timer = Task.detached { [self] in
                try await clock.sleep(for: .seconds(timeout))
                guard end(with: .failure(TimeoutError())) else { return }
                logger.error("hook_copy_timed_out files=\(self.copies.count, privacy: .public)")
            }
            defer { timer.cancel() }
            Thread.detachNewThread { [self] in
                let result = Result { try copy(workspace, copies) { isOver } }
                if !end(with: result) { workspace.remove() }
            }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let end = state.withLock { state in
                        if state.end == nil { state.waiter = continuation }
                        return state.end
                    }
                    if let end { continuation.resume(with: end) }
                }
            } onCancel: {
                end(with: .failure(CancellationError()))
            }
        }

        private var isOver: Bool {
            state.withLock { $0.end != nil }
        }

        /// Whether this was the first end, the one that counts.
        @discardableResult
        private func end(with result: Result<Void, any Error>) -> Bool {
            let (isFirst, waiter) = state.withLock { state in
                guard state.end == nil else { return (false, CheckedContinuation<Void, any Error>?.none) }
                state.end = result
                defer { state.waiter = nil }
                return (true, state.waiter)
            }
            waiter?.resume(with: result)
            return isFirst
        }
    }
#endif
