// swiftlint:disable file_length - at the 600-line cap before `import Core` was added for the
// module cut; splitting the file is a move, which belongs in a change of its own.
import Audio
import Core
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "PipelineQueue")

/// Snapshot restore for `PipelineQueue`, split out of `PipelineQueue.swift` so
/// the primary class body drops under the `type_body_length` lint cap. Orphan
/// recovery is in `PipelineQueue+OrphanRecovery.swift`. An extension of a
/// globally `@MainActor`-isolated type inherits that isolation, so the moved
/// methods need no explicit annotation. Pure move; no behavior change.
extension PipelineQueue {
    // MARK: - Adopting the jobs of a replaced queue

    /// Take over the state of the queue this one replaces, instead of reading
    /// the snapshot file.
    ///
    /// The counterpart to `loadSnapshot()`, and it has to make the same
    /// decisions, because the only difference is where the jobs come from. A
    /// folder change is triggered by the very job transition whose snapshot
    /// write is still in flight, so the file on disk can still show a finished
    /// job as running; restoring it from there would queue that job a second
    /// time (issue #744). The queue being replaced holds the current state in
    /// memory, and the caller has already checked that it holds no unfinished
    /// work.
    ///
    /// Finished jobs are dropped with their sidecars, except failed Notion
    /// exports whose local protocol is still needed for a manual retry.
    /// Keeping every finished job looked harmless and is not: the reaper that
    /// removes a `.done` job after `completedJobLifetime` is a task owned by the
    /// queue the job came from, so an adopted job would carry no reaper, sit in
    /// the list and the snapshot indefinitely, keep its 16 kHz sidecars in the
    /// folder the user navigated away from, and offer the menu an "open" that
    /// reaches into a folder whose security scope died with the old queue.
    /// Failed jobs are kept, because the restore keeps them and a retry is
    /// what cleans up after them. Jobs that wait to be started
    /// (`isHoldingJobs`) are kept and start here.
    package func adoptJobs(of replaced: PipelineQueue) {
        // A write the replaced queue still owes is left to land. Both queues
        // write through the one `PipelineSnapshotStore` for this file, so it
        // lands before anything this queue saves, and what it holds is the
        // state just adopted. Dropping it lost that state whenever the
        // adoption itself writes nothing (see below): a job that had just
        // failed stayed on disk as running and ran again on the next launch.
        var adopted = replaced.jobs
        // An export still running there is not interrupted: it is stopped and
        // started again below, so a slow Notion never keeps the old queue (and
        // the settings it captured) alive.
        let handedOver = replaced.handOverRunningNotionExports()
        let recoveredNotionExports = recoverInterruptedNotionExports(in: &adopted, keeping: Set(handedOver.keys))
        discardFinishedJobs(from: &adopted)
        // First, since a job that owes only its notes needs no audio.
        protocolResumeDispositions = replaced.protocolResumeDispositions
        discardJobsWithMissingAudio(&adopted, interruptedIn: [:], keepingUnstarted: true)
        // A discard drops a job or, for an upload, ends it; interrupted-export
        // normalization is tracked separately, without comparing every field
        // on PipelineJob.
        let changed = adopted.map(\.state) != replaced.jobs.map(\.state) || recoveredNotionExports
        jobs = adopted
        knownFiles = replaced.knownFiles
        for job in jobs where job.state == .done && job.hasPendingNotionExport {
            recordTerminalJob(job)
        }
        // Only when this queue's list differs from what the replaced one held.
        // Every rebuild comes through here once the controller has built a queue
        // itself, including each watch start, and writing an unchanged (usually
        // empty) list would spend an atomic replace on nothing.
        if changed { saveSnapshot() }
        // Tasks, so they start after the caller has installed this queue's callbacks.
        resumeHandedOverNotionExports(handedOver)
        triggerProcessing()
    }

    /// Drop finished jobs and let their sidecars go with them.
    ///
    /// Shared by the restore and the adoption so the two cannot drift: both
    /// start a queue's job list, and which jobs a fresh list may contain is one
    /// decision, not two. It used to be written out at both call sites, held
    /// together only by a comment saying they had to agree.
    private func discardFinishedJobs(from list: inout [PipelineJob]) {
        let finished = list.filter { $0.state == .done && !$0.isHeldAfterCompletion }
        guard !finished.isEmpty else { return }
        list.removeAll { $0.state == .done && !$0.isHeldAfterCompletion }
        removeNamingDataOfDiscardedJobs(finished)
    }

