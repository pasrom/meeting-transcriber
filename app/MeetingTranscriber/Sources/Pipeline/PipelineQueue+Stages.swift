// swiftlint:disable file_length
import Audio
import AudioTapLib
import Core
import Foundation
import os.log
import ProtocolGen
import SpeechProcessing

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "PipelineQueue")

/// Pipeline-stage execution methods, split out of `PipelineQueue.swift` to
/// shrink the primary class body (first slice of an ongoing reduction). An
/// extension of a globally `@MainActor`-isolated type inherits that isolation,
/// so the moved methods need no explicit annotation. Pure move; no behavior
/// change. `file_length` is suppressed here just as it is on
/// `PipelineQueue.swift`; a later slice trims both.
extension PipelineQueue {
    /// Process the first waiting job through the full pipeline:
    /// resample → transcribe → (diarize) → save transcript → generate protocol → save protocol.
    /// Immutable per-job inputs threaded through the pipeline stages.
    struct JobContext {
        let jobID: UUID
        let shortID: String
        let title: String
        let mixPath: URL?
        let appPath: URL?
        let micPath: URL?
        let micDelay: TimeInterval
        let participants: [String]
        /// Persisted-file basename, computed once from title + jobID + the
        /// meeting-start time so the transcript, protocol, diarization and
        /// audio stages all agree on the same `\(slug)` stem.
        let slug: String
    }

    /// Output of the transcription stage, consumed by diarization + protocol save.
    private struct TranscriptionOutput {
        let transcript: String
        /// The recording-level line this job's transcript opens with, resolved
        /// once in `transcribe` and carried so the diarization stage renders
        /// the same one. The job holds the fact it comes from; this is that
        /// fact's rendering for the length of one run.
        let note: String?
        /// Muted stretches on the transcript's timeline, rendered as markers.
        let micMuted: [MicMuteInterval]
        /// Segments cached for diarization reuse (avoids double transcription).
        let cachedSegments: [TimestampedSegment]? // swiftlint:disable:this discouraged_optional_collection
        let isDualSource: Bool
        /// The exact rules snapshot used for the initial transcription. The
        /// defensive re-transcription fallback must not pick up Settings edits
        /// made while this job is being processed.
        let terminologyNormalizer: TerminologyNormalizer
    }

    /// Output of the diarization stage: the transcript to save and what is
    /// known about the speakers in it.
    private struct DiarizationOutput {
        let transcript: String
        let speakerNames: [String]
        let hasSpeakers: Bool
    }

    /// Typed errors thrown by the pipeline stages.
    enum PipelineError: LogSafeError {
        case missingMixPath
        case noMixAudioForDiarization
        case micMutedThroughout

        var errorDescription: String? {
            switch self {
            case .missingMixPath: "Single-source job missing mixPath"
            case .noMixAudioForDiarization: "No mix audio available for diarization"
            case .micMutedThroughout: "The microphone was muted for the whole recording, so there is nothing to transcribe"
            }
        }
    }

    /// Take ownership of this job's run, or give the job up when another queue
    /// already owns it. A queue only ever guards its own re-entry, so a
    /// replacement queue restoring this job from the shared snapshot would run
    /// it a second time alongside the queue it replaced (issue #558). The claim
    /// is process-wide and settles which instance owns the run.
    ///
    /// A job we do not own is given up rather than left waiting, since leaving
    /// it would only re-pick it forever. How it is given up depends on who holds
    /// it. The same job running elsewhere reports under this very ID, so that
    /// copy goes silently: no ledger mark, no terminal record, and the snapshot
    /// left alone, because the owner's view of this job is the current one. A
    /// different job holding the audio reports under an ID nobody is watching
    /// for, so this one ends in error rather than vanishing unanswered.
    private func claimRunOrGiveUpDuplicate(_ job: PipelineJob) -> Bool {
        // A notes-only run never reads the audio, so it holds none: another run
        // of the same recording must not refuse it.
        switch inFlightRuns.begin(jobID: job.id, mixPath: job.generatesNotesOnly == true ? nil : job.mixPath) {
        case .claimed:
            return true

        case .refusedSameJob:
            // The owner reports under this same job ID, so this copy can go
            // without a trace.
            logger.info("[\(job.shortID, privacy: .public)] already running elsewhere, dropping this copy")
            // Into the event log, not just os_log: that file is how the double
            // run was found in the first place, and a job whose story stops
            // there without a word is the gap that made it hard to see.
            eventLog.append(jobID: job.id, event: "duplicate_dropped", from: job.state, to: job.state)
            jobs.removeAll { $0.id == job.id }

        case .refusedSameAudio:
            // A different job holds the audio, so nothing will ever answer for
            // this one. It needs a terminal state of its own, or a caller
            // waiting on it waits forever.
            logger.info("[\(job.shortID, privacy: .public)] audio already running under another job")
            updateJobState(id: job.id, to: .error, error: "This recording is already being processed")
        }
        releaseProcessingFlag()
        triggerProcessing()
        return false
    }

    /// The immutable per-job inputs the stages read, derived once so every
    /// stage agrees on the same basename.
    private static func makeContext(for job: PipelineJob) -> JobContext {
        JobContext(
            jobID: job.id,
            shortID: job.shortID,
            title: job.meetingTitle,
            mixPath: job.mixPath,
            appPath: job.appPath,
            micPath: job.micPath,
            micDelay: job.micDelay,
            participants: job.participants,
            // Anchor the basename on the meeting start; reimport/orphan jobs
            // have no recorded start, so fall back to the enqueue time.
            slug: job.artifactStem,
        )
    }

    /// Throw `CancellationError` once a job's work has been cancelled or the
    /// job is no longer in the queue. A cancelled job writes nothing further,
    /// and this is the check that holds the writes back: run before each write
    /// that follows an await. Cancelling the task alone does not, because a
    /// step that ignores cancellation (a model call that cannot be
    /// interrupted) still returns, and everything after it would then write
    /// for a job that is gone.
    func ensureStillQueued(_ jobID: UUID) throws(CancellationError) {
        guard isStillQueued(jobID) else { throw CancellationError() }
    }

    /// Put the transcript on disk as soon as transcription produced it.
    ///
    /// Diarization is where this pipeline dies hardest, and a model that crashes
    /// on a given recording crashes again next launch, because the restored job
    /// runs the same stage over the same audio. Without this write the
    /// transcript is persisted in no round at all and the recording is lost
    /// however often it is retried. Stage 3 writes the same file again with the
    /// labelled version, so on every path that reaches it this costs one extra
    /// pass over text already in hand and leaves no trace.
    ///
    /// On the paths that do not reach stage 3, the draft is the point, and it
    /// stays: an unlabelled transcript remains for a job that was cancelled or
    /// killed mid-diarization, where previously nothing did. That is the trade,
    /// not an oversight.
    ///
    /// Best effort on purpose: a job that cannot write here will report the real
    /// problem when stage 3 tries again and does not swallow it.
    private func saveTranscriptDraft(_ transcript: String, ctx: JobContext, outputDir: URL) {
        guard let path = try? ProtocolGenerator.saveTranscript(
            transcript, basename: ctx.slug,
            dir: outputDir.appendingPathComponent("protocols"),
        ) else { return }
        if let idx = jobs.firstIndex(where: { $0.id == ctx.jobID }) {
            jobs[idx].transcriptPath = path
            jobs[idx].namingSlug = ctx.slug
        }
    }

    /// Clear `isProcessing` on the way out of `processNext`, unless another
    /// entry's run is still going: the flag is what keeps `triggerProcessing`
    /// from starting a second run beside it, and entries overlap whenever
    /// `processNext` is awaited directly while `processTask` runs.
    private func releaseProcessingFlag() {
        if pipelineRuns.isEmpty { isProcessing = false }
        if !isProcessing, pendingJobs.isEmpty, activeJobs.isEmpty {
            lastDrainID = UUID()
        }
    }

    /// Thin orchestrator: take the next waiting job and run it through the
    /// pipeline — transcribe → diarize → generate protocol → done.
    func processNext() async {
        // A job another entry into this method is already running stays
        // `.waiting` until its run's task first executes; picking it again here
        // would read the claim below as a duplicate and drop the job.
        guard let index = jobs.firstIndex(where: { $0.state == .waiting && pipelineRuns[$0.id] == nil }) else {
            releaseProcessingFlag()
            return
        }
        let job = jobs[index]
        guard claimRunOrGiveUpDuplicate(job) else { return }
        // Function scope on purpose: the run leaves through several exits,
        // including the early return on an empty transcript and every throw.
        // A claim that outlived one of them would lock the recording out of
        // any later attempt for the rest of the session.
        defer { inFlightRuns.end(jobID: job.id) }

        // On a task of its own, recorded under the job, so that cancelling this
        // job cancels exactly this run however this method was entered. Only
        // `cancelWork` cancels it, which is what lets the run read its own
        // task's cancellation as "my job was cancelled or removed". Nothing
        // cancels the entering task, and a cancel of it is not passed on.
        let run = Task { await runPipeline(job) }
        pipelineRuns[job.id] = run
        let continues = await run.value
        pipelineRuns[job.id] = nil

        releaseProcessingFlag()
        if continues { triggerProcessing() }
    }

    /// Run one stage of a job's pipeline run under the cancel rule: not at all
    /// once the job's work is cancelled or the job is gone, and its output
    /// dropped when that happened while the stage ran. A stage that ignores
    /// cancellation (an engine or model call that cannot be interrupted)
    /// still returns, and the next stage would otherwise write for a job that
    /// is gone. Writes that follow an await inside a stage are guarded where
    /// they are made: the protocol save, and the naming session's writers.
    private func stage<T>(_ jobID: UUID, _ body: () async throws -> T) async throws -> T {
        try ensureStillQueued(jobID)
        let output = try await body()
        try ensureStillQueued(jobID)
        return output
    }

