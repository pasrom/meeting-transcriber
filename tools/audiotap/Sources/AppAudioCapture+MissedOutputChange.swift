import CoreAudio
import Foundation
import os.log

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "AppAudioCapture")

/// A tap is built on the output that was the default when its attempt began. A
/// change after that reading and before the adoption reached nobody: the
/// listener's report is dropped while a restart runs, and at the first start
/// the listener does not exist yet. So the default is read once more when a tap
/// is in use, as `MicInputSession` does for the default input.
@available(macOS 14.2, *)
extension AppAudioCapture {
    /// Rebuilds in a row for a change found this way. One that finds the
    /// default as the tap was built on ends the row. A default that moves
    /// within every single attempt must not keep the capture restarting, and
    /// the tap hears the app whichever output it is built on.
    static let maxMissedOutputRebuilds = 3

    /// Where the default is read: the read can wait on a stuck audio server for
    /// good (issue #588), and must hold up neither the main queue, nor the
    /// restarts, nor the next read.
    static let missedOutputQueue = DispatchQueue(
        label: "com.meetingtranscriber.audiotap.missed-output", qos: .userInitiated, attributes: .concurrent,
    )

    /// Main queue. `reported` says whether the listener was there to report a
    /// change, so that one it could not report gets its event here.
    func checkForMissedOutputChange(reported: Bool = true) {
        guard let session = tapSession, session.outputUID != nil else { return }
        Self.missedOutputQueue.async { [weak self, readDefaultOutputUID] in
            let current = readDefaultOutputUID()
            DispatchQueue.main.async { self?.rebuildIfOutputMoved(to: current, since: session, reported: reported) }
        }
    }

    /// Main queue. Nothing to do when the capture or its tap is another one by
    /// now: a stop or a change the listener reported came first.
    private func rebuildIfOutputMoved(to current: String?, since session: AppTapSession, reported: Bool) {
        guard isRunning, tapSession === session, let current else { return }
        guard current != session.outputUID else {
            missedOutputRebuilds = 0
            return
        }
        guard missedOutputRebuilds < Self.maxMissedOutputRebuilds else {
            logger.warning(
                "App audio: the default output changed while the tap was being built, again after \(Self.maxMissedOutputRebuilds, privacy: .public) restarts in a row for that; keeping the tap until it changes once more",
            )
            return
        }
        let action = deviceChangeCoordinator.handle(.deviceChanged)
        guard action != .ignore else { return }
        missedOutputRebuilds += 1
        if !reported { eventLog.recordDeviceChange(.app) { current } }
        eventLog.record(.app, .restart(.outputDeviceChange))
        logger.info("App audio: the default output changed while the tap was being built, recreating tap...")
        applyAction(action)
    }
}