    /// A stopped export is retried manually from its complete local backup.
    private func recoverInterruptedNotionExports(in list: inout [PipelineJob], keeping running: Set<UUID> = []) -> Bool {
        var changed = false
        for index in list.indices
            where list[index].state == .done && list[index].notionExportStatus == .inProgress
            && !running.contains(list[index].id) {
            list[index].finishNotionExport(succeeded: false)
            Self.noteNotionExportFailure(
                on: &list[index], reason: Self.notionExportInterruptedReason,
                backupSaved: list[index].protocolPath != nil,
            )
            changed = true
        }
        return changed
    }

    // MARK: - Snapshot Recovery

    /// Load pipeline queue from the JSON snapshot written by `saveSnapshot()`.
    /// Resets in-progress jobs to `.waiting`, discards `.done` jobs, and drops
    /// jobs whose `mixPath` no longer exists on disk.
    package func loadSnapshot() {
        var loaded: [PipelineJob]
        do {
            // A state saved but not yet on disk is the newer one: a queue that
            // replaces another restores while that queue's last write may
            // still be in flight, and the file would hand it the state before.
            guard let decoded = try PipelineSnapshotStore.latestJobs(in: logDir) else {
                logger.info("No pipeline snapshot to restore")
                return
            }
            loaded = decoded
        } catch {
            logger.error("Failed to load pipeline snapshot: \(error.logText, privacy: .public)")
            return
        }

        // The reset below overwrites the state a job was interrupted in, which
        // is the one field a discard record is worth reading for.
        let interruptedStates = Dictionary(loaded.map { ($0.id, $0.state) }) { _, last in last }

        Self.updateEarlierWarnings(in: &loaded)
        protocolResumeDispositions = resumeDispositions(for: loaded)
        _ = recoverInterruptedNotionExports(in: &loaded)

        // Reset active states back to waiting
        for i in loaded.indices {
            // A job from a snapshot written before templates takes the
            // default now, by the rule an admitted job follows, and keeps it
            // for every later run of its notes.
            loaded[i].protocolTemplate = loaded[i].protocolTemplate ?? defaultProtocolTemplateProvider()
            switch loaded[i].state {
            case .transcribing, .diarizing, .generatingProtocol:
                loaded[i].state = .waiting

            default:
                break
            }
        }

        discardFinishedJobs(from: &loaded)

        // Before the discard rule, which would otherwise drop a job whose
        // relocation finished after its last snapshot write.
        repointRelocatedAudio(&loaded, interruptedIn: interruptedStates)
        discardJobsWithMissingAudio(&loaded, interruptedIn: interruptedStates)

        // Drop what another queue is still running. This is where issue #558
        // brought the job back: a replacement queue reads the same snapshot,
        // finds the job recorded as active, resets it to waiting above and
        // starts it a second time. Speaker naming is exempt because a job
        // parked there is waiting on the user, not executing.
        let beforeInFlightDrop = loaded.count
        loaded.removeAll { job in
            job.state != .speakerNamingPending && inFlightRuns.isInFlight(job)
        }
        let droppedInFlight = loaded.count < beforeInFlightDrop

        // Before the exits below, so a dropped job cannot leave its disposition
        // behind for the session.
        let survivingIDs = Set(loaded.map(\.id))
        protocolResumeDispositions = protocolResumeDispositions.filter { survivingIDs.contains($0.key) }

        guard !loaded.isEmpty else {
            logger.info("Snapshot loaded but no recoverable jobs")
            // Rewrite the file, or a job discarded for good is read, discarded
            // and logged again on every launch from here on, and the record of
            // the loss cannot be told apart from the re-reads of it. Skipped
            // when the in-flight rule dropped something: that job belongs to a
            // queue still running it, whose own transitions own the file.
            if !droppedInFlight { saveSnapshot() }
            return
        }

        jobs = loaded
        for job in jobs where job.state == .done && job.hasPendingNotionExport {
            recordTerminalJob(job)
        }

        // Rebuild the session's naming cache from disk for
        // .speakerNamingPending jobs.
        let missingNamingDataJobIDs = jobs.compactMap { job -> UUID? in
            guard job.state == .speakerNamingPending else { return nil }
            if let slug = job.namingSlug,
               naming.restore(jobID: job.id, slug: slug, in: sidecarDirsNewestFirst(of: job)) {
                return nil
            }
            logger.warning("Naming data not found for job \(job.id), marking as done")
            return job.id
        }
        // Naming data lost — use the normal transition so terminal handling,
        // artifact retention, callbacks, and the durable job record stay in
        // sync with every other completion path. It marks no output for
        // retention: the speakers were never confirmed, so the transcript is
        // the unconfirmed draft and the audio stays.
        for jobID in missingNamingDataJobIDs {
            updateJobState(id: jobID, to: .done)
        }

        saveSnapshot()
        cleanupStalePending()
        logger.info("Restored \(loaded.count) jobs from snapshot")
        triggerProcessing()
        // Restored jobs still waiting for names: the window, or with auto-open
        // off a notification, since they never make the transition again.
        announceRestoredSpeakerNaming()
    }

