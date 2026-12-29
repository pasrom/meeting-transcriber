import Audio
import Foundation

/// The recorder factory `WatchLoop` is handed: a fresh recorder per recording,
/// configured for it.
///
/// Its own file because `WatchingController.swift` sits at the line cap; the
/// members it reaches into (`makeRecorder`, `liveTranscription`, `settings`, `channelHealth`)
/// are internal rather than private for exactly that.
@MainActor
extension WatchingController {
    /// Build the `recorderFactory` closure for `WatchLoop`. Returns a fresh
    /// `DualSourceRecorder` on each invocation; when live captions are eligible,
    /// the coordinator installs mic + app live sinks that pipe captured buffers to
    /// the `LiveTranscriptionController`. `async` so standalone captions can
    /// close their capture first; the prior recording's caption flush is not waited for.
    func makeRecorderFactory() -> @MainActor () async -> any RecordingProvider {
        { [weak self, makeRecorder] in
            // Every attempt, including one whose recorder then fails to start.
            self?.channelHealth.forgetLastRecording()
            let recorder = makeRecorder()
            // Live captions tap the concrete recorder's buffer sinks, so this is
            // the production recorder or nothing. An injected double has no
            // sinks and needs none: captions are off in every test that uses one.
            if let dualSource = recorder as? DualSourceRecorder {
                // Read per recording, so a change applies from the next one
                // without restarting watching.
                dualSource.silentTrackWatchdogEnabled = self?.settings.silentTrackWatchdogEnabled ?? false
                dualSource.micStartsMuted = self?.settings.startRecordingsMicMuted ?? false
                dualSource.boostQuietBuiltInMic = self?.settings.boostQuietBuiltInMic ?? true
                dualSource.micRawArrayGainStore = self?.settings.micRawArrayGainStore
                dualSource.onTracksUnfinished = { [weak self] in
                    let alert = ChannelHealthController.unfinishedTracksAlert
                    self?.notifier.notify(title: alert.title, body: alert.body, urgency: alert.urgency)
                }
                await self?.liveTranscription.attachSinks(to: dualSource)
            }
            // Last, and without a wait after it: the recorder starts in this same
            // turn, so no test can begin in between.
            self?.willOpenDevices()
            return recorder
        }
    }
}
