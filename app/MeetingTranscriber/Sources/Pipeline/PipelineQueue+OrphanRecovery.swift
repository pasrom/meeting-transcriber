import Audio
import AudioTapLib
import Core
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "PipelineQueue")

/// Orphaned-recording recovery for `PipelineQueue`: the staging scan for
/// recordings no job tracks, and the jobs it creates for them. Its own file
/// because `PipelineQueue+Recovery.swift` reached the `file_length` cap.
extension PipelineQueue {
    // MARK: - Orphaned Recording Recovery

    /// A recording the staging scan will recover, with what it read beside it.
    struct OrphanedRecording {
        let group: PairedRecordingResolver.Group
        /// For a group with a mic track: from the mute log of a recording that
        /// never stopped (`MicMuteLog.forRecovery`), else from the sidecar.
        let micMuted: [MicMuteInterval]
        /// The recording sidecar written beside the mix before the recording
        /// was enqueued, so one whose job was lost keeps its title, app,
        /// participants and start. Nil without a readable one of its own.
        let sidecar: RecordingSidecar?
        /// The offset the mix was built with, from the sidecar. Zero without
        /// one, and for one the recording has no room for.
        let micDelay: TimeInterval

        init(group: PairedRecordingResolver.Group, loggedMutes: [MicMuteInterval]) {
            let sidecar = group.mix.flatMap(RecordingSidecar.recorded(besideMix:))
            self.group = group
            self.sidecar = sidecar
            micMuted = loggedMutes.isEmpty ? sidecar?.micMuteIntervals(app: group.app, mic: group.mic) ?? [] : loggedMutes
            micDelay = sidecar?.usableMicDelay(app: group.app, mic: group.mic) ?? 0
        }

        var title: MeetingTitle {
            sidecar?.recordedTitle ?? MeetingTitle(text: "Recovered Recording (\(group.stem))", origin: .placeholder)
        }

        var appName: String {
            sidecar?.appName ?? "Unknown"
        }
    }

    /// Scan `recordingsDir` for `*_mix.wav` files not tracked by any loaded job.
    /// Creates recovery jobs for untracked recordings younger than `maxAge`, or
    /// delivers them as record-only (`PipelineQueue+RecordOnlyRecovery.swift`).
    /// One whose sidecar says record-only has no age limit: nothing of it is
    /// sent, and it was made to be delivered.
    /// Skips files the pipeline is already finished with, successfully or not
    /// (tracked in processed_recordings.json).
    ///
    /// The directory scan + per-file `attributesOfItem` calls run on a
    /// detached task — startup callers don't block the UI on a potentially
    /// slow filesystem (e.g. iCloud-backed recordings dir). Mutations to
    /// `jobs` and the snapshot still happen on the main actor.
    package func recoverOrphanedRecordings(
        recordingsDir: URL,
        maxAge: TimeInterval = 86400,
    ) async {
        let scanned = await scanForOrphanedRecordings(recordingsDir: recordingsDir, maxAge: maxAge)
        await deliverRecordOnly(adoptOrphanedRecordings(scanned))
    }

    /// The recordings in `recordingsDir` that no job of this queue, no run in
    /// this process and no ledger entry accounts for, as of the call.
    func scanForOrphanedRecordings(
        recordingsDir: URL,
        maxAge: TimeInterval = 86400,
    ) async -> [OrphanedRecording] {
        // Read here, on the main actor, before the detached hop: the registry
        // is main-actor isolated, and reading it from inside the detached task
        // would be a different question anyway, asked later.
        let accountedFor = accountedForMixPaths()
        let ledger = processedLedger

        // Off-main: directory scan + processed-list read + per-file
        // attributesOfItem probes + filtering all happen here.
        return await Task.detached(priority: .utility) {
            let fm = FileManager.default
            guard let entries = try? fm.contentsOfDirectory(
                at: recordingsDir,
                includingPropertiesForKeys: [.fileSizeKey, .creationDateKey],
            ) else { return [] }
            let processedPaths = ledger.load()
            let now = Date()
            let recoverable = PairedRecordingResolver.resolve(urls: entries).paired.filter { group in
                // Groups without a real mix file (app+mic-only paired imports)
                // aren't recoverable from the dir scan alone.
                guard let mixURL = group.mix else { return false }
                let stdPath = mixURL.standardizedFileURL.path
                guard !accountedFor.contains(stdPath) else { return false }
                guard !processedPaths.contains(stdPath) else { return false }
                let attrs = try? fm.attributesOfItem(atPath: mixURL.path)
                if let created = attrs?[.creationDate] as? Date,
                   now.timeIntervalSince(created) > maxAge,
                   RecordingSidecar.recorded(besideMix: mixURL)?.recordOnly != true {
                    return false
                }
                // Header-only WAVs are 44 bytes.
                if let size = attrs?[.size] as? Int, size <= 44 {
                    return false
                }
                // A damaged one waits for the recovery to make it again.
                return DualSourceRecorder.hasItsMix(stem: group.stem, in: recordingsDir)
            }
            return MicMuteLog.forRecovery(recoverable, among: entries, in: recordingsDir, keepingLogsOf: accountedFor)
                .map { OrphanedRecording(group: $0.group, loggedMutes: $0.micMuted) }
        }.value
    }

