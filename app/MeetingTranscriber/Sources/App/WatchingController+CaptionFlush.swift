import Foundation

/// Starting the live-caption flush when a recording ends. Its own file because
/// `WatchingController.swift` sits near the line cap.
@MainActor
extension WatchingController {
    /// Commit the pending caption tail of the recording that just ended. Not
    /// called for a call split: the next call attaches in the same main-actor
    /// stretch, before a flush started here would run, so its `attachSinks`
    /// starts the last call's flush itself.
    func startCaptionFlush() {
        if let captionFlushOverride {
            captionFlushOverride()
        } else {
            flushLiveTranscriptionAfterRecording()
        }
    }

    /// ASR retention must cover the buffered caption tail after recording stops.
    /// A count also covers overlapping stop/quick-restart flush tasks.
    /// With a live transcript open, held in `transcriptEnds` so a quit waits for it:
    /// the flush writes the recording's last lines and starts its `end`. Without one
    /// it writes nothing to disk, and a quit does not wait for it.
    func flushLiveTranscriptionAfterRecording() {
        captionFlushesInFlight += 1
        // Read now: the next recording may attach before this task runs.
        let generation = liveTranscription.recordingGeneration
        let flush: @MainActor () async -> Void = { [weak self] in
            guard let self else { return }
            defer { self.captionFlushesInFlight -= 1 }
            await self.liveTranscription.flush(endingRecording: generation)
        }
        if liveTranscription.hasOpenTranscriptFile {
            liveTranscription.transcriptEnds.track(flush)
        } else {
            Task { await flush() }
        }
    }
}
