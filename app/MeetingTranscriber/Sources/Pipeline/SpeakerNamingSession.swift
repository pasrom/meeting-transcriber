import Core
import Foundation
import os.log
import ProtocolGen
import SpeechProcessing

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "SpeakerNamingSession")

/// Owns the speaker-naming half of the pipeline: the (possibly late) naming
/// dialog, its persisted sidecars + recognition forensics, and the late
/// re-diarization / re-apply paths. `PipelineQueue` holds this strongly as
/// `let naming` and sets `naming.delegate = self` post-init, so SwiftUI
/// observation follows through the stored property into this nested
/// `@Observable` (the queue exposes thin forwarders for the direct-dict reads
/// at `PipelineController` / `AppState+RPC`).
@MainActor
@Observable
final class SpeakerNamingSession {
    typealias SpeakerNamingData = PipelineQueue.SpeakerNamingData
    typealias SpeakerNamingResult = PipelineQueue.SpeakerNamingResult

    /// The queue. Weak *at rest* so the queue can own the session strongly with
    /// no retain cycle; a nil delegate makes the synchronous callbacks no-ops.
    ///
    /// Long-running async flows (`reapplySpeakerNames`, `lateDiarization`,
    /// `generateProtocolForExistingJob`) capture this strongly ONCE at flow
    /// start and use the local reference throughout. The strong local keeps the
    /// queue alive for the flow's duration, exactly like the pre-extraction
    /// `self` capture on the queue's own Tasks did, so an in-flight confirm or
    /// re-run survives a `PipelineController.rebuild()` queue swap instead of
    /// dying half-way (transcript rewritten and sidecar deleted, but the
    /// protocol and `.done` never landing, so the new queue re-processes the
    /// job from auto-names and drops the user's corrections). The strong local
    /// also keeps this weak var resolving for any helper that still reads it
    /// mid-flow. Flows that start with an already-nil delegate no-op harmlessly.
    weak var delegate: (any SpeakerNamingSessionDelegate)?

    /// Disk persistence for speaker-naming sidecars (keyed by per-job slug).
    private let namingStore: SpeakerNamingStore
    let speakerMatcherFactory: () -> SpeakerMatcher
    let diarizationFactory: (() -> any DiarizationProvider)?
    /// Optional mode-overriding factory used by `lateDiarization` when the user
    /// picks a different mode in the re-run UI. `nil` = mode override not
    /// supported; `lateDiarization` falls back to `diarizationFactory()`.
    let diarizationFactoryWithMode: ((DiarizerMode) -> any DiarizationProvider)?
    let protocolGeneratorFactory: (() -> (any ProtocolGenerating)?)?
    let outputDir: URL?
    /// nil disables JSONL logging. AppState injects a real instance for
    /// production; tests leave it nil unless they explicitly assert on the log.
    let recognitionStatsLog: RecognitionStatsLog?

    /// RAM cache of naming data, rebuilt from disk on `loadSnapshot()` (via
    /// `restore`). Exposed via a queue forwarder for UI/RPC.
    var speakerNamingDataByJob: [UUID: SpeakerNamingData] = [:]

    /// Handler for speaker naming. When set, called instead of the default
    /// continuation-based popup. Used by tests to auto-complete without UI.
    var speakerNamingHandler: ((SpeakerNamingData) async -> SpeakerNamingResult)?

    /// Per-job snapshot of the auto-name suggestions shown in the dialog, kept
    /// until the user confirms/skips so `recordRecognition` can write the JSONL
    /// row. Cleared on completion. Not persisted across launches — if the user
    /// confirms in a fresh session, the recognition log row will have nil/empty
    /// `autoName` (acceptable; user data is the real signal).
    private var stashedSuggestedAtDialog: [UUID: [String: String]] = [:]
    /// The late-naming tasks still running per job (re-run, confirm, protocol
    /// for accepted auto-names), so cancelling a job can stop its own work.
    /// They run outside the queue's processing task, which is why the queue's
    /// cancel cannot reach them. Keyed per task as well, because one job can
    /// hold two at once: a re-run hands its result to the naming handler,
    /// whose answer starts the next task before the re-run's has returned.
    /// Internal (not private) because the helpers that fill and cancel it live
    /// in SpeakerNamingSession+Late.swift.
    @ObservationIgnored var lateWork: [UUID: [UUID: Task<Void, Never>]] = [:]
    /// Why a job's last re-run came back with nothing, for the dialog it
    /// reopens: the re-run answers after the dialog closed, so the refusal
    /// cannot travel back as the answer's return value. Cleared by the next
    /// answer the session takes for the job, and with its naming data.
    var lateRerunFailures: [UUID: SpeakerNamingRefusal] = [:]
    /// What a program outside the app suggests, see `SpeakerNameSuggestions`.
    var nameSuggestions: [UUID: SpeakerNameSuggestions] = [:]
    /// See the queue's `onSpeakerNamesNeeded` and `onSpeakerNamesSettled`.
    @ObservationIgnored var onNamesNeeded: ((UUID) -> Void)?
    @ObservationIgnored var onNamesSettled: ((UUID) -> Void)?
    private var stashedTopCandidates: [UUID: [String: [TopCandidate]]] = [:]

