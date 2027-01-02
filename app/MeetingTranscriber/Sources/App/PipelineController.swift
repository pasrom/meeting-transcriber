import Audio
import Automation
import Core

// swiftlint:disable file_length
import Foundation
import Observation
import os.log
import Pipeline
import ProtocolGen
import SpeechProcessing

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "PipelineController")

// MARK: - PipelineController

/// Owns the post-processing pipeline concern: the `PipelineQueue` instance, its
/// construction from the current settings + active engine, the per-job
/// notification callbacks, and the file-enqueue entry points.
///
/// Extracted from `AppState` as a concern-specific controller (see the AppState
/// god-class split). `AppState` keeps the engine instances + the active-engine
/// switch and supplies the active engine via `activate(engineProvider:)` (called
/// post stored-property init, where the `[weak self]` engine closure is valid) so
/// this controller never holds an `AppState` back-reference. `settings` +
/// `notifier` are shared references injected at construction.
///
/// `@Observable` because `queue` is read by the menu-bar UI + RPC snapshot: when
/// `rebuild()` swaps in a freshly-wired queue, the views observing `queue`
/// through `AppState.pipeline.queue` must re-read. Nested-`@Observable`
/// observation through `let pipeline` + this stored `var queue` is the same
/// pattern the other extracted controllers use.
@Observable
@MainActor
final class PipelineController {
    /// The active pipeline queue. Written by `rebuild()`, and in debug builds
    /// by `installQueueForTesting`.
    private(set) var queue: PipelineQueue

    // Internal, not private: the `+MeetingNotes` extension reads both.
    let settings: AppSettings
    let notifier: any AppNotifying

    /// Decides the folder a new queue writes into, and tells the user when it is
    /// not the one they chose (see `OutputDirectoryResolver`). Built from the
    /// settings and notifier this controller already holds. Not private:
    /// `WatchingController`'s record-only path writes into the same folder
    /// without a queue and goes through this same instance, so an
    /// unavailability episode is reported once, whichever seam meets it first.
    let outputDirectory: OutputDirectoryResolver

    /// Durable finished-job record store, shared across queue rebuilds and read
    /// by `jobStatus(forID:)` for the automation API. Test-injectable.
    let terminalJobStore: TerminalJobStore
    /// Shared across queue rebuilds; see `PipelineController+Retention.swift`.
    let recordingRetention: RecordingRetention
    /// Shared across queue rebuilds, on `recordingRetention`'s registry; see
    /// `PipelineController+Retention.swift`.
    let recordingCompaction: RecordingCompaction
    /// "Export Combined Recording"; here so an export outlives the Settings
    /// window it was started from.
    let combinedRecordingExport: CombinedRecordingExport
    #if !APPSTORE
        /// Starts the user's hooks. One for the app's life, so that what waits
        /// and what failed survives a rebuild of the queue.
        let hooks: HookDispatcher
        /// Finished recordings whose hooks have not all been started; a quit
        /// waits for them.
        let recordingHooks = UnfinishedWork()
        let hookJobListWait: Duration
        /// The Hooks section of Settings. One instance, so that an open question
        /// survives the Settings scene being rebuilt.
        @ObservationIgnored private(set) lazy var hooksSettings = HooksSettingsModel(settings: settings, dispatcher: hooks)
        /// Asks a hook who spoke. For the app's life too; the jobs are those of the
        /// queue there is at the time.
        @ObservationIgnored private(set) lazy var nameQuestions = makeNameQuestions()
    #endif
    /// The launch probe and the run after it (`startRecordingCompaction`),
    /// kept so a caller that needs that run over can wait for it, as the
    /// queue keeps `lastRecordingRelocation`. It opens and closes the output
    /// folder's scope once.
    @ObservationIgnored private(set) var compactionLaunch: Task<Void, Never>?
    /// The "Compress Existing Recordings" rows in Settings → Recordings, on this
    /// compactor. One instance, so the confirmation survives the Settings
    /// scene being rebuilt.
    @ObservationIgnored private(set) lazy var existingRecordingsCompression = CompressExistingRecordingsState(pipeline: self)

    /// Where the queues this controller builds keep their data and how they
    /// reach the output folder, beyond the settings: the logs and snapshot, the
    /// staging folder they may relocate from, how the output folder's security
    /// scope is opened, the recovery of that staging folder a new queue runs,
    /// and how the output folder is resolved. Production uses `.production`,
    /// the app's own data directories; a test passes temp folders so a queue it
    /// builds never reads or writes the installed app's data. Required wherever
    /// it is taken, never defaulted, so leaving it out cannot silently mean the
    /// app's own folders.
    struct QueueEnvironment {
        var logDir: URL
        var stagingDir: URL
        /// Where the automation API's server stores uploads. The queues do not
        /// read it: a job owns an upload by `PipelineJob.uploadID`, not by
        /// location.
        var uploadsDir: URL
        /// The speaker database and the two history logs a queue appends to as
        /// jobs run. Files, not folders; production names the app's own.
        var speakersDB: URL
        var recognitionStatsLog: URL
        var stageTimingLog: URL
        /// The meeting-notes templates folder, where a job's template is read.
        var protocolTemplateStore: ProtocolTemplateStore
        var securityScope: SecurityScopeAccess = .live
        /// Rescues crashed recordings from the staging folder and enqueues
        /// orphans into the queue it is handed; nil skips it.
        var recoverStagedRecordings: (@MainActor (PipelineQueue) -> Void)?

