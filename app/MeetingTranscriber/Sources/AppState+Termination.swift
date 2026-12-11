// What a quit waits for, as `AppState` answers it (see `TerminationFlush`).
// All of it reads `watching` and `pipeline` at quit time rather than capturing
// a loop or a queue earlier, so it follows whichever ones exist by then.
extension AppState: AppTerminating {
    var hasWorkBeforeQuit: Bool {
        watching.hasWorkBeforeQuit || pipeline.hasPendingSnapshotWrites || standaloneCaptions.holdsCaptions
    }

    func finishRecordingBeforeQuit() async {
        // Queued before watching closes recording admission, run after it.
        let captions = standaloneCaptions.stopForQuit()
        await watching.finishForQuit()
        await captions.value
        // Their caption flush may have begun after the watching finish waited for transcript ends.
        await liveTranscription.transcriptEnds.waitForAll()
    }

    func flushSnapshotsBeforeQuit() async {
        await pipeline.awaitSnapshotFlushes()
    }

    func tearDownBeforeExit() {
        // What the quit's budget did not let finish: an `end` now, so a reader stops.
        liveTranscription.endTranscriptsNow()
        #if !APPSTORE
            stopPersistentLogStreamer()
        #endif
    }
}