    /// One claimed job's run. Returns whether the queue moves on to the next
    /// waiting job, which every exit does except a queue missing its
    /// dependencies.
    private func runPipeline(_ job: PipelineJob) async -> Bool {
        // Cancelled between the claim and this task's first turn: no resume,
        // no work directory, no transcription for a job that is gone.
        guard isStillQueued(job.id) else { return true }
        // A job the restore found interrupted while its protocol was being
        // generated already has its transcript on disk. Attempted under the
        // claim, like every other exit here, and ahead of the dependency guard
        // below: finishing one of these needs neither the transcription engine
        // nor the output folder, and leaving it behind a nil engine would strand
        // a job that only wants one LLM call until the marking dies with the
        // session.
        // A notes retry, ahead of the resume: it has its own reading of the
        // transcript, which ends in the retry still offered, never a full run.
        // Not when the interrupted retry saved its notes: then only what
        // comes after them is missing.
        if job.generatesNotesOnly == true, job.notesAwaitExport != true {
            protocolResumeDispositions.removeValue(forKey: job.id)
            await generateNotesOnly(job)
            return true
        }
        if await resumeProtocolOnly(job) { return true }

        // Read once, so every stage of this run works with the same choices.
        guard let settings = processingSettings, let outputDir else {
            logger.warning("Processing dependencies not configured — skipping")
            return false
        }
        runningEngineTag = Self.engineTag(of: settings.engine)
        defer { runningEngineTag = nil }
        let ctx = Self.makeContext(for: job)

        do {
            // Temp directory for intermediate 16kHz files, cleaned up on any exit.
            // The run suffix is what makes the `defer` below safe: keyed on the
            // job ID alone, two runs of the same job would share this directory,
            // and whichever failed first would delete the other's intermediate
            // files mid-flight, losing a finished transcription (issue #558).
            // The suffix scopes the directory, and therefore the cleanup, to the
            // run that created it.
            let workDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("pipeline_\(ctx.jobID.uuidString)_\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: workDir) }

            let transcription = try await stage(ctx.jobID) {
                try await transcribe(ctx, settings: settings, workDir: workDir)
            }

            // The transcript WITHOUT its recording-level note. A dropped track
            // renders that one line even when the surviving track produced no
            // segments, and the rendered string would then pass a check meant
            // to catch exactly that: a note-only transcript saved as a success,
            // with a protocol generated from one sentence.
            let body = transcription.cachedSegments?.transcriptText(note: nil, micMuted: []) ?? transcription.transcript
            guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                // Compute input RMS only on the failure path — loading the whole
                // mix file is expensive (~MB-per-minute) and we only need it when
                // diagnosing why transcription produced nothing. Paired imports
                // without a real mix file report NaN (RMS unavailable).
                let inputRMS = ctx.mixPath.flatMap { AudioMixer.rmsDecibels(forFileAt: $0) } ?? .nan
                logger.warning(
                    "[\(ctx.shortID, privacy: .public)] transcription_empty inputRMSdBFS=\(inputRMS, privacy: .public). Likely silent input or ASR misconfiguration — check microphone level and engine settings.",
                )
                updateJobState(id: ctx.jobID, to: .error, error: "Empty transcript")
                return true
            }

            let destination = RunDestination(folder: outputDir)
            try await settle(destination, of: ctx.jobID)
            saveTranscriptDraft(transcription.transcript, ctx: ctx, outputDir: destination.folder)

            let diarization = try await stage(ctx.jobID) {
                try await diarize(
                    transcription, ctx: ctx, settings: settings,
                    workDir: workDir, destination: destination,
                )
            }

            try await stage(ctx.jobID) {
                try await generateAndSaveProtocol(
                    diarization: diarization, transcription: transcription,
                    ctx: ctx, workDir: workDir, destination: destination,
                )
            }
        } catch {
            // This run's task is cancelled only when its own job is cancelled
            // or removed, so the task's flag and the job's absence are the
            // record of it, whatever the error says: a stage stopped by the
            // cancellation may report a failure of its own rather than
            // `CancellationError`. Conversely a `CancellationError` for a job
            // still here is a failure, or the job would sit in its working
            // state for good.
            if !isStillQueued(ctx.jobID) {
                logger.info("Job \(ctx.jobID) cancelled")
            } else {
                logger.error("Pipeline error for job \(ctx.jobID): \(error.logText, privacy: .public)")
                updateJobState(id: ctx.jobID, to: .error, error: error.localizedDescription)
            }
        }
        return true
    }

    // MARK: - Pipeline stages

    /// Resample one source to 16 kHz, reporting a failure rather than raising
    /// it.
    ///
    /// Deliberately not throwing: a source that cannot be read at all is a
    /// track without usable audio, not a reason to discard the other one.
    /// `AudioMixer.frameCount` reports 0 for the file this then never wrote, so
    /// the viability verdict folds it into the same arm as an empty track.
    /// While this threw, that fold was unreachable for exactly the inputs its
    /// own documentation named.
    private func resample(
        _ source: URL, to destination: URL, track: String, ctx: JobContext,
    ) async {
        do {
            try await AudioMixer.resampleFile(from: source, to: destination)
        } catch {
            logger.warning(
                "[\(ctx.shortID, privacy: .public)] \(track, privacy: .public)_resample_failed error=\(error.logText, privacy: .public)",
            )
        }
    }

    /// The line this job's transcript opens with, or nil when there is nothing
    /// to say. Rendered from the stored verdict at the point of use rather than
    /// stored as prose, so the wording never has to be parsed back.
    private func transcriptNote(_ jobID: UUID) -> String? {
        job(withID: jobID)?.trackViability?.transcriptNote
    }

    private func mutedFrames(_ jobID: UUID) -> Int {
        (job(withID: jobID)?.micMuteIntervals ?? []).mutedFrames(rate: AudioConstants.targetSampleRate)
    }

    /// Which tracks of a dual-source recording carry audio, and the record of
    /// a dropped one on the job.
    ///
    /// An empty track used to throw out of the whole job and take the intact
    /// one with it: three recordings in issue #724 produced no transcript at
    /// all while holding a complete far end next to a microphone file of 4096
    /// bytes and zero audio packets. Reported in two places because the two
    /// readers differ: `warnings` for whoever looks at the job, the transcript
    /// note for the person reading the file later and for the model that
    /// writes the protocol from it.
    private func resolveTrackViability(
        _ ctx: JobContext, engine: any TranscribingEngine, app16k: URL, mic16k: URL,
    ) -> DualTrackViability {
        let viability = DualTrackViability.resolve(
            appFrames: AudioMixer.frameCount(of: app16k),
            micFrames: AudioMixer.frameCount(of: mic16k),
            minimumFrames: engine.minimumAudioFrames,
            micMutedFrames: mutedFrames(ctx.jobID),
        )
        // Recorded for every dual-source job, not only when a track was
        // dropped: the stages after this one read it, and nil has to keep
        // meaning "no verdict was taken" rather than doubling as "the
        // recording was fine".
        setTrackViability(id: ctx.jobID, viability)
        guard let warning = viability.droppedTrackWarning else { return viability }
        logger.warning(
            "[\(ctx.shortID, privacy: .public)] dual_track_dropped=\(String(describing: viability), privacy: .public)",
        )
        addWarning(id: ctx.jobID, warning)
        return viability
    }

    /// Transcribe the viable tracks of a dual-source pair, keeping whichever
    /// transcribed when the other fails on its own file
    /// (`DualTrackTranscription`). A dropped track downgrades the stored
    /// verdict, which is what the transcript note and both diarization runs
    /// read.
    private func transcribeTracks(
        viability: DualTrackViability, echoRemoved: Bool, tracks: (app: URL, mic: URL),
        ctx: JobContext, settings: JobProcessingSettings,
    ) async throws -> DualTrackTranscription.Kept {
        // Only a `.both` pair has a track to fall back on. With one viable
        // track, or with `.neither`, the first failure is the job's error and
        // the other file is not decoded just to report it.
        let canDropTrack = viability == .both
        let appAttempt = viability == .micOnly
            ? nil
            : try await transcribeTrack(tracks.app, track: "app-audio track", canDrop: canDropTrack, ctx: ctx, settings: settings)
        // An engine that ignores cancellation still returns; the second track
        // is not transcribed for a job that is gone.
        try ensureStillQueued(ctx.jobID)
        let micAttempt = viability == .appOnly || viability == .appOnlyMicMuted
            ? nil
            : try await transcribeTrack(tracks.mic, track: "microphone track", canDrop: canDropTrack, ctx: ctx, settings: settings)
        let kept = try DualTrackTranscription.resolve(app: appAttempt, mic: micAttempt, viability: viability)
        if kept.viability != viability {
            setTrackViability(id: ctx.jobID, kept.viability)
            logger.warning(
                "[\(ctx.shortID, privacy: .public)] dual_track_dropped=\(String(describing: kept.viability), privacy: .public)",
            )
        }
        for warning in kept.warnings {
            addWarning(id: ctx.jobID, warning)
        }
        if echoRemoved, !kept.viability.carriesAppAudio {
            // The canceller took the far end out of the microphone track
            // before the app track failed, so neither track has it any more.
            // Close to unreachable, since the canceller has just read the app
            // file, but if it happens the note alone would say the microphone
            // holds everything there is.
            addWarning(
                id: ctx.jobID,
                "Echo cancellation had removed the other participants from the microphone track, so they are missing from this transcript",
            )
        }
        return kept
    }

    /// Transcribe one file, with a warning on the job when the engine ran out
    /// of output length: the transcript itself shows no gap there. Only a "may",
    /// since an engine caught in a repetition reaches the limit too.
    private func segments(
        of url: URL, track: String, ctx: JobContext, settings: JobProcessingSettings,
    ) async throws -> [TimestampedSegment] {
        let segments = try await settings.transcribeSegments(of: url)
        let passages = settings.engine.truncatedPassages
        if passages > 0 {
            addWarning(
                id: ctx.jobID,
                "Some speech may be missing from the transcript: the engine reached its length limit in "
                    + (passages == 1 ? "one passage" : "\(passages) passages") + " of the \(track)",
            )
        }
        return segments
    }

    /// Transcribe one track of a dual-source pair. With `canDrop`, a failure
    /// on the track's own file is returned instead of thrown, so
    /// `DualTrackTranscription` can keep the other track. Everything else
    /// still ends the run here: a cancellation (a `CancellationError`, or any
    /// error once the job is gone), and an engine-wide failure, which would
    /// only repeat on the other track after loading the same model a second
    /// time.
    private func transcribeTrack(
        _ url: URL, track: String, canDrop: Bool, ctx: JobContext, settings: JobProcessingSettings,
    ) async throws -> DualTrackTranscription.Attempt {
        do {
            return try await .success(segments(of: url, track: track, ctx: ctx, settings: settings))
        } catch let cancellation as CancellationError {
            throw cancellation
        } catch {
            try ensureStillQueued(ctx.jobID)
            guard canDrop, TranscriptionFailureScope.of(error) == .file else { throw error }
            logger.warning("[\(ctx.shortID, privacy: .public)] track_transcription_failed error=\(error.logText, privacy: .public)")
            return .failure(error)
        }
    }