    init(
        namingStore: SpeakerNamingStore,
        speakerMatcherFactory: @escaping () -> SpeakerMatcher,
        diarizationFactory: (() -> any DiarizationProvider)? = nil,
        diarizationFactoryWithMode: ((DiarizerMode) -> any DiarizationProvider)? = nil,
        protocolGeneratorFactory: (() -> (any ProtocolGenerating)?)? = nil,
        outputDir: URL? = nil,
        recognitionStatsLog: RecognitionStatsLog? = nil,
    ) {
        self.namingStore = namingStore
        self.speakerMatcherFactory = speakerMatcherFactory
        self.diarizationFactory = diarizationFactory
        self.diarizationFactoryWithMode = diarizationFactoryWithMode
        self.protocolGeneratorFactory = protocolGeneratorFactory
        self.outputDir = outputDir
        self.recognitionStatsLog = recognitionStatsLog
    }

    // MARK: - Completion

    /// Called by the UI (or the test handler, via the queue forwarder) when the
    /// user confirms, skips, or re-runs speaker naming. Always handles "late"
    /// completion — the pipeline never blocks on naming.
    /// `source` has no default on purpose: the queue's forwarders default it
    /// for the UI, but a new path into the session must state where the
    /// decision came from. An unattributed row would be indistinguishable from
    /// one written before the field existed, which is exactly the ambiguity
    /// this field was added to remove.
    ///
    /// Only a job awaiting naming takes an answer. Confirm, re-run and skip all
    /// move the job out of `.speakerNamingPending` before they return, so a second
    /// answer for the same job (a double click, Re-run then Confirm, a handler
    /// answering after the dialog did) finds it elsewhere and is dropped,
    /// instead of starting a second late flow that races the first. Without a
    /// delegate there is no state to ask, and the session still drops its own
    /// data for the job.
    ///
    /// Returns why an answer was not taken, nil when it was, so the dialog can
    /// say so and stay usable rather than wait for a flow that never started.
    @discardableResult
    func completeSpeakerNaming(
        jobID: UUID, result: SpeakerNamingResult, source: RecognitionSource,
    ) -> SpeakerNamingRefusal? {
        guard let data = speakerNamingDataByJob[jobID] else { return .notAwaitingNaming }
        let job = delegate?.job(withID: jobID)
        if delegate != nil, job?.state != .speakerNamingPending {
            // A job the queue dropped without the session hearing of it leaves
            // nothing to resolve; its in-memory naming goes, its files are not
            // this path's to find.
            if job == nil { forgetNamingData(jobID: jobID) }
            return .notAwaitingNaming
        }
        let slug = job?.namingSlug
        lateRerunFailures.removeValue(forKey: jobID)

        switch result {
        case let .confirmed(userMapping):
            recordRecognition(
                jobID: jobID, title: data.meetingTitle,
                userMapping: userMapping, fallback: data.mapping,
                source: source,
            )
            // Transition out of .speakerNamingPending synchronously so the UI's
            // close-when-empty check sees the change immediately. This synchronous
            // pending → generatingProtocol hop is the RPC idempotency contract; a
            // duplicate confirm is rejected before it can double-record. The
            // transcript rewrite + protocol generation happen async below.
            delegate?.updateJobState(id: jobID, to: .generatingProtocol)
            startLateWork(jobID: jobID) { await self.reapplySpeakerNames(jobID: jobID, mapping: userMapping) }

        case let .leavingOut(answer):
            if let refusal = confirm(answer, jobID: jobID, data: data) { return refusal }

        case let .rerun(speakers):
            return startRerun(jobID: jobID, speakers: speakers, mode: nil)

        case let .rerunWithMode(mode, speakers):
            return startRerun(jobID: jobID, speakers: speakers, mode: mode)

        case .skipped:
            recordRecognition(
                jobID: jobID, title: data.meetingTitle,
                userMapping: nil, fallback: data.mapping,
                source: source,
            )
            acceptAutoNames(jobID: jobID, slug: slug)
        }
        endSuggestions(jobID: jobID)
        return nil
    }

