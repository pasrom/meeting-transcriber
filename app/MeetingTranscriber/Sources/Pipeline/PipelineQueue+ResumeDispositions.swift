import Foundation

extension PipelineQueue {
    /// What to do with each job that was interrupted mid-run, decided before
    /// the reset loop overwrites the state it is decided from.
    ///
    /// The filesystem is only touched for a job that could actually use the
    /// answer. `loadSnapshot` runs on the main actor at launch, and the output
    /// folder may be a network mount, so statting every restored job's
    /// transcript here would be blocking work the state guard then discards.
    /// A job that recorded a second folder costs one more stat, and only until
    /// the first candidate that holds the file answers.
    func resumeDispositions(for loaded: [PipelineJob]) -> [UUID: ProtocolResumeDisposition] {
        var dispositions: [UUID: ProtocolResumeDisposition] = [:]
        for job in loaded where job.state == .generatingProtocol || job.state == .waiting {
            if job.voicesLeftOut == true {
                dispositions[job.id] = resumeWithoutVoices(job)
                continue
            }
            guard job.state == .generatingProtocol else { continue }
            let namingDataOnDisk = sidecarDirsNewestFirst(of: job).contains { folder in
                SpeakerNamingStore(outputDir: folder).hasNamingData(slug: job.namingSlug)
            }
            let disposition = ProtocolResumePolicy.decide(
                interruptedIn: job.state,
                namingDataOnDisk: namingDataOnDisk,
                transcriptExists: Self.fileExists(job.transcriptPath),
                hasNamingSlug: job.namingSlug != nil,
                protocolExists: protocolIsComplete(job),
            )
            if disposition != .fullRun { dispositions[job.id] = disposition }
        }
        return dispositions
    }

    /// Once the voices are out of a job's transcript, that is the one to use,
    /// whatever else is still on disk.
    private func resumeWithoutVoices(_ job: PipelineJob) -> ProtocolResumeDisposition {
        protocolIsComplete(job) ? .finish : .resumeProtocolOnly
    }

    /// An older local protocol can still exist during a corrected
    /// speaker-name export. It must not complete an interrupted export without
    /// regenerating from the corrected transcript, unless this run wrote it
    /// before the export began.
    private func protocolIsComplete(_ job: PipelineJob) -> Bool {
        (!job.hasPendingNotionExport || job.hasInterruptedNotionExportWithBackup) && Self.fileExists(job.protocolPath)
    }

    /// Finish an answer that leaves voices out. Its naming data is read back
    /// unless what is in memory is the one it was given to: with a drive away,
    /// an older copy from another folder may have been read before.
    func finishLeavingOut(_ job: PipelineJob) {
        guard let answer = job.leaveOutAnswer else { return }
        if speakerNamingDataByJob[job.id]?.transcript?.id != answer.transcriptID, let slug = job.namingSlug {
            _ = naming.restore(jobID: job.id, slug: slug, in: sidecarDirsNewestFirst(of: job))
        }
        naming.finishLeavingOut(jobID: job.id)
    }

    /// Retry for a job the user left voices out of.
    func continueWithoutVoices(at index: Int) {
        var job = jobs[index]
        // Its drive may have been away at the launch.
        takeBackUnfinishedRename(of: &job)
        jobs[index] = job
        jobs[index].error = nil
        jobs[index].finishedAt = nil
        removeWarning(id: job.id, Self.rawTranscriptRetainedOnErrorWarning)
        terminalJobStore?.remove(jobID: job.id)
        guard job.voicesLeftOut == true else {
            finishLeavingOut(job)
            return
        }
        protocolResumeDispositions[job.id] = resumeWithoutVoices(job)
        updateJobState(id: job.id, to: .waiting)
        triggerProcessing()
    }
}
