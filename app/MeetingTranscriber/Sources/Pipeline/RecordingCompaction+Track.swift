import Core
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "RecordingCompaction")

/// One track of an entry: its copy encoded, verified, committed under its
/// final name and the WAV removed last (`RecordingCompaction`'s per-track
/// sequence).
extension RecordingCompaction {
    /// The bytes saved are the WAV's size less its copy's.
    enum TrackOutcome: Equatable {
        case compressed(saved: Int64), resumed(saved: Int64)
        case forgotten, nothing
        case skipped(RecordingCompactionPlan.TrackSkip)
    }

    /// One WAV track of an entry, with the names its copy goes through.
    struct Track {
        let wav: URL
        let flac: URL
        let partial: URL
        let jobID: UUID

        init?(_ wav: URL, of jobID: UUID) {
            guard let flac = KeptRecordingCompressor.compressedURL(for: wav) else { return nil }
            self.wav = wav
            self.flac = flac
            partial = KeptRecordingCompressor.partialURL(for: flac)
            self.jobID = jobID
        }
    }

    func compactTrack(_ track: Track, in recordings: URL, context: Context) async -> TrackOutcome {
        let (wav, flac, partial, jobID) = (track.wav, track.flac, track.partial, track.jobID)
        let destinationListed = registry.entry(listing: flac, for: jobID) != nil
        let facts = await worker.facts(wav, flac)
        switch RecordingCompactionPlan.action(for: facts, destinationListed: destinationListed) {
        case let .skip(reason):
            return .skipped(reason)

        case .nothingToDo:
            return .nothing

        case .forgetSource:
            registry.forget([wav], of: jobID)
            return .forgotten

        case .resume:
            // Both listed after a cut-off run: the copy must still be the
            // source's before the source goes.
            // Only a copy that decodes to other samples is a mismatch for
            // good; a cancel or a read error may not happen next time.
            do {
                try await worker.verify(flac, wav)
            } catch {
                return .skipped(Self.skip(for: error))
            }
            guard !isCancelled else { return .skipped(.cancelled) }
            guard registry.isPersisted, registry.entry(listing: flac, for: jobID) != nil,
                  let entry = registry.entry(listing: wav, for: jobID),
                  !RecordingRetentionPolicy.isInUse(entry, excludedPaths: inUse(context))
            else { return .skipped(.recheckFailed) }
            // The cut-off run may have stopped before it pointed the job at the copy.
            context.repointJobAudio(jobID, wav, flac)
            let saved = Self.savedBytes(source: facts.source, copy: Self.liveIdentity(flac))
            return await removeSource(of: track, in: recordings, context: context).map(TrackOutcome.skipped)
                ?? .resumed(saved: saved)

        case .encode:
            guard case let .regular(before) = facts.source else { return .nothing }
            do {
                try await worker.prepare(wav, partial)
            } catch {
                return .skipped(Self.skip(for: error))
            }
            // The verified copy, so the commit renames that file and no other.
            let verified = await worker.identity(partial)
            // An encoder that ignored the cancel still returns here: nothing
            // is committed after a cancel.
            guard !isCancelled else {
                _ = await worker.remove(partial)
                return .skipped(.cancelled)
            }
            guard let verified, commit(track, unchanged: before, verified: verified, context: context) else {
                _ = await worker.remove(partial)
                return .skipped(.recheckFailed)
            }
            return await removeSource(of: track, in: recordings, context: context).map(TrackOutcome.skipped)
                ?? .compressed(saved: Self.savedBytes(source: facts.source, copy: verified))
        }
    }

    /// Why writing or reading back a copy failed, as a skip. Only what the
    /// compressor found wrong with the file is permanent; a cancel or an I/O
    /// error (a full disk, a read error) may not happen next time.
    static func skip(for error: any Error) -> RecordingCompactionPlan.TrackSkip {
        switch error {
        case let failure as KeptRecordingCompressor.Failure:
            return .init(failure)

        case is CancellationError:
            return .cancelled

        default:
            logger.warning("Compaction could not write or read a copy: \(error.localizedDescription, privacy: .private)")
            return .writeFailed
        }
    }

    /// The commit: one main-actor turn, no suspension. The entry must still
    /// list the WAV (an AI-title rename or a newer recording on the path
    /// stops that), no unfinished job may hold any of its paths, retention
    /// must not be about to delete it, the WAV must be the one compared, the
    /// partial the one verified, and the final name must be free. Then the
    /// copy's final name is listed before the rename creates it, so a crash
    /// in between leaves a listed path that does not exist (tolerated
    /// everywhere) and never an untracked file under a track name. False
    /// leaves the partial for the caller to remove.
    func commit(
        _ track: Track,
        unchanged before: RecordingCompactionPlan.TrackFacts.Stamp,
        verified: RecordingCompactionPlan.FileIdentity,
        context: Context,
    ) -> Bool {
        let (wav, flac, partial, jobID) = (track.wav, track.flac, track.partial, track.jobID)
        guard registry.isPersisted,
              let entry = registry.entry(listing: wav, for: jobID),
              !RecordingRetentionPolicy.isInUse(entry, excludedPaths: inUse(context)),
              !RecordingRetentionPolicy.isDue(entry, now: now(), settings: retentionSettings()),
              Self.liveStamp(wav) == before,
              Self.liveIdentity(partial) == verified,
              !FileManager.default.fileExists(atPath: flac.path)
        else { return false }
        registry.register(jobID: jobID, paths: [flac], root: entry.root, recordedAt: entry.recordedAt)
        guard registry.isPersisted else {
            registry.forget([flac], of: jobID)
            return false
        }
        do {
            try rename(partial, flac)
        } catch {
            registry.forget([flac], of: jobID)
            logger.warning("Compaction could not rename a copy: \(error.localizedDescription, privacy: .private)")
            return false
        }
        context.repointJobAudio(jobID, wav, flac)
        return true
    }

    /// Sync the folder, so the copy's name is on the disk before the WAV's
    /// goes; check the entry still lists the WAV (an AI-title rename during
    /// the sync moved it, and its new name must not be forgotten) and that no
    /// job took it into use meanwhile (a re-import); remove it; and forget it
    /// only once it is gone. Nil when it was removed.
    func removeSource(
        of track: Track, in recordings: URL, context: Context,
    ) async -> RecordingCompactionPlan.TrackSkip? {
        await worker.syncFolder(recordings)
        guard let entry = registry.entry(listing: track.wav, for: track.jobID),
              !RecordingRetentionPolicy.isInUse(entry, excludedPaths: inUse(context)),
              // The copy is there, right before its WAV goes.
              Self.liveIdentity(track.flac) != nil else { return .recheckFailed }
        guard await worker.remove(track.wav) else { return .writeFailed }
        registry.forget([track.wav], of: track.jobID)
        return nil
    }
}