    /// Skipped or stale-cleanup path: the user accepted (implicitly or by
    /// timeout) the auto-names. Drops the naming data and transitions to .done.
    /// If a protocol generator is configured AND the job has a transcript,
    /// fires off protocol generation in the background; the job transitions
    /// through .generatingProtocol → .done as that completes, and its sidecar
    /// files go once the saved job has that state and the names.
    private func acceptAutoNames(jobID: UUID, slug: String?) {
        // Probe the factory's actual output, not just its existence — the
        // closure is wired even when None is chosen as the provider, but then
        // returns nil. Without this, the Task path below fizzles silently
        // (generateProtocol guards on factory()) and the job sits in
        // .speakerNamingPending forever.
        let canGenerateProtocol = (protocolGeneratorFactory?() != nil)
            && delegate?.job(withID: jobID)?.transcriptPath != nil

        let speakerNames = speakerNamingDataByJob[jobID].map { Array($0.mapping.values) } ?? []

        // `canGenerateProtocol == true` implies the delegate was alive above
        // (it resolved the job's transcriptPath); binding it here lets the Task
        // closure hold the queue strongly from spawn (see `delegate`).
        if canGenerateProtocol, let delegate {
            forgetNamingData(jobID: jobID)
            // Out of `.speakerNamingPending` now, like a confirm, not on the
            // late task's first turn: until then the job counted as awaiting
            // naming with its naming data already gone, and the dialog would
            // offer it again instead of moving on.
            if delegate.job(withID: jobID)?.state == .speakerNamingPending {
                delegate.updateJobState(id: jobID, to: .generatingProtocol)
            }
            startLateWork(jobID: jobID) {
                // A launch that finds the job still awaiting names but its
                // sidecar gone finishes it without a protocol.
                await delegate.saveNotesSpeakerNames(id: jobID, speakerNames)
                guard delegate.isStillQueued(jobID) else { return }
                self.removeNamingData(jobID: jobID, slug: slug)
                await self.generateProtocolForExistingJob(jobID: jobID, delegate: delegate, speakerNames: speakerNames)
            }
        } else {
            removeNamingData(jobID: jobID, slug: slug)
            if delegate?.job(withID: jobID)?.state == .speakerNamingPending {
                delegate?.finishWithAcceptedAutoNames(jobID: jobID)
            }
        }
    }

    // MARK: - Resolve auto-names + park for the dialog

