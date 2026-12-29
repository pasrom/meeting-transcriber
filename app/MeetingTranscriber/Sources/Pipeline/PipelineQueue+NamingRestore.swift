import Core
import Foundation
import os.log
import ProtocolGen

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "PipelineQueue")

/// What became of a restored job's naming data.
enum NamingDataRestore {
    case restored
    /// Its folder is there and the data is not, or it cannot be decoded.
    case missing
    /// It could not be read, or its folder is not there: a drive that is not
    /// connected, a share that is not mounted.
    case outOfReach
}

/// Naming data of jobs that wait for speaker names, read back from the output
/// folder when a queue takes them over from a snapshot or another queue.
package extension PipelineQueue {
    /// On a job whose naming data is out of reach, and the text of its row in
    /// the menu. Fixed text: a warning is shown, saved and sent to clients.
    static let namingDataOutOfReachWarning =
        "The speaker data of this meeting cannot be read. Check that the drive with its output folder is connected"

    internal static let namingDataLostWarning = "The speaker data of this meeting is gone, so its speakers cannot be named"

    internal static let namingDataGivenUpWarning = "Finished without speaker names, because its speaker data could not be read"

    /// The user's way out for a job in `namingDataOutOfReach`. Its folder may
    /// never come back: deleted, or, in the sandbox, one the app no longer has
    /// access to since another output folder was chosen. The app cannot tell
    /// these from a drive that is not connected, so it does not decide itself.
    func finishWithoutSpeakerNames(id: UUID) {
        guard namingDataOutOfReach.contains(id) else { return }
        finishWithoutNamingData(id, warning: Self.namingDataGivenUpWarning)
    }

    /// Try again for the jobs in `namingDataOutOfReach`, once their drive may
    /// be back. A job that is still out of reach keeps waiting.
    func retryNamingDataOutOfReach() {
        guard !namingDataOutOfReach.isEmpty else { return }
        bringBackNamingData()
    }

    /// Read the naming data of every waiting job that has none in memory, then
    /// do what a restored job is due: the automatic names when its wait is
    /// over, else the naming window, or with auto-open off a notification,
    /// since it never makes the transition again.
    ///
    /// The timeout comes after the read and covers only jobs whose data came
    /// back with it. Without the data the automatic names cannot be accepted,
    /// and the transcript the notes are made from is on the same drive. A job
    /// that had its data may be open in the naming window right now.
    internal func bringBackNamingData() {
        let before = jobs.map(\.warnings)
        let restored = restoreNamingData()
        if jobs.map(\.warnings) != before { saveSnapshot() }
        cleanupStalePending(among: restored)
        announceRestoredSpeakerNaming(restored)
    }

    /// Returns the jobs whose data is back.
    private func restoreNamingData() -> Set<UUID> {
        var restored: Set<UUID> = []
        var lost: [UUID] = []
        for job in jobs where job.state == .speakerNamingPending && speakerNamingDataByJob[job.id] == nil {
            switch namingDataRestore(of: job) {
            case .restored:
                restored.insert(job.id)
                namingDataOutOfReach.remove(job.id)
                removeWarning(id: job.id, Self.namingDataOutOfReachWarning)

            case .outOfReach:
                logger.warning("[\(job.shortID, privacy: .public)] naming_data_out_of_reach")
                namingDataOutOfReach.insert(job.id)
                addWarning(id: job.id, Self.namingDataOutOfReachWarning)

            case .missing:
                logger.warning("[\(job.shortID, privacy: .public)] naming_data_missing, finishing the job")
                lost.append(job.id)
            }
        }
        for id in lost {
            finishWithoutNamingData(id, warning: Self.namingDataLostWarning)
        }
        return restored
    }

    private func namingDataRestore(of job: PipelineJob) -> NamingDataRestore {
        guard let slug = job.namingSlug else { return .missing }
        let result = naming.restore(jobID: job.id, slug: slug, in: sidecarDirsNewestFirst(of: job))
        // A job from before the folders were recorded is looked for in the
        // current one, which says nothing about the drive its files are on.
        if result == .missing, let folder = job.transcriptPath?.deletingLastPathComponent(),
           !FileManager.default.fileExists(atPath: folder.path) {
            return .outOfReach
        }
        return result
    }

    /// The normal transition, so terminal handling, artifact retention,
    /// callbacks and the durable job record stay in sync with every other
    /// completion path. It marks no output for retention: the speakers were
    /// never confirmed, so the transcript is the unconfirmed draft and the
    /// audio stays.
    ///
    /// The notes were waiting for the names. With a provider and a transcript
    /// they are put on offer (`hasRetryableMeetingNotes`) rather than started:
    /// they would be written with the automatic names, which nobody accepted.
    /// A transcript whose folder is away counts: the retry reads it once the
    /// folder is back.
    private func finishWithoutNamingData(_ id: UUID, warning: String) {
        namingDataOutOfReach.remove(id)
        removeWarning(id: id, Self.namingDataOutOfReachWarning)
        addWarning(id: id, warning)
        if let job = job(withID: id), !job.hasSavedProtocol, let transcript = job.transcriptPath,
           FileManager.default.fileExists(atPath: transcript.path)
           || !FileManager.default.fileExists(atPath: transcript.deletingLastPathComponent().path),
           !Self.existingNotes(for: job, transcriptPath: transcript), let generator = protocolGeneratorFactory?() {
            recordNotesFailure(id: id, generator is UnavailableProviderGenerator ? .noProvider : .other)
        }
        updateJobState(id: id, to: .done)
    }
}