    /// The dual-source half of stage 1: resample both tracks, measure the echo
    /// between them, transcribe them separately, and merge the two transcripts
    /// into one timeline.
    ///
    /// Split out of `transcribe` because the echo work pushed that function past
    /// the body-length cap, and because this half now has a shape of its own:
    /// everything here depends on there being two tracks to compare.
    private func transcribeDualSource(
        _ ctx: JobContext, settings: JobProcessingSettings, workDir: URL,
        appAudioPath: URL, micAudioPath: URL,
    ) async throws -> [TimestampedSegment] {
        let app16k = workDir.appendingPathComponent("app_16k.wav")
        let mic16k = workDir.appendingPathComponent("mic_16k.wav")
        async let appResample: Void = resample(appAudioPath, to: app16k, track: "app", ctx: ctx)
        async let micResample: Void = resample(micAudioPath, to: mic16k, track: "mic", ctx: ctx)
        await appResample
        await micResample

        // Which of the two tracks has anything to transcribe, answered before
        // any of the work below.
        let viability = resolveTrackViability(ctx, engine: settings.engine, app16k: app16k, mic16k: mic16k)
        // A dropped track has its own warning.
        await warnAboutDigitalSilence(in: viability.carriesAppAudio ? appAudioPath : nil, Self.appTrackSilenceWarning, jobID: ctx.jobID)

        // Both tracks now exist at 16 kHz. Measure here, before transcription
        // and before any remedy touches the audio, whether they carry the same
        // speech: that means the loudspeaker output is coming back through the
        // microphone. Measuring first is not an ordering detail — a cancelled
        // track no longer correlates with the app track, so a detector run
        // after the remedy would report every repaired recording as clean and
        // take the quarantine off the audio that needed it.
        //
        // Only when both tracks carry audio. The detector correlates one track
        // against the other, so with one of them empty there is nothing to
        // correlate. What the skip saves is measured and modest: it loads the
        // app track first, so an empty microphone means one full load (6 ms for
        // ten minutes) before it bails on the second, and an empty app track
        // means it bails immediately and the skip saves nothing. It is kept for
        // the other reason: without it the run logs "a track could not be read",
        // which describes the wrong thing.
        let echoAnalysis = viability == .both
            ? await measureEchoBleed(
                jobID: ctx.jobID, appURL: app16k, micURL: mic16k, micDelay: ctx.micDelay,
            )
            : EchoBleedAnalysis(verdict: .notMeasured)
        // Read once, so a choice changed while this job cancels its echo cannot
        // leave it with half of the old one and half of the new one.
        let dedupEnabled = echoDedupEnabled
        let intended = EchoRemedy.intended(cancellationEnabled: echoCancellationEnabled, dedupEnabled: dedupEnabled)
        // Both remedies are tied to a verdict the user was told about rather
        // than applied wherever two tracks happen to correlate. For the
        // canceller that also keeps it off the large majority of recordings
        // that have no echo at all, where it could only cost time and take
        // something away.
        var echoRemoved = false
        if intended == .cancellation, echoAnalysis.verdict == .affected {
            echoRemoved = try await cancelEchoOnMicTrack(
                jobID: ctx.jobID, appURL: app16k, micURL: mic16k, micDelay: ctx.micDelay,
            )
        }
        // From the outcome, not the setting: a cancellation that did not happen
        // leaves the microphone track exactly as recorded, and the dedup's
        // reason for standing down goes with it.
        let remedy = EchoRemedy.applied(
            cancellationSucceeded: echoRemoved, dedupEnabled: dedupEnabled,
        )
        announceEchoBleed(echoAnalysis, jobID: ctx.jobID, echoRemoved: echoRemoved)

        // The drop itself: a track with nothing in it is never handed to the
        // engine. `.neither` still hands both over: with nothing on either
        // side there is no transcript to save, and the job fails with what the
        // engine says, its refusal on the first track or, from an engine that
        // returns nothing, "Empty transcript". A track of a `.both` pair that
        // fails on its own file is dropped after the fact, and
        // `transcribed.viability` says so.
        let transcribed = try await transcribeTracks(
            viability: viability, echoRemoved: echoRemoved,
            tracks: (app: app16k, mic: mic16k), ctx: ctx, settings: settings,
        )
        let appSegments = transcribed.app
        // Filtered on the mic track's own timeline, before the merge moves it. The
        // engines are not trusted to stay silent on the zeroes of a muted stretch.
        let micSegments = transcribed.mic
            .removingMuted(job(withID: ctx.jobID)?.micMuteIntervals ?? [])

        // On an affected recording, work out which microphone segments are only
        // the loudspeaker coming back, so the merge can leave them out of the
        // transcript instead of writing the far end twice. Not once the app
        // track is lost: whatever is left of the far end is then on the
        // microphone alone, and removing it as a copy would remove the only one.
        let micEchoVerdicts = transcribed.viability.carriesAppAudio
            ? await classifyMicEcho(
                remedy: remedy, analysis: echoAnalysis,
                tracks: (app: app16k, mic: mic16k, micDelay: ctx.micDelay),
                micSegments: micSegments,
            )
            : []

        let segments = DiarizationProcess.mergeDualSourceSegments(
            appSegments: appSegments,
            micSegments: micSegments,
            micDelay: ctx.micDelay,
            micLabel: settings.micLabel,
            micEchoVerdicts: micEchoVerdicts,
        )
        let suppressed = segments.count { $0.suppressed }
        if suppressed > 0 {
            recordSuppressedSegments(jobID: ctx.jobID, suppressed)
        }
        if !micEchoVerdicts.isEmpty {
            // The whole distribution, not just the count that was acted on. The
            // threshold between "copy" and "someone spoke" is the one number a
            // field report will dispute ("it deleted my sentence"), and without
            // seeing how the segments fell there is nothing to reason from.
            // Numbers only: no audio, no transcript, nothing said.
            let kept = micEchoVerdicts.count { $0 == .ownVoice }
            let mixed = micEchoVerdicts.count { $0 == .mixed }
            let unknown = micEchoVerdicts.count { $0 == .undecided }
            logger
                .info(
                    "echo_dedup suppressed=\(suppressed, privacy: .public) mixed=\(mixed, privacy: .public) own=\(kept, privacy: .public) undecided=\(unknown, privacy: .public) of=\(micSegments.count, privacy: .public)",
                )
        }
        return segments
    }

    /// Stage 1 — resample source audio to 16 kHz and transcribe. Dual-source
    /// tracks are transcribed separately and merged; single-source optionally
    /// runs VAD silence-trimming with timestamp remapping. Caches segments for
    /// diarization reuse.
    private func transcribe(
        _ ctx: JobContext, settings: JobProcessingSettings, workDir: URL,
    ) async throws -> TranscriptionOutput {
        let engine = settings.engine
        updateJobState(id: ctx.jobID, to: .transcribing)
        logger.info("[\(ctx.shortID, privacy: .public)] transcription_start title=\(ctx.title, privacy: .private)")

        // Snapshot terminology once per job. A user edit while either track is
        // decoding must affect the next job, not leave this dual-source result
        // with differently normalized app and microphone segments.
        let normalizer = terminologyNormalizer()
        let transcript: String
        // Segments cached for potential diarization reuse (avoids double transcription)
        var cachedSegments: [TimestampedSegment]? // swiftlint:disable:this discouraged_optional_collection
        let isDualSource = ctx.appPath != nil && ctx.micPath != nil
        let micMuted = job(withID: ctx.jobID)?.micMuteSpansOnTranscript ?? []
        if let appAudioPath = ctx.appPath, let micAudioPath = ctx.micPath {
            let segments = try await transcribeDualSource(
                ctx, settings: settings, workDir: workDir,
                appAudioPath: appAudioPath, micAudioPath: micAudioPath,
            )
            let normalizedSegments = normalizer.normalize(segments)
            cachedSegments = normalizedSegments
            transcript = normalizedSegments.transcriptText(note: transcriptNote(ctx.jobID), micMuted: micMuted)
        } else {
            // Single-source: resample mix to 16kHz
            guard let mixPath = ctx.mixPath else {
                throw PipelineError.missingMixPath
            }
            let mix16k = workDir.appendingPathComponent("mix_16k.wav")
            try await AudioMixer.resampleFile(from: mixPath, to: mix16k)
            await warnAboutUnreadTracks(of: mixPath, jobID: ctx.jobID)

            // Only a microphone-only recording reaches here with mute times. Every
            // constructor gives them only to a job with a mic track: the recorder
            // (`DualSourceRecorder.finish`), a reimport (`PipelineController.enqueueFiles`)
            // and orphan recovery (`MicMuteLog.recoveredIntervals`). A file import has none.
            if !micMuted.isEmpty, AudioMixer.frameCount(of: mix16k) - mutedFrames(ctx.jobID) < engine.minimumAudioFrames {
                throw PipelineError.micMutedThroughout
            }
            // With an app track here, it is the only one: "No microphone".
            let silenceWarning = ctx.appPath == nil ? Self.singleTrackSilenceWarning : Self.appTrackSilenceWarning
            await warnAboutDigitalSilence(in: mixPath, silenceWarning, jobID: ctx.jobID)

            // Optional VAD preprocessing: trim silence before transcription
            var vadMap: VadSegmentMap?
            let transcriptionPath: URL
            if let vadConfig = settings.vadConfig,
               let vadResult = try await trimmedSpeech(audioPath: mix16k, workDir: workDir, config: vadConfig, ctx: ctx) {
                transcriptionPath = vadResult.trimmedPath
                vadMap = vadResult.map
            } else {
                transcriptionPath = mix16k
            }

            // Use transcribeSegments to cache results for diarization
            var segments = try await segments(of: transcriptionPath, track: "recording", ctx: ctx, settings: settings)

            // Remap timestamps back to original timeline if VAD was used
            if let map = vadMap {
                segments = map.remapTimestamps(segments)
            }
            // After the remap: with the pauses cut out, a phrase would be looked
            // for across words said minutes apart.
            segments = normalizer.normalize(segments.removingMuted(micMuted))

            cachedSegments = segments
            // Single-source has one track and no viability verdict, so no note.
            transcript = segments.transcriptText(note: nil, micMuted: micMuted)
        }

        let segCount = cachedSegments?.count ?? 0
        let totalSecs = cachedSegments?.last?.end ?? 0
        // Stash for stage-timing RTF: diarization/protocol of this job process
        // the same audio length. Not for a job cancelled while it was
        // transcribed: removing it cleared this bookkeeping, and writing it
        // back would leave an entry nothing removes again.
        if isStillQueued(ctx.jobID) { jobAudioSeconds[ctx.jobID] = totalSecs }
        logger.info(
            "[\(ctx.shortID, privacy: .public)] transcription_complete segments=\(segCount, privacy: .public) duration=\(totalSecs, privacy: .public)s",
        )

        return TranscriptionOutput(
            transcript: transcript,
            note: transcriptNote(ctx.jobID),
            micMuted: micMuted,
            cachedSegments: cachedSegments,
            isDualSource: isDualSource,
            terminologyNormalizer: normalizer,
        )
    }

    /// Stage 2 — optional speaker diarization. Returns the labeled transcript
    /// with its structured speaker names, or the original transcript and no names
    /// when diarization is disabled, unavailable, or fails. Drives the speaker-naming
    /// dialog loop and persists naming data + recognition forensics as side
    /// effects.
    /// Throws only `CancellationError`, and that is the point: every failure
    /// inside is caught and downgraded to a warning, so a diarization problem
    /// costs the speaker labels and never the transcript. A cancellation is not
    /// a diarization problem. Downgraded with the rest, it carried a cancelled
    /// run on into stage 3, which saved the transcript, moved the recording
    /// and asked for a protocol for a job that was gone. The typed throw keeps
    /// what the old non-throwing signature gave: the compiler, not a comment,
    /// refuses any other error escaping past the block.
    private func diarize(
        _ transcription: TranscriptionOutput, ctx: JobContext,
        settings: JobProcessingSettings, workDir: URL, destination: RunDestination,
    ) async throws(CancellationError) -> DiarizationOutput {
        let engine = settings.engine
        // Without diarization a two-track transcript still tells the two sides apart.
        var output = DiarizationOutput(
            transcript: transcription.transcript, speakerNames: [],
            hasSpeakers: transcription.cachedSegments?.hasSpeakerLabels ?? false,
        )

        guard settings.diarizeEnabled, let diarizationFactory else { return output }
        // An engine without per-utterance timestamps (one that emits a single
        // whole-recording segment) can't be diarized — assignSpeakers would
        // collapse the entire meeting onto one speaker. Skip it and tell the
        // user why. Dual-source transcripts keep their per-track Remote/mic
        // labels (set in transcribe()); single-source stays unlabeled.
        guard engine.providesTimestamps else {
            logger.info("[\(ctx.shortID, privacy: .public)] diarization_skipped_no_timestamps")
            addWarning(
                id: ctx.jobID,
                "Speaker diarization needs per-utterance timestamps, which the selected transcription engine doesn't produce — speakers not labeled",
            )
            return output
        }
        let diarizeProcess = diarizationFactory()
        guard diarizeProcess.isAvailable else {
            logger.info("[\(ctx.shortID, privacy: .public)] diarization_skipped")
            return output
        }

        updateJobState(id: ctx.jobID, to: .diarizing)
        do {
            // Inside the block on purpose: preparing the mix is part of
            // diarizing, and this catch is what keeps a diarization problem from
            // costing more than the speaker labels. Outside it, a missing or
            // unreadable source here failed the whole job, discarding a
            // transcript that was already finished. Stage 3 tolerates a missing
            // mix, so there is nothing further downstream that needs it.
            let mix16k = try await ensureMixAudio(workDir: workDir, ctx: ctx)
            let run = try await runDiarization(
                diarizeProcess: diarizeProcess, useDualTrack: transcription.isDualSource,
                speakers: settings.speakerRange, workDir: workDir, ctx: ctx,
            )
            // Match against the speaker DB and park the job for the (possibly
            // late) naming dialog. A speaker-count/mode re-run is no longer an
            // in-line loop here; it's driven after the job reaches
            // `.speakerNamingPending` via `completeSpeakerNaming`, so both the
            // interactive UI and the test handler take the same path.
            var autoNames: [String: String] = [:]
            if let currentDiarization = run.combined {
                try await settle(destination, of: ctx.jobID)
                autoNames = naming.resolveSpeakerNames(
                    diarization: currentDiarization,
                    job: (jobID: ctx.jobID, title: ctx.title, slug: ctx.slug, participants: ctx.participants),
                    diarizeProcess: diarizeProcess, isDualSource: transcription.isDualSource,
                    outputDir: destination.folder,
                )
            }

            var labeled: LabeledTranscript?
            // Also without a labeled transcript: the names can still be given.
            defer { naming.storeNamingData(jobID: ctx.jobID, slug: ctx.slug, segments: labeled?.segments, in: destination.folder) }
            labeled = try await labeledTranscript(
                from: run, autoNames: autoNames, transcription: transcription,
                settings: settings, mix16k: mix16k,
            )
            if let labeled {
                output = DiarizationOutput(transcript: labeled.text, speakerNames: Array(autoNames.values), hasSpeakers: true)
            }
            let segCount = run.combined?.segments.count ?? 0
            logger.info("[\(ctx.shortID, privacy: .public)] diarization_complete segments=\(segCount, privacy: .public)")
        } catch {
            // A cancelled job ends the run here, whatever the diarizer reported:
            // one stopped by the cancellation may throw an error of its own.
            // Nothing failed, and the job is gone. Any other error, including a
            // stray `CancellationError` for a job still ours, costs the labels.
            guard isStillQueued(ctx.jobID) else { throw CancellationError() }
            // Continue with original transcript either way.
            if DiarizationError.isNoSpeech(error) {
                logger.info("[\(ctx.shortID, privacy: .public)] diarization_no_speech")
            } else {
                logger.warning("[\(ctx.shortID, privacy: .public)] diarization_failed error=\(error.logText, privacy: .public)")
                addWarning(id: ctx.jobID, "Diarization failed — speakers not identified")
            }
        }

        return output
    }