    /// Match a diarization result against the speaker DB, persist naming data +
    /// recognition forensics, and return the auto-name mapping to apply to the
    /// transcript. Parks the job for the (possibly late) naming dialog by
    /// stashing `SpeakerNamingData`; the dialog is driven later by
    /// `completeSpeakerNaming`, so this stage never blocks the pipeline. A job
    /// that opts out via `autoSkipNaming` (headless blocking-transcribe)
    /// finishes on the auto-names without a dialog.
    func resolveSpeakerNames(
        diarization: DiarizationResult,
        job: (jobID: UUID, title: String, slug: String, participants: [String]),
        diarizeProcess: any DiarizationProvider,
        isDualSource: Bool, outputDir: URL,
    ) -> [String: String] {
        let (jobID, title, slug, participants) = job
        // No embeddings → no matching or dialog; keep the diarizer's own names.
        // A job cancelled while it was diarized gets no naming data, sidecar or
        // stashed forensics: this is where the run's naming writes start.
        guard let embeddings = diarization.embeddings, delegate?.isStillQueued(jobID) ?? true else {
            return diarization.autoNames
        }

        let matcher = speakerMatcherFactory()
        let verbose = matcher.matchVerbose(embeddings: embeddings)
        let matches = SpeakerMatcher.includingSpeakersWithoutEmbedding(verbose, in: diarization)
        let matched = matches.mapValues(\.assignedName)
        var autoNames = matched
        // Only for the voices that were compared: a logged speaker without
        // candidates had no voice, one with an empty list met an empty DB.
        let topCandidates = verbose.mapValues(\.topCandidates)

        // Pre-match participants to remaining speakers.
        if !participants.isEmpty {
            autoNames = SpeakerMatcher.preMatchParticipants(
                matches: matches,
                speakingTimes: diarization.speakingTimes,
                participants: participants,
            )
        }

        let suggestedAtDialog = autoNames
        let autoMatched = matched.count { $0.key != $0.value }
        logger.info("[recognition] \(matched.count) speakers, \(autoMatched) auto, \(matched.count - autoMatched) unknown")

        // Stash recognition forensics so the late-confirm path can write the
        // JSONL row when the user actually confirms (possibly later, via the
        // re-openable dialog). The headless row below reads them too.
        stashForensics(jobID: jobID, suggested: suggestedAtDialog, topCandidates: topCandidates)

        if delegate?.job(withID: jobID)?.autoSkipNaming == true {
            // Headless blocking-transcribe: accept the auto-assigned names
            // (exactly like a `.skipped` dialog result) so the job finishes on
            // its own. No naming data, kept or written: nobody will resolve it,
            // parking would wedge the job until the stale cleanup (never with
            // "Forever", `AppSettings.staleNamingTimeout`), and a file on disk
            // makes a quit during the protocol call re-run the whole job
            // (`ProtocolResumePolicy`). The mode is for stage timings.
            delegate?.setNamingMetadata(jobID: jobID, slug: slug, usedDiarizerMode: diarizeProcess.mode, wroteSidecarsIn: nil)
            // Log it as a resolution like every other path, tagged `.headless`:
            // the names still land in the transcript, so leaving no row would
            // hide an auto-accept nobody reviewed.
            recordRecognition(
                jobID: jobID, title: title,
                userMapping: nil, fallback: autoNames,
                source: .headless,
            )
            return autoNames
        }

        // Use persisted 16kHz path (survives workDir cleanup).
        let recordings = outputDir.appendingPathComponent("recordings")
        let persistedAudioPath = recordings.appendingPathComponent("\(slug)_16k.wav")
        let micDelay = delegate?.job(withID: jobID)?.micDelay
        let namingData = SpeakerNamingData(
            jobID: jobID,
            meetingTitle: title,
            mapping: autoNames,
            speakingTimes: diarization.speakingTimes,
            embeddings: embeddings,
            audioPath: persistedAudioPath,
            segments: diarization.segments.map { seg in
                SpeakerNamingData.Segment(start: seg.start, end: seg.end, speaker: seg.speaker)
            },
            participants: participants,
            isDualSource: isDualSource,
            tracks: isDualSource ? .persisted(inRecordings: recordings, slug: slug, micDelay: micDelay) : nil,
        )

        // Slug + mode early. The data goes to disk with the transcript's
        // segments, once those are labeled (`storeNamingData`).
        delegate?.setNamingMetadata(jobID: jobID, slug: slug, usedDiarizerMode: diarizeProcess.mode, wroteSidecarsIn: nil)

        // Production/interactive: stash the naming data so the queue parks the
        // job at `.speakerNamingPending` and pops the (re-openable) dialog. The
        // pipeline continues with the auto-names; the dialog confirms later via
        // `completeSpeakerNaming` without blocking.
        speakerNamingDataByJob[jobID] = namingData
        return autoNames
    }

    // MARK: - Persistence

    /// Store the naming data `resolveSpeakerNames` put together, in one write
    /// with what the transcript is rendered from (`segments`, nil when it could
    /// not be labeled). A voice can be left out only of a transcript whose
    /// segments are on disk: a restart finishes the answer from them.
    func storeNamingData(
        jobID: UUID, slug: String,
        // swiftlint:disable:next discouraged_optional_collection
        segments: [TimestampedSegment]?, in outputDir: URL,
    ) {
        guard var data = speakerNamingDataByJob[jobID] else { return }
        data.transcript = segments.map { .init(segments: $0) }
        guard saveNamingData(data, slug: slug, in: outputDir) else { return }
        speakerNamingDataByJob[jobID] = data
        delegate?.setNamingMetadata(jobID: jobID, slug: nil, usedDiarizerMode: nil, wroteSidecarsIn: outputDir)
    }

