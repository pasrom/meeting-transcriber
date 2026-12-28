import Core
import Foundation
import Pipeline
import ProtocolGen
import SpeechProcessing

/// How `QueueEnvironment` is wired in production, with the staging-folder
/// recovery it hands each new queue. Split out of `PipelineController.swift` to
/// keep that file under the `file_length` limit, as `AppSettings+Computed` and
/// `AudioMixer+AssetFallback` are. Pure move; no behavioural difference from
/// declaring these inline.
extension PipelineController.QueueEnvironment {
    static var production: Self {
        Self(
            logDir: AppPaths.ipcDir,
            stagingDir: AppPaths.recordingsDir,
            uploadsDir: AppPaths.uploadsDir,
            speakersDB: AppPaths.speakersDB,
            recognitionStatsLog: RecognitionStatsLog.defaultPath,
            stageTimingLog: StageTimingLog.defaultPath,
            protocolTemplateStore: .production,
            recoverStagedRecordings: stagingRecovery(dataDir: AppPaths.dataDir),
        )
    }

    /// `dataDir` holds the token of the automation server, and what a write of
    /// it left behind when the process ended goes with that of the queue's two
    /// folders.
    static func stagingRecovery(dataDir: URL) -> @MainActor (PipelineQueue) -> Void {
        { PipelineController.recoverStagedRecordings(into: $0, dataDir: dataDir) }
    }
}

extension PipelineController {
    /// Fire-and-forget: dir scan + per-file attr probes run off-main so app
    /// startup (and the first call to `enqueueFiles`) isn't blocked by a slow
    /// filesystem. Recovered jobs appear in `queue.jobs` once the scan returns.
    private static func recoverStagedRecordings(into q: PipelineQueue, dataDir: URL) {
        // Taken here, before any wait for another recovery: the age guards
        // that tell a crashed recording from a live one are measured from it.
        let requestedAt = Date()
        Task {
            // Rescue recordings whose writer was killed mid-stream (#379), then
            // hand off to the orphan scan which enqueues the results. Off the
            // main actor, through `StagingRecoveryGate` (one recovery at a time
            // in this process), so the dir scans + per-file rewrites/re-mixes
            // don't block startup. Order matters, and `recover` keeps it:
            //   1. create the processed-recordings ledger if there is none, so
            //      its one-time seeding never sees the mix step 3 writes,
            //   2. repair unfinalized WAV headers so a crashed mic track reads,
            //   3. re-mix crashed recordings (raw app .tmp + mic) into a _mix.wav,
            //   4. delete the temps that are empty or mixed.
            // The staging folder and the ledger come from the queue, not from
            // `AppPaths`: the steps repair, re-mix and delete files, so a
            // controller built against another staging folder would otherwise
            // reach into the real one, which is exactly what injecting the
            // folder was meant to prevent.
            let failed = await StagingRecoveryGate.recover(
                in: q.stagingDir, seeding: q.processedLedger, otherOwnFolders: [dataDir], requestedAt: requestedAt,
            )
            if !failed.isEmpty { q.onRecordingsNotRecovered?(failed) }
            await q.recoverOrphanedRecordings(recordingsDir: q.stagingDir)
        }
    }

    /// What the staging recovery of `queue` asks and reports.
    func configureRecovery(of queue: PipelineQueue) {
        queue.recordOnlyRecovery = RecordOnlyRecovery(
            isOn: { [settings] in settings.recordOnly },
            destination: { [outputDirectory] in await outputDirectory.recordOnlyDestination() },
            notifier: notifier,
        )
        queue.onRecordingsNotRecovered = { [weak self, staging = queue.stagingDir] in self?.reportNotRecovered($0, in: staging) }
    }

    /// Tell the user about recordings the staging recovery could not put
    /// together. The recovery names each once per launch, however often it
    /// tries.
    func reportNotRecovered(_ stems: [String], in staging: URL) {
        let folder = OutputSettingsLogic.displayPath(for: staging, home: FileManager.default.homeDirectoryForCurrentUser)
        notifier.notify(
            title: "Recording not recovered",
            body: "The audio of \(stems.joined(separator: ", ")) is kept in \(folder), but could not be put together. "
                + "The disk may be full. The app tries again after its next launch.",
        )
    }
}
