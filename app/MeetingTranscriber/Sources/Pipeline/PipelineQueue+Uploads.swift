import Core
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "PipelineQueue")

/// Files the automation API received: which job owns one, and deleting it
/// once nothing reads it.
extension PipelineQueue {
    /// The job's audio when the job owns it: a job made from an upload
    /// (`PipelineJob.uploadID`). Every upload decision keys on this, never on
    /// where the file sits: a job imported by path owns nothing, even when its
    /// path is a stored upload, so it can never delete one an unused upload ID
    /// still names. Reads no file, so the menu may ask it through
    /// `canRetryJob` on every render.
    func uploadedAudio(of job: PipelineJob) -> URL? {
        job.uploadID == nil ? nil : job.mixPath
    }

    /// The error of an upload job the restore would have to run again from
    /// its audio after its upload was already deleted.
    static let uploadGoneOnRestore =
        "The uploaded file was already deleted when this job had to run again after a restart. Upload it again."

    /// End in `.error` the upload jobs among `missing`, restored jobs the
    /// restore would have to run again from audio that is gone, instead of
    /// dropping them as it drops any other such job. Their upload was deleted
    /// on purpose when they parked for names; a re-diarization or a confirm
    /// that a quit interrupted then sends them back to `.waiting`. Ending them
    /// with a reason and a finished-job record lets a client polling the job
    /// read why, where a dropped job answers 404. Returns their IDs.
    func failRestoredUploadJobs(
        among missing: [PipelineJob], in loaded: inout [PipelineJob], interruptedIn: [UUID: JobState],
    ) -> Set<UUID> {
        let lost = Set(missing.filter { uploadedAudio(of: $0) != nil }.map(\.id))
        for index in loaded.indices where lost.contains(loaded[index].id) {
            loaded[index].state = .error
            loaded[index].error = Self.uploadGoneOnRestore
            loaded[index].recordFinishTime()
            let shortID = loaded[index].shortID
            logger.warning("[\(shortID, privacy: .public)] restored upload job failed: its upload is gone")
            eventLog.append(
                jobID: loaded[index].id, event: "upload_gone_on_restore", from: interruptedIn[loaded[index].id], to: .error,
            )
            recordTerminalJob(loaded[index])
        }
        return lost
    }

    /// Whether a job in `state` may still read its source audio. A job parked
    /// for speaker names reads only the sidecars stage 3 wrote, and a finished
    /// or failed one reads nothing; every earlier state may still run the
    /// audio through the pipeline.
    package static func stillReadsSourceAudio(_ state: JobState) -> Bool {
        !state.isTerminal && state != .speakerNamingPending
    }

    /// The job is done with its source audio (finished, failed, or removed):
    /// an upload is deleted once nothing else reads it, and any other file is
    /// recorded in the processed-recordings ledger as before. An upload stays
    /// out of the ledger: its only reader is the orphan scan of staging, and
    /// an upload's random name can never match anything there.
    func releaseSourceAudio(of job: PipelineJob) {
        if uploadedAudio(of: job) != nil {
            deleteUploadIfUnused(of: job)
        } else {
            processedLedger.markProcessed(mixPath: job.mixPath)
        }
    }

    /// Delete `job`'s uploaded file once nothing reads it. Called when the
    /// job parks for names (`updateJobState`) and through
    /// `releaseSourceAudio`. A failed upload job is not kept for Retry: on a
    /// host nobody looks at, a failed job is never dismissed, so its file
    /// would stay for good. The client still has the original and can upload
    /// it again.
    ///
    /// Kept while another job still reads the same file: one of this queue that
    /// has not got past the audio (`stillReadsSourceAudio`), or a run claimed
    /// for this job or this file on any queue of the process. The job's own
    /// claim is still open while its run reports the state, so it is ignored
    /// exactly when this queue is the one running the job; any other claim on
    /// the ID or the path holds, such as a copy of this job running on another
    /// queue while this one removes its copy.
    func deleteUploadIfUnused(of job: PipelineJob) {
        guard let file = uploadedAudio(of: job) else { return }
        let claimedElsewhere = pipelineRuns[job.id] == nil && inFlightRuns.isInFlight(job)
        guard !claimedElsewhere,
              !otherJobHoldsAudio(of: job, in: \.mixPaths, holderCounts: Self.stillReadsSourceAudio) else { return }
        do {
            try FileManager.default.removeItem(at: file)
            logger.info("[\(job.shortID, privacy: .public)] uploaded audio deleted")
        } catch CocoaError.fileNoSuchFile {
            // Already gone: deleted when the job parked for names.
        } catch {
            logger.error("[\(job.shortID, privacy: .public)] uploaded audio not deleted: \(error.localizedDescription, privacy: .public)")
        }
    }
}