    /// The run went on in another folder after its naming data was saved: the
    /// data follows, because the audio it names is written there. The copy in
    /// the folder that is away stays on the job's list for the cleanup.
    func moveNamingData(jobID: UUID, slug: String, to outputDir: URL) {
        guard let data = speakerNamingDataByJob[jobID] else { return }
        let moved = data.withAudio(inRecordings: outputDir.appendingPathComponent("recordings"))
        speakerNamingDataByJob[jobID] = moved
        // A failure puts a warning on the job. The old copy still fits the
        // transcript, and `restore` finds its audio in the new folder.
        if !saveNamingData(moved, slug: slug, in: outputDir) { speakerNamingDataByJob[jobID]?.transcript = nil }
    }

    /// Persist naming data, surfacing a per-job warning on failure (the store
    /// stays I/O-only; the session owns the job-state side effect). A silent
    /// failure would mean late-confirm won't work after a restart, so make it
    /// visible: log + warning on the job.
    ///
    /// The folder is passed, never implied: the late paths write beside the
    /// audio the payload describes, while a job running here now writes under
    /// this session's.
    ///
    /// Returns whether the write landed, because only a folder that actually
    /// received the payload may be recorded on the job. Recording one that did
    /// not is what made the recorded order unable to answer "which of these
    /// files is newest".
    ///
    /// A failed save also removes what an earlier run stored, in every folder
    /// the job recorded. By then the transcript carries this run's labels, and
    /// the earlier naming data, restored at the next launch, would put names on
    /// the wrong lines. Without any that launch finishes the job as it is. An
    /// app that dies between the transcript and this save needs no such care:
    /// the job is still `.diarizing` in the snapshot and runs again in full.
    ///
    /// Nothing is written for a job that is gone: a sidecar for it would be an
    /// orphan nothing ever cleans up.
    @discardableResult
    func saveNamingData(_ data: SpeakerNamingData, slug: String, in outputDir: URL) -> Bool {
        // Without a delegate nobody is left to say the job is gone.
        guard delegate?.isStillQueued(data.jobID) ?? true else { return false }
        do {
            try SpeakerNamingStore(outputDir: outputDir).save(data, slug: slug)
            return true
        } catch {
            // Error left redacted: the write target is `<title-slug>_naming.json`,
            // so a file-write error description would leak the meeting title.
            logger.error("Failed to save naming data: \(error.localizedDescription)")
            delegate?.addWarning(id: data.jobID, "Late re-confirm unavailable — naming data could not be persisted")
            for store in stores(in: (delegate?.job(withID: data.jobID)?.sidecarOutputDirs ?? []) + [outputDir]) {
                store.deleteNamingJSON(slug: slug)
            }
            return false
        }
    }