    /// Ensure a 16 kHz mix exists for diarization, returning its path. Single
    /// source already resampled it in the transcribe stage; paired imports
    /// without a real `_mix.wav` mix `app + mic` directly into the workdir cache
    /// (no persistent mix file written).
    private func ensureMixAudio(workDir: URL, ctx: JobContext) async throws -> URL {
        let mix16k = workDir.appendingPathComponent("mix_16k.wav")
        guard !FileManager.default.fileExists(atPath: mix16k.path) else { return mix16k }
        if let mixPath = ctx.mixPath, FileManager.default.fileExists(atPath: mixPath.path) {
            try await AudioMixer.resampleFile(from: mixPath, to: mix16k)
        } else if let appAudioPath = ctx.appPath, let micAudioPath = ctx.micPath {
            // Off the main actor: it loads both tracks whole. Re-importing
            // the pair is the way back to a recording whose combined file was
            // removed, so this is not a rare path.
            let (mix, delay) = (mixTracks, ctx.micDelay)
            try await Task.detached(priority: .userInitiated) {
                try mix(appAudioPath, micAudioPath, mix16k, delay)
            }.value
        } else {
            throw PipelineError.noMixAudioForDiarization
        }
        return mix16k
    }

    /// Run diarization for one loop iteration. Dual-track diarizes the app and
    /// mic tracks separately and tolerates either track failing (a silent track
    /// on a host without a real input device, or a silent remote side in a solo
    /// meeting) by falling back to the surviving track; the `combined` result is
    /// the prefixed merge, or the single-track fallback, fed into speaker naming.
    /// Single-source diarizes the mix directly.
    private func runDiarization(
        diarizeProcess: any DiarizationProvider, useDualTrack: Bool,
        speakers: SpeakerCountRange, workDir: URL, ctx: JobContext,
    ) async throws -> DiarizationRun {
        guard useDualTrack else {
            let diarization = try await diarizeProcess.run(
                audioPath: workDir.appendingPathComponent("mix_16k.wav"),
                speakers: speakers, meetingTitle: ctx.title,
            )
            return DiarizationRun(app: nil, mic: nil, combined: diarization)
        }

        return try await runDualTrackDiarization(
            diarizeProcess: diarizeProcess,
            tracks: (
                app: workDir.appendingPathComponent("app_16k.wav"),
                mic: workDir.appendingPathComponent("mic_16k.wav"),
                micDelay: ctx.micDelay,
                viability: job(withID: ctx.jobID)?.trackViability,
            ),
            speakers: speakers, title: ctx.title, jobID: ctx.jobID,
        )
    }

    /// Diarize the app + mic tracks separately, tolerating either track failing
    /// (a silent mic on a host without a real input device, or a silent remote
    /// side in a solo meeting) by falling back to the surviving track; only a
    /// both-track failure propagates. On a single-track fallback the `combined`
    /// result is that track's *unprefixed* diarization, so downstream naming keys
    /// stay consistent with the persisted single-track transcript, rather than the
    /// `R_`/`M_`-prefixed merge. Shared by the batch (`runDiarization`) and the
    /// session's late re-run so the fallback can't diverge between them. Internal
    /// (not private) because it is a `SpeakerNamingSessionDelegate` witness.
    ///
    /// A track the transcribe stage already measured as empty
    /// (`tracks.viability`) is never offered to the diarizer. Without that it
    /// still ran on a zero-frame file, and the job collected a second warning
    /// for one cause which named the wrong one: nothing failed to diarize,
    /// there was nothing to diarize. Nil means no verdict was taken (a late
    /// re-run on a job from before this existed) and every track is offered,
    /// as it was.
    func runDualTrackDiarization(
        diarizeProcess: any DiarizationProvider,
        tracks: (app: URL, mic: URL, micDelay: TimeInterval, viability: DualTrackViability?),
        speakers: SpeakerCountRange, title: String, jobID: UUID,
    ) async throws -> DiarizationRun {
        let sid = PipelineJob.shortID(for: jobID)

        var appDiarization: DiarizationResult?
        var appError: (any Error)?
        if tracks.viability?.carriesAppAudio ?? true {
            do {
                appDiarization = try await diarizeProcess.run(
                    audioPath: tracks.app, speakers: speakers, meetingTitle: title,
                )
            } catch {
                appError = error
            }
        }
        // A cancelled run must not go on to the second track: the app track's
        // `CancellationError` is caught above like any track failure, and the
        // mic track would then be diarized in full for a job that is gone.
        try Task.checkCancellation()

        var micDiarization: DiarizationResult?
        var micError: (any Error)?
        if tracks.viability?.carriesMicAudio ?? true {
            do {
                let rawMic = try await diarizeProcess.run(
                    audioPath: tracks.mic,
                    speakers: .auto, // auto-detect local speakers
                    meetingTitle: title,
                )
                // Shift the mic diarization onto the app/canonical timeline so it
                // aligns with the mic transcript segments, which
                // `mergeDualSourceSegments` already shifted by `+micDelay`.
                micDiarization = DiarizationProcess.shiftSegments(rawMic, by: tracks.micDelay)
            } catch {
                micError = error
            }
        }
        // Again after the mic track, so that a cancellation arriving during it
        // is not taken for a failed track: the fallback below would log it as
        // one and put a warning on the job.
        try Task.checkCancellation()

        // Tolerate one silent/failed track and fall back to the other: a silent
        // local mic on a host without a real input device (app-only), or a silent
        // remote side in a solo meeting (mic-only). Each fallback keeps the other
        // track's segments with their raw tag instead of force-matching them; only
        // a both-track failure is a genuine diarization failure that propagates.
        let combined: DiarizationResult
        switch (appDiarization, micDiarization) {
        case let (app?, mic?):
            combined = DiarizationProcess.mergeDualTrackDiarization(appDiarization: app, micDiarization: mic)

        case let (app?, nil):
            // Only when it was tried and did not work. A track that held no
            // audio was never offered, and the transcribe stage has already
            // said so once. Nor for a track without speech: someone who only
            // listens has a full-length, near-silent one, and nothing failed.
            if DiarizationError.isNoSpeech(micError) {
                logger.info("[\(sid, privacy: .public)] mic_diarization_no_speech")
            } else if micError != nil {
                logger.warning(
                    "[\(sid, privacy: .public)] mic_diarization_failed error=\(micError?.logText ?? "unknown", privacy: .public) — falling back to app-only diarization",
                )
                addWarning(id: jobID, "Mic track diarization failed — speaker labels reflect remote audio only")
            }
            combined = app

        case let (nil, mic?):
            // Mirror of the arm above: silent when the track was never offered
            // or holds no speech.
            if DiarizationError.isNoSpeech(appError) {
                logger.info("[\(sid, privacy: .public)] app_diarization_no_speech")
            } else if appError != nil {
                logger.warning(
                    "[\(sid, privacy: .public)] app_diarization_failed error=\(appError?.logText ?? "unknown", privacy: .public) — falling back to mic-only diarization",
                )
                addWarning(id: jobID, "App track diarization failed — speaker labels reflect local mic only")
            }
            combined = mic

        case (nil, nil):
            throw noTrackDiarized(app: appError, mic: micError, shortID: sid)
        }
        return DiarizationRun(app: appDiarization, mic: micDiarization, combined: combined)
    }

    /// The error to pass on when neither track gave a result: a failure before
    /// a track without speech, because the caller warns about failures only.
    private func noTrackDiarized(app: (any Error)?, mic: (any Error)?, shortID: String) -> any Error {
        let errors = [app, mic].compactMap(\.self)
        let failure = errors.first { !DiarizationError.isNoSpeech($0) }
        if failure == nil, let noSpeech = errors.first { return noSpeech }
        logger.warning(
            "[\(shortID, privacy: .public)] diarization_failed_both app=\(app?.logText ?? "unknown", privacy: .public) mic=\(mic?.logText ?? "unknown", privacy: .public)",
        )
        return failure ?? DiarizationError.notAvailable
    }

    /// Apply speaker names to the transcript for whichever topology the run
    /// produced (dual-track, mic-fail app-only fallback, app-fail mic-only
    /// fallback, or single-source), returning the labeled transcript, or `nil`
    /// when no diarization is available, leaving the caller's transcript
    /// unchanged. The topologies share the merge + format tail, applied once here.
    private func labeledTranscript(
        from run: DiarizationRun, autoNames: [String: String],
        transcription: TranscriptionOutput, settings: JobProcessingSettings, mix16k: URL,
    ) async throws -> LabeledTranscript? {
        // cachedSegments is set by the transcribe stage in practice; the
        // single-source branch re-transcribes defensively if it's somehow nil.
        let cachedSegments: [TimestampedSegment]
        if let cached = transcription.cachedSegments {
            cachedSegments = cached
        } else if transcription.isDualSource {
            return nil
        } else {
            let rawSegments = try await settings.transcribeSegments(of: mix16k)
            cachedSegments = transcription.terminologyNormalizer.normalize(rawSegments)
        }
        return renderLabeledTranscript(
            run: run, cachedSegments: cachedSegments,
            isDualSource: transcription.isDualSource, autoNames: autoNames,
            note: transcription.note, micMuted: transcription.micMuted, micLabel: settings.micLabel,
        )
    }

    /// Render the speaker-labeled transcript text from a diarization run +
    /// transcript segments: pick the topology, assign speakers, merge
    /// consecutive blocks, and format. Shared by the batch path
    /// (`labeledTranscript`) and the late re-diarization rewrite
    /// (the session's `rewriteTranscriptFromLateRun`) so both re-segment
    /// identically. Returns nil when the run carries no usable diarization.
    /// This is the `SpeakerNamingSessionDelegate` witness, with the name of the
    /// microphone speaker as it is now.
    func renderLabeledTranscript( // swiftlint:disable:this function_parameter_count
        run: DiarizationRun, cachedSegments: [TimestampedSegment],
        isDualSource: Bool, autoNames: [String: String], note: String?, micMuted: [MicMuteInterval],
    ) -> LabeledTranscript? {
        renderLabeledTranscript(
            run: run, cachedSegments: cachedSegments, isDualSource: isDualSource,
            autoNames: autoNames, note: note, micMuted: micMuted, micLabel: micLabel,
        )
    }

