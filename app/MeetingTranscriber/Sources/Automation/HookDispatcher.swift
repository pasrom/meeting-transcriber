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
    /// `send` waits for no program and returns at once. When the dispatcher goes
    /// away its programs keep running. One is stopped when its hook may no longer
    /// have the event or is set to something else, and a ready-made one at a quit
    /// (`stopBuiltIns`), which is also what the waiting functions are for.
    @MainActor
    @Observable
    package final class HookDispatcher {
        /// Calls `onStart` when the program has been started; a run that ends
        /// without a start does not have to.
        package typealias Run = @Sendable (
            _ program: HookProgram, _ input: Data, _ copies: [HookFileCopy], _ onStart: @escaping @Sendable () -> Void,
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
            /// What the hook was when the event came. Changed since then, it
            /// would send the event somewhere else, or send something else.
            var program: HookProgram
        }

        package struct Failure: Identifiable {
            package let id = UUID()
            let event: Event
            package let endedAt: Date
            package let run: HookRun
            /// The hook has other settings now than when it got the event.
            package fileprivate(set) var isFromBeforeChange = false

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
        /// For a quit, so never taken back.
        private var startsNoBuiltIn = false
        /// The tests of ready-made hooks, under a key for each: on no list, but a quit has to
        /// end them too.
        private var tests: [UUID: Task<Void, Never>] = [:]
        private let hooks: () -> [any HookSubscriber]
        private let notifier: any AppNotifying
        private let run: Run
        private let testRunner: HookRunner

        /// - Parameter hooks: the user's list as it is now. Asked again before
        ///   every start, so an answer taken back in between counts.
        package convenience init(
            hooks: @escaping () -> [any HookSubscriber],
            notifier: any AppNotifying,
            run: @escaping Run = HookDispatcher.runProgram,
        ) {
            self.init(hooks: hooks, notifier: notifier, run: run, testRunner: HookRunner())
        }

        /// - Parameter testRunner: what a test of a ready-made hook is run with, `run` being for events.
        init(hooks: @escaping () -> [any HookSubscriber], notifier: any AppNotifying, run: @escaping Run, testRunner: HookRunner) {
            self.hooks = hooks
            self.notifier = notifier
            self.run = run
            self.testRunner = testRunner
        }

        /// The production way to run a hook.
        package nonisolated static let runProgram: Run = { await HookRunner().run($0, input: $1, copies: $2, onStart: $3) }

        // MARK: - Events

        /// Whether a hook would get such an event now.
        package func hasSubscriber(for event: HookPayload.Event) -> Bool {
            !subscribers(to: event).isEmpty
        }

        /// The hooks that would get such an event now, as they are now.
        package func subscribers(to event: HookPayload.Event) -> [any HookSubscriber] {
            hooks().filter { $0.accepts(event.rawValue) }
        }

        /// Queues the event in every hook that is on and subscribed to it.
        /// Returns whether at least one took it.
        @discardableResult
        package func send(_ payload: HookPayload) -> Bool {
            send(payload, to: subscribers(to: payload.event))
        }

        /// The same for an event of a moment ago, with the subscribers of that
        /// time. A hook that is not among them, or was changed since, does not
        /// get it.
        @discardableResult
        package func send(_ payload: HookPayload, to earlier: [any HookSubscriber]) -> Bool {
            let name = payload.event.rawValue
            let subscribers = subscribers(to: payload.event).filter { hook in
                earlier.contains { $0.id == hook.id && $0.program == hook.program }
            }
            guard !subscribers.isEmpty else { return false }
            let job = payload.jobID.map { String($0.prefix(8).lowercased()) } ?? "-"
            let input: Data
            do {
                input = try payload.line()
            } catch {
                logger.error("[\(job, privacy: .public)] hook_event_not_encoded event=\(name, privacy: .public)")
                return false
            }
            // Every one of them, not up to the first that takes it.
            return subscribers.map { hook in
                enqueue(Event(name: name, input: input, copies: payload.copies, job: job, program: hook.program), in: hook.id)
            }.contains(true)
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
                if startsNoBuiltIn, case .builtIn = event.program {
                    logger.warning(
                        "[\(event.job, privacy: .public)] hook_dropped hook=\(hook, privacy: .public) event=\(event.name, privacy: .public) reason=quit",
                    )
                    continue
                }
                guard mayHave(event, hook) else {
                    logger.info(
                        "[\(event.job, privacy: .public)] hook_dropped hook=\(hook, privacy: .public) event=\(event.name, privacy: .public) reason=withdrawn",
                    )
                    continue
                }
                let run = run
                // Weak, and never cancelled on the way out: the program goes on
                // without the dispatcher.
                let (starts, start) = AsyncStream.makeStream(of: Never.self)
                let task = Task { [weak self] in
                    let result = await run(event.program, event.input, event.copies) { start.finish() }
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

        private var runningBuiltIns: [Task<Void, Never>] {
            queues.values.compactMap(\.running).compactMap { running in
                if case .builtIn = running.event.program { running.task } else { nil }
            } + tests.values
        }

        /// Whether a ready-made hook runs, or a test of one, which a quit would stop.
        package var isBuiltInRunning: Bool {
            !runningBuiltIns.isEmpty
        }

        /// Returns once no ready-made hook runs or waits any more. One can take
        /// ten minutes, so the caller sets the limit.
        package func waitForBuiltIns() async {
            while let task = runningBuiltIns.first {
                await task.value
            }
        }

        /// For a quit: stops the ready-made hooks, starts no other from here on
        /// and returns once they have ended. One would go on to an address that
        /// the user may change after the next launch, with nobody to stop it. One
        /// that ignores the request is killed a second later, and that is done
        /// from this process, so the quit has to wait for it. The caller sets the
        /// limit: one that is stuck in the system does not end even then. A
        /// program of the user's own is left alone.
        package func stopBuiltIns() async {
            startsNoBuiltIn = true
            runningBuiltIns.forEach { $0.cancel() }
            await waitForBuiltIns()
        }

        /// The app is about to exit: what waits is lost, and the log says how
        /// much. What `stopBuiltIns` dropped before has a line for each event.
        package func stopForQuit() {
            startsNoBuiltIn = true
            let count = counts.waiting
            for hook in Array(queues.keys) {
                queues[hook]?.waiting = []
            }
            if count > 0 { logger.warning("hook_dropped reason=quit events=\(count, privacy: .public)") }
        }

        // MARK: - The user

        /// To be called after every change of the hook list. Drops what is
        /// waiting for a hook that may no longer have it, or that is set to
        /// something else now, stops such a run, and forgets a hook that is gone.
        package func hooksChanged() {
            for hook in Array(queues.keys) {
                let waiting = queues[hook]?.waiting ?? []
                let kept = waiting.filter { mayHave($0, hook) }
                if kept.count < waiting.count {
                    queues[hook]?.waiting = kept
                    logger.info("hook_dropped hook=\(hook, privacy: .public) reason=withdrawn events=\(waiting.count - kept.count, privacy: .public)")
                }
                if let running = queues[hook]?.running {
                    // Its queue goes once the program has ended.
                    if !mayHave(running.event, hook) { running.task.cancel() }
                } else if configuration(hook) == nil {
                    queues[hook] = nil
                }
            }
        }

        /// Puts the failed events at the end of the queue, oldest first,
        /// unchanged. One the hook no longer gets stays where it is, and so does
        /// one from before a change of the hook unless `includingOlder` says
        /// that the user wants it sent with the new settings.
        package func runAgain(_ hook: HookConfiguration.ID, includingOlder: Bool = false) {
            guard let current = configuration(hook), let failures = queues[hook]?.failures else { return }
            let program = current.program
            var (kept, again): ([Failure], [Event]) = ([], [])
            for failure in failures {
                var event = failure.event
                if current.accepts(event.name), includingOlder || event.program == program {
                    event.program = program
                    again.append(event)
                } else {
                    kept.append(failure)
                }
            }
            queues[hook]?.failures = kept
            queues[hook]?.failureAnnounced = false
            queues[hook]?.waiting += again
            startNext(hook)
        }

        package func clearFailures(_ hook: HookConfiguration.ID) {
            queues[hook]?.failures = []
            queues[hook]?.failureAnnounced = false
            queues[hook]?.notDelivered = 0
        }

        // MARK: - Tests of a ready-made hook

        /// Tries a ready-made hook with settings that need not be saved, see
        /// `BuiltInHookTest`. Ends early when the caller is cancelled, and at a quit.
        package func sendTest(_ settings: BuiltInHookSettings, to destination: HookDestination? = nil) async -> BuiltInHookTest.Result {
            var result = BuiltInHookTest.Result.failed(reason: HookRun.Outcome.stopped.summary)
            guard !startsNoBuiltIn else { return result }
            let id = UUID()
            let test = Task {
                result = await BuiltInHookTest.send(settings, to: destination, with: testRunner)
                tests[id] = nil
            }
            tests[id] = test
            await withTaskCancellationHandler { await test.value } onCancel: { test.cancel() }
            return result
        }

        // MARK: - Status

        package func status(of hook: HookConfiguration.ID) -> Status {
            guard let queue = queues[hook] else { return Status() }
            let program = configuration(hook)?.program
            let failures = queue.failures.map { failure in
                var failure = failure
                failure.isFromBeforeChange = failure.event.program != program
                return failure
            }
            return Status(
                isRunning: queue.running != nil, waiting: queue.waiting.count, failures: failures,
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

        /// Ends with the ready-made hook that runs with this instance now, also
        /// when it is on no list any more. Nil when none does.
        package func runningProgram(with instance: UUID) -> Task<Void, Never>? {
            queues.values.compactMap(\.running).first { running in
                if case let .builtIn(program) = running.event.program { program.instance == instance } else { false }
            }?.task
        }

        /// Whether the hook as it is now is the one the event was for, and still
        /// gets such events.
        private func mayHave(_ event: Event, _ hook: HookConfiguration.ID) -> Bool {
            guard let current = configuration(hook) else { return false }
            return current.accepts(event.name) && current.program == event.program
        }

        private func configuration(_ hook: HookConfiguration.ID) -> (any HookSubscriber)? {
            hooks().first { $0.id == hook }
        }
    }
#endif
