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
        static func makeHooks(
            settings: AppSettings, notifier: any AppNotifying, run: @escaping HookDispatcher.Run,
        ) -> HookDispatcher {
            let hooks = HookDispatcher(hooks: { [settings] in settings.hooks }, notifier: notifier, run: run)
            settings.onHooksChanged = { [weak hooks] in hooks?.hooksChanged() }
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
            guard hooks.hasSubscriber(for: .recordingFinished) else { return }
            // Now, so that the time in the event is that of the end.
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
                hooks.send(payload)
                // Part of the work, so that a quit waits for the program's start.
                await hooks.waitForStarts()
            }
        }
    }
#endif