        // A key path is not `Sendable`, which this has to be.
        // swiftlint:disable:next prefer_key_path
        var resolveOutputDir: @MainActor (OutputDirectoryResolver) -> URL = { $0.current }
        /// Finds out at launch whether FLAC can be written here; runs off the
        /// main actor. A test passes a fixed answer.
        var probeKeptRecordingCodec: @Sendable () -> KeptRecordingCodecStatus = { KeptRecordingCodecProbe.run() }
        /// Reads the free space for `RecordingSpaceMonitor`. Here, so that a test
        /// on isolated folders does not judge the disk of its host.
        var readDiskSpace: RecordingSpaceMonitor.Read = { RecordingSpaceMonitor.readDisk($0, outputFolder: $1) }
        /// Mounts the volume of an output folder that is away; blocks, and runs
        /// off the main actor. A test passes one that mounts nothing.
        var mountOutputVolume: @Sendable (Data) -> Void = { AppSettings.mountVolume(ofOutputFolder: $0) }
        /// The file steps of the compactor this controller owns.
        var compactionWorker = RecordingCompactionWorker()
        /// The queue the controller starts with; nil builds a bare one on this
        /// environment's folders. A test passes one wired to mocks, so the
        /// controller never holds a queue the test did not choose.
        var initialQueue: PipelineQueue?
        #if !APPSTORE
            /// How a hook is run; a test passes programs that never start one.
            var runHook = HookDispatcher.runProgram
            /// The same for one that is asked for speaker names.
            var askHook = HookNameQuestions.runProgram
            /// At launch, off the main actor, with the user's temporary folder.
            var removeAbandonedHookFolders: @Sendable (URL) -> Void = HookRunner.removeAbandonedFolders(in:)
            /// Removes what a ready-made hook remembers under an instance that is
            /// no longer used. Off the main actor.
            var removeHookState: @Sendable (UUID) -> Void = { BuiltInHookState.remove($0) }
            /// How long `recording.finished` waits for the job list to reach
            /// the disk. Any healthy write takes milliseconds.
            var hookJobListWait: Duration = .seconds(2)
        #endif
    }

    @ObservationIgnored let queueEnvironment: QueueEnvironment

    /// The speaker database this controller's queues use, for the rest of the
    /// app state that reads or changes it alongside them (the RPC snapshot and
    /// speaker actions), so all of them agree on one file.
    var speakersDB: URL {
        queueEnvironment.speakersDB
    }

    /// How the queues this controller builds open the output folder's scope,
    /// for a retention pass that runs before any of them is built.
    var queueSecurityScope: SecurityScopeAccess {
        queueEnvironment.securityScope
    }

    /// Called with the new queue whenever `rebuild()` replaces it, so a holder
    /// of the old one can follow. The active `WatchLoop` is one: it enqueues
    /// every recording it finishes into the queue it was given, so without
    /// following a folder change its recordings would land in the old folder
    /// through a queue nothing else shows.
    @ObservationIgnored var onQueueReplaced: ((PipelineQueue) -> Void)?

    /// The output-folder bookmark the current queue was built from, so a change
    /// of folder can be noticed without resolving the bookmark again.
    @ObservationIgnored private var queueBuiltFromBookmark: Data?

    /// The queue `rebuild()` last installed, the only one a folder change may
    /// replace: a queue the controller did not build (a test's, with mock
    /// engines and its own logs) is left alone, as `ensureQueue()` leaves it.
    @ObservationIgnored private weak var builtQueue: PipelineQueue?

    /// Whether the staging recovery still has to run in this process. A queue
    /// built by the launch restore comes without it, and a meeting waiting for
    /// names then keeps that queue in place, so the next watch start, import or
    /// manual recording runs the recovery on the queue there is.
    @ObservationIgnored private var stagedRecoveryIsDue = true

    /// Source of the currently-active engine. Set by `activate`; nil before
    /// then, which makes `makeQueue()` return nil and `rebuild()` a no-op. Only
    /// reachable at process teardown, since `rebuild`/`ensureQueue` are driven
    /// by user actions while `AppState` is alive. Captures the owner weakly.
    private var engineProvider: (() -> (any TranscribingEngine)?)?