    private func renderLabeledTranscript( // swiftlint:disable:this function_parameter_count
        run: DiarizationRun, cachedSegments: [TimestampedSegment],
        isDualSource: Bool, autoNames: [String: String], note: String?, micMuted: [MicMuteInterval], micLabel: String,
    ) -> LabeledTranscript? {
        // Suppressed copies leave before anything gets a speaker. Left in,
        // they would be labeled like real speech and merged into adjacent
        // same-speaker blocks, where the trailing `transcriptText` filter can
        // no longer see them — the duplicates would return in exactly the
        // rendering the default settings produce. Only this rendering drops
        // them; the stored segments keep the mark.
        let cachedSegments = cachedSegments.filter { !$0.suppressed }
        let topology: DiarizationProcess.LabelingTopology?
        if isDualSource, let appDiar = run.app, let micDiar = run.mic {
            topology = .dualTrack(cached: cachedSegments, micLabel: micLabel, app: appDiar, mic: micDiar)
        } else if isDualSource, let appDiar = run.app {
            // Mic diarization failed (silent track / no input device). Keep the
            // mic transcript with its raw `micLabel` — better than emitting
            // "speakers not identified" on a recording with good remote audio.
            topology = .dualTrackAppOnly(cached: cachedSegments, micLabel: micLabel, app: appDiar)
        } else if isDualSource, let micDiar = run.mic {
            // App diarization failed (silent remote side / solo meeting). Keep the
            // app transcript with its raw `Remote` tag and diarize the mic track —
            // better than emitting "speakers not identified" on a recording with
            // good local audio. Mirror of the app-only fallback above.
            topology = .dualTrackMicOnly(cached: cachedSegments, micLabel: micLabel, mic: micDiar)
        } else if let combined = run.combined {
            topology = .single(segments: cachedSegments, diarization: combined)
        } else {
            return nil
        }
        guard let topology else { return nil }
        let labeled = DiarizationProcess.labelSegments(topology, autoNames: autoNames)
        return LabeledTranscript(segments: labeled, note: note, micMuted: micMuted)
    }

    /// A file that later speaker naming reads could not be stored. The job goes
    /// on, since its transcript does not need it, but renaming speakers or
    /// running the diarization again then has nothing to work from. Only the
    /// suffix and the error's domain and code: the file name carries the
    /// meeting title, and the error text the whole path.
    private func noteNamingFileNotStored(_ suffix: String, error: any Error, ctx: JobContext) {
        let cause = error as NSError
        diagnostics.warning("[\(ctx.shortID)] naming_file_not_stored file=\(suffix) error=\(cause.domain) \(cause.code)")
    }

    /// Stage 3 — persist the transcript + audio, run protocol generation
    /// (unless speaker naming is still pending), and transition the job to its
    /// terminal state.
    private func generateAndSaveProtocol(
        diarization: DiarizationOutput, transcription: TranscriptionOutput,
        ctx: JobContext, workDir: URL, destination: RunDestination,
    ) async throws {
        let namingDataFolder = destination.folder
        try await settle(destination, of: ctx.jobID)
        let outputDir = destination.folder
        // --- Save Transcript & Audio ---
        // Keep the transcript until the terminal state, even when the user
        // opted out of a separate raw file: late speaker naming still needs to
        // rewrite it before generating the final protocol.
        let protocolsDir = outputDir.appendingPathComponent("protocols")
        let knownFolder = Self.folderForKnownFile(in: protocolsDir)
        let txtPath = try ProtocolGenerator.saveTranscript(diarization.transcript, basename: ctx.slug, dir: protocolsDir)
        logger.info("[\(ctx.shortID, privacy: .public)] transcript_saved file=\(txtPath.lastPathComponent, privacy: .private)")

        if let idx = jobs.firstIndex(where: { $0.id == ctx.jobID }) {
            jobs[idx].transcriptPath = txtPath
            jobs[idx].transcriptHasSpeakers = diarization.hasSpeakers
            noteKnownFile(txtPath, in: knownFolder, of: ctx.jobID)
            jobs[idx].namingSlug = ctx.slug
            // Where the sidecars below land, so a later restore can clean them
            // up even if the output folder setting has moved on since. Records
            // rather than overwrites; see `previousSidecarOutputDirs`.
            jobs[idx].recordSidecarOutputDir(outputDir)
        }
        if outputDir != namingDataFolder {
            naming.moveNamingData(jobID: ctx.jobID, slug: ctx.slug, to: outputDir)
        }

        let recordingsDir = outputDir.appendingPathComponent("recordings")
        try await storeRecording(ctx: ctx, outputDir: outputDir)
        try await storeNamingAudio(ctx: ctx, isDualSource: transcription.isDualSource, workDir: workDir, outputDir: outputDir)

        // --- Persist transcript segments for late re-assignment ---
        if let cachedSegments = transcription.cachedSegments {
            let suffix = "_segments.json"
            do {
                let data = try JSONEncoder().encode(cachedSegments)
                // The words of the meeting, like the transcript.
                try FileManager.default.writeForOwnerOnly(
                    data, to: recordingsDir.appendingPathComponent("\(ctx.slug)\(suffix)"),
                )
            } catch {
                noteNamingFileNotStored(suffix, error: error, ctx: ctx)
            }
        }

        // --- Protocol Generation (optional) ---
        // Skip when naming is pending — protocol will be generated on
        // confirm (with the right names) or on skip/stale-cleanup (with
        // the current auto-names). Saves an LLM call we'd otherwise
        // have to redo.
        if naming.speakerNamingDataByJob[ctx.jobID] == nil {
            try await generateProtocol(
                jobID: ctx.jobID, transcript: diarization.transcript, title: ctx.title,
                protocolsDir: protocolsDir, speakerNames: diarization.speakerNames,
            )
        }

        if let namingData = naming.speakerNamingDataByJob[ctx.jobID] {
            updateJobState(id: ctx.jobID, to: .speakerNamingPending)
            // Auto-pop the dialog now that the job is in the right state.
            // The window's onAppear guard reads pendingSpeakerNamingJobs,
            // which only includes .speakerNamingPending jobs, so the
            // notification has to come after the transition above. With
            // auto-open off the job waits for the menu bar, and a user
            // notification says so instead.
            if autoOpensSpeakerNaming {
                NotificationCenter.default.post(name: .showSpeakerNaming, object: nil)
            } else if let job = job(withID: ctx.jobID) {
                onSpeakerNamesWaiting?([job])
            }
            onSpeakerNamesNeeded?(ctx.jobID)
            // Tests drive naming through an injected handler instead of the UI.
            // Re-invoke it here, after the `.speakerNamingPending` transition,
            // mirroring the late-rerun re-invocation, so the test path runs the
            // exact same `completeSpeakerNaming` flow the production UI does
            // (rerun/mode-override/skip cleanup all included) rather than a
            // divergent in-line state machine. The session captures `self`
            // (the session) strongly for the op duration, never the delegate.
            naming.invokeHandler(jobID: ctx.jobID, data: namingData)
        } else {
            updateJobState(id: ctx.jobID, to: .done)
        }
    }

    // MARK: - Protocol generation

    /// Run the LLM protocol generator over a transcript, save the .md file,
    /// stash its path on the job. Without a protocol generator nothing is generated,
    /// but an export that is switched on and cannot run still gets its warning.
    /// Used by: main pipeline (if no naming pending) and the session's
    /// reapplySpeakerNames / skipped / stale paths. Internal (not private)
    /// because it is a `SpeakerNamingSessionDelegate` witness.
    ///
    /// Throws only `CancellationError`: when the job was cancelled or removed
    /// before the call, during it, or while the model was writing. Nothing is
    /// generated or saved for it then, and nothing is reported as a failure.
    ///
    /// `title` only names the notes file when the job has no basename yet; the
    /// provider is given the job's `promptTitle`.
    func generateProtocol(
        jobID: UUID, transcript: String, title: String, protocolsDir: URL,
        speakerNames: [String] = [],
    ) async throws(CancellationError) {
        try await generateProtocol(
            jobID: jobID, transcript: transcript, title: title, protocolsDir: protocolsDir,
            speakerNames: speakerNames, transcriptIsTheOutputWithoutAProvider: true,
        )
    }

    /// `transcriptIsTheOutputWithoutAProvider: false` for a run that was
    /// started with a provider: resumed after the provider was switched off,
    /// it still owes a protocol, so its transcript does not stand in for one.
    ///
    /// The result says whether a provider was there when this asked for one.
    /// A caller that needs to know reads it instead of asking the factory
    /// again: the setting can change while the model writes.
    @discardableResult
    func generateProtocol( // swiftlint:disable:this function_parameter_count
        jobID: UUID, transcript: String, title: String, protocolsDir: URL,
        speakerNames: [String], transcriptIsTheOutputWithoutAProvider: Bool,
    ) async throws(CancellationError) -> ProtocolGenerationOutcome {
        // No generator and no LLM call for a job that is already gone.
        try ensureStillQueued(jobID)
        guard let job = job(withID: jobID) else { return .attempted }
        // Whoever asks for notes has the final text, whatever comes of them.
        noteSettledTranscript(of: jobID, text: transcript)
        guard let protocolGeneratorFactory, let generator = protocolGeneratorFactory() else {
            // No protocol, so no export, but an export that is switched on and
            // cannot run is still worth a reason on the job.
            if transcriptIsTheOutputWithoutAProvider { markOutputWritten(jobID: jobID, output: job.transcriptPath) }
            await resolveNotionExport(jobID: jobID)
            // The token's read is a suspension: the job may have been cancelled.
            try ensureStillQueued(jobID)
            return .noProvider
        }
        let shortID = PipelineJob.shortID(for: jobID)
        // Reuse the basename fixed when the transcript was saved (persisted as
        // namingSlug), so the .md shares the .txt/audio stem exactly. This runs
        // only after a transcript exists, so namingSlug is set on every real
        // path; the fallback only keeps generation working without one.
        let initialBasename = job.notesBasename ?? job.namingSlug
            ?? Self.namingSlug(title: title, jobID: jobID, startTime: Date())
        let meetingStartTime = job.meetingStartTime
        recordNotesSpeakerNames(id: jobID, speakerNames)
        updateJobState(id: jobID, to: .generatingProtocol)
        let (resolved, template) = await protocolInstructions(for: job)
        var instructions = resolved
        instructions.fileNameDate = Self.fileNameDate(of: job)
        let frontmatter = await notesFrontmatter(for: job, speakerNames: speakerNames)
        // The reads are suspensions: the job may have been cancelled meanwhile.
        try ensureStillQueued(jobID)
        let protocolMD: String
        do {
            // The record from the segments. Only a picked transcript, or a job
            // saved before the record existed, has nothing but its text.
            let diarized = job.transcriptHasSpeakers ?? SpeakerSlotRename.everyLineNamesASpeaker(in: transcript)
            protocolMD = try await generator.generate(
                transcript: transcript,
                // The job's own title, never `title`: only a title the
                // meeting or the user gave may reach the prompt.
                title: job.promptTitle,
                diarized: diarized,
                meetingStartTime: meetingStartTime,
                instructions: instructions,
            )
        } catch {
            // Cancelled while the model was writing. A generator stopped this
            // way may report an error of its own (the CLI one does), and either
            // way it is no failure, and there is no job left to warn.
            try ensureStillQueued(jobID)
            // `ProtocolError` promises its log text (`LogSafeError`), and any
            // other error shows its domain and code. Its messages are
            // content-free: ClaudeCLIProtocolGenerator sources cliFailed's
            // text from the stream-json result event (never generated
            // content, see ClaudeCLIProtocolGenerator.publicFailureMessage)
            // or a fixed placeholder, never from the accumulated protocol
            // text; every other case (cliNotFound, timeout, emptyProtocol,
            // and OpenAIProtocolGenerator's connection/HTTP errors) already
            // only ever carried diagnostic text. Safe to log at .public —
            // restores the visibility traded away in PR #692's 4th commit.
            // Content-free means no meeting content: an HTTP error still
            // carries part of the server's response body, which stays on the
            // generator's own line; here it is the status, and the job keeps
            // the kind.
            logger.warning("[\(shortID, privacy: .public)] protocol_generation_failed error=\(error.logText, privacy: .public)")
            // Matched by /v1 clients and persisted jobs; keep the text stable.
            addWarning(id: jobID, Self.protocolGenerationFailedWarning)
            recordNotesFailure(id: jobID, MeetingNotesFailure(error))
            await resolveNotionExport(jobID: jobID)
            try ensureStillQueued(jobID)
            return .attempted
        }

        let notes = await notesWithCheckedTimes(protocolMD, transcript: transcript, instructions: instructions, job: job)

        // A job cancelled or removed during the call gets no protocol file and
        // no renamed artifacts: a generator that ignores cancellation still
        // returns its text. Checked here, after the await, because the job's
        // own output options are only answered while it is in the queue.
        try ensureStillQueued(jobID)

        let outputOptions = transcriptOutputOptions(forJobID: jobID)
        var basename = initialBasename
        if outputOptions.useAITitleForFilenames,
           let titleSlug = ProtocolGenerator.extractTitle(from: notes).flatMap(ProtocolGenerator.toSnakeCase) {
            basename = await renameToAITitle(
                jobID: jobID, from: initialBasename, titleSlug: titleSlug, protocolsDir: protocolsDir,
            )
            // The rename waits for a save.
            try ensureStillQueued(jobID)
        }
        // Checked again after the model call, which can take many minutes.
        if notesAppearedDuringTheCall(of: job, basename: basename, protocolsDir: protocolsDir) { return .attempted }

        try await saveGeneratedNotes(
            notes, transcript: outputOptions.includeFullTranscriptInProtocol ? transcript : nil,
            basename: basename, jobID: jobID, protocolsDir: protocolsDir, speakerNames: speakerNames,
            template: template, frontmatter: frontmatter,
        )
        return .attempted
    }

