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
            // Also in `.waiting`: a launch can end before it gets to the job.
            if job.notesAwaitExport == true, Self.fileExists(job.protocolPath) {
                dispositions[job.id] = .finish
                continue
            }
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

    /// The notes are on disk: what is left is the export they may still be owed
    /// and the terminal transition. The token's read can wait for the user; a
    /// quit there finds the job as it was, since `notesAwaitExport` stays.
    func finishRestored(_ job: PipelineJob) async {
        protocolResumeDispositions.removeValue(forKey: job.id)
        // An earlier export was still running: it may have made its page.
        let wasSending = job.notionExportStatus == .inProgress
        let configuration = job.notesAwaitExport == true && !wasSending ? await resolveNotionExport(jobID: job.id).configuration : nil
        await readSettledTranscript(of: job.id)
        guard let index = jobs.firstIndex(where: { $0.id == job.id }) else { return }
        jobs[index].notesAwaitExport = nil
        let speakerNames = job.notesSpeakerNames ?? job.notionExportSpeakerNames ?? []
        if wasSending || configuration != nil {
            // Unless it is queued below, it is left to Retry as interrupted.
            jobs[index].beginNotionExport(speakerNames: speakerNames, localBackupSaved: true)
        }
        if let configuration, let backup = notionBackup(of: job) {
            queueNotionExport(PendingNotionExport(
                protocolMD: backup.notes, transcript: backup.transcript, speakerNames: speakerNames,
                configuration: configuration, savedLocally: true,
            ), jobID: job.id)
        }
        if pendingNotionExports[job.id] == nil, jobs[index].hasInterruptedNotionExportWithBackup {
            jobs[index].finishNotionExport(succeeded: false)
            recordNotionExportFailure(jobID: job.id, reason: Self.notionExportInterruptedReason)
        }
        eventLog.append(jobID: job.id, event: "finished_after_restore", from: .waiting, to: .done)
        markOutputWritten(jobID: job.id, output: job.protocolPath)
        noteSavedNotes(of: job.id)
        updateJobState(id: job.id, to: .done)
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
        // Made before the quit, whatever became of an earlier export.
        let notesAreMade = job.notesAwaitExport == true && Self.fileExists(job.protocolPath)
        protocolResumeDispositions[job.id] = notesAreMade ? .finish : resumeWithoutVoices(job)
        updateJobState(id: job.id, to: .waiting)
        triggerProcessing()
    }
}
