#if !APPSTORE
    import Automation
    import Core
    import Foundation
    import os.log
    import Pipeline

    private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "Hooks")

    extension PipelineController {
        /// The dispatcher reads the list of hooks as it is at every event and
        /// every start, and hears of each change.
        static func makeHooks(settings: AppSettings, notifier: any AppNotifying, environment: QueueEnvironment) -> HookDispatcher {
            let hooks = HookDispatcher(hooks: { [settings] in settings.hookSubscribers }, notifier: notifier, run: environment.runHook)
            settings.onHooksChanged = { [weak hooks] in hooks?.hooksChanged() }
            let removeState = environment.removeHookState
            settings.onHookInstanceRetired = { [weak hooks] instance in
                // Told to stop, it can still write there until it has ended.
                let program = hooks?.runningProgram(with: instance)
                Task.detached(priority: .utility) {
                    await program?.value
                    removeState(instance)
                }
            }
            return hooks
        }

        /// Tells the hooks of a recording that just ended, without holding up
        /// the watch loop that calls it.
        ///
        /// A job is announced only once the job list that names it has been
        /// written: if the app died before, the recording would come back under
        /// another job ID, and the one the hook got would never exist. Not
        /// longer than `hookJobListWait`: a list that cannot be written keeps
        /// no hook from learning that the recording ended.
        func recordingFinished(_ recording: FinishedRecording) {
            // Both now: the time in the event is that of the end, and a hook the
            // user adds or changes during the wait below was not meant.
            let subscribers = hooks.subscribers(to: .recordingFinished)
            guard !subscribers.isEmpty else { return }
            let occurredAt = Date()
            _ = recordingHooks.track { [hooks, queue, hookJobListWait] in
                // Off the main actor, since it looks at the files.
                let payload = await Task.detached { HookPayload(recording, occurredAt: occurredAt) }.value
                if case let .queued(job) = recording.outcome,
                   await !TerminationFlush.run(within: hookJobListWait, { await queue.awaitSnapshotFlush() }) {
                    logger.warning(
                        "[\(job.uuidString.prefix(8).lowercased(), privacy: .public)] hook_sent_before_job_list event=recording.finished",
                    )
                }
                hooks.send(payload, to: subscribers)
                // Part of the work, so that a quit waits for the program's start.
                await hooks.waitForStarts()
            }
        }
    }
#endif