    init(
        settings: AppSettings,
        notifier: any AppNotifying,
        queueEnvironment: QueueEnvironment,
        terminalJobStore: TerminalJobStore? = nil,
    ) {
        self.settings = settings
        self.notifier = notifier
        self.queueEnvironment = queueEnvironment
        self.combinedRecordingExport = CombinedRecordingExport(securityScope: queueEnvironment.securityScope)
        self.outputDirectory = OutputDirectoryResolver(
            settings: settings, notifier: notifier, mount: queueEnvironment.mountOutputVolume,
        )
        self.terminalJobStore = terminalJobStore
            ?? TerminalJobStore(
                path: queueEnvironment.logDir.appendingPathComponent("terminal_jobs.json"),
            )
        self.queue = queueEnvironment.initialQueue
            ?? PipelineQueue(
                logDir: queueEnvironment.logDir, stagingDir: queueEnvironment.stagingDir,
            )
        recordingRetention = Self.makeRecordingRetention(
            logDir: queueEnvironment.logDir, settings: settings, notifier: notifier,
        )
        recordingCompaction = Self.makeRecordingCompaction(
            retention: recordingRetention, settings: settings, worker: queueEnvironment.compactionWorker,
        )
        #if !APPSTORE
            hookJobListWait = queueEnvironment.hookJobListWait
            hooks = Self.makeHooks(settings: settings, notifier: notifier, environment: queueEnvironment)
            followHookChanges()
        #endif
    }

    /// Wire the active-engine source. Called once from `AppState.init` after its
    /// stored-property init.
    func activate(engineProvider: @escaping () -> (any TranscribingEngine)?) {
        self.engineProvider = engineProvider
        observeOutputFolder()
        startRecordingRetention()
        compactionLaunch = startRecordingCompaction()
        #if !APPSTORE
            let removeAbandonedHookFolders = queueEnvironment.removeAbandonedHookFolders
            Task.detached(priority: .utility) { removeAbandonedHookFolders(FileManager.default.temporaryDirectory) }
        #endif
    }

    // MARK: - Queue lifecycle

    /// Rebuild the queue against the current settings + active engine and
    /// re-install the job-state callbacks. The watch-start path calls this so a
    /// fresh session picks up the latest settings/engine, but it must not swap the
    /// queue while that queue still owns unfinished work. Two hazards:
    ///
    /// 1. An in-flight job (`isProcessing`): the running job's `processTask` holds
    ///    the current queue alive to completion, so a replacement would
    ///    `loadSnapshot()` the same job (reset from `.transcribing`/`.diarizing`/
    ///    `.generatingProtocol` back to `.waiting`) and process it a second time.
    /// 2. A job parked at `.speakerNamingPending`: `isProcessing` is already false
    ///    (`processNext` returned), but the naming session's in-memory data lives
    ///    only on the current queue. A fresh queue restores the parked job from
    ///    the snapshot without that data, orphaning the user's pending naming.
    ///
    /// A third case needs the job states rather than `isProcessing`: a late
    /// confirm or re-run from the naming dialog runs in a task of the naming
    /// session, so the job sits in `.diarizing` or `.generatingProtocol` while
    /// `isProcessing` is false and nothing is parked for naming. A fresh queue
    /// would pick that job up from the snapshot and run it a second time.
    ///
    /// So the queue is replaced only when every job it holds is finished. The
    /// engine, diarization, VAD and speaker range do not wait for that: each job
    /// reads them when its run starts (`JobProcessingSettings`). The output
    /// folder does, see `rebuildIfOutputFolderChanged()`, and the microphone
    /// speaker's name waits for the next rebuild.
    ///
    /// `recoversStagedRecordings: false` skips the staging-folder recovery; the
    /// reason is at its one caller, `rebuildIfOutputFolderChanged()`.
    func rebuild(recoversStagedRecordings: Bool = true) {
        guard canReplaceQueue else {
            logger.info("Skipping queue rebuild: a job is unfinished or awaiting speaker naming")
            if recoversStagedRecordings { recoverStagedRecordingsIfDue() }
            return
        }
        // Adopted from, rather than re-read from the file, whenever the queue
        // being replaced is one this controller built: that is exactly the case
        // where it has already loaded the snapshot and holds the newer state in
        // memory. The first queue is not one of those, so it reads the file,
        // which is how a run interrupted by a crash or a quit comes back.
        //
        // Captured before `makeQueue()`, which calls the owner's engine provider.
        // `PipelineControllerTests.testTheAdoptionSourceIsDecidedBeforeTheEngineProviderRuns`
        // says what reading the identity afterwards would cost.
        let replaced = queueWasBuiltHere ? queue : nil
        guard let built = makeQueue() else { return }
        // Before the restore, which at once announces a job waiting for names and reports one it finishes.
        configureCallbacks(on: built)
        followOutputFolder(with: built)
        if let replaced {
            built.adoptJobs(of: replaced)
            replaced.retire(handingOverTo: built)
        } else {
            built.loadSnapshot()
        }
        if recoversStagedRecordings { recoverStagedRecordings(into: built) }
        built.refreshKnownSpeakerNames()
        queue = built
        // Recorded only after an install, so a queue built for inspection and
        // dropped cannot advance it; see
        // `testAQueueBuiltWithoutBeingInstalledDoesNotDisarmTheFolderChange`.
        queueBuiltFromBookmark = settings.customOutputDirBookmark
        builtQueue = built
        onQueueReplaced?(queue)
        reachOutputFolderIfAway(from: built)
        tidyRecordings()
    }

