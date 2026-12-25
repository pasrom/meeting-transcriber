import Foundation
import Pipeline

/// What every loop the controller holds is wired to, whichever path built it.
///
/// Its own file because `WatchingController.swift` sits at the line cap; the
/// members it reaches into (`builtLoops`, `channelHealth`, `pipeline`) are internal rather
/// than private for exactly that.
@MainActor
extension WatchingController {
    /// Called from the `watchLoop` observer for each loop it is handed. A loop
    /// keeps these callbacks after it is let go of; `recorderStopped` ignores
    /// a recorder other than the one the level poll read last.
    func adopt(_ loop: WatchLoop) {
        builtLoops.add(loop)
        loop.onMicMuteAvailabilityChange = { [weak self] in self?.syncMicMuteHotkey() }
        loop.onRecorderStopped = { [weak self] in self?.channelHealth.recorderStopped($0) }
        #if !APPSTORE
            loop.onRecordingFinished = { [pipeline] in pipeline.recordingFinished($0) }
        #endif
    }
}
