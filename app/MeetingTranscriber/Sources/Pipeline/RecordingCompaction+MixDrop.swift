import Core
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "RecordingCompaction")

/// The mix-drop part of a compaction run ("Keep combined recording" off):
/// a two-track recording's combined file is removed only after
/// `KeptMixProof` rebuilt it exactly from the two tracks and the sidecar's
/// delay, in a commit turn that rechecks everything first. The rule is
/// `KeptMixPolicy`; the sequence and its crash points are in
/// `docs/architecture/pipeline.md`.
extension RecordingCompaction {
    /// Remove the combined recording of one entry if the proof allows it,
    /// and clear its mark unless what kept the mix may change by next time.
    func dropMix(
        _ candidate: RecordingCompactionPlan.Candidate,
        in recordings: URL,
        context: Context,
        summary: inout RecordingCompactionSummary,
    ) async {
        inWorkPaths = []
        defer { inWorkPaths = [] }
        var retry = false
        switch await proveAndRemoveMix(of: candidate.jobID, under: candidate.root, in: recordings, context: context) {
        case .removed:
            summary.mixesRemoved += 1

        case .forgotten:
            summary.mixesForgotten += 1

        case let .kept(reason):
            summary.mixesKept[reason, default: 0] += 1
            // Two listed mixes resolve only through a FLAC part that takes
            // this entry; without one, waiting would repeat this every run.
            let entry = registry.entry(of: candidate.jobID, under: candidate.root)
            retry = !reason.isPermanent && (reason != .ambiguous || entry.map(flacWillTake) == true)
        }
        if !retry, mayClearMark(root: candidate.root, recordings: recordings), registry.clearAwaiting(.mixDrop, jobID: candidate.jobID, root: candidate.root) {
            summary.marksCleared += 1
        }
    }

    private enum MixOutcome: Equatable {
        case removed, forgotten
        case kept(KeptMixPolicy.Skip)
    }

    /// The policy on the main actor; the file facts and the proof off it;
    /// the folder flushed, so the tracks' names are on the disk before the
    /// mix's goes; then the commit turn.
    private func proveAndRemoveMix(
        of jobID: UUID, under root: URL, in recordings: URL, context: Context,
    ) async -> MixOutcome {
        guard let entry = registry.entry(of: jobID, under: root) else { return .kept(.noMix) }
        inWorkPaths.formUnion(entry.paths.map(RecordingRetentionPolicy.pathKey))
        let environment = RecordingRetentionPolicy.Environment.live(excludedPaths: [], scopedRoot: context.scopeRoot)
        let files: KeptMixPolicy.Files
        switch KeptMixPolicy.files(of: entry.paths, root: root, environment: environment) {
        case let .failure(reason): return .kept(reason)
        case let .success(listed): files = listed
        }
        let facts = await worker.fileFacts(files.all)
        // A listed mix that is gone (removed by hand, or a quit between the
        // unlink and the forget below) beside tracks that are all there, and
        // still so after the await: a rename meanwhile is no removal.
        if facts.first?.source == .missing, KeptMixPolicy.skip(for: Array(facts.dropFirst())) == nil {
            guard entryStillStanding(files, jobID: jobID, root: root, context: context) != nil,
                  Self.liveStamp(files.mix) == nil else { return .kept(.recheckFailed) }
            registry.forget([files.mix], of: jobID)
            context.repointJobAudio(jobID, files.mix, nil)
            return .forgotten
        }
        // Every verdict after an await is on the paths read before it: one
        // that would clear the mark stands only while the entry still lists
        // them (an AI-title rename meanwhile moves them all).
        func kept(_ reason: KeptMixPolicy.Skip) -> MixOutcome {
            reason.isPermanent && entryStillStanding(files, jobID: jobID, root: root, context: context) == nil
                ? .kept(.recheckFailed) : .kept(reason)
        }
        if let skip = KeptMixPolicy.skip(for: facts) { return kept(skip) }
        // A mix the folder or its flags will not let go is not proven again
        // on every run for nothing; the mark stays for when it can go.
        guard await worker.canUnlink(files.mix) else { return .kept(.unlinkFailed) }
        // Read off the main actor, once the facts say it is a regular file
        // whose content is here.
        let sidecar = await worker.readSidecar(files.sidecar)
        let delay: TimeInterval
        switch KeptMixPolicy.decide(.success(files), sidecar: sidecar) {
        case let .skip(reason): return kept(reason)
        case let .attempt(_, micDelay): delay = micDelay
        }
        let stamps = facts.map(\.source)
        guard !isCancelled else { return .kept(.cancelled) }
        do {
            try await worker.proveMix(files, micDelay: delay, in: proofFolder)
        } catch {
            return kept(Self.mixSkip(for: error))
        }
        guard !isCancelled else { return .kept(.cancelled) }
        await worker.syncFolder(recordings)
        return commitMixRemoval(files, unchanged: stamps, jobID: jobID, root: root, context: context)
    }