    /// The notes without the times the model made up, when the template asked
    /// for times of the transcript. Off the main actor: a picked transcript can
    /// be large.
    private func notesWithCheckedTimes(
        _ notes: String, transcript: String, instructions: ProtocolInstructions, job: PipelineJob,
    ) async -> String {
        let start = job.meetingStartTime
        guard let checked = await Task.detached(operation: {
            instructions.checkingTimes(in: notes, transcript: transcript, meetingStartTime: start)
        }).value else { return notes }
        logger.info(
            "[\(job.shortID, privacy: .public)] notes_times kept=\(checked.kept, privacy: .public) removed=\(checked.removed, privacy: .public)",
        )
        return checked.notes
    }

    /// Saves the notes the model wrote and queues their Notion export when one
    /// is configured. `transcript` is the full transcript to carry along with
    /// them, nil when the job's output options leave it out.
    /// The fallback warning follows the notes: it is added when notes from
    /// the fallback are saved or go to Notion, and removed when notes from the
    /// template are saved locally, which replaces the earlier ones. Notes that
    /// are neither saved nor exported change nothing.
    private func saveGeneratedNotes( // swiftlint:disable:this function_parameter_count
        _ protocolMD: String, transcript: String?, basename: String, jobID: UUID, protocolsDir: URL,
        speakerNames: [String], template: (id: ProtocolTemplateID, fellBack: Bool), frontmatter: String?,
    ) async throws(CancellationError) {
        let notes = transcript.map { protocolMD + "\n\n---\n\n\(MarkdownToNotionBlocks.transcriptHeading)\n\n" + $0 } ?? protocolMD
        let markdown = (frontmatter ?? "") + notes

        // Saved first, even for a Notion-only export: the job reaches `.done` and
        // the queue moves on while the export runs, so this is what a quit or a
        // failed export falls back on. A successful Notion-only export removes it.
        // Before the export's token is read, too: macOS may ask the user about
        // that, and a quit meanwhile would lose the notes.
        let savedLocally = saveProtocolLocally(markdown, basename: basename, jobID: jobID, protocolsDir: protocolsDir)
        let fallback = ProtocolTemplateStore.fallbackWarning(for: template.id)
        if savedLocally {
            if let index = jobs.firstIndex(where: { $0.id == jobID }) {
                jobs[index].notesHaveFrontmatter = frontmatter != nil
                jobs[index].notesAwaitExport = true
            }
            if template.fellBack { addWarning(id: jobID, fallback) } else { removeWarning(id: jobID, fallback) }
            markOutputWritten(jobID: jobID, output: job(withID: jobID)?.protocolPath)
            // Before the token, whose read can wait for the user: after a quit
            // there the saved job has to say that the notes are made.
            saveSnapshot()
        }
        let configuration = await resolveNotionExport(jobID: jobID).configuration
        // Cancelled during the read, the job exports nothing.
        try ensureStillQueued(jobID)
        if let index = jobs.firstIndex(where: { $0.id == jobID }) { jobs[index].notesAwaitExport = nil }
        if template.fellBack, configuration != nil { addWarning(id: jobID, fallback) }
        if let configuration {
            queueNotionExport(
                PendingNotionExport(
                    protocolMD: protocolMD,
                    transcript: transcript,
                    speakerNames: speakerNames,
                    configuration: configuration,
                    savedLocally: savedLocally,
                ),
                jobID: jobID,
            )
        }
    }

    private func notesFrontmatter(for job: PipelineJob, speakerNames: [String]) async -> String? {
        guard transcriptOutputOptions(forJobID: job.id).addFrontmatterToNotes else { return nil }
        return await MeetingNotesFrontmatter(job: job, speakerNames: speakerNames).block()
    }

    /// What `job`'s meeting notes are asked for with: its template, and which
    /// template that is and whether it fell back to the built-in one, for the
    /// warning `saveGeneratedNotes` sets with the notes. Every job carries one
    /// from admission or restore (`loadSnapshot`); the current default only
    /// stands in for a job that somehow has none.
    ///
    /// The folder is listed and the file read off the main actor, as the
    /// prompt file was read in the generator before templates: the folder can
    /// sit on a slow volume.
    private func protocolInstructions(
        for job: PipelineJob,
    ) async -> (instructions: ProtocolInstructions, template: (id: ProtocolTemplateID, fellBack: Bool)) {
        let templateID = job.protocolTemplate ?? defaultProtocolTemplateProvider()
        let store = protocolTemplateStore
        let (instructions, templateWarning) = await Task.detached { store.instructions(for: templateID) }.value
        logger.info(
            "[\(job.shortID, privacy: .public)] protocol_template template=\(templateID.storedValue, privacy: .private) fallback=\(templateWarning != nil, privacy: .public)",
        )
        return (instructions, (templateID, templateWarning != nil))
    }

    /// Reads the export configuration and, when the export is on but cannot run
    /// (no token or no database), tells the job why. Every way out of
    /// `generateProtocol` asks, not only the one that produced a protocol,
    /// because the user who switched the export on wants the reason in each.
    @discardableResult
    func resolveNotionExport(jobID: UUID) async -> NotionExportResolution {
        let resolution = await notionExportConfigurationProvider?() ?? .disabled
        if case .unconfigured = resolution {
            addWarning(id: jobID, Self.notionExportUnconfiguredWarning)
        }
        return resolution
    }

    private func saveProtocolLocally(_ markdown: String, basename: String, jobID: UUID, protocolsDir: URL) -> Bool {
        let shortID = PipelineJob.shortID(for: jobID)
        do {
            let knownFolder = Self.folderForKnownFile(in: protocolsDir)
            let mdPath = try ProtocolGenerator.saveProtocol(markdown, basename: basename, dir: protocolsDir)
            logger.info("[\(shortID, privacy: .public)] protocol_saved file=\(mdPath.lastPathComponent, privacy: .private)")
            if let idx = jobs.firstIndex(where: { $0.id == jobID }) {
                jobs[idx].protocolPath = mdPath
                noteKnownFile(mdPath, in: knownFolder, of: jobID)
                noteSavedNotes(of: jobID)
            }
            return true
        } catch {
            // Private, unlike the generation failure above: a file-write
            // CocoaError names the file, and the file name is the meeting title.
            logger.warning("[\(shortID, privacy: .public)] protocol_save_failed error=\(error.localizedDescription, privacy: .private)")
            // Matched by /v1 clients and persisted jobs; keep the text stable.
            addWarning(id: jobID, "Protocol was generated but could not be saved; the transcript was saved")
            // Notes of an earlier run are no copy of these, for Retry to send
            // or for the transcript to be deleted.
            if let index = jobs.firstIndex(where: { $0.id == jobID }) { jobs[index].protocolPath = nil }
            return false
        }
    }

    /// Where the audio and the sidecar of a transcript's recording are kept:
    /// `recordings` and `protocols` lie side by side in the output folder.
    nonisolated static func recordingsDir(besideProtocols protocolsDir: URL) -> URL {
        protocolsDir.deletingLastPathComponent().appendingPathComponent("recordings")
    }

    /// `renameJobArtifacts`, with its moves saved on the job before the first
    /// one: an app that ends before the new names are saved finds the files
    /// again (`takeBackUnfinishedRename`). When the moves cannot be saved, or
    /// another job took the title while this waited, the files keep their names.
    private func renameToAITitle(jobID: UUID, from oldStem: String, titleSlug: String, protocolsDir: URL) async -> String {
        func movesNow() -> [ArtifactRenamePlan.Move] {
            titleRename(jobID: jobID, from: oldStem, titleSlug: titleSlug, protocolsDir: protocolsDir)?.moves ?? []
        }
        let moves = movesNow()
        if !moves.isEmpty {
            setUnfinishedRename(id: jobID, moves)
            saveSnapshot()
            guard await jobsAreOnDisk(), !isRetired, isStillQueued(jobID), movesNow() == moves else {
                setUnfinishedRename(id: jobID, nil)
                logger.warning("[\(PipelineJob.shortID(for: jobID), privacy: .public)] ai_title_rename_skipped reason=not_saved_or_taken")
                addWarning(id: jobID, Self.originalNamesKeptWarning)
                return oldStem
            }
        }
        let stem = renameJobArtifacts(jobID: jobID, from: oldStem, titleSlug: titleSlug, protocolsDir: protocolsDir)
        // Notes under the new name belong to no job the disk knows until then.
        if stem != oldStem { _ = await jobsAreOnDisk() }
        return stem
    }

    private static let originalNamesKeptWarning =
        "Could not rename the output files to the AI meeting title; the original names were kept"

