import Pipeline

// The pipeline side of a quit (see `TerminationFlush`): whether a snapshot
// write or the start of a hook is still owed, and waiting for it.
extension PipelineController {
    // Every queue this controller builds writes the same file, so asking the
    // current queue covers the writes of the queues it replaced as well:
    // they all go through the one `PipelineSnapshotStore` for that file.

    /// Whether a snapshot write has not landed on disk yet.
    var hasPendingSnapshotWrites: Bool {
        queue.isSnapshotWorkerActive
    }

    /// Whether a hook still has to be told of a recording that ended.
    var hasRecordingHooksToStart: Bool {
        #if !APPSTORE
            !recordingHooks.isEmpty
        #else
            false
        #endif
    }

    /// Return once the hooks have been started for the recordings that ended,
    /// not once they are done: a program of the user's own outlives the app. A
    /// hook that is busy is not waited for.
    func awaitRecordingHookStarts() async {
        #if !APPSTORE
            await recordingHooks.waitForAll()
        #endif
    }

    /// Whether a hook runs that a quit stops: one of the app's own, or a test of
    /// one, or one that is asked for speaker names.
    var isHookToStopRunning: Bool {
        #if !APPSTORE
            hooks.isBuiltInRunning || nameQuestions.isAsking
        #else
            false
        #endif
    }

    /// Tell those asked for names to stop, and ask no more.
    func stopNameQuestions() {
        #if !APPSTORE
            nameQuestions.stopForQuit()
        #endif
    }

    /// Return once the app's own hooks have done what they have to do.
    func awaitBuiltInHooks() async {
        #if !APPSTORE
            await hooks.waitForBuiltIns()
        #endif
    }

    /// Stop the app's own hooks, and return once they and those asked for names
    /// have ended. One that ignores the request is killed a second later.
    func stopHooks() async {
        #if !APPSTORE
            async let questions: Void = nameQuestions.waitForEnd()
            await hooks.stopBuiltIns()
            await questions
        #endif
    }

    /// Return once every snapshot write has landed, including one that a
    /// state change made while this was waiting started. Not bounded here;
    /// the caller bounds it (see `TerminationFlush`).
    func awaitSnapshotFlushes() async {
        await queue.awaitSnapshotFlush()
    }
}
