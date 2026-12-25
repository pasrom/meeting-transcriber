#if !APPSTORE
    import Core
    import Foundation
    import Observation
    import os.log

    private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "Hooks")

    /// Hands events to the user's hooks and remembers what failed, in memory
    /// only: a quit forgets what is waiting.
    ///
    /// Every hook has a queue of its own and runs one program at a time, in the
    /// order the events came, so a hanging one delays only itself. An event is
    /// started at most once per hook unless the user asks for it again.
    ///
    /// Nothing here waits for a program: `send` returns at once. When the
    /// dispatcher goes away its programs keep running; only taking consent back
    /// stops one.
    @MainActor
    @Observable
    package final class HookDispatcher {
        /// Calls `onStart` when the program has been started; a run that ends
        /// without a start does not have to.
        package typealias Run = @Sendable (
            _ path: String, _ input: Data, _ copies: [HookFileCopy], _ onStart: @escaping @Sendable () -> Void,
        ) async -> HookRun

        /// The most events one hook holds: waiting, running and failed together.
        nonisolated static let limit = 100

        /// An event as it is sent, and sent again: its bytes do not change.
        struct Event: Equatable {
            let name: String
            let input: Data
            /// Made anew at every start, so of the files as they are then.
            let copies: [HookFileCopy]
            /// For the log, in the short form the pipeline's lines carry.
            let job: String
        }

        package struct Failure: Identifiable {
            package let id = UUID()
            let event: Event
            package let endedAt: Date
            package let run: HookRun

            package var eventName: String {
                event.name
            }
        }

        package struct Status {
            package fileprivate(set) var isRunning = false
            package fileprivate(set) var waiting = 0
            /// Oldest first.
            package fileprivate(set) var failures: [Failure] = []
            /// Events that found the queue full and were not taken.
            package fileprivate(set) var notDelivered = 0
        }

        /// Over all hooks, for `/state`.
        package struct Counts: Codable, Equatable {
            package fileprivate(set) var waiting = 0
            package fileprivate(set) var running = 0
            package fileprivate(set) var failed = 0

            package static let empty = Self()
        }

        private struct Running {
            let event: Event
            let task: Task<Void, Never>
            /// Ends when the program has been started, or never will be.
            let started: Task<Void, Never>
        }

        private struct Queue {
            var waiting: [Event] = []
            var running: Running?
            var failures: [Failure] = []
            var notDelivered = 0
            /// A failure was announced, and since then the hook has not
            /// succeeded and the user has not acted on the list.
            var failureAnnounced = false

            var isFull: Bool {
                waiting.count + failures.count + (running == nil ? 0 : 1) >= HookDispatcher.limit
            }
        }

        private var queues: [HookConfiguration.ID: Queue] = [:]
        private let hooks: () -> [HookConfiguration]
        private let notifier: any AppNotifying
        private let run: Run

        /// - Parameter hooks: the user's list as it is now. Asked again before
        ///   every start, so an answer taken back in between counts.
        package init(
            hooks: @escaping () -> [HookConfiguration],
            notifier: any AppNotifying,
            run: @escaping Run = HookDispatcher.runProgram,
        ) {
            self.hooks = hooks
            self.notifier = notifier
            self.run = run
        }

        /// The production way to run a hook.
        package nonisolated static let runProgram: Run = { await HookRunner().run($0, input: $1, copies: $2, onStart: $3) }

        // MARK: - Events

        /// Whether a hook would get such an event now.
        package func hasSubscriber(for event: HookPayload.Event) -> Bool {
            hooks().contains { $0.accepts(event.rawValue) }
        }

        /// Queues the event in every hook that is on and subscribed to it.
        /// Returns whether at least one took it.
        @discardableResult
        package func send(_ payload: HookPayload) -> Bool {
            let name = payload.event.rawValue
            let subscribers = hooks().filter { $0.accepts(name) }
            guard !subscribers.isEmpty else { return false }
            let job = payload.jobID.map { String($0.prefix(8).lowercased()) } ?? "-"
            let input: Data
            do {
                input = try payload.line()
            } catch {
                logger.error("[\(job, privacy: .public)] hook_event_not_encoded event=\(name, privacy: .public)")
                return false
            }
            let event = Event(name: name, input: input, copies: payload.copies, job: job)
            // Every one of them, not up to the first that takes it.
            return subscribers.map { enqueue(event, in: $0.id) }.contains(true)
        }

        private func enqueue(_ event: Event, in hook: HookConfiguration.ID) -> Bool {
            var queue = queues[hook, default: Queue()]
            if queue.isFull {
                guard !queue.failures.isEmpty else {
                    queue.notDelivered += 1
                    queues[hook] = queue
                    logger.warning(
                        "[\(event.job, privacy: .public)] hook_not_delivered hook=\(hook, privacy: .public) event=\(event.name, privacy: .public) reason=full dropped=\(queue.notDelivered, privacy: .public)",
                    )
                    return false
                }
                queue.failures.removeFirst()
            }
            queue.waiting.append(event)
            queues[hook] = queue
            startNext(hook)
            return true
        }

        private func startNext(_ hook: HookConfiguration.ID) {
            while let queue = queues[hook], queue.running == nil, let event = queue.waiting.first {
                queues[hook]?.waiting.removeFirst()
                guard let configuration = configuration(hook), configuration.accepts(event.name) else {
                    logger.info(
                        "[\(event.job, privacy: .public)] hook_dropped hook=\(hook, privacy: .public) event=\(event.name, privacy: .public) reason=withdrawn",
                    )
                    continue
                }
                let run = run
                let path = configuration.path
                // Weak, and never cancelled on the way out: the program goes on
                // without the dispatcher.
                let (starts, start) = AsyncStream.makeStream(of: Never.self)
                let task = Task { [weak self] in
                    let result = await run(path, event.input, event.copies) { start.finish() }
                    start.finish()
                    self?.ended(event, in: hook, with: result)
                }
                // A task, because more than one can wait for it and a stream has
                // one reader.
                let started = Task { for await _ in starts {} }
                queues[hook]?.running = Running(event: event, task: task, started: started)
            }
        }

        private func ended(_ event: Event, in hook: HookConfiguration.ID, with result: HookRun) {
            guard var queue = queues[hook] else { return }
            queue.running = nil
            logger.info(
                "[\(event.job, privacy: .public)] hook_ended hook=\(hook, privacy: .public) event=\(event.name, privacy: .public) result=\(result.outcome.summary, privacy: .public) seconds=\(result.duration, format: .fixed(precision: 1), privacy: .public) waiting=\(queue.waiting.count, privacy: .public)",
            )
            guard configuration(hook) != nil else {
                queues[hook] = nil
                return
            }
            switch result.outcome {
            case .succeeded:
                queue.failureAnnounced = false

            case .stopped:
                break

            default:
                queue.failures.append(Failure(event: event, endedAt: Date(), run: result))
                if !queue.failureAnnounced {
                    queue.failureAnnounced = true
                    // Without its name: `/state` shows title and body.
                    notifier.notify(title: "A hook failed", body: "See \(SettingsSection.hooks.location).")
                }
            }
            queues[hook] = queue
            startNext(hook)
        }

        // MARK: - The end of the app

        /// Returns once every program that is due has been started, or could not
        /// be. What waits behind a running program is not due.
        package func waitForStarts() async {
            for running in queues.values.compactMap(\.running) {
                await running.started.value
            }
        }

        /// The app is about to exit: what waits is lost, and the log says how
        /// much. A program that runs is left alone.
        package func dropWaiting() {
            let count = counts.waiting
            guard count > 0 else { return }
            for hook in Array(queues.keys) {
                queues[hook]?.waiting = []
            }
            logger.warning("hook_dropped reason=quit events=\(count, privacy: .public)")
        }

        // MARK: - The user

        /// To be called after every change of the hook list. Drops what is
        /// waiting for a hook that may no longer have it, stops such a run, and
        /// forgets a hook that is gone.
        package func hooksChanged() {
            for hook in Array(queues.keys) {
                let current = configuration(hook)
                let waiting = queues[hook]?.waiting ?? []
                let kept = waiting.filter { current?.accepts($0.name) == true }
                if kept.count < waiting.count {
                    queues[hook]?.waiting = kept
                    logger.info("hook_dropped hook=\(hook, privacy: .public) reason=withdrawn events=\(waiting.count - kept.count, privacy: .public)")
                }
                if let running = queues[hook]?.running {
                    // Its queue goes once the program has ended.
                    if current?.accepts(running.event.name) != true { running.task.cancel() }
                } else if current == nil {
                    queues[hook] = nil
                }
            }
        }

        /// Puts the failed events at the end of the queue, oldest first,
        /// unchanged. One the hook no longer gets stays where it is.
        package func runAgain(_ hook: HookConfiguration.ID) {
            guard let current = configuration(hook), let failures = queues[hook]?.failures else { return }
            queues[hook]?.failures = failures.filter { !current.accepts($0.event.name) }
            queues[hook]?.failureAnnounced = false
            queues[hook]?.waiting += failures.map(\.event).filter { current.accepts($0.name) }
            startNext(hook)
        }

        package func clearFailures(_ hook: HookConfiguration.ID) {
            queues[hook]?.failures = []
            queues[hook]?.failureAnnounced = false
            queues[hook]?.notDelivered = 0
        }

        // MARK: - Status

        package func status(of hook: HookConfiguration.ID) -> Status {
            guard let queue = queues[hook] else { return Status() }
            return Status(
                isRunning: queue.running != nil, waiting: queue.waiting.count, failures: queue.failures,
                notDelivered: queue.notDelivered,
            )
        }

        package var counts: Counts {
            queues.values.reduce(into: Counts()) { counts, queue in
                counts.waiting += queue.waiting.count
                counts.running += queue.running == nil ? 0 : 1
                counts.failed += queue.failures.count
            }
        }

        private func configuration(_ hook: HookConfiguration.ID) -> HookConfiguration? {
            hooks().first { $0.id == hook }
        }
    }
#endif