    /// Remove all naming-related data for a job: RAM caches, disk JSON, and
    /// sidecar files. Also clears the recognition-stats stash dicts so they
    /// don't leak across rerun / stale-cleanup paths.
    /// `outputDirs` overrides where the sidecars are looked for. Left nil, the
    /// folders are taken from the job; the session's own store is the fallback
    /// when that yields nothing, which happens for a job that recorded no
    /// folder, for a job the delegate no longer tracks, and when the delegate
    /// is gone.
    ///
    /// Following the job rather than the session matters because the two can
    /// disagree: a job's sidecars sit under the folder that was current when
    /// they were written, this store writes to the folder that is current now.
    /// Reaching that state takes a restart, not just a new folder: while a job
    /// is parked for naming it is not terminal, so it blocks the queue rebuild
    /// and the session keeps the old folder. Change the folder, quit, and the
    /// next launch restores that job against the new one.
    ///
    /// The cost is not mainly leftover files. For the confirm and auto-accept
    /// paths the job goes `.done`, and the reaper 60 seconds later removes it
    /// through `removeJob`, which passes the job's folder: those leaked a
    /// delay, not the files. `cancelJob` has no reaper and did leak them for
    /// good, reachable through a late re-diarization, which puts an
    /// already-named job back into `.diarizing` where Cancel is offered.
    ///
    /// The lasting damage is a wrong resume verdict: a `_naming.json` left in
    /// the old folder makes `ProtocolResumePolicy` read the job as still
    /// needing a full run, so after a quit mid-protocol the job starts over
    /// and parks in the dialog again. The confirmed transcript file is not
    /// deleted, it is stranded under the old folder while the job points at a
    /// fresh one, and the confirmed names are already in the speaker
    /// database, so the returning dialog comes pre-filled. What is lost is the
    /// run, not the file.
    ///
    /// In the sandboxed build the old folder carries no security scope, so the
    /// deletion there fails and is logged once per sidecar; that is no worse
    /// than deleting in a folder that holds nothing, only louder.
    ///
    /// The parameter stays for the one caller that cannot use the job: the
    /// snapshot restore's discard path has already taken the jobs out of the
    /// list, so the delegate cannot find them.
    ///
    /// Several folders, because a job can have written sidecars under more than
    /// one: the naming data goes down when it is saved and the audio tracks only
    /// in stage 3, with an output-folder change possible in between. Cleaning up
    /// only the latest would strand the rest for good, so every recorded folder
    /// is visited; one that holds nothing costs a no-op.
    ///
    /// An empty list and a list left out come to the same thing: the session's
    /// own store. They can, because that store is always built on the folder
    /// the queue writes to, so the only way to reach it with an empty list is a
    /// queue with no output folder, whose store is a no-op anyway.
    func removeNamingData(jobID: UUID, slug: String?, in outputDirs: [URL] = []) {
        forgetNamingData(jobID: jobID)
        let resolved = outputDirs.isEmpty
            ? (delegate?.job(withID: jobID)?.sidecarOutputDirs ?? [])
            : outputDirs
        for store in stores(in: resolved) {
            store.deleteNamingJSON(slug: slug)
            store.cleanupSidecarFiles(slug: slug)
        }
    }

    /// The in-memory half of `removeNamingData`: the naming data and the
    /// recognition stashes, no files.
    func forgetNamingData(jobID: UUID) {
        speakerNamingDataByJob.removeValue(forKey: jobID)
        lateRerunFailures.removeValue(forKey: jobID)
        endSuggestions(jobID: jobID)
        stashedSuggestedAtDialog.removeValue(forKey: jobID)
        stashedTopCandidates.removeValue(forKey: jobID)
    }

    /// Removes only the transcript-bearing segment sidecar. The queue uses this
    /// when the user opts out of permanent raw transcript output; audio remains
    /// governed by the normal recording-retention policy.
    func removeTranscriptSegments(slug: String?) throws {
        try namingStore.deleteTranscriptSegments(slug: slug)
    }

    /// Stores for each of `outputDirs`, or this session's own when the list is
    /// empty.
    private func stores(in outputDirs: [URL]) -> [SpeakerNamingStore] {
        outputDirs.isEmpty ? [namingStore] : outputDirs.map { SpeakerNamingStore(outputDir: $0) }
    }

    /// The folder a job's sidecars are in: the newest folder the job recorded,
    /// else this session's own.
    ///
    /// The newest folder the job recorded that holds any of `suffixes`, or nil
    /// when none does.
    ///
    /// Probed rather than assumed, because a recorded folder is not proof that
    /// the file is there: the newest can be one the user has since removed, and
    /// stage 3 persists the mix, the two tracks and the segments as four
    /// independent best-effort moves, so one folder can hold some of them and
    /// another the rest.
    ///
    /// Each caller asks for what it reads, for the same reason. Nil rather than
    /// a folder known to lack the file, so the caller reports "not found"
    /// instead of failing later against a path it was handed.
    func sidecarDir(of job: PipelineJob, slug: String, holdingAnyOf suffixes: [String]) -> URL? {
        let root = job.sidecarDirs(orCurrent: outputDir).reversed().first { folder in
            let store = SpeakerNamingStore(outputDir: folder)
            return suffixes.contains { store.hasSidecar(slug: slug, suffix: $0) }
        }
        return root.map { $0.appendingPathComponent("recordings") }
    }