    /// Rebuild the queue when the output folder has changed since it was built,
    /// as soon as it holds no unfinished work: another one was chosen, or the
    /// chosen one was away then and `found` is where it is now.
    ///
    /// A queue writes into the folder it was built with and holds that folder's
    /// security scope for its lifetime, so without this every import and
    /// recording would keep landing in the old folder while Settings shows the
    /// new one. A job already running finishes where it started; the rebuild
    /// waits for it (`observeOutputFolder` re-checks on every job change).
    /// Compared by bookmark data, not by resolving it: the check runs on every
    /// job change, and a resolution can touch a slow volume.
    func rebuildIfOutputFolderChanged(found: OutputDirectoryResolution? = nil) {
        guard queueWasBuiltHere, canReplaceQueue,
              settings.customOutputDirBookmark != queueBuiltFromBookmark || isElsewhere(found, than: queue.outputDir)
        else { return }
        logger.info("Output folder changed, rebuilding the pipeline queue")
        // Without the staging recovery: unlike a launch or a watch start, a
        // folder change can come mid-recording, and the recovery tells a
        // crashed recording from a live one only by how recently its files were
        // written, so a track that has been silent for half a minute would be
        // re-mixed or deleted underneath its writer. The recovery exists for
        // what an earlier process left behind, and the next watch start runs
        // it again.
        rebuild(recoversStagedRecordings: false)
    }

