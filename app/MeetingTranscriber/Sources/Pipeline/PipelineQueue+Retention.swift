import Foundation

/// The queue's side of the recording retention setting: it records what stage 3
/// moved, says when a job finished with its outputs written, and runs the
/// cleaner with the paths its unfinished jobs hold. Every call is a no-op on a
/// queue built without a `RecordingRetention`.
package extension PipelineQueue {
    /// Record the tracks stage 3 moved, as `persistAudioToOutput` reports
    /// them: never an import, a file already in the output folder or a failed
    /// move. Called right after the move, not at `.done`: a run restored after
    /// a quit finds its audio already in the output folder, reads it as
    /// "already at destination" and moves nothing, so an entry left for the
    /// end would never be written for it.
    internal func registerRelocatedAudio(jobID: UUID, moved: [URL], root: URL) {
        guard let recordingRetention,
              let job = jobs.first(where: { $0.id == jobID }) else { return }
        recordingRetention.registry.register(
            jobID: jobID, paths: moved, root: root, recordedAt: job.artifactStartTime,
        )
    }

    /// Mark the job's recording due for retention now that `output`, the
    /// output the run meant to produce, is written: the saved protocol, or
    /// with no protocol provider the transcript. Called where that output is
    /// produced (the exits of `generateProtocol`, a restore that finds the
    /// protocol already written, and accepting the auto-names with no
    /// provider), never at `.done`, which a failed protocol run, a confirm
    /// that could not write the names and a restore that lost the naming data
    /// all reach too. Before the job is done the cleaner still keeps the
    /// recording, since the job holds its tracks. A recording that could not
    /// be moved has no entry in the registry yet, so its place on the list of
    /// leftovers keeps the output for the move that comes later.
    internal func markOutputWritten(jobID: UUID, output: URL?) {
        // Named is not written: the file has to be there, with content.
        guard let output, RecordingRetentionPolicy.isWrittenFile(output) else { return }
        recordingRetention?.registry.markEligible(jobID: jobID, output: output, at: Date())
        if let job = job(withID: jobID) { stagingLeftovers.noteOutput(output, of: job.audioPaths) }
    }

    /// Run a retention pass with this queue's output folder and its unfinished
    /// jobs. Returns once the pass (or the one it joined) is done. None while
    /// nobody knows which recordings the saved jobs still need.
    func sweepRetainedRecordings() async {
        guard !savedJobsAreUnknown else { return }
        await recordingRetention?.sweep(retentionSweepContext)
    }

    /// How many recordings that pass would delete under `proposed`; see
    /// `RecordingRetention.recordingsDeleted`.
    func recordingsDeleted(by proposed: RecordingRetentionSettings) -> Int? {
        savedJobsAreUnknown ? nil : recordingRetention?.recordingsDeleted(by: proposed, in: retentionSweepContext)
    }

    /// How many recordings a queue on `folder` would delete that this one keeps
    /// out of reach; see `RecordingRetention.recordingsDeleted(byLeaving:for:)`.
    func recordingsDeleted(byMovingTo folder: URL) -> Int? {
        guard !savedJobsAreUnknown else { return nil }
        let scoped = securityScope.start(folder) ? folder : nil
        defer { scoped.map(securityScope.stop) }
        return recordingRetention?.recordingsDeleted(byLeaving: outputDir, for: .init(
            excludedPaths: { [weak self] in self?.retentionExcludedPaths ?? [] },
            scopeRoot: scoped, securityScope: securityScope, outputRoot: folder,
        ))
    }

    /// Run a compaction pass with this queue's output folder, its scope and
    /// its unfinished jobs. Returns once the run (or the one it joined) is done.
    /// None while the saved jobs are unknown, as for retention.
    /// `folder` is the one a run wrote into instead of this queue's.
    func compactRecordings(
        _ requests: [RecordingCompactionPlan.Request] = RecordingCompactionPlan.automaticRequests, under folder: URL? = nil,
    ) async {
        guard let recordingCompaction, let root = folder ?? outputDir else { return }
        guard !savedJobsAreUnknown else {
            if requests.contains(where: \.isExplicit) { recordingCompaction.recordRequestedRunNotStarted(.queueStateUnreadable) }
            return
        }
        await recordingCompaction.run(.init(
            excludedPaths: { [weak self] in self?.retentionExcludedPaths ?? [] },
            repointJobAudio: { [weak self] jobID, from, to in self?.repointFinishedJobAudio(jobID: jobID, from: from, to: to) },
            outputRoot: root,
            scopeRoot: root == outputDir ? scopedOutputDir : (standInFolders[root] == true ? root : nil),
            securityScope: securityScope,
        ), requests: requests)
    }

    /// Point a job of this queue that names `from` at `to`, the compressed
    /// copy that replaced it, or at nothing for a combined recording a run
    /// removed after its proof, and persist that. Only a finished job can still
    /// name a track the compactor converted (an unfinished one holds its
    /// tracks), and it can stay in memory for a while (a held export or notes
    /// retry); a later notes retry with an AI-title rename moves what the job
    /// names, so the job has to name the files that exist.
    internal func repointFinishedJobAudio(jobID: UUID, from: URL, to: URL?) {
        guard let job = jobs.first(where: { $0.id == jobID }) else { return }
        let key = RecordingRetentionPolicy.pathKey(from)
        func moved(_ url: URL?) -> URL? {
            url.flatMap { RecordingRetentionPolicy.pathKey($0) == key ? to : $0 }
        }
        let paths = RelocatedAudioPaths(mix: moved(job.mixPath), app: moved(job.appPath), mic: moved(job.micPath))
        guard paths.mix != job.mixPath || paths.app != job.appPath || paths.mic != job.micPath else { return }
        recordRelocatedAudio(jobID: jobID, paths)
    }

    /// What a pass run on this queue's behalf needs: its output folder, its
    /// scope access and the tracks its unfinished jobs hold.
    private var retentionSweepContext: RecordingRetention.SweepContext {
        .init(
            excludedPaths: { [weak self] in self?.retentionExcludedPaths ?? [] },
            scopeRoot: scopedOutputDir,
            securityScope: securityScope,
            outputRoot: outputDir,
        )
    }

    /// Every track of every job in this queue that is not done. All three
    /// tracks, because a run reads `_app.wav` and `_mic.wav` too. And every file
    /// of a saved job that cannot be read, whose state nobody knows.
    ///
    /// This queue's jobs are the whole answer: the controller replaces a queue
    /// only once all its jobs are finished, so no other queue is running one.
    /// The in-flight claims are added as a backstop only; they name the mix
    /// path a run was claimed with, usually the staging path, so they rarely
    /// match a relocated file.
    var retentionExcludedPaths: Set<String> {
        inFlightRuns.claimedAudioPaths.union(Self.heldTrackKeys(of: jobs))
            .union(filesOfUnreadableJobs.map(RecordingRetentionPolicy.pathKey))
    }

    /// What the pass that runs before a queue is built keeps: the same, read
    /// from the snapshot.
    static func heldTrackKeys(inSnapshotAt logDir: URL) throws -> Set<String> {
        try heldTrackKeys(of: PipelineSnapshotStore.latestJobs(in: logDir) ?? [])
            .union(PipelineSnapshot.filesOfUnreadableJobs(in: logDir).map(RecordingRetentionPolicy.pathKey))
    }

    /// Every track of every job in `jobs` that is not done, in the form the
    /// policy compares paths in.
    static func heldTrackKeys(of jobs: [PipelineJob]) -> Set<String> {
        Set(
            jobs.filter { $0.state != .done }
                .flatMap(\.audioPaths)
                .map(RecordingRetentionPolicy.pathKey),
        )
    }
}