    /// Rebuild the RAM naming cache for a restored `.speakerNamingPending` job
    /// from its on-disk sidecar. `.missing` when no candidate folder holds one
    /// (the queue then finishes the job), `.outOfReach` when one of them could
    /// not be asked, so the data may still be there. Called from
    /// `restoreNamingData`.
    ///
    /// `outputDirs` are the folders to try, empty meaning this session's own
    /// store. The freshest readable payload that names this job wins; which
    /// folders are offered is `sidecarDirsNewestFirst`'s decision, and ties fall
    /// back to that order.
    func restore(jobID: UUID, slug: String, in outputDirs: [URL] = []) -> NamingDataRestore {
        // In the order given, which is newest recorded first, and that order is
        // now truthful: a folder is recorded only by a write that landed there.
        // Taking the file's modification time instead was tried and dropped — a
        // backup restore or a sync client can restamp an older copy, and a
        // backward clock correction between two real writes inverts it.
        //
        // Only payloads that name this job. The slug carries the title, the
        // start minute and eight hex digits of the id, so two jobs can agree on
        // it, and a file left by another job would otherwise be restored here.
        var result = NamingDataRestore.missing
        let stores = stores(in: outputDirs)
        for store in stores {
            do {
                guard let data = try store.load(slug: slug), data.jobID == jobID else { continue }
                speakerNamingDataByJob[jobID] = data.withAudio(foundIn: stores.compactMap(\.recordingsDir))
                return .restored
            } catch {
                result = .outOfReach
            }
        }
        return result
    }

    /// Auto-resolve pending naming items older than maxAge. Generates the
    /// protocol with auto-names, transitions them to .done, deletes sidecars.
    /// `pendingJobs` is the queue's already-filtered `.speakerNamingPending` list.
    func cleanupStalePending(pendingJobs: [PipelineJob], maxAge: TimeInterval = StaleNamingTimeout.oneDayInterval) {
        let now = Date()
        for job in pendingJobs where now.timeIntervalSince(job.namingDeadlineStart) > maxAge {
            logger.info("Auto-resolving stale pending naming for \(job.meetingTitle, privacy: .private)")
            // Log it like any other resolution. This used to accept the
            // auto-names with no row at all, which made a job that nobody ever
            // decided indistinguishable from one that was never diarized.
            if let data = speakerNamingDataByJob[job.id] {
                recordRecognition(
                    jobID: job.id, title: data.meetingTitle,
                    userMapping: nil, fallback: data.mapping,
                    source: .stale,
                )
            }
            acceptAutoNames(jobID: job.id, slug: job.namingSlug)
        }
    }

    // MARK: - Recognition forensics

    /// What the dialog suggests, by the labels it shows: a re-run gives the
    /// labels to other voices, so it replaces both.
    func stashForensics(jobID: UUID, suggested: [String: String], topCandidates: [String: [TopCandidate]]) {
        stashedSuggestedAtDialog[jobID] = suggested
        stashedTopCandidates[jobID] = topCandidates
    }

    /// Pull stashed forensics for a job and write the recognition-stats row.
    /// Falls back to the original SpeakerNamingData mapping when the stash is
    /// missing (e.g. the user confirmed in a fresh app session). Logs outcome
    /// counts immediately; the JSONL append runs in a detached Task.
    /// Nothing is written about `leftOut`: a voice that is no part of the
    /// meeting says nothing about how well people are recognised.
    func recordRecognition(
        jobID: UUID, title: String,
        // swiftlint:disable:next discouraged_optional_collection
        userMapping: [String: String]?, fallback: [String: String],
        source: RecognitionSource, leftOut: Set<String> = [],
    ) {
        let events = RecognitionStats.buildEvents(
            suggested: (stashedSuggestedAtDialog[jobID] ?? fallback).filter { !leftOut.contains($0.key) },
            userMapping: userMapping,
            topCandidates: stashedTopCandidates[jobID] ?? [:],
            jobID: jobID, meetingTitle: title, source: source,
        )
        var counts: [RecognitionAction: Int] = [:]
        for e in events {
            counts[e.action, default: 0] += 1
        }
        let parts = RecognitionAction.allCases
            .map { "\($0.rawValue)=\(counts[$0] ?? 0)" }
            .joined(separator: " ")
        logger.info("[recognition] outcome \(parts, privacy: .public)")
        if let recognitionStatsLog {
            Task { await recognitionStatsLog.append(events) }
        }
    }
}