    /// Re-check `rebuildIfOutputFolderChanged()` whenever the chosen folder
    /// changes, and, while a change is still waiting for the queue to finish,
    /// whenever the queue's jobs or processing flag change.
    /// `withObservationTracking` fires once, so each firing re-arms.
    private func observeOutputFolder() {
        withObservationTracking {
            let pending = settings.customOutputDirBookmark != queueBuiltFromBookmark
            if pending {
                _ = queue.isProcessing
                _ = queue.jobs
            }
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.rebuildIfOutputFolderChanged()
                self?.observeOutputFolder()
            }
        }
    }

    #if DEBUG
        /// Test-only: replace the live queue, for the one case that must do so
        /// while `rebuild()` runs. Construction goes through
        /// `QueueEnvironment.initialQueue`, production through `rebuild()`.
        ///
        /// Debug-only, unlike the repo's other test seams, because it assigns
        /// where `rebuild()` adopts jobs, configures callbacks, updates the
        /// bookmark, runs recovery and announces the replacement. A production
        /// caller would hand the UI a queue the running watch loop does not
        /// use, and the jobs in flight would vanish from view.
        func installQueueForTesting(_ replacement: PipelineQueue) {
            queue = replacement
        }
    #endif

    /// Rebuild only when the queue isn't already wired to an engine. The
    /// manual-recording + file-enqueue paths call this so an already-configured
    /// queue (e.g. one a test injected) isn't replaced.
    func ensureQueue() {
        if queue.engine == nil {
            rebuild()
        } else {
            recoverStagedRecordingsIfDue()
        }
    }

    /// A `PipelineQueue` wired to the active engine, the diarization and
    /// protocol factories and the current settings. Nil when no engine is wired
    /// yet; see `engineProvider`.
    ///
    /// Wiring only; `rebuild` owns the steps that make a queue live.
    ///
    /// Not free of effect even so: a `PipelineQueue` takes the output folder's security scope
    /// in its initialiser and holds it for its lifetime, so a queue built and dropped takes and releases one.
    func makeQueue() -> PipelineQueue? {
        guard let engine = engineProvider?() else { return nil }
        return PipelineQueue(
            engine: engine,
            diarizationFactory: { [self] in makeFluidDiarizer(mode: settings.diarizerMode) },
            diarizationFactoryWithMode: { [self] mode in makeFluidDiarizer(mode: mode) },
            protocolGeneratorFactory: { [self] in makeProtocolGenerator() },
            // Captured by value, for every job this queue will run. A fallback is not reported here:
            // `rebuild()` then tries to reach the folder (`reachOutputFolder`), and replaces this queue if that works.
            outputDir: queueEnvironment.resolveOutputDir(outputDirectory),
            logDir: queueEnvironment.logDir,
            stagingDir: queueEnvironment.stagingDir,
            staleNamingMaxAge: { [settings] in settings.staleNamingMaxAge },
            echoDedupEnabled: { [settings] in settings.echoDedupEnabled },
            echoCancellationEnabled: { [settings] in settings.echoCancellationEnabled },
            autoOpenSpeakerNaming: { [settings] in settings.autoOpenSpeakerNaming },
            includeFullTranscriptInProtocol: settings.includeFullTranscriptInProtocol,
            saveRawTranscriptSeparately: settings.saveRawTranscriptSeparately,
            useAITitleForFilenames: settings.useAITitleForFilenames,
            transcriptOutputOptionsProvider: { [settings] in
                TranscriptOutputOptions(
                    includeFullTranscriptInProtocol: settings.includeFullTranscriptInProtocol,
                    saveRawTranscriptSeparately: settings.saveRawTranscriptSeparately,
                    useAITitleForFilenames: settings.useAITitleForFilenames,
                    addFrontmatterToNotes: settings.addFrontmatterToNotes,
                )
            },
            // The setting as chosen, also when its file is gone: the run then
            // falls back with a warning on the job, where stamping the
            // built-in one here would leave nothing on the job that says so.
            defaultProtocolTemplateProvider: { [settings] in settings.defaultProtocolTemplate },
            protocolTemplateStore: queueEnvironment.protocolTemplateStore,
            speakerMatcherFactory: SpeakerMatcher.factory(dbPath: speakersDB, notifier: notifier),
            processingSettings: { [weak self, settings] in
                JobProcessingSettings(
                    engine: self?.engineProvider?() ?? engine,
                    diarizeEnabled: settings.diarize,
                    speakerRange: settings.speakerRange,
                    vadConfig: settings.vadEnabled ? VADConfig(threshold: settings.vadThreshold) : nil,
                    micLabel: settings.micName,
                )
            },
            recognitionStatsLog: RecognitionStatsLog(path: queueEnvironment.recognitionStatsLog),
            terminologyNormalizer: { [weak settings] in
                settings?.terminologyNormalizerForJob() ?? TerminologyNormalizer()
            },
            stageTimingLog: StageTimingLog(path: queueEnvironment.stageTimingLog),
            notionExportConfigurationProvider: { [settings] in await NotionExportConfiguration.resolve(settings: settings) },
            terminalJobStore: terminalJobStore,
            securityScope: queueEnvironment.securityScope,
            recordingRetention: recordingRetention,
            recordingCompaction: recordingCompaction,
        )
    }

    /// One-stop FluidDiarizer instantiation. Captures the current tuning fields
    /// from settings so both the global-mode factory and the per-job
    /// mode-override factory stay in sync. Tuning only affects `.offline` mode,
    /// but is harmless when passed to the other modes.
    private func makeFluidDiarizer(mode: DiarizerMode) -> FluidDiarizer {
        FluidDiarizer(
            mode: mode,
            tuning: OfflineDiarizerTuning(
                clusterThreshold: settings.clusterThreshold,
                warmStartFa: settings.warmStartFa,
                warmStartFb: settings.warmStartFb,
                minSegmentDurationSeconds: settings.minSegmentDurationSeconds,
                excludeOverlap: settings.excludeOverlap,
            ),
        )
    }

    // `makeProtocolGenerator` + `configureCallbacks` are module-internal (not
    // `private`) to preserve the access level they had on `AppState` before this
    // extraction — they encode real behavior (provider selection, notification
    // routing) that is unit-tested directly, same altitude as the other wiring
    // methods above.
    func makeProtocolGenerator() -> (any ProtocolGenerating)? {
        if settings.isNotesProviderUnavailable { return UnavailableProviderGenerator() }
        let language = settings.protocolLanguage
        switch settings.protocolProvider {
        #if !APPSTORE
            case .claudeCLI:
                let claudeBin = settings.claudeBin
                return StoredKeyProtocolGenerator(key: settings.storedClaudeKey) { key in
                    ClaudeCLIProtocolGenerator(claudeBin: claudeBin, language: language, anthropicAPIKey: key)
                }
        #endif

        case .openAICompatible:
            return makeOpenAIProtocolGenerator(language: language)

        case .none:
            return nil
        }
    }

    func configureCallbacks(on target: PipelineQueue? = nil) {
        let queue = target ?? queue
        #if !APPSTORE
            queue.onTranscriptFinished = { [hooks] in hooks.send(HookPayload($0)) }
            queue.wantsFinishedTranscript = { [hooks] in hooks.hasSubscriber(for: .transcriptFinished) }
            queue.onNotesFinished = { [hooks] in hooks.send(HookPayload($0)) }
            queue.wantsFinishedNotes = { [hooks] in hooks.hasSubscriber(for: .notesFinished) }
            queue.onSpeakerNamesNeeded = { [weak self] in self?.nameQuestions.ask($0) }
            queue.onSpeakerNamesSettled = { [weak self] in self?.nameQuestions.stop($0) }
        #endif
        queue.onNotionExportFinished = { [notifier] in notifier.notifyNotionExport(job: $0, failureReason: $1) }
        queue.onJobStateChange = { [notifier, settings] job, _, newState in
            switch newState {
            case .done:
                let note = PipelineQueue.doneNotification(for: job, announceNotesFailure: settings.notifyOnMeetingNotesFailure)
                notifier.notify(title: note.title, body: note.body)

            case .error:
                if let body = PipelineQueue.failureMessage(for: job) {
                    notifier.notify(title: "Processing Failed", body: body)
                }

            default:
                break
            }
        }
        queue.onSpeakerNamesWaiting = { [notifier] in notifier.notify(title: "Name Speakers", body: PipelineQueue.speakerNamesWaitingMessage($0)) }
        queue.onUnusableVoices = { [notifier] in notifier.notify(title: "Voice not saved", body: PipelineQueue.unusableVoicesMessage($1, in: $0)) }
        configureRecovery(of: queue)
    }

    // MARK: - File enqueue

    /// Filters `urls` to files that currently exist on disk, enqueues them, and
    /// returns the count of files that existed. RPC-friendly entry point.
    ///
    /// NOTE: this is the count of *files that existed*, not jobs created — a
    /// paired `_app` + `_mic` import collapses two files into one job. The
    /// `/action/enqueueFiles` response contract is the file count, so this must
    /// not be derived from `enqueueExistingFilesReturningIDs(_:).count`.
    @discardableResult
    func enqueueExistingFiles(_ urls: [URL]) -> Int {
        let existing = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !existing.isEmpty else { return 0 }
        enqueueFiles(existing)
        return existing.count
    }

    /// Like `enqueueExistingFiles` but returns the created job IDs so an
    /// automation client can poll each job's status. `[]` when no URL exists on
    /// disk. Distinct from the file count above: paired imports yield fewer IDs
    /// than files.
    @discardableResult
    func enqueueExistingFilesReturningIDs(_ urls: [URL], autoSkipNaming: Bool = false) -> [UUID] {
        let existing = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        guard !existing.isEmpty else { return [] }
        return enqueueFiles(existing, autoSkipNaming: autoSkipNaming)
    }

    @discardableResult
    func enqueueFiles(_ urls: [URL], autoSkipNaming: Bool = false) -> [UUID] {
        ensureQueue()

        // Every kept container: a recording the app compressed after its job
        // finished still pairs into one dual-source job.
        let resolution = PairedRecordingResolver.resolve(urls: urls, extensions: RecordingFileSuffix.keptExtensions)
        var ids: [UUID] = []

        for group in resolution.paired {
            let sidecar = RecordingSidecar.readForReimport(
                fromDirectory: group.directory,
                basename: group.stem,
            )
            let title = sidecar?.title ?? group.stem
            let appName = sidecar?.appName ?? "File"
            let micDelay = sidecar?.usableMicDelay(app: group.app, mic: group.mic) ?? 0
            let participants = sidecar?.participants ?? []

            // For paired groups: pass `group.mix` directly (nil when only app+mic
            // were selected — the pipeline mixes app+mic into the workdir cache
            // on the fly, no persistent `_mix.wav` is written to the user's
            // recordings dir).
            let job = PipelineJob(
                meetingTitle: title, appName: appName,
                mixPath: group.mix, appPath: group.app, micPath: group.mic,
                micDelay: micDelay,
                // An older sidecar does not say whether its title was the
                // meeting's own, and a re-import never sends one to the prompt.
                titleOrigin: .placeholder,
                micMuteIntervals: sidecar?.micMuteIntervals(app: group.app, mic: group.mic) ?? [], participants: participants,
                // Record-only fleet flow: a separate host reprocesses recordings
                // captured elsewhere. Anchor the output basename on the sidecar's
                // real meeting-start time, not this reprocessing moment.
                meetingStartTime: sidecar?.startedAt,
                autoSkipNaming: autoSkipNaming,
            )
            ids.append(job.id)
            queue.enqueue(job)
        }

        for url in resolution.singletons {
            ids.append(enqueueSingleFile(url, title: url.deletingPathExtension().lastPathComponent, autoSkipNaming: autoSkipNaming))
        }

        return ids
    }

    /// Enqueue a file the automation API received (`POST /v1/upload`) as one
    /// single-source job with `title`, the upload's original file name, that
    /// owns the file (`uploadID`): the queue deletes it once the job no longer
    /// reads it. The only place a job gets an upload ID. Never paired: a
    /// stored upload is named `<id>.<ext>`, and two uploads are two jobs. Nil, with nothing enqueued, when the queue has no engine or no
    /// output folder, so a job is never created where it cannot run; the
    /// shipped app always has both once the queue is ensured, and the RPC
    /// layer answers 503 and leaves the upload unused.
    func enqueueUpload(_ file: URL, uploadID: String, title: String, autoSkipNaming: Bool) -> UUID? {
        ensureQueue()
        guard queue.engine != nil, queue.outputDir != nil else { return nil }
        return enqueueSingleFile(file, title: title, autoSkipNaming: autoSkipNaming, uploadID: uploadID)
    }

    private func enqueueSingleFile(_ url: URL, title: String, autoSkipNaming: Bool, uploadID: String? = nil) -> UUID {
        let job = PipelineJob(
            meetingTitle: title,
            appName: "File",
            mixPath: url,
            appPath: nil,
            micPath: nil,
            micDelay: 0,
            titleOrigin: .placeholder,
            autoSkipNaming: autoSkipNaming,
            uploadID: uploadID,
        )
        queue.enqueue(job)
        return job.id
    }

    // MARK: - Job status

    /// Current status of a job for the automation API: the live job if it's
    /// still in the queue, otherwise the persisted terminal record once the
    /// queue has reaped it, otherwise nil (unknown ID → the RPC layer 404s).
    func jobStatus(forID id: UUID) -> JobStatusDTO? {
        if let job = queue.jobs.first(where: { $0.id == id }) {
            return JobStatusDTO(job: job)
        }
        return terminalJobStore.lookup(jobID: id)
    }

    /// Finished jobs available for discovery, including queued jobs whose store
    /// records were evicted. Prefer the queue as with the single-job lookup.
    func finishedJobs() -> [JobStatusDTO] {
        let liveJobs = Dictionary(queue.jobs.map { ($0.id.uuidString, $0) }) { first, _ in first }
        let records = terminalJobStore.records
        let storedIDs = Set(records.map(\.jobID))
        let stored = records.compactMap { record -> JobStatusDTO? in
            guard let job = liveJobs[record.jobID] else { return record }
            return job.state.isTerminal ? JobStatusDTO(job: job) : nil
        }
        let finishedInQueue = queue.jobs
            .filter { $0.state.isTerminal && !storedIDs.contains($0.id.uuidString) }
            .map(JobStatusDTO.init(job:))
        // Timestamps are normalized UTC strings with fixed precision. A stable
        // sort keeps undated store records ahead of undated queue-only jobs.
        return (stored + finishedInQueue).sorted { ($0.finishedAt ?? "") > ($1.finishedAt ?? "") }
    }

    // MARK: - Speaker naming (automation API)

    /// Naming data for a job that is *actually* awaiting resolution — both in
    /// `.speakerNamingPending` state and with stashed data. Guarding on the
    /// state (not just the dict) makes confirm/skip idempotent: confirming
    /// transitions the job out of `.speakerNamingPending` synchronously, so a
    /// duplicate call (e.g. an automation retry) is rejected before it can
    /// double-record recognition or spawn a second re-apply.
    private func pendingNamingData(forID id: UUID) -> PipelineQueue.SpeakerNamingData? {
        guard queue.jobs.first(where: { $0.id == id })?.state == .speakerNamingPending else { return nil }
        return queue.speakerNamingDataByJob[id]
    }

    /// The speaker-naming choice awaiting resolution for a job, or nil when the
    /// job has no naming pending (unknown ID → the RPC layer 404s). Excludes
    /// embeddings.
    func namingStatus(forID id: UUID) -> NamingStatusDTO? {
        guard let data = pendingNamingData(forID: id) else { return nil }
        let speakers = data.mapping.keys.sorted().map { label in
            NamingStatusDTO.Speaker(
                label: label,
                suggested: data.mapping[label] ?? label,
                speakingSeconds: data.speakingTimes[label] ?? 0,
            )
        }
        return NamingStatusDTO(
            jobID: id.uuidString, meetingTitle: data.meetingTitle,
            speakers: speakers, participants: data.participants,
        )
    }

    /// Confirm speaker names for a pending job. Returns false when the job has no
    /// naming awaiting resolution (→ the RPC layer 404s); idempotent on retry.
    @discardableResult
    func confirmNaming(jobID: UUID, mapping: [String: String]) -> Bool {
        resolveNaming(jobID: jobID, result: .confirmed(mapping))
    }

    /// Skip speaker naming for a single pending job (accept the auto-names).
    /// Returns false when the job has no naming awaiting resolution.
    @discardableResult
    func skipNaming(jobID: UUID) -> Bool {
        resolveNaming(jobID: jobID, result: .skipped)
    }

    /// Shared guard + dispatch for confirm/skip: act only on a job actually
    /// awaiting naming, returning whether it did (false → 404).
    private func resolveNaming(jobID: UUID, result: PipelineQueue.SpeakerNamingResult) -> Bool {
        // Tagged `.rpc`: nobody was looking at a dialog, so a row from here must
        // not read as a human decision in the recognition log. Whether the job
        // was awaiting naming is the session's answer, so a refused answer can
        // never read as taken.
        queue.completeSpeakerNaming(jobID: jobID, result: result, source: .rpc) == nil
    }

    // MARK: - Blocking transcribe (one-call automation API)

    /// Enqueue a single file with `autoSkipNaming` so it completes headlessly
    /// (the queue accepts the auto-assigned speaker names instead of parking at
    /// `.speakerNamingPending`), then wait until the job reaches a terminal
    /// state. Returns `.noFile` when the path doesn't exist, `.timedOut` with
    /// the in-flight status once `maxWaitSeconds` elapses (the job keeps running
    /// and will still finish on its own), else `.completed` with the terminal
    /// status. A Notion export is not waited for: `export` says if it is pending.
    /// `onEnqueued` gets the job id as soon as the job exists, before the wait.
    func transcribeAndWait(
        path: URL,
        maxWaitSeconds: Double,
        pollInterval: Duration = .milliseconds(200),
        onEnqueued: @MainActor (UUID) -> Void = { _ in },
    ) async -> BlockingTranscribeResult {
        guard let jobID = enqueueExistingFilesReturningIDs([path], autoSkipNaming: true).first
        else { return .noFile }
        onEnqueued(jobID)
        return await waitForTerminal(jobID: jobID, maxWaitSeconds: maxWaitSeconds, pollInterval: pollInterval)
    }

    /// Wait until `jobID` reaches a terminal state or `maxWaitSeconds` elapse:
    /// `.completed` with the terminal status, else `.timedOut` with the
    /// in-flight one (nil when the job cannot be read). The wait of
    /// `transcribeAndWait`, and of `POST /v1/transcribe` with an upload ID,
    /// which enqueues on its own.
    func waitForTerminal(
        jobID: UUID, maxWaitSeconds: Double, pollInterval: Duration = .milliseconds(200),
    ) async -> BlockingTranscribeResult {
        let deadline = ContinuousClock.now.advanced(by: .seconds(maxWaitSeconds))
        while ContinuousClock.now < deadline {
            if let job = queue.jobs.first(where: { $0.id == jobID }) {
                if job.state.isTerminal { return .completed(JobStatusDTO(job: job)) }
            } else if let record = terminalJobStore.lookup(jobID: jobID) {
                return .completed(record) // already reaped from the live queue
            }
            try? await Task.sleep(for: pollInterval)
        }
        // Final read: a job that went terminal in the last sub-interval window (or
        // while enqueuing with maxWaitSeconds==0) is completed, not timed out.
        let final = jobStatus(forID: jobID)
        if let final, final.state.isTerminal { return .completed(final) }
        return .timedOut(final)
    }
}