    /// What to do with each job that was interrupted mid-run, decided before
    /// the reset loop overwrites the state it is decided from.
    ///
    /// The filesystem is only touched for a job that could actually use the
    /// answer. `loadSnapshot` runs on the main actor at launch, and the output
    /// folder may be a network mount, so statting every restored job's
    /// transcript here would be blocking work the state guard then discards.
    /// A job that recorded a second folder costs one more stat, and only until
    /// the first candidate that holds the file answers.
    private func resumeDispositions(for loaded: [PipelineJob]) -> [UUID: ProtocolResumeDisposition] {
        var dispositions: [UUID: ProtocolResumeDisposition] = [:]
        for job in loaded where job.state == .generatingProtocol {
            let namingDataOnDisk = sidecarDirsNewestFirst(of: job).contains { folder in
                SpeakerNamingStore(outputDir: folder).hasNamingData(slug: job.namingSlug)
            }
            let disposition = ProtocolResumePolicy.decide(
                interruptedIn: job.state,
                namingDataOnDisk: namingDataOnDisk,
                transcriptExists: Self.fileExists(job.transcriptPath),
                hasNamingSlug: job.namingSlug != nil,
                // An older local protocol can still exist during a corrected
                // speaker-name export. It must not complete an interrupted
                // export without regenerating from the corrected transcript,
                // unless this run wrote it before the export began.
                protocolExists: (!job.hasPendingNotionExport || job.hasInterruptedNotionExportWithBackup)
                    && Self.fileExists(job.protocolPath),
            )
            if disposition != .fullRun { dispositions[job.id] = disposition }
        }
        return dispositions
    }