    /// The entry, while the registry is saved, it still lists exactly
    /// `files` and no unfinished job holds any of them; nil otherwise.
    private func entryStillStanding(
        _ files: KeptMixPolicy.Files, jobID: UUID, root: URL, context: Context,
    ) -> RetainedRecording? {
        let environment = RecordingRetentionPolicy.Environment.live(excludedPaths: [], scopedRoot: context.scopeRoot)
        guard registry.isPersisted, let entry = registry.entry(of: jobID, under: root),
              (try? KeptMixPolicy.files(of: entry.paths, root: root, environment: environment).get()) == files,
              !RecordingRetentionPolicy.isInUse(entry, excludedPaths: inUse(context))
        else { return nil }
        return entry
    }

    /// How long the main-actor unlink took, in milliseconds only; a warning
    /// above 50 ms, the point where it shows in the UI.
    private static func logUnlinkDuration(_ duration: Duration) {
        let milliseconds = duration / .milliseconds(1)
        if milliseconds > 50 {
            logger.warning("Compaction mix unlink took \(milliseconds, format: .fixed(precision: 1), privacy: .public) ms on the main actor")
        } else {
            logger.debug("Compaction mix unlink took \(milliseconds, format: .fixed(precision: 1), privacy: .public) ms")
        }
    }

    /// Why a proof did not pass. Only a difference is a verdict on the mix;
    /// a file that does not open as audio is too; the rest (a cancel, a full
    /// temporary folder, a rebuild the environment stopped) is tried again.
    private static func mixSkip(for error: any Error) -> KeptMixPolicy.Skip {
        switch error {
        case KeptRecordingCompressor.Failure.mismatch:
            return .mismatch

        case KeptMixProof.Failure.lowSpace:
            return .lowSpace

        case KeptMixProof.Failure.undecodable:
            return .undecodable

        case is CancellationError:
            return .cancelled

        default:
            // Domain and code only: the description of a file error names
            // the file, and its name is the meeting title.
            let error = error as NSError
            logger.warning("Compaction could not rebuild a mix: \(error.domain, privacy: .public) \(error.code, privacy: .public)")
            return .rebuildFailed
        }
    }

    /// The commit: one main-actor turn, no suspension. The registry is
    /// saved; the entry still lists exactly these four files (an AI-title
    /// rename moves them, a FLAC conversion renames them); no unfinished job
    /// holds any of them; retention is not about to delete them; each file
    /// is the size and age it had before the proof; the setting still asks
    /// for it. Then the mix is unlinked and forgotten in the same turn. The
    /// unlink is on the main actor on purpose, unlike the FLAC part's: the
    /// recheck and the removal are then one turn, so no enqueue, rename or
    /// retention pass can land between them. A crash between the unlink and
    /// the registry write leaves the mix listed but gone, which retention
    /// tolerates and the next run forgets. The cost is one `unlink(2)` on the
    /// main actor, which a hung mount can hold; its duration is logged.
    private func commitMixRemoval(
        _ files: KeptMixPolicy.Files,
        unchanged before: [RecordingCompactionPlan.TrackFacts.Source],
        jobID: UUID,
        root: URL,
        context: Context,
    ) -> MixOutcome {
        guard !isCancelled else { return .kept(.cancelled) }
        guard let entry = entryStillStanding(files, jobID: jobID, root: root, context: context),
              !RecordingRetentionPolicy.isDue(entry, now: now(), settings: retentionSettings()),
              files.all.map({ Self.liveStamp($0).map(RecordingCompactionPlan.TrackFacts.Source.regular) }) == before
        else { return .kept(.recheckFailed) }
        let started = ContinuousClock.now
        let removal = Result { try removeMix(files.mix) }
        Self.logUnlinkDuration(ContinuousClock.now - started)
        do {
            try removal.get()
        } catch CocoaError.fileNoSuchFile {
            // Gone already: the listing follows.
        } catch {
            logger.warning("Compaction could not remove a mix: \(error.localizedDescription, privacy: .private)")
            return .kept(.unlinkFailed)
        }
        registry.forget([files.mix], of: jobID)
        context.repointJobAudio(jobID, files.mix, nil)
        return .removed
    }
}