// Outside the class body, which is at its length limit.
private extension PipelineController {
    /// Whether the queue holds no unfinished work: nothing processing, and
    /// every job done or failed. A job held before its start has nothing on
    /// this queue yet and moves along, and so does one parked for naming whose
    /// naming data is out of reach: the next queue reads the data again. Any
    /// other job parked for naming keeps the queue.
    var canReplaceQueue: Bool {
        !queue.isProcessing
            && queue.jobs.allSatisfy { job in
                job.state.isTerminal || (queue.isHoldingJobs && job.state == .waiting)
                    || queue.namingDataOutOfReach.contains(job.id)
            }
            && queue.canHandOverNotionExports(builtHere: queueWasBuiltHere)
    }

    /// Whether the installed queue is one this controller built, as opposed to
    /// one it was given.
    var queueWasBuiltHere: Bool {
        queue === builtQueue
    }

    func makeOpenAIProtocolGenerator(language: String) -> any ProtocolGenerating {
        guard let endpoint = settings.usedOpenAIEndpoint else { return UnusableEndpointGenerator() }
        let (model, connection) = (settings.openAIModel, settings.activeOpenAIConnectionID)
        let (placement, headerName) = (settings.openAIAPIKeyPlacement, settings.openAIAPIKeyHeaderName)
        let (temperature, topP) = (settings.openAITemperature, settings.openAITopP)
        let isCurrent: @MainActor @Sendable () -> Bool = { [settings] in
            settings.usedOpenAIEndpoint == endpoint && settings.activeOpenAIConnectionID == connection
        }
        return StoredKeyProtocolGenerator(key: settings.storedOpenAIKey, isCurrent: isCurrent) { key in
            OpenAIProtocolGenerator(
                endpoint: endpoint, model: model, language: language,
                apiKey: key, apiKeyPlacement: placement, apiKeyHeaderName: headerName,
                temperature: temperature, topP: topP,
            )
        }
    }

    /// What each newly installed queue catches up on.
    func tidyRecordings() {
        moveRecordingsLeftInStaging()
        Task { [weak self] in await self?.sweepRetainedRecordings() }
    }

    func recoverStagedRecordings(into queue: PipelineQueue) {
        stagedRecoveryIsDue = false
        queueEnvironment.recoverStagedRecordings?(queue)
    }

    /// Must not run while something records, for the reason given in
    /// `rebuildIfOutputFolderChanged()`. Every recording passes a watch start's
    /// `rebuild()` or `ensureQueue()` before it begins, so the first one finds
    /// it due and later calls, an import during a recording say, do not.
    func recoverStagedRecordingsIfDue() {
        guard stagedRecoveryIsDue, queueWasBuiltHere else { return }
        recoverStagedRecordings(into: queue)
    }
}