    private static func fileExists(_ url: URL?) -> Bool {
        guard let url else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    /// Finish a job the app was killed in the middle of generating a protocol
    /// for, without re-running the stages whose results are already on disk.
    ///
    /// Re-running them is not merely slower. A late confirm transits
    /// `.generatingProtocol` too, and a full run there would re-diarize, throw
    /// away the names the user had just confirmed and park the job back in the
    /// dialog they had just closed.
    ///
    /// `protocolsDir` comes from the transcript's own location rather than the
    /// current `outputDir`, because the setting may have been repointed since
    /// the run and the `.md` belongs beside the `.txt` it was made from.
    ///
    /// Returns false when the transcript turned out to be unreadable, so the
    /// caller falls back to the full run instead of finishing a job with
    /// nothing to show.
    func resumeProtocolOnly(_ job: PipelineJob) async -> Bool {
        // Peeked, not consumed: a transcript that turns out unreadable this
        // launch (a volume not mounted yet) must not permanently downgrade the
        // job to a full run.
        guard let disposition = protocolResumeDispositions[job.id] else { return false }
        if disposition == .finish {
            // Killed between writing the protocol and the terminal transition.
            // Everything is on disk; a second LLM call would only overwrite an
            // identical file.
            protocolResumeDispositions.removeValue(forKey: job.id)
            if let index = jobs.firstIndex(where: { $0.id == job.id }), jobs[index].hasInterruptedNotionExportWithBackup {
                jobs[index].finishNotionExport(succeeded: false)
                recordNotionExportFailure(jobID: job.id, reason: Self.notionExportInterruptedReason)
            }
            eventLog.append(jobID: job.id, event: "finished_after_restore", from: .waiting, to: .done)
            markOutputWritten(jobID: job.id, output: job.protocolPath)
            noteSavedNotes(of: job.id)
            updateJobState(id: job.id, to: .done)
            return true
        }
        guard let transcriptPath = job.transcriptPath,
              let transcript = try? String(contentsOf: transcriptPath, encoding: .utf8),
              // The same bar the main pipeline sets: a crash mid-write leaves a
              // truncated or empty file, and spending an LLM call on it would
              // publish whatever came back as the meeting protocol.
              !transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            addWarning(id: job.id, "Could not read the saved transcript; the meeting was processed again")
            return false
        }
        protocolResumeDispositions.removeValue(forKey: job.id)
        eventLog.append(
            jobID: job.id, event: "resumed_protocol_only",
            from: .waiting, to: .generatingProtocol,
        )
        do {
            try await generateProtocol(
                jobID: job.id, transcript: transcript, title: job.meetingTitle,
                protocolsDir: transcriptPath.deletingLastPathComponent(),
                speakerNames: job.notesSpeakerNames ?? job.notionExportSpeakerNames ?? [],
                // It was interrupted generating a protocol, so it owes one.
                transcriptIsTheOutputWithoutAProvider: false,
            )
            updateJobState(id: job.id, to: .done)
        } catch {
            // Cancelled with its job: nothing is left to finish, and still
            // `true`, since a full run of a job that is gone would be worse.
        }
        return true
    }

    /// Point restored jobs at audio their relocation already moved
    /// (`RelocatedAudioRepoint`), and do what stage 3 will not do for them:
    /// move the recording sidecar still beside the staging mix (stage 3 takes
    /// it only from a job naming that mix) and register the repointed files
    /// and that sidecar (stage 3 registers only what its own run moves). Why,
    /// and what is left out: "The snapshot can lag the move" in
    /// `docs/architecture/pipeline.md`. The restore's snapshot write persists
    /// the new paths.
    private func repointRelocatedAudio(_ loaded: inout [PipelineJob], interruptedIn: [UUID: JobState]) {
        guard let outputDir else { return }
        let recordingsDir = outputDir.appendingPathComponent("recordings")
        let fm = FileManager.default
        // A job another queue still runs is dropped further down, and that
        // queue's run owns its files and its entry.
        for index in loaded.indices where !inFlightRuns.isInFlight(loaded[index]) {
            let job = loaded[index]
            guard let paths = RelocatedAudioRepoint.plan(
                for: job, stagingDir: stagingDir, recordingsDir: recordingsDir,
                exists: { fm.fileExists(atPath: $0.path) },
            ) else { continue }
            loaded[index].recordRelocatedAudio(paths)
            let before = [job.mixPath, job.appPath, job.micPath]
            var registered = zip(before, [paths.mix, paths.app, paths.mic])
                .compactMap { old, new in new != old ? new : nil }
            if let stagingMix = job.mixPath, let relocatedMix = paths.mix, relocatedMix != stagingMix,
               let sidecar = takeRecordingSidecar(of: job, from: stagingMix, besideRelocated: relocatedMix) {
                registered.append(sidecar)
            }
            // Not `registerRelocatedAudio`: it looks the job up in `jobs`,
            // which the restore has not filled yet.
            recordingRetention?.registry.register(
                jobID: job.id, paths: registered, root: outputDir, recordedAt: job.artifactStartTime,
            )
            logger.info("[\(job.shortID, privacy: .public)] repointed_relocated_audio")
            eventLog.append(
                jobID: job.id, event: "repointed_relocated_audio", from: interruptedIn[job.id], to: job.state,
            )
        }
    }