    private func setUnfinishedRename(
        id: UUID, _ moves: [ArtifactRenamePlan.Move]?, // swiftlint:disable:this discouraged_optional_collection
    ) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[index].unfinishedRename = moves
    }

    /// The stem a rename to `titleSlug` would give the job and the moves it
    /// takes, or nil when no name is free.
    private func titleRename(
        jobID: UUID, from oldStem: String, titleSlug: String, protocolsDir: URL,
    ) -> (stem: String, moves: [ArtifactRenamePlan.Move])? {
        let dirs = ArtifactRenamePlan.Directories(
            protocols: protocolsDir, recordings: Self.recordingsDir(besideProtocols: protocolsDir),
        )
        let exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
        return ArtifactRenamePlan.availableStem(
            titleSlug: titleSlug, shortID: PipelineJob.shortID(for: jobID), currentStem: oldStem, in: dirs, exists: exists,
        ).map { stem in
            (stem, stem == oldStem ? [] : ArtifactRenamePlan.moves(from: oldStem, to: stem, in: dirs, exists: exists))
        }
    }

    /// Moves the files of a rename the app did not live to record back to the
    /// names `job` has, so that everything it names is there again. With none
    /// of them in reach, on a drive that is away say, the plan is kept for the
    /// next launch or Retry.
    func takeBackUnfinishedRename(of job: inout PipelineJob) {
        guard let moves = job.unfinishedRename,
              moves.contains(where: { Self.fileExists($0.from) || Self.fileExists($0.to) }) else { return }
        let made = moves.filter { !Self.fileExists($0.from) && Self.fileExists($0.to) }
        let stuck = undoArtifactMoves(made, shortID: job.shortID)
        let undone = made.filter { !stuck.contains($0) }
        job.unfinishedRename = stuck.isEmpty ? nil : stuck
        recordingRetention?.registry.repoint(
            jobID: job.id, moves: undone.map { (from: $0.to, to: $0.from) },
        )
        // Its file names may have followed the rename.
        if let sidecar = undone.first(where: { $0.from.lastPathComponent.hasSuffix(RecordingSidecar.recordingFilenameSuffix) })?.from {
            RecordingSidecar.moveRecordingSidecar(
                from: sidecar, toDirectory: sidecar.deletingLastPathComponent(),
                stem: String(sidecar.lastPathComponent.dropLast(RecordingSidecar.recordingFilenameSuffix.count)),
            )
        }
        logger.info("[\(job.shortID, privacy: .public)] ai_title_rename_taken_back stuck=\(stuck.count, privacy: .public)")
    }

    /// Gives a job's artifacts the stem built from the AI meeting title
    /// (`titleSlug`), and returns the stem the job carries afterwards: the new
    /// one, or `oldStem` when nothing was renamed.
    ///
    /// All-or-nothing. The plan names every file explicitly (see
    /// `ArtifactRenamePlan`) and never overwrites: a stem is only taken when none
    /// of its artifacts exist, so another meeting's audio can't be replaced, and
    /// a move onto an existing file fails instead of deleting it. If any move
    /// fails the ones already done are undone and the job keeps its old stem and
    /// paths, so the paths on the job never point at files that aren't there.
    /// Only a failed undo (a file that moved and cannot move back) leaves files
    /// under the new name, and the warning on the job says so.
    ///
    /// Job paths are repointed only for files that actually moved, and
    /// `meetingTitle` is left alone: it is the caller's title, read back through
    /// `/state` and `/v1/jobs`, and it is the input to later protocol runs.
    @discardableResult
    func renameJobArtifacts(
        jobID: UUID,
        from oldStem: String,
        titleSlug: String,
        protocolsDir: URL,
    ) -> String {
        let shortID = PipelineJob.shortID(for: jobID)
        guard let (newStem, moves) = titleRename(
            jobID: jobID, from: oldStem, titleSlug: titleSlug, protocolsDir: protocolsDir,
        ) else {
            logger.warning("[\(shortID, privacy: .public)] ai_title_rename_skipped reason=no_free_name")
            return oldStem
        }
        guard newStem != oldStem else { return oldStem }

        // Each stays in its folder, so that needs no look after the move.
        let known = moves.compactMap { move in
            job(withID: jobID).flatMap { copySource(of: move.from, for: $0) }.map { (move.to, $0.deletingLastPathComponent()) }
        }
        var done: [ArtifactRenamePlan.Move] = []
        do {
            for move in moves {
                try moveArtifact(move.from, move.to)
                done.append(move)
            }
        } catch {
            let stuck = undoArtifactMoves(done, shortID: shortID)
            setUnfinishedRename(id: jobID, nil)
            // Files whose move back failed stay under the new name; the
            // registry follows exactly those, or it would forget them.
            recordingRetention?.registry.repoint(jobID: jobID, moves: stuck.map { ($0.from, $0.to) })
            logger.warning("[\(shortID, privacy: .public)] ai_title_rename_failed error=\(error.localizedDescription, privacy: .private)")
            addWarning(
                id: jobID,
                !stuck.isEmpty
                    ? "Could not rename the output files to the AI meeting title, and some could not be moved back; check the output folder"
                    : Self.originalNamesKeptWarning,
            )
            return oldStem
        }
        logger.info("[\(shortID, privacy: .public)] ai_title_rename moved=\(done.count, privacy: .public)")
        // The recording sidecar moved with the tracks; its file names follow them.
        let recordings = Self.recordingsDir(besideProtocols: protocolsDir)
        let renamedSidecar = recordings.appendingPathComponent(newStem + RecordingSidecar.recordingFilenameSuffix)
        if done.contains(where: { $0.to == renamedSidecar }) {
            RecordingSidecar.moveRecordingSidecar(from: renamedSidecar, toDirectory: recordings, stem: newStem)
        }

        if let idx = jobs.firstIndex(where: { $0.id == jobID }) {
            func moved(_ url: URL?) -> URL? {
                guard let url else { return nil }
                return done.first { $0.from.standardizedFileURL == url.standardizedFileURL }?.to ?? url
            }
            known.forEach { noteKnownFile($0, in: $1, of: jobID) }
            jobs[idx].unfinishedRename = nil
            jobs[idx].namingSlug = newStem
            jobs[idx].transcriptPath = moved(jobs[idx].transcriptPath)
            jobs[idx].protocolPath = moved(jobs[idx].protocolPath)
            jobs[idx].recordRelocatedAudio(RelocatedAudioPaths(
                mix: moved(jobs[idx].mixPath), app: moved(jobs[idx].appPath), mic: moved(jobs[idx].micPath),
            ))
            recordingRetention?.registry.repoint(jobID: jobID, moves: done.map { (from: $0.from, to: $0.to) })
            saveSnapshot()
        }
        return newStem
    }

    /// Move `done` back, newest first, and return the moves that could not be
    /// undone: those files stay under the new name.
    private func undoArtifactMoves(_ done: [ArtifactRenamePlan.Move], shortID: String) -> [ArtifactRenamePlan.Move] {
        done.reversed().filter { move in
            do {
                try moveArtifact(move.to, move.from)
                return false
            } catch {
                logger
                    .error(
                        "[\(shortID, privacy: .public)] ai_title_rename_undo_failed file=\(move.from.lastPathComponent, privacy: .private) error=\(error.localizedDescription, privacy: .private)",
                    )
                return true
            }
        }
    }

    /// A screen recording can keep the microphone on a track of its own, and
    /// only the first track of a file is read (`AudioMixer.audioTrackCount`).
    private func warnAboutUnreadTracks(of url: URL, jobID: UUID) async {
        guard let count = await AudioMixer.audioTrackCount(of: url), count > 1 else { return }
        addWarning(id: jobID, "Only the first of \(count) audio tracks was transcribed")
    }

    // MARK: - VAD Preprocessing

    /// `preprocessWithVAD`, or nil with a warning when it fails. It only saves
    /// the engine the silence, so a model that is missing offline must not cost
    /// the transcript.
    private func trimmedSpeech(
        audioPath: URL, workDir: URL, config: VADConfig, ctx: JobContext,
    ) async throws -> (trimmedPath: URL, map: VadSegmentMap)? {
        do {
            return try await preprocessWithVAD(audioPath: audioPath, workDir: workDir, config: config)
        } catch {
            // The error's type does not tell a cancelled job from a failure:
            // see `runPipeline`.
            try ensureStillQueued(ctx.jobID)
            logger.warning("[\(ctx.shortID, privacy: .public)] vad_failed error=\(error.logText, privacy: .public)")
            addWarning(id: ctx.jobID, "Voice activity detection could not run, so silence was not trimmed")
            return nil
        }
    }

    /// The cached VAD, replaced when the threshold in Settings has changed.
    func vad(for config: VADConfig) -> FluidVAD {
        if let vad, vad.threshold == config.threshold { return vad }
        let replacement = FluidVAD(threshold: config.threshold)
        vad = replacement
        return replacement
    }

    /// Run VAD on a 16kHz audio file. Returns trimmed audio path and segment map,
    /// or nil where the file is to be read as it is: with no speech detected, or
    /// nothing to cut.
    private func preprocessWithVAD(audioPath: URL, workDir: URL, config: VADConfig) async throws
        -> (trimmedPath: URL, map: VadSegmentMap)? {
        let vadInstance = vad(for: config)
        let (samples, _) = try await AudioMixer.loadAudioAsFloat32(url: audioPath)
        let map = try await vadInstance.detectSpeech(samples: samples)

        guard !map.segments.isEmpty else {
            logger.info("VAD: no speech detected")
            return nil
        }

        let duration = TimeInterval(samples.count) / TimeInterval(AudioConstants.targetSampleRate)
        guard map.trimmedDuration < duration else {
            logger.info("VAD: nothing to trim")
            return nil
        }

        let speechSamples = map.extractSpeechSamples(from: samples)
        guard !speechSamples.isEmpty else { return nil }

        let trimmedPath = workDir.appendingPathComponent("vad_trimmed.wav")
        try AudioMixer.saveWAV(samples: speechSamples, sampleRate: AudioConstants.targetSampleRate, url: trimmedPath)

        let origStr = String(format: "%.1f", duration)
        let trimStr = String(format: "%.1f", map.trimmedDuration)
        logger.info("VAD trimmed: \(origStr)s → \(trimStr)s")

        return (trimmedPath, map)
    }

    // MARK: - Audio File Copy

    /// On a job whose recording could not leave the app's own folder in
    /// stage 3. Fixed text: a warning is shown, saved and sent to clients.
    static let recordingNotMovedWarning = "The recording could not be moved to the output folder. It is still in the app's own folder"

    /// The files of `paths` that belong to the app and still sit in staging,
    /// though they should be in `destination`.
    nonisolated static func leftInStaging(_ paths: [URL], stagingDir: URL, destination: URL) -> [URL] {
        paths.filter { path in
            AudioPersistencePolicy.action(source: path, stagingDir: stagingDir, destinationDir: destination) == .move
                && FileManager.default.fileExists(atPath: path.path)
        }
    }

    /// Stage 3: move the job's own recording to the output folder and put the
    /// new paths on the job. Off the main actor: with the output folder on
    /// another volume it copies hundreds of MB, and the menu, meeting detection
    /// and Stop would wait for it.
    ///
    /// The move runs to its end also for a job removed meanwhile: that is where
    /// the removal wants the recording.
    private func storeRecording(ctx: JobContext, outputDir: URL) async throws {
        let recordingsDir = outputDir.appendingPathComponent("recordings")
        let (staging, move) = (stagingDir, moveRecordingFile)
        jobsMovingTheirRecording.insert(ctx.jobID)
        let (relocated, moved) = await Task.detached(priority: .userInitiated) {
            Self.persistAudioToOutput(ctx: ctx, outputDir: recordingsDir, stagingDir: staging, move: move)
        }.value
        jobsMovingTheirRecording.remove(ctx.jobID)
        // Before the job can be found gone: a later move then picks up the rest.
        let isLeft = noteWhatIsLeftInStaging(of: ctx, destination: recordingsDir)
        try ensureStillQueued(ctx.jobID)
        // Recorded before the job's next transition, so the snapshot that
        // transition writes already names the new locations. That ordering is
        // the whole fix: a quit during the protocol call must leave a snapshot
        // the restore can still find the audio by.
        recordRelocatedAudio(jobID: ctx.jobID, relocated)
        registerRelocatedAudio(jobID: ctx.jobID, moved: moved, root: outputDir)
        if isLeft {
            addWarning(id: ctx.jobID, Self.recordingNotMovedWarning)
        } else {
            // A run repeated after a quit may carry it from the run before.
            removeWarning(id: ctx.jobID, Self.recordingNotMovedWarning)
        }
    }

    /// Stage 3: keep the 16 kHz audio for a new diarization, moved instead of
    /// copied to avoid double I/O, and off the main actor like the recording.
    ///
    /// Replacing, because a job run a second time keeps its stem and the first
    /// run's copies are already there; a plain move fails on them. Only when
    /// this run has a copy, so a missing one never costs the old.
    private func storeNamingAudio(ctx: JobContext, isDualSource: Bool, workDir: URL, outputDir: URL) async throws {
        let recordingsDir = outputDir.appendingPathComponent("recordings")
        let move = moveRecordingFile
        var tracks = [("mix_16k.wav", "_16k.wav")]
        if isDualSource { tracks += [("app_16k.wav", "_app_16k.wav"), ("mic_16k.wav", "_mic_16k.wav")] }
        let files = tracks.map { name, suffix in (source: workDir.appendingPathComponent(name), suffix: suffix) }
        let failures = await Task.detached(priority: .userInitiated) {
            files.compactMap { file -> (suffix: String, error: any Error)? in
                guard FileManager.default.fileExists(atPath: file.source.path) else { return nil }
                do {
                    try move(file.source, recordingsDir.appendingPathComponent("\(ctx.slug)\(file.suffix)"))
                    return nil
                } catch {
                    return (file.suffix, error)
                }
            }
        }.value
        guard isStillQueued(ctx.jobID) else {
            // The removal could not see files that were still on their way.
            naming.removeNamingData(jobID: ctx.jobID, slug: ctx.slug, in: [outputDir])
            throw CancellationError()
        }
        for (suffix, error) in failures {
            noteNamingFileNotStored(suffix, error: error, ctx: ctx)
        }
    }

    /// Hand the recording of a job that left the list (cancelled, dismissed,
    /// or finished and cleaned up) to the output folder, and nothing else
    /// of it: no transcript, sidecars, protocol or naming data.
    ///
    /// The recording is the user's data, not something derived from it. Left
    /// in the staging folder it would sit where nobody looks, hundreds of MB of
    /// private audio per job, with nothing that ever cleans it up: the ledger
    /// marks it processed. The same ownership rule as a finished job
    /// (`AudioPersistencePolicy`), so a file the user picked for import is
    /// never touched, and a recording stage 3 already moved stays where it is.
    ///
    /// Left alone while another job of this queue points at the same files,
    /// a failed one included: a failed job keeps its recording for Retry, and
    /// a recovered orphan or a re-import can share the staged file. Left alone
    /// too while a run claimed elsewhere still reads them: a queue replaced
    /// while it worked has the job, and this one does not know its state. The
    /// claim of this queue's own run does not count, because that run is being
    /// stopped by the removal.
    ///
    /// Left to stage 3 while that is moving the same files for the job, so
    /// no file is copied twice at the same time.
    ///
    /// Nothing happens for a recording that has already moved, so the cleanup
    /// of a finished job usually finds nothing to do. When stage 3 could not
    /// move it, this is the second attempt.
    ///
    /// Best effort. The ledger does not wait for it: `removeJob` marks the
    /// recording processed straight away, because orphan recovery does not
    /// merely offer an unmarked recording, it enqueues and processes it, and a
    /// cancelled meeting must not come back as a transcript and protocol. A
    /// move that fails or is cut short by a quit leaves the recording in
    /// staging, marked, never deleted and never processed again, for
    /// `moveRecordingsLeftInStaging` to move later; a half copy never takes a
    /// recording's name (`moveIntoPlace`).
    ///
    /// Off the main actor, because Cancel is a click: with the output folder
    /// on another volume the move is a copy of hundreds of MB. The task holds
    /// the queue, and with it the output folder's security scope, until the
    /// move is done.
    func relocateRecordingOfRemovedJob(_ job: PipelineJob) {
        guard let outputDir else { return }
        let destination = outputDir.appendingPathComponent("recordings")
        let (staging, move) = (stagingDir, moveRecordingFile)
        guard !Self.leftInStaging(job.audioPaths, stagingDir: staging, destination: destination).isEmpty else { return }
        let claimedElsewhere = pipelineRuns[job.id] == nil && inFlightRuns.isInFlight(job)
        guard !claimedElsewhere,
              !otherJobHoldsAudio(of: job, in: \.audioPaths, holderCounts: { _ in true }) else { return }
        // Not for a recording somebody else still has: whoever that is lists it
        // on leaving. Before the move, stage 3's included, so a quit during it
        // or a failure leaves a recording the next launch still finds.
        let ctx = Self.makeContext(for: job)
        noteWhatIsLeftInStaging(of: ctx, destination: destination)
        guard !jobsMovingTheirRecording.contains(job.id) else { return }
        let output = stagingLeftovers.output(ofStem: ctx.slug)
        let claim = inFlightRuns.beginMoving(job.audioPaths)
        lastRecordingRelocation = Task { [self] in
            // With the folder away it stays on the list for the chosen one:
            // creating the folder anew would hide the recording under its drive.
            guard await outputFolderIsThere() else {
                inFlightRuns.endMoving(claim)
                return
            }
            let moved = await Task.detached(priority: .utility) {
                Self.persistAudioToOutput(ctx: ctx, outputDir: destination, stagingDir: staging, move: move).moved
            }.value
            inFlightRuns.endMoving(claim)
            if let output { recordingRetention?.registry.registerMovedLate(moved, root: outputDir, output: output, at: Date()) }
            if noteWhatIsLeftInStaging(of: ctx, destination: destination) {
                logger.warning("[\(ctx.shortID, privacy: .public)] removed_recording_left_in_staging")
            }
        }
    }

    /// Move `source` to `destination` so that `destination` only ever names a
    /// complete file. On one volume a move is a rename, which is atomic. Across
    /// volumes it is a copy, so the copy is built under a hidden `.partial`
    /// name no reader takes for a recording, renamed into place once it is
    /// complete, and only then is the source removed: a copy that fails leaves
    /// the source untouched and nothing in the destination folder, and one cut
    /// short by a quit leaves at worst a hidden `.partial`, which the next
    /// attempt replaces. `asIfAcrossVolumes` takes the copy path regardless, for tests.
    nonisolated static func moveIntoPlace(_ source: URL, to destination: URL, asIfAcrossVolumes: Bool = false) throws {
        let fm = FileManager.default
        let crossing = asIfAcrossVolumes || !onSameVolume(source, destination.deletingLastPathComponent())
        guard crossing else {
            if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
            try fm.moveItem(at: source, to: destination)
            return
        }
        let partial = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).partial")
        try? fm.removeItem(at: partial)
        do {
            try fm.copyItem(at: source, to: partial)
        } catch {
            try? fm.removeItem(at: partial)
            throw error
        }
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: partial, to: destination)
        try fm.removeItem(at: source)
    }

    nonisolated private static func onSameVolume(_ lhs: URL, _ rhs: URL) -> Bool {
        let key = URLResourceKey.volumeIdentifierKey
        guard let left = try? lhs.resourceValues(forKeys: [key]).volumeIdentifier,
              let right = try? rhs.resourceValues(forKeys: [key]).volumeIdentifier
        else { return false }
        return left.isEqual(right)
    }

    /// Hand the app's own staging recordings over to the protocol output
    /// directory, per `AudioPersistencePolicy`. Nil `mixPath` (paired imports
    /// without a `_mix.wav` source) → mix slot is skipped, no persistent mix is
    /// written. `outputDir` here is `<root>/recordings`, reachable because the
    /// queue holds the security scope on the root.
    ///
    /// `moved` lists the destinations this run moved this job's audio to, and
    /// the recording sidecar that moved with the mix; the retention registry
    /// records exactly these. Imports, files already in the output folder and
    /// failed moves are never in it.
    ///
    /// Internal (not private) because `PipelineQueue+StagingLeftovers.swift` calls it.
    nonisolated static func persistAudioToOutput(
        ctx: JobContext, outputDir: URL, stagingDir: URL, move: MoveRecordingFile,
    ) -> (paths: RelocatedAudioPaths, moved: [URL]) {
        let (mixPath, appPath, micPath) = (ctx.mixPath, ctx.appPath, ctx.micPath)
        // Each move below renames-in-place — if two of the three URLs point at
        // the same file, the first move destroys the source for the next one.
        // Loud failure in dev/CI > silent data destruction.
        if let mixStd = mixPath?.standardizedFileURL {
            precondition(
                appPath.map { mixStd != $0.standardizedFileURL } ?? true,
                "persistAudioToOutput: mixPath aliases appPath — would destroy source",
            )
            precondition(
                micPath.map { mixStd != $0.standardizedFileURL } ?? true,
                "persistAudioToOutput: mixPath aliases micPath — would destroy source",
            )
        }

        let fm = FileManager.default
        try? fm.createDirectory(at: outputDir, withIntermediateDirectories: true)

        var moved: [URL] = []
        // Reuse the job's single basename so the audio copies match the
        // transcript/protocol stems exactly (same meeting-start stamp + shortID).
        func persist(_ src: URL?, _ suffix: String) -> URL? {
            guard let src else { return nil }
            let name = "\(ctx.slug)\(suffix)"
            let dst = outputDir.appendingPathComponent(name)
            switch AudioPersistencePolicy.action(
                source: src, stagingDir: stagingDir, destinationDir: outputDir,
            ) {
            case .alreadyAtDestination:
                // Moving would just rename in place with a fresh
                // `<today_timestamp>_<title>` prefix, which produces an endless
                // compounding-rename loop on every re-import (orphan recovery
                // re-picks the new name on next launch).
                logger.info("Audio already in output dir, skipping rename: \(src.lastPathComponent, privacy: .private)")
                return src

            case .leaveInPlace:
                logger.info("Imported audio left in place: \(src.lastPathComponent, privacy: .private)")
                return src

            case .move:
                break
            }
            // The policy decides from path shape alone, so a source another run
            // of this job already relocated still reads as `.move`. Falling
            // through would delete that run's destination copy and then fail the
            // move on the missing source, and since staging audio is moved
            // rather than copied, no copy would remain anywhere.
            guard fm.fileExists(atPath: src.path) else {
                logger.info("Audio already relocated, skipping: \(name, privacy: .private)")
                // Not reported as moved: the file there may be one the user or
                // a sync tool put there, and this run cannot show it moved it.
                // The run that did move it recorded it at the time.
                return fm.fileExists(atPath: dst.path) ? dst : src
            }
            do {
                try move(src, dst)
                logger.info("Audio moved: \(name, privacy: .private)")
                // The mix heads the list, though it moves last.
                moved.insert(dst, at: suffix == RecordingFileSuffix.mix ? 0 : moved.count)
                if suffix == RecordingFileSuffix.mix { MicMuteLog.remove(besideMix: src) }
                return dst
            } catch {
                // Error left redacted: a file-move CocoaError embeds the
                // meeting-title-derived filename in its description (the same
                // data the sibling .private annotation hides).
                logger.warning("Failed to move audio \(name, privacy: .private): \(error.localizedDescription)")
                return src
            }
        }

        // The mix goes last, and only once no track of its own is left behind:
        // tracks in staging without their mix look like a recording a crash cut
        // short, and its sidecar follows the mix.
        let (app, mic) = (persist(appPath, RecordingFileSuffix.app), persist(micPath, RecordingFileSuffix.mic))
        let tracksLeft = leftInStaging([appPath, micPath].compactMap(\.self), stagingDir: stagingDir, destination: outputDir)
        let paths = RelocatedAudioPaths(
            mix: tracksLeft.isEmpty ? persist(mixPath, RecordingFileSuffix.mix) : mixPath, app: app, mic: mic,
        )
        // The recording sidecar follows its mix out of staging, so a re-import
        // of the relocated tracks finds it under their stem. Keyed on where the
        // mix is now, not on this run moving it: a run restored after a quit
        // finds the mix already relocated and still takes a sidecar left behind.
        if let mixPath, let relocated = paths.mix, relocated != mixPath,
           let staged = RecordingSidecar.recordingSidecarURL(besideMix: mixPath),
           let sidecar = RecordingSidecar.moveRecordingSidecar(from: staged, toDirectory: outputDir, stem: ctx.slug) {
            moved.append(sidecar)
        }
        return (paths, moved)
    }
}
