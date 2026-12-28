import Audio
import Core
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "PipelineQueue")

/// What a queue needs to deliver a recovered recording as record-only.
package struct RecordOnlyRecovery {
    /// Whether the mode is on now.
    let isOn: @MainActor () -> Bool
    /// Asked once per write, like the watch loop's.
    let destination: @MainActor () async -> RecordOnlyDestination
    let notifier: any AppNotifying

    package init(
        isOn: @escaping @MainActor () -> Bool,
        destination: @escaping @MainActor () async -> RecordOnlyDestination,
        notifier: any AppNotifying,
    ) {
        self.isOn = isOn
        self.destination = destination
        self.notifier = notifier
    }
}

/// Recovered recordings that must not be transcribed or sent: they go to the
/// record-only folder, as the stop they never had would have put them there.
extension PipelineQueue {
    /// The mode may have been switched between the recording and the restart.
    /// Either setting is enough, so in doubt nothing is sent. The other mistake
    /// can be undone: the user imports the files.
    func isRecordOnly(_ recording: OrphanedRecording) -> Bool {
        recording.sidecar?.recordOnly == true || recordOnlyRecovery?.isOn() == true
    }

    func deliverRecordOnly(_ recordings: [OrphanedRecording]) async {
        guard !recordings.isEmpty else { return }
        guard let recovery = recordOnlyRecovery else {
            logger.error("\(recordings.count) recovered record-only recording(s) stay in staging: no output folder")
            return
        }
        for recording in recordings {
            guard let mix = recording.group.mix else { continue }
            // One write per recording in this process: another queue's recovery
            // can have found it as well.
            let claim = UUID()
            guard inFlightRuns.begin(jobID: claim, mixPath: mix) == .claimed else { continue }
            defer { inFlightRuns.end(jobID: claim) }
            // Another write of it can have ended since the scan. Its mix is
            // gone then, or in the ledger when it could not be removed.
            guard FileManager.default.fileExists(atPath: mix.path),
                  !processedLedger.load().contains(mix.standardizedFileURL.path) else { continue }
            let destination = await recovery.destination()
            do {
                let kept = try await Task.detached(priority: .utility) {
                    try RecordOnlyWrite(recovered: recording, mix: mix, destination: destination).perform().stagingFilesKept
                }.value
                inFlightRuns.noteDelivered(mixPath: mix)
                MicMuteLog.remove(besideMix: mix)
                if kept.contains(mix) { processedLedger.markProcessed(mixPath: mix) }
                logger.info("Recovered a recording as record-only")
            } catch {
                logger.error("Record-only recovery failed: \(error.logText, privacy: .public)")
                // The age limit of the scan does not apply to the first kind.
                let nextTry = recording.sidecar?.recordOnly == true
                    ? "after its next launch" : "after a launch within 24 hours of the recording"
                recovery.notifier.notify(
                    title: "Record-only output failed",
                    body: "A recovered recording could not be written: \(error.localizedDescription) "
                        + "It is kept, and the app tries again \(nextTry).",
                    urgency: .timeSensitive,
                )
            }
        }
    }
}

private extension RecordOnlyWrite {
    /// Reads the length of the mix when nothing says when it was recorded.
    init(recovered recording: PipelineQueue.OrphanedRecording, mix: URL, destination: RecordOnlyDestination) {
        let sidecar = recording.sidecar
        let startedAt = sidecar?.startedAt
            ?? DateFormatter.filenameStamp("yyyyMMdd_HHmmss").date(from: recording.group.stem)
            ?? (try? FileManager.default.attributesOfItem(atPath: mix.path)[.creationDate] as? Date)
            ?? Date()
        self.init(
            title: recording.title,
            appName: recording.appName,
            recording: RecordingResult(
                mixPath: mix, appPath: recording.group.app, micPath: recording.group.mic, micDelay: recording.micDelay,
                recordingStartDate: startedAt,
                recordingStopDate: sidecar?.stoppedAt ?? startedAt.addingTimeInterval(AudioMixer.duration(of: mix) ?? 0),
                micMuteIntervals: recording.micMuted,
            ),
            trigger: sidecar?.trigger,
            participants: sidecar?.participants ?? [],
            destination: destination,
            transfer: Self.linkOrCopy,
        )
    }
}