    /// The recording sidecar of a repointed mix, under the stem the mix was
    /// found under, or nil when there is none there. One still beside the
    /// staging mix is moved first; one already there is taken as it is (a
    /// kill after stage 3 moved it but before stage 3 registered anything).
    private func takeRecordingSidecar(of job: PipelineJob, from stagingMix: URL, besideRelocated mix: URL) -> URL? {
        guard let relocated = RecordingSidecar.recordingSidecarURL(besideMix: mix, extensions: RecordingFileSuffix.keptExtensions),
              let staged = RecordingSidecar.recordingSidecarURL(besideMix: stagingMix) else { return nil }
        let fm = FileManager.default
        if fm.fileExists(atPath: staged.path),
           RecordingSidecar.moveRecordingSidecar(
               from: staged, toDirectory: relocated.deletingLastPathComponent(),
               stem: String(relocated.lastPathComponent.dropLast(RecordingSidecar.recordingFilenameSuffix.count)),
           ) == nil {
            // No path: the file name carries the meeting title.
            logger.warning("[\(job.shortID, privacy: .public)] repoint_sidecar_not_moved")
        }
        return fm.fileExists(atPath: relocated.path) ? relocated : nil
    }

    /// Discard jobs whose audio file no longer exists, EXCEPT
    /// `.speakerNamingPending` — those have their own slug-based `_16k.wav`
    /// sidecar and don't need the original mix.wav. Paired imports with nil
    /// `mixPath`: keep them, `appPath` is the ground-truth source and it's
    /// checked at processNext time.
    ///
    /// Losing a job is worth a line. This used to drop one without a trace
    /// anywhere, which is how the quit-during-protocol-generation case stayed
    /// invisible: the job simply was not there any more, and the event log
    /// ended mid-run. A job that reaches this rule now leaves a record naming
    /// it, whether its audio was deleted, its relocation failed, or its
    /// snapshot predates the job carrying its relocated paths.
    ///
    /// `keepingUnstarted` spares a `.waiting` job, which says itself what is
    /// missing once it runs. Not an upload's: it ends here, with the advice to
    /// upload the file again.
    private func discardJobsWithMissingAudio(
        _ loaded: inout [PipelineJob], interruptedIn: [UUID: JobState], keepingUnstarted: Bool = false,
    ) {
        let missing = loaded.filter { job in
            // Export-only retries read the complete Markdown backup, and notes
            // retries the transcript, not audio.
            if job.state == .done, job.isHeldAfterCompletion { return false }
            // A notes retry that was still waiting at the quit, likewise.
            if job.generatesNotesOnly == true { return false }
            // A failed upload job deleted its file on purpose
            // (`deleteUploadIfUnused`); its error stays listed like any other.
            if job.state == .error, uploadedAudio(of: job) != nil { return false }
            if keepingUnstarted, job.state == .waiting, uploadedAudio(of: job) == nil { return false }
            guard let mixPath = job.mixPath else { return false }
            // Exempt, like `.speakerNamingPending`: a job the resume can finish
            // reads its transcript and nothing else, so discarding it for a
            // missing mix throws away the one thing that could still complete
            // the meeting.
            guard protocolResumeDispositions[job.id] == nil else { return false }
            return job.state != .speakerNamingPending
                && !FileManager.default.fileExists(atPath: mixPath.path)
        }
        let failedUploads = failRestoredUploadJobs(among: missing, in: &loaded, interruptedIn: interruptedIn)
        let dropped = missing.filter { !failedUploads.contains($0.id) }
        guard !dropped.isEmpty else { return }
        let missingIDs = Set(dropped.map(\.id))
        loaded.removeAll { missingIDs.contains($0.id) }
        for job in dropped {
            logger.warning("Discarded restored job \(job.shortID, privacy: .public): audio no longer at the recorded path")
            eventLog.append(
                jobID: job.id, event: "discarded_missing_audio",
                from: interruptedIn[job.id], to: job.state,
            )
        }
    }

