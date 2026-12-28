import CoreAudio
import Foundation
import os.log

private let logger = Logger(subsystem: "com.meetingtranscriber.audiotap", category: "AppAudioCapture")

/// Rebuilds the tap when a process that carries the app's calls is missing from
/// it (issue #1148), and logs a tap's first buffer. Every tap build looks those
/// processes up (`translatePIDs`), so this is only for one that connects to Core
/// Audio, or is relaunched, afterwards. Why the rebuild is a plain restart and
/// not behind the watchdog's setting: `docs/architecture/recording.md`.
@available(macOS 14.2, *)
extension AppAudioCapture {
    /// Each rebuild is exposed to the restart wedge (issue #588), and one per
    /// recording is what a daemon that starts late needs. The rest is for one
    /// that is relaunched, bounded in case it keeps crashing.
    static let maxCallAudioRebuilds = 3

    /// Called by `start()` once the capture runs.
    func followCallAudioProcesses() {
        callAudio.start { [weak self] live in self?.tapCallAudioProcesses(live) }
    }

    /// Rebuild the tap if it lacks one of `live`. Main queue, like every
    /// restart. Whatever is under way there settles it: while a restart runs
    /// this does nothing, since that restart looks the processes up itself and
    /// asks for another check once it is complete.
    private func tapCallAudioProcesses(_ live: [TappedProcess]) {
        guard isRunning, let session = tapSession else { return }
        // Object and pid together, in case a relaunched daemon got the old
        // one's object ID. A refused one is not worth another attempt.
        let known = session.tappedProcesses + session.refusedProcesses
        let missing = live.filter { !known.contains($0) }
        guard !missing.isEmpty else { return }
        let names = pidSummary(missing.map(\.pid))
        guard callAudioRebuilds < Self.maxCallAudioRebuilds else {
            // Nothing can act on a report any more, so stop reading the list.
            callAudio.stop()
            logger.error(
                "App audio: call audio process [\(names, privacy: .public)] is not in the tap, \(Self.maxCallAudioRebuilds, privacy: .public) rebuilds already in this recording; not rebuilding again",
            )
            return
        }
        let action = deviceChangeCoordinator.handle(.rebuildRequested)
        guard action != .ignore else { return }
        callAudioRebuilds += 1
        eventLog.record(.app, .restart(.callAudioProcessAppeared))
        logger.info(
            "App audio: call audio process [\(names, privacy: .public)] appeared after the tap was built; rebuilding the tap to include it (rebuild \(self.callAudioRebuilds, privacy: .public))",
        )
        applyAction(action)
    }

    /// The first buffer of a tap that was built for an app with a call audio
    /// process: how long the tap waited and what each tapped process was doing.
    /// With the lines of the tap build before it, this tells from a log whether
    /// a tap on the idle daemon began to deliver by itself, as it did on macOS
    /// 27.3. Called on the write queue; the read runs on the diagnostics queue.
    func logFirstCallAudioBuffer(from session: AppTapSession, arrivedAt ticks: UInt64) {
        guard !callAudio.lookup.bundleIDs.isEmpty else { return }
        let waited = Self.seconds(machTicksToSeconds(ticks - min(session.builtTicks, ticks)))
        logger.info(
            "App audio: first buffer \(waited, privacy: .public) s after the tap was built",
        )
        silentTrackDiagnostics.probeAsync(
            session.tappedProcesses, aggregateID: session.aggregateID, reason: "first buffer",
        )
    }
}
