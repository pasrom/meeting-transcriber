import Core
import Foundation
import Observation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "RecordingCompaction")

/// Converts the WAV tracks of finished recordings to lossless FLAC in the
/// output folder, after their job is done.
///
/// Its only input is `RecordingRetentionRegistry.entries`: it never picks a
/// recording by listing a folder (the one listing is the sweep of its own
/// leftover partial copies). Two triggers share one path: a job reaching
/// `.done` with `AppSettings.compressKeptRecordings` on marks its entry
/// (`RetainedRecording.awaiting`) and starts a run, and a run at launch picks
/// up every marked entry, so a quit in the middle of an encode only delays
/// that recording. The "Compress Existing Recordings" action is a third
/// trigger on the same `run` (`RecordingCompactionPlan.Request.everyEntry`):
/// every entry still listing a WAV track, with the setting on or off.
///
/// Per track: the file facts and the encode, decode-compare and sync run off
/// the main actor (`RecordingCompactionWorker`); then one main-actor turn with
/// no suspension rechecks the entry, lists the copy's final name in the
/// registry, and only then renames the partial to it; then the folder is
/// synced and the WAV removed, and only after that is the WAV forgotten. So
/// no file under a track name is ever untracked, and the WAV is the last
/// thing to go. After an entry's tracks, its recording sidecar's `files` is
/// rewritten to the names as they are now. The sequence and what each crash
/// point leaves are in `docs/architecture/pipeline.md`.
@Observable
@MainActor
package final class RecordingCompaction {
    /// How old a partial copy must be before the sweep removes it. A run in
    /// progress names its own, so this only bounds leftovers of a run that
    /// was cut off, whatever the setting says now.
    static let partialMaxAge: TimeInterval = 24 * 3600

    @ObservationIgnored let registry: RecordingRetentionRegistry

    /// What the launch probe found; the runs do nothing but the sweep until
    /// it says `available`.
    package var codecStatus: KeptRecordingCodecStatus = .unknown

    /// True while a run is going.
    package private(set) var isRunning = false
    /// The log line of the last run that looked at entries.
    package private(set) var lastRunSummary: String?
    /// How far the run going on is, in tracks; nil before its selection and
    /// between runs.
    package private(set) var progress: RecordingCompactionProgress?
    /// What the last run the user asked for did, for Settings; nil while one
    /// is going and before the first.
    package private(set) var lastRequestedRun: RecordingCompactionSummary?

    package private(set) var requestedRun: RequestedRun = .idle

    /// Paths of the entry being worked on, its copies' names and its partial
    /// copies, standardized. Composed into retention's held paths, so a pass
    /// during the run keeps the entry whole, and kept out of the sweep.
    package internal(set) var inWorkPaths: Set<String> = []

    /// Paths held by the unfinished jobs of the queue currently in use, set
    /// by the controller, as for `RecordingRetention.heldPaths`.
    @ObservationIgnored package var heldPaths: () -> Set<String> = { [] }

    /// Whether an output folder only stands in for the chosen one, as for
    /// `RecordingRetention.isStandIn`. The run the user asks for skips it.
    @ObservationIgnored package var isStandIn: (URL) -> Bool = { _ in false }

    // Not private where `RecordingCompaction+MixDrop.swift` and
    // `RecordingCompaction+Track.swift` read them.
    @ObservationIgnored private let isEnabled: () -> Bool
    @ObservationIgnored private let dropsMix: () -> Bool
    @ObservationIgnored let retentionSettings: () -> RecordingRetentionSettings
    @ObservationIgnored let now: () -> Date
    @ObservationIgnored let worker: RecordingCompactionWorker
    @ObservationIgnored let rename: (URL, URL) throws -> Void
    @ObservationIgnored let removeMix: (URL) throws -> Void
    @ObservationIgnored let proofFolder: URL
    @ObservationIgnored private let report: (RecordingCompactionSummary) -> Void

    @ObservationIgnored private var running: Task<Void, Never>?
    /// The pass going on inside `running`, its own task so a cancel stops it
    /// and not the loop: a request that joins after the cancel still runs.
    @ObservationIgnored private var pass: Task<Void, Never>?
    /// Every request waits here, the first one too, so a cancel before its
    /// pass starts finds it: one item per output folder, with its newest
    /// context and the requests still to run, `RecordingCompactionPlan.joined`.
    /// A job can save outside the queue's folder, and the next one asks for
    /// that again. The loop takes the next pass out in the same turn it sets
    /// `currentPass` and `pass`.
    @ObservationIgnored private var pending: [(context: Context, requests: [RecordingCompactionPlan.Request])] = [] {
        didSet { refreshRequestedRun() }
    }

    @ObservationIgnored private var cancelRequested = false
    /// The requests of the pass going on, empty between passes.
    @ObservationIgnored private var currentPass: [RecordingCompactionPlan.Request] = [] {
        didSet { refreshRequestedRun() }
    }

    /// The output folder of the run going on, nil between runs. A run keeps
    /// the folder it was started with when the queue moves to another one.
    @ObservationIgnored private var runRoot: URL?
    /// The request of the part going on, for `isCancelled` and `pairResolves`.
    @ObservationIgnored private var activeRequest: RecordingCompactionPlan.Request = .awaiting(.flac)

    /// The private folder a mix proof writes its rebuild into, cleared of
    /// old leftovers at the start of every run (`runOnce`): in the temporary
    /// folder (the container's, in the App Store build), never in the output
    /// folder.
    nonisolated static let defaultProofFolder = FileManager.default.temporaryDirectory
        .appendingPathComponent("MeetingTranscriber-MixProof", isDirectory: true)

    /// `isEnabled` is the FLAC setting and `dropsMix` the "Keep combined
    /// recording" setting switched off, both read live; `retentionSettings`
    /// the settings retention acts on, so an entry about to be deleted is not
    /// worked on first. `rename` and `removeMix` run on the main actor in the
    /// commit turns and are injectable so a test can read the registry at
    /// that moment. `report` defaults to one public info line per run.
    package init(
        registry: RecordingRetentionRegistry,
        isEnabled: @escaping () -> Bool,
        dropsMix: @escaping () -> Bool = { false },
        retentionSettings: @escaping () -> RecordingRetentionSettings,
        now: @escaping () -> Date = Date.init,
        worker: RecordingCompactionWorker = RecordingCompactionWorker(),
        rename: @escaping (URL, URL) throws -> Void = RecordingCompaction.renameExclusive,
        removeMix: @escaping (URL) throws -> Void = RecordingFileDeleter.unlinkFile,
        proofFolder: URL = RecordingCompaction.defaultProofFolder,
        report: @escaping (RecordingCompactionSummary) -> Void = { logger.info("\($0.logLine, privacy: .public)") },
    ) {
        self.registry = registry
        self.isEnabled = isEnabled
        self.dropsMix = dropsMix
        self.retentionSettings = retentionSettings
        self.now = now
        self.worker = worker
        self.rename = rename
        self.removeMix = removeMix
        self.proofFolder = proofFolder
        self.report = report
    }

    /// Whether a run should do `kind` now: FLAC while its setting is on and
    /// the probe found it, the mix drop while "Keep combined recording" is off.
    func wants(_ kind: CompactionKind) -> Bool {
        switch kind {
        case .flac: isEnabled() && codecStatus == .available
        case .mixDrop: dropsMix()
        }
    }

    /// Whether a run should do `request` now: an automatic one while its
    /// kind is wanted, the user's run whenever the probe found FLAC, with the
    /// FLAC setting on or off.
    private func allows(_ request: RecordingCompactionPlan.Request) -> Bool {
        switch request {
        case let .awaiting(kind): wants(kind)
        case .everyEntry: codecStatus == .available
        }
    }

    /// How many recordings under `root` the explicit run would work on, for
    /// Settings, with the run's selection rules. By name only: no file of a
    /// recording is looked at on the main actor (the caller may resolve the
    /// output folder's bookmark, as General already does to show it); what the
    /// files say (gone, evicted) is the run's to find and count.
    package func compressibleCount(under root: URL) -> Int {
        RecordingCompactionPlan.select(registry.entries, request: .everyEntry, in: .init(
            outputRoot: root, now: now(), retention: retentionSettings(),
            environment: .byName(excludedPaths: heldPaths().union(inWorkPaths)),
        )).compressibleCount
    }

    /// Record that the run the user asked for could not start, for Settings.
    package func recordRequestedRunNotStarted(_ reason: RecordingCompactionSummary.NotRun) {
        lastRequestedRun = RecordingCompactionSummary(explicit: true, notRun: reason)
    }

    /// Whether a run is expected to remove the WAV of a track `entry` lists
    /// beside its FLAC, so the storage limit counts the pair once
    /// (`RecordingRetention.pairResolves`): the entry in work, or one still
    /// marked as owed FLAC while the setting is on and the probe has not
    /// ruled FLAC out (the rule `markFinished` marks by, so the launch pass,
    /// which runs before the probe answers, counts a pair a quit left once),
    /// under the folder of the run going on or `idleRoot`, the folder the
    /// next run would be given.
    ///
    /// Known limit: a marked entry a run passes over (due under the age rule,
    /// held by a job that ended in an error), and a session whose probe never
    /// answers, still count the pair once while that lasts. So does a marked
    /// pair whose unlink failed, or met after the setting was switched off
    /// and on, or after a run returned early because its scope did not open:
    /// it waits for the next job to finish or the next launch, the only
    /// automatic events that start a run, or for the user's run.
    package func pairResolves(_ entry: RetainedRecording, idleRoot: URL?) -> Bool {
        // The FLAC part's entry only: the mix part resolves no pair.
        if activeRequest.kind == .flac, RecordingRetentionPolicy.isInUse(entry, excludedPaths: inWorkPaths) { return true }
        guard flacWillTake(entry) else { return false }
        let key = RecordingRetentionPolicy.pathKey(entry.root)
        return [runRoot, idleRoot].contains { $0.map(RecordingRetentionPolicy.pathKey) == key }
    }

    /// Whether a FLAC part will take `entry`: it is marked for FLAC, the
    /// setting is on and the probe has not ruled FLAC out. Lenient before the
    /// probe answers, so a pass then treats a pair a quit left as resolving.
    func flacWillTake(_ entry: RetainedRecording) -> Bool {
        entry.awaiting.contains(.flac) && isEnabled() && codecStatus.unavailableReason == nil
    }

    /// Mark the entry of a job that just reached `.done` under `root`, the
    /// output folder its queue writes to, as owed each kind of work its
    /// setting asks for now. Returns whether a run should start now: not for
    /// a job with no entry there (an import). FLAC is marked even while the
    /// probe has not answered, so a launch run converts it once it has; not
    /// once the probe found no FLAC, since nothing would ever clear that
    /// mark. The mix drop is marked for every recording while the option is
    /// off; the run keeps the mix of one it cannot prove and clears the mark.
    @discardableResult
    func markFinished(jobID: UUID, root: URL) -> Bool {
        var asked: [CompactionKind] = []
        if dropsMix() { asked.append(.mixDrop) }
        if isEnabled(), codecStatus.unavailableReason == nil { asked.append(.flac) }
        guard !asked.isEmpty else { return false }
        let marked = asked.filter { registry.markAwaiting($0, jobID: jobID, root: root) }
        guard !marked.isEmpty else {
            // Relocated under an output folder the setting has moved away
            // from since: no run here can reach it, so it stays as it is.
            if registry.entries.contains(where: { $0.jobID == jobID }) {
                logger.info("[\(PipelineJob.shortID(for: jobID), privacy: .public)] compaction_not_marked reason=other_output_folder")
            }
            return false
        }
        return marked.contains(where: wants)
    }

    /// Stop the run in progress after the step it is in, and drop a queued
    /// one. A copy not yet committed is removed; the entry stays marked.
    func cancel() {
        pending = []
        stopPass()
    }

    /// Stop only the run the user asked for: the pass going on when it is
    /// that one, keeping what automatic requests owe, or, while it waits
    /// behind an automatic pass, its place in the queue, leaving that pass
    /// alone. What it leaves unconverted stays WAV.
    package func cancelRequestedRun() {
        let waiting = pending.contains { $0.requests.contains(where: \.isExplicit) }
        // A repeat queued behind a running one goes with it.
        if waiting {
            pending = pending.map { ($0.context, $0.requests.filter { !$0.isExplicit }) }.filter { !$0.requests.isEmpty }
        }
        if currentPass.contains(where: \.isExplicit) {
            stopPass()
        } else if waiting {
            // Never started, so no pass writes its summary.
            lastRequestedRun = RecordingCompactionSummary(explicit: true, cancelled: true)
        }
    }

    private func stopPass() {
        guard let pass else { return }
        cancelRequested = true
        pass.cancel()
    }

    /// Written only when it changes: an equal write still redraws Settings.
    /// Waiting only behind a pass that is going: a request the loop has not
    /// taken yet, with no pass going, is as good as running.
    private func refreshRequestedRun() {
        let now: RequestedRun = if currentPass.contains(where: \.isExplicit) {
            .running
        } else if pending.contains(where: { $0.requests.contains(where: \.isExplicit) }) {
            currentPass.isEmpty ? .running : .waiting
        } else {
            .idle
        }
        if now != requestedRun { requestedRun = now }
    }

    /// Run once, or join the run in progress and make sure another follows
    /// it with the newest context for this output folder and what these requests
    /// add. Returns once the work asked for is done.
    package func run(_ context: Context, requests: [RecordingCompactionPlan.Request] = RecordingCompactionPlan.automaticRequests) async {
        // The newest context, and every kind either caller asked for: a join
        // never drops work another caller queued.
        let root = RecordingRetentionPolicy.pathKey(context.outputRoot)
        if let index = pending.firstIndex(where: { RecordingRetentionPolicy.pathKey($0.context.outputRoot) == root }) {
            pending[index] = (context, RecordingCompactionPlan.joined(pending[index].requests, requests))
        } else if !requests.isEmpty {
            pending.append((context, RecordingCompactionPlan.joined([], requests)))
        }
        if let running {
            await running.value
            return
        }
        let task = Task(priority: .utility) { [self] in
            while let queued = pending.first {
                // One turn, current before it leaves `pending` (`requestedRun`
                // never reads idle in between): a cancel from here finds it.
                var rest = queued.requests
                let next = RecordingCompactionPlan.nextPass(from: &rest)
                currentPass = next
                pending.replaceSubrange(0 ..< 1, with: rest.isEmpty ? [] : [(queued.context, rest)])
                let once = Task(priority: .utility) { [self] in await runOnce(queued.context, requests: next) }
                pass = once
                await once.value
                pass = nil
                currentPass = []
                // A cancel ends its own pass; what was queued after it runs.
                cancelRequested = false
            }
            running = nil
            isRunning = false
        }
        running = task
        isRunning = true
        await task.value
    }

    /// A cancel, or the setting of the work in progress switched off while
    /// the run is going: the run stops after the step it is in, and what it
    /// has not done stays marked. The run the user asked for ignores the
    /// FLAC setting.
    var isCancelled: Bool {
        cancelRequested || Task.isCancelled || !allows(activeRequest)
    }

    func inUse(_ context: Context) -> Set<String> {
        context.excludedPaths().union(heldPaths())
    }

    private func runOnce(_ context: Context, requests: [RecordingCompactionPlan.Request]) async {
        let explicit = requests.contains(where: \.isExplicit)
        runRoot = context.outputRoot
        var summary = RecordingCompactionSummary(explicit: explicit)
        if explicit { lastRequestedRun = nil }
        defer {
            runRoot = nil
            progress = nil
            if explicit {
                // Only a cancel that stopped something: one pressed after the
                // last track leaves nothing unconverted.
                if summary.skippedTracks[.cancelled] != nil { summary.cancelled = true }
                lastRequestedRun = summary
            }
        }
        // Only the user's run: it takes recordings from any time, while an
        // automatic one takes those marked under the user's own setting.
        guard !explicit || !isStandIn(context.outputRoot) else {
            summary.notRun = .outputFolderAway
            logger.info("Compaction run skipped: the chosen output folder cannot be used right now")
            return
        }
        // One scope for the whole run, on the object the caller resolved: a
        // queue rebuild can release the queue's own while the run is going.
        if let scopeRoot = context.scopeRoot {
            // Returning here skips the sweep and the proof folder's clear
            // too; the next run that opens its scope does both.
            guard context.securityScope.start(scopeRoot) else {
                summary.notRun = .outputFolderNotOpened
                logger.warning("Compaction run skipped: the output folder's access could not be opened")
                return
            }
        }
        defer { context.scopeRoot.map(context.securityScope.stop) }

        let recordings = context.outputRoot.appendingPathComponent("recordings", isDirectory: true)
        // Whatever the setting says: a cut-off run's partial is a full-size
        // copy of private audio.
        summary.sweptPartials = await worker.sweep(
            recordings, olderThan: now().addingTimeInterval(-Self.partialMaxAge), keeping: inWorkPaths,
        )
        if summary.sweptPartials > 0 {
            logger.info("Compaction removed \(summary.sweptPartials, privacy: .public) leftover partial copies")
        }
        // So is a mix proof's rebuild that a quit cut off.
        await worker.clearProofFolder(proofFolder, now: now())

        let allowed = requests.filter(allows)
        guard !allowed.isEmpty, !cancelRequested, !Task.isCancelled else {
            summary.notRun = RecordingCompactionSummary.NotRun(codecStatus)
            summary.cancelled = summary.notRun == nil && (cancelRequested || Task.isCancelled)
            return
        }
        let owed = allowed.filter { hasWork(for: $0) }
        guard !owed.isEmpty else { return }
        defer {
            lastRunSummary = summary.logLine
            report(summary)
        }
        guard registry.persist() else {
            summary.registryNotSaved = true
            logger.warning("Compaction run skipped: the registry could not be saved")
            return
        }
        for request in owed {
            guard !cancelRequested, !Task.isCancelled else { break }
            await runPart(request, in: recordings, context: context, summary: &summary)
        }
    }

    /// One kind of work over the entries `request` takes.
    private func runPart(
        _ request: RecordingCompactionPlan.Request, in recordings: URL, context: Context,
        summary: inout RecordingCompactionSummary,
    ) async {
        activeRequest = request
        guard !isCancelled else { return }
        let selection = RecordingCompactionPlan.select(registry.entries, request: request, in: .init(
            outputRoot: context.outputRoot, now: now(), retention: retentionSettings(),
            environment: .live(excludedPaths: inUse(context), scopedRoot: context.scopeRoot),
        ))
        switch request.kind {
        case .flac:
            summary.skippedEntries = selection.skipped
            summary.outsideFolder = selection.outsideFolder

        case .mixDrop:
            summary.mixSkippedEntries = selection.skipped
        }
        // For Settings, which shows the user's run only.
        if request.isExplicit {
            progress = RecordingCompactionProgress(total: selection.candidates.reduce(0) { $0 + $1.tracks.count })
        }
        for candidate in selection.candidates {
            guard !isCancelled else {
                if request.kind == .flac { summary.cancelled = cancelRequested || Task.isCancelled }
                break
            }
            switch request.kind {
            case .flac:
                summary.entries += 1
                await compact(candidate, kind: .flac, in: recordings, context: context, summary: &summary)

            case .mixDrop:
                summary.mixEntries += 1
                await dropMix(candidate, in: recordings, context: context, summary: &summary)
            }
        }
    }

    // MARK: - One entry

    private func compact(
        _ candidate: RecordingCompactionPlan.Candidate,
        kind: CompactionKind,
        in recordings: URL,
        context: Context,
        summary: inout RecordingCompactionSummary,
    ) async {
        let jobID = candidate.jobID
        inWorkPaths = []
        defer { inWorkPaths = [] }
        // Set when something that may work next time stopped a track; the
        // mark stays then.
        var retry = false
        var namesChanged = false // this run changed what the entry lists
        let marked = registry.entry(of: jobID, under: candidate.root)?.awaiting.contains(kind) == true
        var markedHere = false // by the user's run, for a quit after the last unlink
        var attempted: Set<String> = []
        // The tracks are read from the registry before each one, not taken
        // from the selection: an AI-title rename during the run moves them,
        // and the entry follows the move.
        while let wav = nextTrack(of: jobID, under: candidate.root, scopeRoot: context.scopeRoot, skipping: attempted) {
            guard !isCancelled else {
                retry = true
                summary.cancelled = cancelRequested || Task.isCancelled
                break
            }
            attempted.insert(RecordingRetentionPolicy.pathKey(wav))
            guard let track = Track(wav, of: jobID) else { progress?.advance(); continue }
            inWorkPaths.formUnion([track.flac, track.partial].map(RecordingRetentionPolicy.pathKey))
            // Saved before a WAV can go, so an entry a quit leaves with no WAV
            // and the old names is still selected and its sidecar repaired.
            if !marked, !markedHere { markedHere = registry.markAwaiting(kind, jobID: jobID, root: candidate.root) }
            let outcome = await compactTrack(track, in: recordings, context: context)
            progress?.advance()
            switch outcome {
            case let .compressed(saved):
                summary.compressed += 1
                summary.bytesSaved += saved
                namesChanged = true

            case let .resumed(saved):
                summary.resumed += 1
                summary.bytesSaved += saved
                namesChanged = true

            case .forgotten:
                summary.forgotten += 1
                namesChanged = true

            case .nothing:
                break

            case let .skipped(reason):
                summary.skippedTracks[reason, default: 0] += 1
                // A recheck that failed because the entry gave the WAV up (a
                // rename, followed by the loop above, or a newer recording
                // on the path) leaves nothing to come back for.
                let givenUp = reason == .recheckFailed && registry.entry(listing: wav, for: jobID) == nil
                if !reason.isPermanent, !givenUp { retry = true }
            }
        }
        // An output folder that went away (an unplugged drive) makes every
        // track read as gone; that is no reason to give up on the recording.
        // Nor is a `recordings` folder that is not there or cannot be listed:
        // a volume detached from a custom mount point leaves that point as
        // an empty folder, so the root looks present (measured). The
        // condition retention uses before it takes files for gone.
        let finished = !retry && mayClearMark(root: candidate.root, recordings: recordings)
        // When a name changed (also before a cancel), or a marked entry
        // finished (a crash before the rewrite left its mark, and old names);
        // an untouched sidecar, perhaps not downloaded, is not read here.
        let needsRewrite = namesChanged || finished && (marked || markedHere)
        let rewrote = needsRewrite ? rewriteSidecar(jobID: jobID, root: candidate.root) : true
        // A failed rewrite keeps the mark, which brings the entry back for it.
        // The mark the user's run set goes too while the entry still lists a
        // WAV track (a cancel, a track left for a reason that may pass): the
        // next press takes it by that WAV, and no automatic run picks it up.
        if rewrote, finished || markedHere && listsWAVTrack(jobID: jobID, under: candidate.root),
           registry.clearAwaiting(kind, jobID: jobID, root: candidate.root), marked {
            summary.marksCleared += 1
        }
    }

    /// Whether an entry's mark may go after its work stopped for no reason
    /// that may change: not after a cancel, and not while its output folder
    /// is gone or its `recordings` folder cannot be listed, which make every
    /// file read as gone.
    func mayClearMark(root: URL, recordings: URL) -> Bool {
        !isCancelled && FileManager.default.fileExists(atPath: root.path)
            && FileManager.default.isReadableFile(atPath: recordings.path)
    }

    /// The first WAV track the entry lists now, directly in its root's
    /// `recordings` folder, that this run has not tried yet. The entry's
    /// paths join the in-work set as they are read, so retention holds what
    /// a rename moved too.
    private func nextTrack(of jobID: UUID, under root: URL, scopeRoot: URL?, skipping attempted: Set<String>) -> URL? {
        guard let entry = registry.entry(of: jobID, under: root) else { return nil }
        inWorkPaths.formUnion(entry.paths.map(RecordingRetentionPolicy.pathKey))
        let environment = RecordingRetentionPolicy.Environment.live(excludedPaths: [], scopedRoot: scopeRoot)
        return entry.paths.first { path in
            RecordingCompactionPlan.isWAVTrack(path)
                && !attempted.contains(RecordingRetentionPolicy.pathKey(path))
                && RecordingRetentionPolicy.isInRecordingsFolder(path, of: root, in: environment)
        }
    }
}