    /// Drop the naming sidecars of the `.done` jobs the restore threw away.
    ///
    /// Dropping a job has to drop what belongs to it, the same rule `removeJob`
    /// follows unconditionally. This restore is the last owner of those files:
    /// the slug that names them lives on the job, nothing sweeps the output
    /// folder for orphans, and the reaping task that would normally remove them
    /// never runs for a job already gone by the time the app comes back. Left
    /// alone they stay for good, and for a dual-source hour that is hundreds of
    /// MB per job.
    ///
    /// **Only the `.done` rule feeds this.** The missing-audio rule fires on few
    /// populations, after `repointRelocatedAudio` took the jobs whose audio
    /// stage 3 moved: snapshots written before a job carried its relocated
    /// paths, files the user really did delete, relocations that failed, and
    /// relocated audio the repoint cannot find (under an output folder the
    /// setting has moved away from, or under a stem an AI-title rename changed
    /// before its snapshot write landed). The first of those can still be a
    /// late re-diarization or late re-confirm running on a queue that
    /// `rebuild()` swapped out, reading the
    /// very sidecars this would delete, and the registry cannot separate them
    /// because only `processNext` ever claims a run. So that rule keeps its
    /// hands off, at the price of leaving those legacy jobs' sidecars behind.
    ///
    /// The in-flight check below is not merely belt and braces: the transition
    /// to `.done` happens inside the claimed run, before `processNext` releases
    /// the claim, so an in-session `rebuild()` can restore a `.done` job that is
    /// still being worked on.
    ///
    /// The directory comes from the job, not from the current setting: the
    /// queue's `outputDir` is wherever the user points today, and repointing it
    /// would otherwise have this clean the new folder while the files sit in
    /// the old one, with the job that names them discarded in the same breath.
    ///
    /// Removals are synchronous on the main actor, unlike the snapshot write
    /// further down. The realistic set is one job, the measured worst case a
    /// few hundred unlinks, and the precedent for moving filesystem work off
    /// this actor is a rename deadlock rather than unlink.
    ///
    /// Five unlinks per recorded folder, not per job, since the cleanup visits
    /// every folder the job wrote under, so a job that recorded a second one
    /// doubles its share. Whether those extra unlinks hit depends on the job:
    /// one whose sidecars were already swept leaves the older folder empty, but
    /// a job that reached `.done` without any sweep (the branch below that
    /// finishes a job whose naming data went missing, or a kill right after the
    /// terminal transition) still has its audio sidecars there, and removing
    /// those is the point of this path. Bounded by the same argument either way,
    /// because a job records at most one folder per run it survived.
    private func removeNamingDataOfDiscardedJobs(_ discarded: [PipelineJob]) {
        for job in discarded where !inFlightRuns.isInFlight(job) {
            naming.removeNamingData(
                jobID: job.id, slug: job.namingSlug, in: allSidecarDirs(of: job),
            )
        }
    }

    // MARK: - Retrying a Failed Job

    /// Run a failed job again from its audio. Returns false, and changes
    /// nothing, unless `canRetryJob` holds.
    ///
    /// A failed job stays listed, and in the snapshot, until it is dismissed,
    /// but nothing used to run it again: the only way back was finding the
    /// staged audio and importing it by hand. That matters most when the
    /// failure was the app's, fixed in a later version, since the restored job
    /// then fails for a reason that no longer exists.
    ///
    /// By hand on purpose, not automatic. Most failures are deterministic (a
    /// silent capture, audio the engine refuses), and re-running those on every
    /// launch would cost a full transcription and an error notification each
    /// time for nothing. The user can tell a transient failure from a
    /// permanent one; this code cannot.
    ///
    /// The job keeps its ID, so its snapshot entry and event-log history
    /// continue rather than forking. The processed ledger is not consulted: a
    /// retry is an explicit request, like a re-import.
    ///
    /// Refused for any job not in `.error`, and while another job here, or a
    /// run on another queue, still holds the same audio: two jobs for one
    /// recording would transcribe it twice and write two sets of outputs.
    ///
    /// Everything the failed run left keyed on this job goes first, since the
    /// retry reuses the ID and would otherwise inherit it:
    /// - the speaker-naming state (in-memory naming data, recognition stashes,
    ///   the sidecars on disk). Diarization parks it before stage 3 writes the
    ///   transcript, which can throw, and a retry that produced none of its own
    ///   would skip the protocol and park in the dialog with the old mapping;
    /// - the audio length the stage-timing stats charge to the job;
    /// - a protocol-only resume the restore marked and a failed full run left
    ///   behind, which would publish the failed run's undiarized draft;
    /// - the durable terminal record. The API answers from the live job while
    ///   there is one, and a retried job that is then cancelled leaves without
    ///   a new record, so the old error would be served for it again.
    @discardableResult
    package func retryJob(id: UUID) -> Bool {
        guard canRetryJob(id: id), let index = jobs.firstIndex(where: { $0.id == id }) else { return false }
        guard Self.sourceAudioExists(for: jobs[index]) else {
            noteRetryAudioMissing(at: index)
            return false
        }
        naming.removeNamingData(
            jobID: id, slug: jobs[index].namingSlug, in: allSidecarDirs(of: jobs[index]),
        )
        jobAudioSeconds.removeValue(forKey: id)
        protocolResumeDispositions.removeValue(forKey: id)
        terminalJobStore?.remove(jobID: id)
        jobs[index].prepareForRetry()
        updateJobState(id: id, to: .waiting)
        triggerProcessing()
        return true
    }

