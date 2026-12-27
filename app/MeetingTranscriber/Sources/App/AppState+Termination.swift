// What a quit waits for, as `AppState` answers it (see `TerminationFlush`).
// All of it reads `watching` and `pipeline` at quit time rather than capturing
// a loop or a queue earlier, so it follows whichever ones exist by then.
extension AppState: AppTerminating {
    var hasWorkBeforeQuit: Bool {
        watching.hasWorkBeforeQuit || pipeline.hasPendingSnapshotWrites || pipeline.hasRecordingHooksToStart
            || standaloneCaptions.holdsCaptions
    }

    func finishRecordingBeforeQuit() async {
        // Queued before watching closes recording admission, run after it.
        let captions = standaloneCaptions.stopForQuit()
        await watching.finishForQuit()
        await captions.value
        // Their caption flush may have begun after the watching finish waited for transcript ends.
        await liveTranscription.transcriptEnds.waitForAll()
        // Last, since it needs no waiting to happen: when the budget runs out
        // before, the start still comes if the process lives long enough.
        await pipeline.awaitRecordingHookStarts()
    }

    func flushSnapshotsBeforeQuit() async {
        await pipeline.awaitSnapshotFlushes()
    }

    func tearDownBeforeExit() {
        idleSleepGuard.stop()
        // What the quit's budget did not let finish: an `end` now, so a reader stops.
        liveTranscription.endTranscriptsNow()
        #if !APPSTORE
            pipeline.hooks.dropWaiting()
            stopPersistentLogStreamer()
        #endif
        // Last: while macOS asks the user about the key, this waits, up to its
        // limit. A second of that is left to a pane that still has one to hand over.
        settings.finishSavingAPIKeysBeforeQuit(reserve: 1)
    }
}