    /// The mix paths a job of this queue or a run in this process already has,
    /// which the scan skips and the adoption checks again.
    private func accountedForMixPaths() -> Set<String> {
        Set(jobs.compactMap { $0.mixPath?.standardizedFileURL.path }).union(inFlightRuns.claimedAudioPaths)
    }

    /// Give each scanned orphan a job of its own, except the ones returned:
    /// those are record-only and get none.
    @discardableResult
    func adoptOrphanedRecordings(_ scanned: [OrphanedRecording]) -> [OrphanedRecording] {
        // Taking them on here would process each one on a queue nobody sees,
        // and a second time on the active one. With no successor left they
        // stay in staging for the next watch start or launch.
        if isRetired { return successor?.adoptOrphanedRecordings(scanned) ?? [] }

        // Asked again, because the scan was out on another task: a recording
        // the watch loop enqueued, or another queue started, meanwhile was in
        // neither set the scan checked, and a second job for it would end in
        // an error. One cancelled meanwhile has left the list, but its cancel
        // is in the ledger. One on the list of recordings to move can have no
        // mark there, and that move would take the audio from under the job.
        // Both files are read on the main actor, so not when the scan found
        // nothing, the usual answer.
        let accountedFor = scanned.isEmpty ? [] : accountedForMixPaths()
            .union(processedLedger.load()).union(stagingLeftovers.pathsToMove())
        // A record-only write that ended meanwhile is in none of them, but its
        // mix is gone.
        let untracked = scanned.filter { candidate in
            guard let mix = candidate.group.mix else { return false }
            return !accountedFor.contains(mix.standardizedFileURL.path) && FileManager.default.fileExists(atPath: mix.path)
        }

        let recordOnly = untracked.filter(isRecordOnly)
        let candidates = untracked.filter { !isRecordOnly($0) }
        guard !candidates.isEmpty else { return recordOnly }

        for candidate in candidates {
            let group = candidate.group
            guard let mixURL = group.mix else { continue }
            let title = candidate.title
            // No `capture`: a consumer that matches its own observations by
            // that window may have had this recording's before the job was lost.
            var job = PipelineJob(
                meetingTitle: title.text,
                appName: candidate.appName,
                mixPath: mixURL, appPath: group.app, micPath: group.mic,
                micDelay: candidate.micDelay, titleOrigin: title.origin, micMuteIntervals: candidate.micMuted,
                participants: candidate.sidecar?.participants ?? [],
                meetingStartTime: candidate.sidecar?.startedAt,
            )
            // The mute log stays beside the recording. This job is not on
            // disk yet (`saveSnapshot()` only schedules the write), so a
            // process that dies now adopts the recording again and needs the
            // log again. It goes when the recording leaves staging
            // (`persistAudioToOutput`).
            stampTranscriptOutputOptions(on: &job)
            jobs.append(job)
            eventLog.append(jobID: job.id, event: "recovered", from: nil, to: .waiting, recording: group.stem)
        }
        saveSnapshot()
        logger.info("Recovered \(candidates.count) orphaned recording(s)")
        triggerProcessing()
        return recordOnly
    }
}