    /// Whether the menu offers Retry for this job: a hint from the queue's
    /// state, never a file check. It stands for what the menu shows on every
    /// render, and the recording can sit on a network or removable volume,
    /// where a `fileExists` can block the main thread. `retryJob` looks at the
    /// file itself on every click, and one that finds it gone says so on the
    /// job. The offer stays, so a volume that comes back is retryable again.
    ///
    /// Decided live, never from the error text. A job refused because another
    /// run held its audio is a duplicate only while that run holds it: once the
    /// owner failed, was cancelled or was dismissed, nothing processes the
    /// recording any more and this job is the way back to it. An owner that
    /// finished keeps blocking for as long as it is listed, since retrying then
    /// would write the same meeting a second time.
    ///
    /// The job must name an audio file. After the owner moved the recording
    /// (stage 3 relocates a staged one into the output folder) the duplicate
    /// still names the staging path, so it is offered, and the click reports the
    /// file gone.
    ///
    /// Never for a job that owns an upload: its file was deleted when it
    /// failed (`deleteUploadIfUnused`), so a retry could only report it gone.
    package func canRetryJob(id: UUID) -> Bool {
        guard let job = jobs.first(where: { $0.id == id }), job.state == .error,
              Self.sourceAudio(for: job) != nil, uploadedAudio(of: job) == nil else { return false }
        return !audioIsHeldElsewhere(for: job)
    }

    private static let retryAudioMissingNote = "The recording is no longer there, so there is nothing to retry."

    /// The retry found nothing to run on. The menu shows an error job's error
    /// text, so the reason goes there, once; the failure it had stays in front.
    private func noteRetryAudioMissing(at index: Int) {
        let failure = jobs[index].error ?? ""
        guard !failure.hasSuffix(Self.retryAudioMissingNote) else { return }
        jobs[index].error = failure.isEmpty ? Self.retryAudioMissingNote : "\(failure) \(Self.retryAudioMissingNote)"
        saveSnapshot()
    }

    /// The file a run reads first: the mix, or for a paired import without
    /// one, the app track.
    private static func sourceAudio(for job: PipelineJob) -> URL? {
        job.mixPath ?? job.appPath
    }

    private static func sourceAudioExists(for job: PipelineJob) -> Bool {
        sourceAudio(for: job).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    /// Whether a run is claimed for this job or its mix file on any queue, or
    /// another job in this one that has not failed holds the same mix file.
    /// Paired imports without a mix file are compared by the claim alone.
    /// A failed holder does not count: it processes nothing any more, and this
    /// job is the way back to the recording.
    private func audioIsHeldElsewhere(for job: PipelineJob) -> Bool {
        inFlightRuns.isInFlight(job) || otherJobHoldsAudio(of: job, in: \.mixPaths) { $0 != .error }
    }

    /// Whether a job of this queue other than `job` points at one of `job`'s
    /// audio files, as `files` names them, in a state `holderCounts` accepts.
    /// The one rule behind `audioIsHeldElsewhere` (Retry: a failed job does
    /// not count), the move of a cancelled job's recording (every job counts,
    /// since a failed one keeps its recording for Retry) and the deletion of an
    /// upload (only a job that may still read it counts); each says which
    /// files and which holders count.
    func otherJobHoldsAudio(
        of job: PipelineJob, in files: KeyPath<PipelineJob, [URL]>, holderCounts: (JobState) -> Bool,
    ) -> Bool {
        let mine = Set(job[keyPath: files].map(\.standardizedFileURL.path))
        guard !mine.isEmpty else { return false }
        return jobs.contains { other in
            other.id != job.id && holderCounts(other.state)
                && other[keyPath: files].contains { mine.contains($0.standardizedFileURL.path) }
        }
    }
}
