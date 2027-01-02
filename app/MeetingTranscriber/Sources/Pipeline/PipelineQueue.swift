import Audio
import AudioTapLib
import Core

// swiftlint:disable file_length
import Foundation
import os.log
import ProtocolGen
import SpeechProcessing

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "PipelineQueue")

/// Output policy captured when a job enters the queue. Capturing it per job
/// means a Settings change applies to the next recording without changing the
/// privacy semantics of a recording that is already being processed.
package struct TranscriptOutputOptions {
    let includeFullTranscriptInProtocol: Bool
    let saveRawTranscriptSeparately: Bool
    let useAITitleForFilenames: Bool
    let addFrontmatterToNotes: Bool

    package init(
        includeFullTranscriptInProtocol: Bool, saveRawTranscriptSeparately: Bool, useAITitleForFilenames: Bool,
        addFrontmatterToNotes: Bool = false,
    ) {
        self.includeFullTranscriptInProtocol = includeFullTranscriptInProtocol
        self.saveRawTranscriptSeparately = saveRawTranscriptSeparately
        self.useAITitleForFilenames = useAITitleForFilenames
        self.addFrontmatterToNotes = addFrontmatterToNotes
    }
}

/// Raw diarization output for one run of the diarize loop. `combined` is the
/// result fed into speaker naming (the prefixed dual-track merge, the app-only
/// or mic-only single-track fallback, or the single-source result); `app`/`mic`
/// are retained for the dual-track assignment step. Internal top-level (not `PipelineQueue`-nested)
/// because it crosses the queue ↔ `SpeakerNamingSession` boundary in both
/// directions via `SpeakerNamingSessionDelegate`.
struct DiarizationRun {
    let app: DiarizationResult?
    let mic: DiarizationResult?
    let combined: DiarizationResult?
}

/// A transcript with speakers: its text, and the segments it was made from,
/// each still with the label it was given.
struct LabeledTranscript {
    let segments: [TimestampedSegment]
    let text: String

    init(segments: [TimestampedSegment], note: String?, micMuted: [MicMuteInterval]) {
        self.segments = segments
        text = DiarizationProcess.mergeConsecutiveSpeakers(segments).transcriptText(note: note, micMuted: micMuted)
    }
}

@MainActor
@Observable
// swiftlint:disable:next attributes type_body_length
package class PipelineQueue {
    /// Internal setter (not `private(set)`) because the stage and recovery
    /// extension methods in sibling files (PipelineQueue+Stages.swift,
    /// PipelineQueue+Recovery.swift) mutate jobs across the file boundary:
    /// in-place field updates, snapshot restore (whole-array assign), and
    /// recovery appends.
    package internal(set) var jobs: [PipelineJob] = []
    @ObservationIgnored private var menuTrackingDepth = 0
    @ObservationIgnored private var expiredCompletedJobIDs: Set<UUID> = []
    @ObservationIgnored private var completedJobRemovalTokens: [UUID: UUID] = [:]
    /// Fires for every finished export, first attempt or retry, with the short
    /// failure cause or nil on success.
    @ObservationIgnored package var onNotionExportFinished: ((PipelineJob, String?) -> Void)?
    /// Fires once for a job that became done with notes its run saved, never
    /// for notes that failed, were found already there, or exist only in
    /// Notion. Returns whether somebody was told where the files are and may
    /// still open them; the Markdown then stays, also with "Skip local
    /// markdown" on. Must return at once: the transition waits for it.
    @ObservationIgnored package var onNotesFinished: ((FinishedNotes) -> Bool)?
    /// Asked before a report is put together: false when nobody would take it.
    @ObservationIgnored package var wantsFinishedNotes: () -> Bool = { true }
    /// Fires once for a job that became done with a transcript of its own whose
    /// names are settled, before `onNotesFinished`. Returns whether somebody was
    /// told where the file is; it then keeps its name. Must return at once.
    @ObservationIgnored package var onTranscriptFinished: ((FinishedTranscript) -> Bool)?
    /// As `wantsFinishedNotes`.
    @ObservationIgnored package var wantsFinishedTranscript: () -> Bool = { true }
    /// Jobs whose current run has settled the text, see `noteSettledTranscript`.
    @ObservationIgnored var settledTranscripts: [UUID: SettledTranscript] = [:]
    /// Reads a transcript for `readSettledTranscript`. Injectable so a test can
    /// have one that does not answer.
    @ObservationIgnored var readSettledFile = PipelineQueue.liveReadSettledFile
    /// How long a job waits for that. Not measured: time for a disk to start.
    @ObservationIgnored var settledFileReadLimit: Duration = .seconds(10)
    /// Jobs whose current run has its notes on disk, see `noteSavedNotes`, with
    /// the place a copy of them may be made from.
    @ObservationIgnored var savedNotes: [UUID: SavedNotes] = [:]
    /// By job and path, see `noteKnownFile`.
    @ObservationIgnored var knownFiles: [UUID: [String: URL]] = [:]
    /// What the saved jobs this version cannot read name, taken over with the
    /// saved list. They are in no list here, but their recordings are theirs.
    @ObservationIgnored var filesOfUnreadableJobs: [URL] = []
    /// The saved list could not be opened or is no list, so nobody knows which
    /// recordings its jobs still need. For as long as the app runs.
    @ObservationIgnored package internal(set) var savedJobsAreUnknown = false
    @ObservationIgnored var pendingNotionExports: [UUID: PendingNotionExport] = [:]
    @ObservationIgnored var notionExportTasks: [UUID: NotionExportRun] = [:]
    /// Where the snapshot file lives. Not private: `loadSnapshot` in
    /// PipelineQueue+Recovery.swift and `PipelineController` read it too.
    package let logDir: URL

    /// File-backed skip list of already-processed recordings, consulted by
    /// `recoverOrphanedRecordings` so completed jobs aren't re-queued as
    /// orphans on the next launch.
    package let processedLedger: ProcessedRecordingsLedger

    /// Append-only JSONL log of job state transitions (`pipeline_log.jsonl`).
    /// Self-ensures its own dir, so it doesn't share the queue's cached
    /// `logDirCreated` flag.
    let eventLog: PipelineEventLog

    /// Jobs the restore found interrupted mid-protocol, and what to do with
    /// them, derived from the snapshot state before it was reset to `.waiting`.
    ///
    /// Deliberately not persisted: the snapshot state IS the durable marking,
    /// and a quit before the resume runs simply degrades to a full run rather
    /// than losing anything. A second field would have to be kept in step with
    /// the state it was derived from, for no gain.
    var protocolResumeDispositions: [UUID: ProtocolResumeDisposition] = [:]

    // Dependencies for processing
    /// The settings the next run starts with, nil on a queue without an engine.
    /// Read through a closure like `isEchoCancellationEnabled`: the queue
    /// outlives a Settings change, for days while a meeting waits for names.
    /// A run keeps what it read (`runPipeline`).
    private let processingSettingsProvider: () -> JobProcessingSettings?

    var processingSettings: JobProcessingSettings? {
        processingSettingsProvider()
    }

    package var engine: (any TranscribingEngine)? {
        processingSettings?.engine
    }

    /// The microphone speaker's name as chosen now, for a late re-run. A job
    /// that runs takes it from the settings it started with. The re-run needs
    /// no earlier name: `DiarizationProcess.labelSegments` tells the tracks
    /// apart without it.
    var micLabel: String {
        processingSettings?.micLabel ?? JobProcessingSettings.defaultMicLabel
    }

    /// `engineTag` of the engine the current run started with.
    /// Internal because `runPipeline` in PipelineQueue+Stages.swift sets it.
    var runningEngineTag: String?

    let diarizationFactory: (() -> any DiarizationProvider)?
    /// Optional mode-overriding factory used by `lateDiarization` when the
    /// user picks a different mode in the re-run UI. `nil` = mode override
    /// not supported, `lateDiarization` falls back to `diarizationFactory()`
    /// (current global setting). Production wires both via `AppState`.
    let diarizationFactoryWithMode: ((DiarizerMode) -> any DiarizationProvider)?
    let protocolGeneratorFactory: (() -> (any ProtocolGenerating)?)?
    package let outputDir: URL?
    /// Opens and closes security-scoped access on `outputDir`. Injectable so a
    /// test can record where and when the scope is held; see `SecurityScopeAccess`.
    let securityScope: SecurityScopeAccess
    /// `outputDir`, when this queue holds the security scope on it.
    ///
    /// Opened once in `init`, on the URL object this queue was built with (the
    /// one that resolved from the bookmark), and closed in `deinit`. Everything
    /// the queue and its naming session read or write under the output folder
    /// therefore runs inside it, with no call site opening a scope of its own.
    /// One scope for the lifetime rather than one per call, because the defect
    /// this replaces was a call site that opened none, or opened it on the
    /// wrong URL. A rebuilt queue opens its own; the queue it replaces keeps
    /// its scope until it is deallocated, which a running job delays, since
    /// the processing task holds the queue until the job returns.
    ///
    /// Internal (not private) because a retention pass opens its own nested
    /// scope on it, and deletes only under a folder whose scope is held.
    let scopedOutputDir: URL?
    /// The folders of runs that could not write into `outputDir`, and whether
    /// this queue holds the folder's security scope.
    @ObservationIgnored var standInFolders: [URL: Bool] = [:]
    /// Where `DualSourceRecorder` writes, i.e. the audio this app produced and
    /// may therefore relocate. Injectable so a test can exercise the hand-off
    /// without writing into the real user directory; see `AudioPersistencePolicy`.
    package let stagingDir: URL

    /// How long a job may wait for its names before `cleanupStalePending()`
    /// accepts the auto-names (`AppSettings.staleNamingTimeout`); nil keeps it
    /// waiting. Read through a closure, like `isEchoCancellationEnabled`. Its
    /// only caller today is the cleanup on snapshot restore, which runs right
    /// after the queue is built, so in practice a change applies at the next
    /// launch.
    private let staleNamingMaxAgeProvider: () -> TimeInterval?

    var staleNamingMaxAge: TimeInterval? {
        staleNamingMaxAgeProvider()
    }

    /// Leave loudspeaker copies out of the transcript (`AppSettings.echoDedupEnabled`).
    /// Read through a closure like `isEchoCancellationEnabled`: Settings offers
    /// the two as one choice, and a copy of one next to a live read of the other
    /// leaves a changed choice with neither.
    private let isEchoDedupEnabled: () -> Bool

    var echoDedupEnabled: Bool {
        isEchoDedupEnabled()
    }

    /// Take the far end out of the microphone audio (`AppSettings.echoCancellationEnabled`).
    /// Wins over `echoDedupEnabled`; `EchoRemedy` holds that precedence.
    ///
    /// Read through a closure rather than copied at construction. The queue is
    /// built once when watching starts, so a copied value meant turning the
    /// feature on mid-session did nothing at all until watching was restarted:
    /// the switch said yes and the next recording was processed by a queue
    /// still holding no.
    private let isEchoCancellationEnabled: () -> Bool

    var echoCancellationEnabled: Bool {
        isEchoCancellationEnabled()
    }

    /// Pop the naming window when a job reaches `.speakerNamingPending`
    /// (`AppSettings.autoOpenSpeakerNaming`). Read through a closure for the
    /// same reason as `isEchoCancellationEnabled`: the queue outlives a
    /// Settings change. Only the automatic pops ask; a window the user opens,
    /// or one a late re-run they started returns to, opens regardless.
    private let isSpeakerNamingAutoOpenEnabled: () -> Bool

    var autoOpensSpeakerNaming: Bool {
        isSpeakerNamingAutoOpenEnabled()
    }

    /// Produces the canceller for a run, or nil when no model can be resolved.
    ///
    /// Stored non-optional with the production resolution as its default, so
    /// there is one thing to call rather than a factory and a fallback path
    /// that only one of them is ever tested. Returning an optional is what
    /// makes "no model available" injectable at all: with a factory that
    /// always produced a canceller, the branch that reports a missing model
    /// could only be reached by removing the file from the machine.
    let echoCancellerFactory: () -> (any EchoCancelling)?
    /// Compatibility policy for snapshots created before a job carried its own
    /// output options.
    private let fallbackTranscriptOutputOptions: TranscriptOutputOptions
    /// Reads the current Settings only when a job is enqueued; the values are
    /// then copied onto the job and remain stable for its whole lifecycle.
    private let transcriptOutputOptionsProvider: () -> TranscriptOutputOptions
    /// Where a job's meeting-notes template is read when its notes are made.
    /// Internal because `generateProtocol` in PipelineQueue+Stages.swift reads it.
    let protocolTemplateStore: ProtocolTemplateStore

    /// The templates folder of a queue that was handed none: beside its log
    /// folder, for the reason `logDir` has no default. Production passes
    /// `AppPaths.protocolTemplatesDir` through `PipelineController`.
    private static func templateStore(besideLogDir logDir: URL) -> ProtocolTemplateStore {
        ProtocolTemplateStore(directory: logDir.appendingPathComponent("Protocol Templates", isDirectory: true))
    }

    /// The current default template: stamped on a job when it is admitted, and
    /// used for a job without one (from a snapshot written before templates).
    /// Internal for the same reason as `protocolTemplateStore`.
    let defaultProtocolTemplateProvider: () -> ProtocolTemplateID
    let speakerMatcherFactory: () -> SpeakerMatcher
    /// nil disables JSONL logging. AppState injects a real instance for production;
    /// tests leave it nil unless they explicitly want to assert on the log.
    package let recognitionStatsLog: RecognitionStatsLog?
    /// Explicit canonical spelling rules, applied after the ASR engine returns
    /// text. Kept separate from decoder vocabulary because decoder hints are
    /// probabilistic while representation rules are deterministic.
    let terminologyNormalizer: () -> TerminologyNormalizer

    /// nil disables per-stage timing capture. AppState injects a real instance;
    /// tests leave it nil unless asserting on the log.
    package let stageTimingLog: StageTimingLog?

    let completedJobLifetime: TimeInterval

    /// Resolve the exporter and its destination/output policy together for each export.
    let notionExportConfigurationProvider: (@MainActor () async -> NotionExportResolution)?

    /// Process-wide claim on the runs currently executing, so a replacement
    /// queue cannot start a job the queue it replaced is still working on.
    /// Defaults to the shared instance; tests inject their own to stay isolated
    /// from each other.
    let inFlightRuns: InFlightRunRegistry

    /// Durable store of finished-job records for the automation API readback.
    /// nil (default) disables it; production injects one, tests opt in.
    let terminalJobStore: TerminalJobStore?

    /// Records the audio stage 3 relocates and deletes it once the retention
    /// setting says it is due; see `PipelineQueue+Retention.swift`. Shared
    /// across queue rebuilds. nil (default) disables it; production injects
    /// one, tests opt in.
    package let recordingRetention: RecordingRetention?

    /// Converts a finished job's kept tracks to FLAC when the setting asks for
    /// it; see `PipelineQueue+Retention.swift`. Shared across queue rebuilds
    /// and with `recordingRetention`'s registry. nil (default) disables it.
    package let recordingCompaction: RecordingCompaction?

    /// Moves one artifact during the AI-title rename. Injectable so a test can
    /// make a move, or the move undoing it, fail; production moves the file.
    let moveArtifact: (URL, URL) throws -> Void

    /// The production `moveArtifact`.
    static let liveMoveArtifact: (URL, URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) }

    /// Builds the mix of an app and a mic track into a file, with the mic
    /// delay: `AudioMixer.mix` at the pipeline's rate.
    package typealias MixTracks = @Sendable (_ app: URL, _ mic: URL, _ output: URL, _ micDelay: TimeInterval) throws -> Void

    /// Builds the mix of a two-track job that has none (an import of the
    /// pair). Injectable so a test can see where it runs.
    let mixTracks: MixTracks

    /// Moves one file out of staging or the work folder to its place in the
    /// output folder. Always called off the main actor, because to another
    /// volume it copies: a fault or a delay injected here shows that.
    package typealias MoveRecordingFile = @Sendable (_ source: URL, _ destination: URL) throws -> Void

    let moveRecordingFile: MoveRecordingFile

    /// The production `moveRecordingFile`.
    nonisolated static let liveMoveRecordingFile: MoveRecordingFile = { try moveIntoPlace($0, to: $1) }

    /// The production `mixTracks`.
    package nonisolated static let liveMixTracks: MixTracks = { app, mic, output, delay in
        try AudioMixer.mix(
            appAudioPath: app, micAudioPath: mic, outputPath: output, micDelay: delay,
            sampleRate: AudioConstants.targetSampleRate,
        )
    }

    /// Cached batch FluidVAD — reused across queued jobs. EngineController
    /// releases it at idle when `unloadModelsWhenIdle` is enabled.
    /// Not private: `vad(for:)` in PipelineQueue+Stages.swift reads and writes
    /// it, too.
    package var vad: FluidVAD?

    /// Internal setter (not `private(set)`) because `processNext` in
    /// PipelineQueue+Stages.swift clears this flag across the file boundary.
    package internal(set) var isProcessing = false
    /// The next job is waiting for `beforeNextJob`; none is running.
    package private(set) var isHoldingJobs = false
    /// Asked before each job starts: what it has to wait for, nil to start at
    /// once. `PipelineController` looks here whether the queue still writes
    /// where the chosen output folder is, and replaces the queue if not.
    @ObservationIgnored package var beforeNextJob: () -> Task<Void, Never>? = { nil }
    /// Asked before a run writes into `outputDir`: the folder to use instead
    /// when that is away, nil when it is there. See `settle(_:of:)`.
    @ObservationIgnored package var outputFolderStandIn: () async -> OutputFolderStandIn? = { nil }
    /// Asked before the recording of a removed job moves into `outputDir`. Only
    /// looks: unlike a run, whose transcript is at stake, a click on Dismiss
    /// may not mount a drive, which can bring up a login dialog.
    @ObservationIgnored package var outputFolderIsThere: () async -> Bool = { true }

    /// Durable drain signal: an observer may miss a busy→idle transition that
    /// fits in one actor turn. Internal setter for PipelineQueue+Stages.
    package internal(set) var lastDrainID: UUID?

    /// Historical average wall-clock seconds per (stage, engine, diarizer-mode)
    /// config (last 30 days), used by the menu to show "live vs. typical".
    /// Keyed by full config so the menu compares a Sortformer run against
    /// Sortformer history, not a blended offline/Sortformer average. Refreshed
    /// from `stageTimingLog` at launch and after each stage; empty until the log
    /// has data. Read via `averageSeconds(forJobID:stage:)`.
    private(set) var stageAverageByConfig: [StageConfig: Double] = [:]

    /// When the current `.transcribing`/`.diarizing`/`.generatingProtocol` state
    /// was entered, per job — so `updateJobState` can record the state's duration
    /// on exit (keyed by job to stay correct if transitions ever interleave).
    /// Ignored by observation on purpose: no view needs a re-render when a stage
    /// starts, because `jobs[].state` is observed on its own, and a view that read
    /// this dictionary would be rebuilt on every transition for no gain.
    @ObservationIgnored private var stageStartByJob: [UUID: ContinuousClock.Instant] = [:]
    /// Seconds of sub-stages already logged as events of their own inside a
    /// job's current stage (the echo canceller's run inside `.transcribing`),
    /// taken out of the enclosing stage's event when that stage is left.
    /// Ignored by observation for the same reason as `stageStartByJob`.
    @ObservationIgnored private var excludedSubStageSecondsByJob: [UUID: Double] = [:]
    /// Audio length (seconds) each job processed, captured when transcription
    /// completes, so stage durations can be normalised into an RTF.
    /// Internal (not private) because `transcribe` in PipelineQueue+Stages.swift stamps it.
    var jobAudioSeconds: [UUID: Double] = [:]

    private var processTask: Task<Void, Never>?
    /// The task running each job's pipeline run, for as long as the run lasts.
    /// Cancelling a job cancels its entry here and nothing else. The job's state
    /// cannot stand in for this: a late speaker re-run and a late confirm move a
    /// job back to `.diarizing` / `.generatingProtocol` on a task of the naming
    /// session's own, while the queue may be running a different job.
    ///
    /// The run's own task rather than `processTask`, because `processTask` is
    /// only one of the ways into `processNext`: a caller awaiting `processNext`
    /// directly runs the job on its own task, and cancelling `processTask` then
    /// stopped whatever that task held, or nothing. Keyed by job rather than a
    /// single slot for the same reason: two such entries can overlap.
    /// Internal (not private) because `processNext` in PipelineQueue+Stages.swift
    /// fills it.
    @ObservationIgnored var pipelineRuns: [UUID: Task<Bool, Never>] = [:]
    /// The move of the last removed job's recording, which runs off the main
    /// actor. Tests await it; nothing else needs to.
    /// Internal (not private) because `relocateRecordingOfRemovedJob` in
    /// PipelineQueue+Stages.swift sets it.
    @ObservationIgnored var lastRecordingRelocation: Task<Void, Never>?
    /// The last run of `moveRecordingsLeftInStaging`. Tests await it.
    @ObservationIgnored package internal(set) var lastLeftoverMove: Task<Void, Never>?
    /// Jobs whose recording stage 3 is moving right now. That move finishes
    /// also when the job is removed meanwhile, so the removal starts no second
    /// one on the same files (`relocateRecordingOfRemovedJob`).
    @ObservationIgnored var jobsMovingTheirRecording: Set<UUID> = []
    /// Where a naming file that could not be stored is reported. A test puts a
    /// recorder here; internal because PipelineQueue+Stages.swift writes to it.
    @ObservationIgnored var diagnostics: any DiagnosticsLogging = OSLogDiagnostics(category: "PipelineQueue")

    /// Called when a job completes (success or error) — for notifications
    package var onJobStateChange: ((PipelineJob, JobState, JobState) -> Void)?

    /// Called when confirming a job's speakers left names out of the speaker
    /// DB because their voice sample was unusable (NaN/Inf embedding), at
    /// most once per name and job — for notifications.
    package var onUnusableVoices: ((PipelineJob, [String]) -> Void)?
    /// Called with the stems of recordings in staging that hold audio and that
    /// this queue's staging recovery could not mix, for notifications. Every
    /// recovery reports them again.
    package var onRecordingsNotRecovered: (([String]) -> Void)?
    /// How a recovered recording is delivered as record-only. Without it one
    /// made in that mode stays in staging, never processed.
    @ObservationIgnored package var recordOnlyRecovery: RecordOnlyRecovery?
    /// Called instead of opening the naming window when auto-open is off
    /// (`AppSettings.autoOpenSpeakerNaming`): with the meeting that just
    /// started waiting for names, or on launch with all that were already
    /// waiting — for notifications.
    package var onSpeakerNamesWaiting: (([PipelineJob]) -> Void)?
    /// Names `onUnusableVoices` already reported, per job. A job can be
    /// confirmed more than once (late naming, re-runs): the same name needs
    /// telling once, a newly affected one still does.
    private var unusableVoicesReported: [UUID: Set<String>] = [:]

    // MARK: - Speaker Naming

    /// Owns the speaker-naming session (dialog, sidecars, recognition
    /// forensics, late re-run). Held strongly; the session holds this queue as
    /// a *weak* delegate, so there's no retain cycle. Exposed as a stored
    /// property so SwiftUI observation follows into the nested `@Observable`
    /// when the UI reads the forwarders below.
    let naming: SpeakerNamingSession

    /// RAM cache of naming data, owned by `naming`. Forwarded (get + set) so the
    /// direct-dict reads at `PipelineController` / `AppState+RPC` and the tests
    /// keep working AND keep observing the session's storage.
    package internal(set) var speakerNamingDataByJob: [UUID: SpeakerNamingData] {
        get { naming.speakerNamingDataByJob }
        set { naming.speakerNamingDataByJob = newValue }
    }

    /// Handler for speaker naming, owned by `naming`. Forwarded so tests can set
    /// it on the queue as before. When set, called instead of the default
    /// continuation-based popup.
    var speakerNamingHandler: ((SpeakerNamingData) async -> SpeakerNamingResult)? {
        get { naming.speakerNamingHandler }
        set { naming.speakerNamingHandler = newValue }
    }

    /// Naming data of the first job awaiting naming, nil when there is none.
    package var pendingSpeakerNaming: SpeakerNamingData? {
        speakerNamingData(forJobID: nil)
    }

    /// Filesystem slug for a job's persisted artefacts. Thin alias for
    /// `SpeakerNamingStore.slug` — kept so existing call sites (`processNext`,
    /// tests) don't have to reach into the store for a pure helper.
    static func namingSlug(title: String, jobID: UUID, startTime: Date) -> String {
        SpeakerNamingStore.slug(title: title, jobID: jobID, startTime: startTime)
    }

    /// The job the naming window shows: `preferred` while it is awaiting
    /// naming, else the first job that is. Only ever a job awaiting naming.
    /// A selection can outlive that state (a re-run moves its job to
    /// `.diarizing`, and the window reopens when another job reaches naming),
    /// and showing that job again would offer a dialog whose answers the
    /// session no longer takes.
    package func namingJobID(preferring preferred: UUID?) -> UUID? {
        let pending = pendingSpeakerNamingJobs
        if let preferred, pending.contains(where: { $0.id == preferred }) { return preferred }
        return pending.first?.id
    }

    /// Why the job's last re-run came back with nothing, for the dialog.
    package func lateRerunFailure(forJobID jobID: UUID) -> SpeakerNamingRefusal? {
        naming.lateRerunFailures[jobID]
    }

    /// Naming data for the job `namingJobID(preferring:)` picks.
    package func speakerNamingData(forJobID jobID: UUID?) -> SpeakerNamingData? {
        namingJobID(preferring: jobID).flatMap { speakerNamingDataByJob[$0] }
    }

    /// Diarizer mode used to produce the current `speakerNamingDataByJob`
    /// entry for the given job. `nil` for legacy jobs persisted before the
    /// field existed — callers fall back to the current global setting.
    package func usedDiarizerMode(forJobID jobID: UUID) -> DiarizerMode? {
        jobs.first { $0.id == jobID }?.usedDiarizerMode
    }

    /// Jobs waiting for the user to name their speakers. One whose naming data
    /// is out of reach is not among them: it has nothing to show or to answer,
    /// and would stand in front of a job that has.
    package var pendingSpeakerNamingJobs: [PipelineJob] {
        jobs.filter { $0.state == .speakerNamingPending && !namingDataOutOfReach.contains($0.id) }
    }

    /// Jobs in `.speakerNamingPending` whose naming data could not be read when
    /// they were restored, because its drive is not connected say. See
    /// `restoreNamingData`.
    package internal(set) var namingDataOutOfReach: Set<UUID> = []

    /// Called by the UI (and the test handler) when the user confirms, skips, or
    /// re-runs speaker naming. Thin forwarder to the naming session, which
    /// always handles "late" completion — the pipeline never blocks on naming.
    /// Returns why the answer was not taken, nil when it was.
    @discardableResult
    package func completeSpeakerNaming(
        jobID: UUID, result: SpeakerNamingResult, source: RecognitionSource = .dialog,
    ) -> SpeakerNamingRefusal? {
        naming.completeSpeakerNaming(jobID: jobID, result: result, source: source)
    }

    /// Called by the UI when the user confirms or skips speaker naming without a
    /// specific job in hand — resolves the first pending job and forwards to
    /// the session, which takes answers only for a job awaiting naming.
    func completeSpeakerNaming(result: SpeakerNamingResult, source: RecognitionSource = .dialog) {
        guard let jobID = pendingSpeakerNamingJobs.first?.id else { return }
        naming.completeSpeakerNaming(jobID: jobID, result: result, source: source)
    }

    /// Default factory for `speakerMatcherFactory`: a matcher that writes to a
    /// throwaway tmp path. Production callers (AppState) MUST inject an explicit
    /// factory pointing at the real `speakers.json`. This keeps the user's real
    /// DB safe from any test that constructs a PipelineQueue without injection.
    nonisolated static func throwawayMatcherFactory() -> () -> SpeakerMatcher {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("PipelineQueue-throwaway-\(UUID().uuidString).json")
        return { SpeakerMatcher(dbPath: path) }
    }

    /// Performs the actual disk write for the snapshot worker. Defaults to
    /// `PipelineSnapshot.save`; tests inject substitutes to count writes or
    /// simulate a stalled `replaceItemAt`.
    let snapshotWriter: @Sendable ([PipelineJob], URL) throws -> Void

    /// Simple init for skeleton tests and basic queue usage.
    ///
    /// `stagingDir` is a parameter rather than always `AppPaths.recordingsDir`
    /// because this queue decides from it whether finished audio is the app's
    /// own to relocate; a caller working in temp folders must be able to say so.
    ///
    /// `logDir` has no default for the same reason, more strongly: the snapshot,
    /// the event log and the processed-recordings ledger all live there, so a
    /// default of the app's own folder put every caller that left it out into
    /// the installed app's queue and history. Production passes
    /// `AppPaths.ipcDir` through `PipelineController.QueueEnvironment.production`.
    package init(
        logDir: URL,
        stagingDir: URL = AppPaths.recordingsDir,
        speakerMatcherFactory: @escaping () -> SpeakerMatcher = PipelineQueue.throwawayMatcherFactory(),
        snapshotWriter: @escaping @Sendable ([PipelineJob], URL) throws -> Void = PipelineSnapshot.save,
        stageTimingLog: StageTimingLog? = nil,
        completedJobLifetime: TimeInterval = 60,
        notionExportConfigurationProvider: (@MainActor () async -> NotionExportResolution)? = nil,
        terminalJobStore: TerminalJobStore? = nil,
        staleNamingMaxAge: @escaping () -> TimeInterval? = { StaleNamingTimeout.oneDay.maxAge },
        inFlightRuns: InFlightRunRegistry? = nil,
        echoCancellationEnabled: @escaping () -> Bool = { false },
        echoCancellerFactory: (() -> (any EchoCancelling)?)? = nil,
        autoOpenSpeakerNaming: @escaping () -> Bool = { true },
        defaultProtocolTemplateProvider: @escaping () -> ProtocolTemplateID = { .builtIn },
        protocolTemplateStore: ProtocolTemplateStore? = nil,
    ) {
        self.logDir = logDir
        self.processedLedger = ProcessedRecordingsLedger(logDir: self.logDir)
        eventLog = PipelineEventLog(logDir: self.logDir)
        processingSettingsProvider = { nil }
        self.diarizationFactory = nil
        self.diarizationFactoryWithMode = nil
        self.protocolGeneratorFactory = nil
        self.outputDir = nil
        securityScope = .live
        scopedOutputDir = nil
        self.stagingDir = stagingDir
        staleNamingMaxAgeProvider = staleNamingMaxAge
        isEchoDedupEnabled = { true }
        isEchoCancellationEnabled = echoCancellationEnabled
        self.echoCancellerFactory = echoCancellerFactory ?? { Self.bundledEchoCanceller() }
        isSpeakerNamingAutoOpenEnabled = autoOpenSpeakerNaming
        let outputOptions = TranscriptOutputOptions(
            includeFullTranscriptInProtocol: true,
            saveRawTranscriptSeparately: true,
            useAITitleForFilenames: false,
        )
        fallbackTranscriptOutputOptions = outputOptions
        transcriptOutputOptionsProvider = { outputOptions }
        self.protocolTemplateStore = protocolTemplateStore ?? Self.templateStore(besideLogDir: logDir)
        self.defaultProtocolTemplateProvider = defaultProtocolTemplateProvider
        self.speakerMatcherFactory = speakerMatcherFactory
        self.snapshotWriter = snapshotWriter
        self.recognitionStatsLog = nil
        terminologyNormalizer = { TerminologyNormalizer() }
        self.stageTimingLog = stageTimingLog
        self.completedJobLifetime = completedJobLifetime
        self.notionExportConfigurationProvider = notionExportConfigurationProvider
        self.terminalJobStore = terminalJobStore
        recordingRetention = nil
        recordingCompaction = nil
        moveArtifact = Self.liveMoveArtifact
        mixTracks = Self.liveMixTracks
        moveRecordingFile = Self.liveMoveRecordingFile
        self.inFlightRuns = inFlightRuns ?? .shared
        naming = SpeakerNamingSession(
            namingStore: SpeakerNamingStore(outputDir: nil),
            speakerMatcherFactory: speakerMatcherFactory,
        )
        naming.delegate = self
    }

    // MARK: - Known speaker names (issue #155)

    //
    // Cached snapshot of speaker names for the SpeakerNamingView's
    // "known voices" chip row. SwiftUI re-evaluates view bodies often
    // (every keystroke / hover / @State change in any sub-view), so
    // doing the work in the body — `speakerMatcherFactory().allSpeakerNames()`
    // — re-opens speakers.json and re-decodes every embedding per render.
    // With ~37 embeddings the main thread pinned at 100% CPU after
    // extended uptime (issue #155).
    //
    // The cache is refreshed on init and after every code path that
    // mutates the on-disk DB (recognition outcomes, rename, delete,
    // merge). UI reads `knownSpeakerNames` directly with zero I/O.

    package private(set) var knownSpeakerNames: [String] = []

    package func refreshKnownSpeakerNames() {
        let next = speakerMatcherFactory().allSpeakerNames()
        // Compare-before-assign: @Observable fires SwiftUI invalidations on
        // every set, even when the value is identical. The factory + decode
        // already happened at this point, but skipping the assign keeps
        // downstream view bodies from re-rendering unnecessarily.
        guard next != knownSpeakerNames else { return }
        knownSpeakerNames = next
    }

    /// Apply a speaker DB update via the matcher AND refresh the cached
    /// names in one step. Use instead of calling `matcher.updateDB(...)` +
    /// `refreshKnownSpeakerNames()` separately at internal pipeline sites.
    /// Internal (not private) because it is the `SpeakerNamingSessionDelegate`
    /// witness the session calls from `reapplySpeakerNames`; keeping the
    /// write+refresh pairing here preserves its atomicity (issue #155).
    func updateSpeakerDB(
        matcher: SpeakerMatcher,
        mapping: [String: String],
        embeddings: [String: [Float]],
        speakingTimes: [String: TimeInterval],
        jobID: UUID,
    ) {
        let outcome = matcher.updateDB(
            mapping: mapping,
            embeddings: embeddings,
            speakingTimes: speakingTimes,
        )
        refreshKnownSpeakerNames()
        // A DB that could not be read or written is reported by the matcher
        // itself, and then no voice was kept; only when the rest was saved is
        // the per-voice skip this job's to report.
        let reported = unusableVoicesReported[jobID, default: []]
        let newlyUnusable = outcome.unusableVoice.filter { !reported.contains($0) }
        guard outcome.persistence == .saved, !newlyUnusable.isEmpty,
              let job = job(withID: jobID) else { return }
        unusableVoicesReported[jobID] = reported.union(newlyUnusable)
        onUnusableVoices?(job, newlyUnusable)
    }

    /// The notification for a finished job. With meeting notes that failed and
    /// `announceNotesFailure` on (`AppSettings.notifyOnMeetingNotesFailure`),
    /// it says so with the fixed sentence for the kind of failure; otherwise
    /// "Meeting Notes Ready" or "Transcript Saved". Standard urgency: the
    /// failure is over by the time it is announced, and a batch import with a
    /// signed-out CLI posts one per job.
    ///
    /// A notes-only run (`generatesNotesOnly`) that saved nothing saved no
    /// transcript either, so it never reads "Transcript Saved", and a failure
    /// of it does not add "The transcript is saved". That covers a transcript
    /// that could not be read, which only a notes-only run can meet.
    package static func doneNotification(for job: PipelineJob, announceNotesFailure: Bool) -> (title: String, body: String) {
        if job.generatesNotesOnly == true, !job.hasSavedProtocol, job.notesFailure == nil || !announceNotesFailure {
            let reason = job.notesFailure?.summary ?? "Notes already exist next to the transcript, so nothing was written"
            return ("Meeting Notes Not Saved", announceNotesFailure ? "\"\(job.meetingTitle)\": \(reason)." : job.meetingTitle)
        }
        guard let failure = job.notesFailure, announceNotesFailure else {
            return (job.hasSavedProtocol ? "Meeting Notes Ready" : "Transcript Saved", job.meetingTitle)
        }
        let savedATranscript = job.generatesNotesOnly != true
        let body = "\"\(job.meetingTitle)\": \(failure.summary)." + (savedATranscript ? " The transcript is saved." : "")
        return ("Meeting Notes Failed", failure.hint.map { "\(body) \($0)" } ?? body)
    }

    /// Notification text for a job that failed: which meeting and why, or only
    /// why for one without a title. Nil without a reason.
    package static func failureMessage(for job: PipelineJob) -> String? {
        let title = job.meetingTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return job.error.map { title.isEmpty ? $0 : "\"\(title)\": \($0)" }
    }

    /// Notification text for `onUnusableVoices`.
    package static func unusableVoicesMessage(_ names: [String], in job: PipelineJob) -> String {
        "No usable voice sample for \(names.joined(separator: ", ")) in \"\(job.meetingTitle)\": too short "
            + "or too quiet to remember, so it will not be recognised next time. The transcript keeps the name."
    }

    /// On snapshot restore: brings jobs that still wait for names to the user,
    /// by the naming window (the same post as after processing, which
    /// `MeetingTranscriberApp` brings forward) or, with auto-open off, by
    /// `onSpeakerNamesWaiting`. A job restored already pending never makes the
    /// `.speakerNamingPending` transition again, so this is its only prompt.
    func announceRestoredSpeakerNaming(_ restored: Set<UUID>) {
        let waiting = pendingSpeakerNamingJobs.filter { restored.contains($0.id) }
        guard !waiting.isEmpty else { return }
        if autoOpensSpeakerNaming {
            NotificationCenter.default.post(name: .showSpeakerNaming, object: nil)
        } else {
            onSpeakerNamesWaiting?(waiting)
        }
    }

    /// Notification text for `onSpeakerNamesWaiting`.
    package static func speakerNamesWaitingMessage(_ jobs: [PipelineJob]) -> String {
        let what = jobs.count == 1
            ? "\"\(jobs[0].meetingTitle)\" is waiting for speaker names."
            : "\(jobs.count) meetings are waiting for speaker names."
        return what + " Open Name Speakers... in the menu bar."
    }

    /// Full init with all processing dependencies. `processingSettings` wins
    /// over `engine`, `diarizeEnabled`, `speakerRange`, `vadConfig` and
    /// `micLabel`, which are for a queue whose choices never change.
    package init(
        engine: any TranscribingEngine,
        diarizationFactory: @escaping () -> any DiarizationProvider,
        diarizationFactoryWithMode: ((DiarizerMode) -> any DiarizationProvider)? = nil,
        protocolGeneratorFactory: @escaping () -> (any ProtocolGenerating)?,
        outputDir: URL,
        logDir: URL,
        stagingDir: URL = AppPaths.recordingsDir,
        diarizeEnabled: Bool = false,
        staleNamingMaxAge: @escaping () -> TimeInterval? = { StaleNamingTimeout.oneDay.maxAge },
        echoDedupEnabled: @escaping () -> Bool = { true },
        echoCancellationEnabled: @escaping () -> Bool = { false },
        echoCancellerFactory: (() -> (any EchoCancelling)?)? = nil,
        autoOpenSpeakerNaming: @escaping () -> Bool = { true },
        speakerRange: SpeakerCountRange = .auto,
        micLabel: String = "Me",
        includeFullTranscriptInProtocol: Bool = true,
        saveRawTranscriptSeparately: Bool = true,
        useAITitleForFilenames: Bool = false,
        transcriptOutputOptionsProvider: (() -> TranscriptOutputOptions)? = nil,
        defaultProtocolTemplateProvider: @escaping () -> ProtocolTemplateID = { .builtIn },
        protocolTemplateStore: ProtocolTemplateStore? = nil,
        speakerMatcherFactory: @escaping () -> SpeakerMatcher = PipelineQueue.throwawayMatcherFactory(),
        snapshotWriter: @escaping @Sendable ([PipelineJob], URL) throws -> Void = PipelineSnapshot.save,
        vadConfig: VADConfig? = nil,
        processingSettings: (() -> JobProcessingSettings?)? = nil,
        recognitionStatsLog: RecognitionStatsLog? = nil,
        terminologyNormalizer: @escaping () -> TerminologyNormalizer = { TerminologyNormalizer() },
        stageTimingLog: StageTimingLog? = nil,
        completedJobLifetime: TimeInterval = 60,
        notionExportConfigurationProvider: (@MainActor () async -> NotionExportResolution)? = nil,
        terminalJobStore: TerminalJobStore? = nil,
        inFlightRuns: InFlightRunRegistry? = nil,
        securityScope: SecurityScopeAccess = .live,
        recordingRetention: RecordingRetention? = nil,
        recordingCompaction: RecordingCompaction? = nil,
        moveArtifact: @escaping (URL, URL) throws -> Void = PipelineQueue.liveMoveArtifact,
        mixTracks: @escaping MixTracks = PipelineQueue.liveMixTracks,
        moveRecordingFile: @escaping MoveRecordingFile = PipelineQueue.liveMoveRecordingFile,
    ) {
        self.logDir = logDir
        self.processedLedger = ProcessedRecordingsLedger(logDir: self.logDir)
        eventLog = PipelineEventLog(logDir: self.logDir)
        processingSettingsProvider = processingSettings ?? {
            JobProcessingSettings(
                engine: engine, diarizeEnabled: diarizeEnabled, speakerRange: speakerRange, vadConfig: vadConfig,
                micLabel: micLabel,
            )
        }
        self.diarizationFactory = diarizationFactory
        self.diarizationFactoryWithMode = diarizationFactoryWithMode
        self.protocolGeneratorFactory = protocolGeneratorFactory
        self.outputDir = outputDir
        self.securityScope = securityScope
        scopedOutputDir = securityScope.start(outputDir) ? outputDir : nil
        self.stagingDir = stagingDir
        staleNamingMaxAgeProvider = staleNamingMaxAge
        isEchoDedupEnabled = echoDedupEnabled
        isEchoCancellationEnabled = echoCancellationEnabled
        self.echoCancellerFactory = echoCancellerFactory ?? { Self.bundledEchoCanceller() }
        isSpeakerNamingAutoOpenEnabled = autoOpenSpeakerNaming
        let outputOptions = TranscriptOutputOptions(
            includeFullTranscriptInProtocol: includeFullTranscriptInProtocol,
            saveRawTranscriptSeparately: saveRawTranscriptSeparately,
            useAITitleForFilenames: useAITitleForFilenames,
        )
        fallbackTranscriptOutputOptions = outputOptions
        self.transcriptOutputOptionsProvider = transcriptOutputOptionsProvider ?? { outputOptions }
        self.protocolTemplateStore = protocolTemplateStore ?? Self.templateStore(besideLogDir: logDir)
        self.defaultProtocolTemplateProvider = defaultProtocolTemplateProvider
        self.speakerMatcherFactory = speakerMatcherFactory
        self.snapshotWriter = snapshotWriter
        self.recognitionStatsLog = recognitionStatsLog
        self.terminologyNormalizer = terminologyNormalizer
        self.stageTimingLog = stageTimingLog
        self.completedJobLifetime = completedJobLifetime
        self.notionExportConfigurationProvider = notionExportConfigurationProvider
        self.terminalJobStore = terminalJobStore
        self.recordingRetention = recordingRetention
        self.recordingCompaction = recordingCompaction
        self.moveArtifact = moveArtifact
        self.mixTracks = mixTracks
        self.moveRecordingFile = moveRecordingFile
        self.inFlightRuns = inFlightRuns ?? .shared
        naming = SpeakerNamingSession(
            namingStore: SpeakerNamingStore(outputDir: outputDir),
            speakerMatcherFactory: speakerMatcherFactory,
            diarizationFactory: diarizationFactory,
            diarizationFactoryWithMode: diarizationFactoryWithMode,
            protocolGeneratorFactory: protocolGeneratorFactory,
            outputDir: outputDir,
            recognitionStatsLog: recognitionStatsLog,
        )
        naming.delegate = self
        refreshStageAverages()
    }

    /// May run off the main actor: the snapshot worker can hold the last
    /// reference. `SecurityScopeAccess` requires `stop` to be callable from
    /// any thread for that reason.
    deinit {
        if let scopedOutputDir {
            securityScope.stop(scopedOutputDir)
        }
        for (folder, isScoped) in standInFolders where isScoped {
            securityScope.stop(folder)
        }
    }

    package var activeJobs: [PipelineJob] {
        jobs.filter { [.transcribing, .diarizing, .generatingProtocol].contains($0.state) }
    }

    package var pendingJobs: [PipelineJob] {
        jobs.filter { $0.state == .waiting }
    }

    /// Whether a job is being worked on, or is next in a queue that is running
    /// or holds it before its start (`isHoldingJobs`).
    /// Not a job waiting for its speakers to be named, however long that takes,
    /// nor one waiting in a queue that cannot run it. Read from the jobs and not
    /// from `isProcessing` alone, which stays set for a cancelled job until its
    /// model call returns.
    package var isWorkingOnAJob: Bool {
        jobs.contains { job in
            switch job.state {
            case .transcribing, .diarizing, .generatingProtocol: true
            case .waiting: isProcessing || isHoldingJobs
            case .done: job.notionExportStatus == .inProgress
            case .speakerNamingPending, .error: false
            }
        }
    }

    package var completedJobs: [PipelineJob] {
        jobs.filter { $0.state == .done }
    }

    package func enqueue(_ inputJob: PipelineJob) {
        var job = inputJob
        stampTranscriptOutputOptions(on: &job)
        jobs.append(job)
        eventLog.append(jobID: job.id, event: "enqueued", from: nil, to: job.state)
        saveSnapshot()
        logger.info("Enqueued job: \(job.meetingTitle, privacy: .private) (\(job.id))")
        triggerProcessing()
    }

    /// Resolves the output policy for an existing job. The fallback keeps
    /// snapshots from versions before per-job settings compatible.
    /// Internal because pipeline stages in sibling files use it.
    func transcriptOutputOptions(forJobID jobID: UUID) -> TranscriptOutputOptions {
        guard let job = jobs.first(where: { $0.id == jobID }) else {
            return fallbackTranscriptOutputOptions
        }
        return TranscriptOutputOptions(
            includeFullTranscriptInProtocol: job.includeFullTranscriptInProtocol
                ?? fallbackTranscriptOutputOptions.includeFullTranscriptInProtocol,
            saveRawTranscriptSeparately: job.saveRawTranscriptSeparately
                ?? fallbackTranscriptOutputOptions.saveRawTranscriptSeparately,
            useAITitleForFilenames: job.useAITitleForFilenames
                ?? fallbackTranscriptOutputOptions.useAITitleForFilenames,
            addFrontmatterToNotes: job.addFrontmatterToNotes
                ?? fallbackTranscriptOutputOptions.addFrontmatterToNotes,
        )
    }

    /// Copy the current settings onto a newly admitted job: the transcript
    /// output options and, unless the job brought its own, the default
    /// meeting-notes template. Recovery uses the same admission rule as regular
    /// enqueueing so a later settings change cannot change output handling for
    /// an already recovered recording.
    func stampTranscriptOutputOptions(on job: inout PipelineJob) {
        let outputOptions = transcriptOutputOptionsProvider()
        if job.includeFullTranscriptInProtocol == nil {
            job.includeFullTranscriptInProtocol = outputOptions.includeFullTranscriptInProtocol
        }
        if job.saveRawTranscriptSeparately == nil {
            job.saveRawTranscriptSeparately = outputOptions.saveRawTranscriptSeparately
        }
        if job.useAITitleForFilenames == nil {
            job.useAITitleForFilenames = outputOptions.useAITitleForFilenames
        }
        if job.addFrontmatterToNotes == nil {
            job.addFrontmatterToNotes = outputOptions.addFrontmatterToNotes
        }
        if job.protocolTemplate == nil {
            job.protocolTemplate = defaultProtocolTemplateProvider()
        }
    }

    /// Test-only: insert a fully-formed job at any state, bypassing
    /// `enqueue()` and the processing trigger. Lets snapshot/observer tests
    /// exercise terminal states (`.done`, `.error`) without spinning real
    /// engines. Production code MUST go through `enqueue()`.
    func insertJobForTesting(_ job: PipelineJob) {
        jobs.append(job)
    }

    /// Wait for the queue to drain: any in-flight processing finishes and no
    /// jobs remain in `.waiting`. Used by tests that enqueue a job and need to
    /// observe a terminal state without racing against the spawned process task
    /// from `enqueue` → `triggerProcessing()`.
    func awaitProcessing() async {
        while isProcessing || !pendingJobs.isEmpty {
            // A run first: its job stays `.waiting` until the run's task gets
            // going, and an already finished `processTask` would return at once
            // and spin this loop on the main actor the run needs.
            if let run = pipelineRuns.values.first {
                _ = await run.value
                // Lets the entry that ran it take the run off the record.
                await Task.yield()
            } else if let task = processTask {
                await task.value
            } else {
                // processTask not yet assigned — yield so the spawning Task
                // can run.
                await Task.yield()
            }
        }
        await awaitNotionExports()
    }

    /// Every folder a job's sidecars may sit in, newest last. What a cleanup
    /// wants: it has to reach all of them, since a job can have written under
    /// more than one root.
    ///
    /// One place for a decision that was spelled out at each call site in three
    /// different ways. An empty record in the job means it predates the field or
    /// never wrote sidecars, and then the folder this queue writes to is what
    /// the code did before the field existed.
    func allSidecarDirs(of job: PipelineJob) -> [URL] {
        job.sidecarDirs(orCurrent: outputDir)
    }

    /// The same folders a read should try, newest first.
    ///
    /// Newest first because that is where the latest write put the file, and
    /// several rather than one because a recorded folder is not proof that the
    /// file arrived: saving naming data logs its failure and carries on, so the
    /// newest folder can be one the write never reached while an earlier one
    /// still holds a usable cache.
    ///
    /// The same folders, not more: adding this queue's own folder for a job
    /// that recorded some would let a `_naming.json` the user already resolved,
    /// left behind in the current folder by a build that recorded only one
    /// folder, make the resume read the job as still needing a full run.
    func sidecarDirsNewestFirst(of job: PipelineJob) -> [URL] {
        allSidecarDirs(of: job).reversed()
    }

    package func removeJob(id: UUID) {
        // An export-only retry still needs its job to retain a created page's
        // ID if the remote request completes after the menu closes.
        guard !jobs.contains(where: { $0.id == id && $0.state == .done && $0.notionExportStatus == .inProgress }) else { return }
        expiredCompletedJobIDs.remove(id)
        completedJobRemovalTokens.removeValue(forKey: id)
        let removed = jobs.first { $0.id == id }
        if let index = jobs.firstIndex(where: { $0.id == id }) {
            // Unconditional, because removing a job has to remove what belongs
            // to it. A job dismissed while still awaiting speaker naming used to
            // strand its sidecars for good: only cancelling cleaned them up, and
            // Cancel is not offered in that state. Nothing sweeps the output
            // folder for them and the job is gone from the snapshot that would
            // have named them. Resolved jobs have nothing left here, so this
            // costs them a no-op.
            // The folder is passed explicitly although `nil` would now resolve
            // to the same one: the discard path next door has to pass it (its
            // jobs are not in the list any more), and spelling it out at every
            // queue-side call keeps the three readable side by side.
            naming.removeNamingData(
                jobID: id, slug: jobs[index].namingSlug, in: allSidecarDirs(of: jobs[index]),
            )
            jobs.remove(at: index)
        }
        cancelWork(of: id)
        forgetStageBookkeeping(for: id)
        savedNotes.removeValue(forKey: id)
        settledTranscripts.removeValue(forKey: id)
        knownFiles.removeValue(forKey: id)
        namingDataOutOfReach.remove(id)
        // A restored job marked for a protocol-only resume keeps no claim on
        // that once it is gone.
        protocolResumeDispositions.removeValue(forKey: id)
        saveSnapshot()
        // After the save, as in `updateJobState`: the saved list no longer
        // names the job when its upload goes.
        if let removed {
            releaseSourceAudio(of: removed)
            relocateRecordingOfRemovedJob(removed)
        }
    }

    /// Stop what is still running for a job that is being dropped: its
    /// pipeline run, when this queue is running one for it, and its late naming
    /// work. Only the job's own work: a job in a working state may be in a late
    /// re-run or late confirm, on the naming session's tasks, while the queue
    /// runs a different job, and stopping the queue's run then stopped that
    /// other job half-way and left this one going. The late work is cancelled
    /// whatever the state, because accepting auto-names starts it while the job
    /// is still `.speakerNamingPending`.
    private func cancelWork(of id: UUID) {
        pipelineRuns[id]?.cancel()
        naming.cancelLateWork(jobID: id)
    }

    package func beginMenuTracking() {
        menuTrackingDepth += 1
    }

    package func endMenuTracking() {
        guard menuTrackingDepth > 0 else { return }
        menuTrackingDepth -= 1
        guard menuTrackingDepth == 0 else { return }
        let expired = expiredCompletedJobIDs
        expiredCompletedJobIDs.removeAll()
        for id in expired {
            expireCompletedJob(id: id)
        }
    }

    private func expireCompletedJob(id: UUID) {
        guard jobs.contains(where: { $0.id == id && $0.state == .done && !$0.isHeldAfterCompletion }) else { return }
        // Native menus update in place. Removing a finished export's row while
        // the menu is open moves its actions underneath the pointer.
        if menuTrackingDepth > 0, jobs.contains(where: { $0.id == id && $0.notionExportStatus != nil }) {
            expiredCompletedJobIDs.insert(id)
        } else {
            removeJob(id: id)
        }
    }

    /// Cancel a job. Removes the job + cleans up sidecar files if naming was
    /// pending. Done/error jobs are not affected.
    ///
    /// The recording is marked processed, so the cancel holds. Without that,
    /// orphan recovery offers it again, and not only on the next launch:
    /// switching watching on rebuilds the queue and rebuilding scans for
    /// orphans, so the job the user just stopped came back within the session,
    /// relabelled as a recovered recording. Cancelling that copy only re-armed
    /// the loop. Re-importing the file by hand stays the way back and never
    /// consults the ledger.
    ///
    /// Everything else is what dismissing a job does, so it goes through
    /// `removeJob`: its naming data and sidecars go, its stage bookkeeping is
    /// forgotten, and its own work is stopped (`cancelWork`), whatever state
    /// it is in.
    ///
    /// That includes the one thing of the job that is kept, its recording,
    /// moved out of staging into the output folder
    /// (`relocateRecordingOfRemovedJob`).
    ///
    /// Not while voices the user left out may still be in the transcript: the
    /// answer would go with the job and the file would keep them. Dismissing
    /// one that ended in an error is the user's choice.
    package func cancelJob(id: UUID) {
        guard let job = job(withID: id), job.state != .done, job.state != .error, job.leaveOutAnswer == nil else { return }
        removeJob(id: id)
    }

    func updateJobState(id: UUID, to newState: JobState, error: String? = nil) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        let oldState = jobs[index].state
        // Skip a true no-op: same state AND no error to record. Without this,
        // re-entering the same state (e.g. the confirm path enters
        // `.generatingProtocol` twice) fires a redundant log line, snapshot
        // write, and `onJobStateChange` callback, and would latently schedule a
        // second `removeJob` cleanup Task on a re-`.done`. An error-only update
        // (same state, new message) must still apply and persist.
        guard oldState != newState || error != nil else { return }
        jobs[index].state = newState
        if let error { jobs[index].error = error }
        // The stale-naming wait counts from the first entry, see
        // `namingDeadlineStart`. Returning from a late re-diarization is the
        // same wait, not a new one.
        if newState == .speakerNamingPending, jobs[index].namingStartedAt == nil {
            jobs[index].namingStartedAt = Date()
        }
        if newState == .done {
            forgetMissingNotes(at: index)
            // Only now, with the notes saved, is a failure over: a retry that
            // fails again, or finds no provider, keeps it and stays on offer.
            if jobs[index].hasSavedProtocol { clearNotesFailure(at: index) }
            removeRawTranscriptArtifactsIfSafe(for: index)
            // After the removal, so that no transcript is named that is gone.
            reportFinishedTranscript(at: index)
            reportFinishedNotes(at: index)
        } else if newState == .error,
                  !transcriptOutputOptions(forJobID: id).saveRawTranscriptSeparately,
                  jobs[index].transcriptPath != nil {
            let warning = Self.rawTranscriptRetainedOnErrorWarning
            if !jobs[index].warnings.contains(warning) {
                jobs[index].warnings.append(warning)
            }
        }
        if newState.isTerminal {
            jobs[index].recordFinishTime()
            // A run that failed after saving its notes leaves no claim to the
            // retry under the same ID, which has to save its own.
            savedNotes.removeValue(forKey: id)
            settledTranscripts.removeValue(forKey: id)
        }
        recordStageTransition(from: oldState, to: newState, jobID: id)
        eventLog.append(jobID: id, event: "state_change", from: oldState, to: newState)
        saveSnapshot()
        onJobStateChange?(jobs[index], oldState, newState)

        // After the snapshot save, so the saved list already shows the state
        // that no longer needs the file when the file goes. Parked for names,
        // the job reads only the sidecars stage 3 wrote.
        if newState == .speakerNamingPending {
            deleteUploadIfUnused(of: jobs[index])
        }
        if newState.isTerminal {
            releaseSourceAudio(of: jobs[index])
            recordTerminalJob(jobs[index])
        }
        if newState == .done {
            startPendingNotionExport(jobID: id)
            scheduleCompletedJobRemoval(id: id)
            if recordingRetention != nil {
                Task { [weak self] in await self?.sweepRetainedRecordings() }
            }
            // Where its run wrote, which is not `outputDir` when that was away.
            let standIn = jobs[index].sidecarOutputDir.flatMap { standInFolders[$0] == nil ? nil : $0 }
            if let root = standIn ?? outputDir,
               recordingCompaction?.markFinished(jobID: id, root: root) == true {
                Task { [weak self] in await self?.compactRecordings(under: root) }
            }
            // A held export retries from its Markdown, and a notes retry from
            // the transcript, never from the audio sidecars, and either may be
            // held for as long as the user leaves it.
            if jobs[index].isHeldAfterCompletion {
                naming.removeNamingData(jobID: id, slug: jobs[index].namingSlug, in: allSidecarDirs(of: jobs[index]))
            }
        }
    }

    func scheduleCompletedJobRemoval(id: UUID) {
        guard jobs.contains(where: { $0.id == id && $0.state == .done && !$0.isHeldAfterCompletion }) else { return }
        let token = UUID()
        completedJobRemovalTokens[id] = token
        expiredCompletedJobIDs.remove(id)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(self?.completedJobLifetime ?? 60))
            guard self?.completedJobRemovalTokens[id] == token else { return }
            self?.expireCompletedJob(id: id)
        }
    }

    /// Persist a durable terminal-state record so the automation API can read
    /// back a finished job's outcome even after `completedJobLifetime` removes
    /// it from the in-memory list. No-op when no store is wired.
    func recordTerminalJob(_ job: PipelineJob) {
        terminalJobStore?.record(JobStatusDTO(job: job))
    }

    /// Deletes raw transcript artifacts only after a successfully completed job
    /// has saved a protocol. A failed or disabled protocol generator leaves the
    /// transcript intact so users can recover the meeting content instead of
    /// losing it with no generated minutes to show for it.
    private func removeRawTranscriptArtifactsIfSafe(for index: Int) {
        guard !transcriptOutputOptions(forJobID: jobs[index].id).saveRawTranscriptSeparately else { return }
        guard jobs[index].hasCompletedNotionExport || Self.fileExists(jobs[index].protocolPath) else {
            if jobs[index].transcriptPath != nil {
                // Matched by /v1 clients and persisted jobs; keep the texts stable.
                // The second is for notes this run saved and cannot reach now.
                let warning = jobs[index].protocolPath == nil
                    ? Self.rawTranscriptRetainedWithoutNotesWarning : "Raw transcript could not be removed"
                if !jobs[index].warnings.contains(warning) {
                    jobs[index].warnings.append(warning)
                }
            }
            return
        }

        let transcriptPath = jobs[index].transcriptPath
        let slug = jobs[index].namingSlug
        if let transcriptPath {
            do {
                try FileManager.default.removeItem(at: transcriptPath)
                logger.info("Transcript removed according to output setting")
                jobs[index].transcriptPath = nil
            } catch CocoaError.fileNoSuchFile {
                // A failed or interrupted write may leave only the path; the
                // desired final state is still no raw transcript.
                jobs[index].transcriptPath = nil
            } catch {
                logger.warning(
                    "Failed to remove transcript according to output setting: \(error.logText, privacy: .public)",
                )
                jobs[index].warnings.append("Raw transcript could not be removed")
            }
        }
        do {
            try naming.removeTranscriptSegments(slug: slug)
        } catch {
            logger.warning(
                "Failed to remove transcript segments according to output setting: \(error.logText, privacy: .public)",
            )
            let warning = "Raw transcript segments could not be removed"
            if !jobs[index].warnings.contains(warning) {
                jobs[index].warnings.append(warning)
            }
        }
    }

    func addWarning(id: UUID, _ message: String) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        guard !jobs[index].warnings.contains(message) else { return }
        jobs[index].warnings.append(message)
    }

    func removeWarning(id: UUID, _ message: String) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[index].warnings.removeAll { $0 == message }
    }

    /// Record why this job's meeting notes could not be generated
    /// (`PipelineJob.notesFailure`).
    func recordNotesFailure(id: UUID, _ failure: MeetingNotesFailure) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[index].notesFailure = failure
    }

    /// Record which tracks of this job's recording had audio. Read back through
    /// `job(withID:)` like every other per-job field.
    func setTrackViability(id: UUID, _ viability: DualTrackViability) {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[index].trackViability = viability
    }

    /// Attach the echo detector's verdict to a job. Recorded even when it did
    /// not fire, so a later "why does my transcript have duplicates" can tell a
    /// missed detection from one that never ran.
    /// Internal (not private) because `PipelineQueue+EchoBleed.swift` calls it.
    /// Record where stage 3 left a job's audio, and persist it.
    ///
    /// The snapshot write is the point. Leaving it to the next state transition
    /// works only where there is one: `generateProtocol` returns before its
    /// `.generatingProtocol` transition when no protocol generator is
    /// configured, so a quit right after the relocation would leave a snapshot
    /// still naming the emptied staging path and the restore would discard the
    /// job exactly as it did before this fix.
    func recordRelocatedAudio(jobID: UUID, _ paths: RelocatedAudioPaths) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        jobs[index].recordRelocatedAudio(paths)
        saveSnapshot()
    }

    func recordEchoVerdict(jobID: UUID, _ verdict: EchoDetectionDTO) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        jobs[index].echo = verdict
    }

    /// Record how many microphone segments the merge left out of the transcript.
    /// Written after the verdict rather than with it: the count only exists once
    /// the segments are known, which is two stages later.
    /// The optional chain doubles as the guard: segments are only ever
    /// suppressed on an `.affected` verdict, so a nil `echo` means this count
    /// belongs to no measurement, and dropping it is more honest than
    /// inventing a verdict record to hang it on.
    /// Internal (not private) because `PipelineQueue+Stages.swift` calls it.
    func recordSuppressedSegments(jobID: UUID, _ count: Int) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        jobs[index].echo?.suppressedSegments = count
    }

    /// Record whether the far end was taken out of the microphone audio.
    /// Written only once the stage has decided, so a job that never reached it
    /// keeps the field absent — and absent means nobody tried, which is not
    /// what false means.
    /// Guarded by the same optional chain as the suppressed count, for the same
    /// reason: cancellation only ever runs on an `.affected` verdict, so a nil
    /// `echo` means this answer belongs to no measurement.
    /// Internal (not private) because `PipelineQueue+EchoCancellation.swift`
    /// calls it.
    func recordEchoRemoved(jobID: UUID, _ removed: Bool) {
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        jobs[index].echo?.removed = removed
    }

    /// Sample this job's current stage directly. Naming follow-ups may overlap
    /// another job, so they must not reset or stop a shared elapsed counter.
    /// Ignoring the stage-start dictionary keeps clock reads out of SwiftUI
    /// observation; the native menu updater owns the changing text.
    package func elapsedSeconds(forJobID id: UUID, at instant: ContinuousClock.Instant = ContinuousClock.now) -> TimeInterval {
        guard let start = stageStartByJob[id] else { return 0 }
        return (instant - start).inSeconds
    }

    // MARK: - Stage timing metrics

    /// On every state change: if we left a timed stage, log its wall-clock
    /// duration; if we entered one, stamp its start. Measuring per-state
    /// excludes the speaker-naming pause (see `StageKind(jobState:)`). A
    /// sub-stage logged as an event of its own (the echo canceller's run inside
    /// `.transcribing`) is taken back out of the enclosing stage's event, so
    /// that average stays the cost of the stage for the jobs that never run it.
    /// The menu's elapsed timer keeps the run, since the state is still
    /// `.transcribing` while it runs, so on an echo-cancelled job that timer
    /// reads above the average and can say "longer than usual": the stage is
    /// taking longer, and the alternative, re-stamping the stage start after
    /// the run, would make a counter the user is watching jump backwards.
    private func recordStageTransition(from oldState: JobState, to newState: JobState, jobID: UUID) {
        // A same-state "transition" (e.g. the confirm path re-enters
        // .generatingProtocol while already .generatingProtocol) is not a stage
        // boundary; ignore it so it neither logs a partial event nor resets the start.
        guard oldState != newState else { return }
        let excluded = excludedSubStageSecondsByJob.removeValue(forKey: jobID) ?? 0
        if let leaving = StageKind(jobState: oldState), let start = stageStartByJob.removeValue(forKey: jobID) {
            // audioSeconds is 0 for stages with no known audio length (e.g. a
            // late re-diarization with no transcription this session);
            // aggregate() then excludes it from the RTF but still counts its
            // wall-clock.
            logStageTiming(
                stage: leaving, wallClock: max(0, (ContinuousClock.now - start).inSeconds - excluded),
                jobID: jobID, audioSeconds: jobAudioSeconds[jobID] ?? 0,
            )
        }
        if StageKind(jobState: newState) != nil {
            stageStartByJob[jobID] = ContinuousClock.now
        }
    }

    /// Drop every per-job timing entry. One place, because the two exits that
    /// bypass the terminal transition (`removeJob`, `cancelJob`) each have to
    /// reap all of them, and a dictionary added to one and not the other is
    /// how a job cancelled mid-stage came to leak its entries once before.
    private func forgetStageBookkeeping(for id: UUID) {
        stageStartByJob.removeValue(forKey: id)
        excludedSubStageSecondsByJob.removeValue(forKey: id)
        jobAudioSeconds.removeValue(forKey: id)
    }

    /// Record one echo-cancellation run on `micURL`: logged as its own stage
    /// event, remembered so leaving `.transcribing` can take it back out of
    /// that stage's event, and written to the job as `echo.cancellationSeconds`.
    /// One clock reading for all three, so the per-job record a driver reads
    /// over the API and the average Settings shows never disagree about what
    /// a run cost. The clock is read before anything else so the file's
    /// header read below is not inside the measured span.
    ///
    /// Called only for a run that processed the track, whatever the
    /// self-check then made of it; which runs that includes and why is on
    /// `EchoDetectionDTO.cancellationSeconds`. Dropped for a job that is no
    /// longer in the list, the same guard `recordEchoRemoved` applies, so a
    /// run finishing after its job was cancelled leaves no entry behind.
    /// Internal (not private) because `PipelineQueue+EchoCancellation.swift`
    /// calls it.
    func recordEchoCancellationTiming(jobID: UUID, startedAt: ContinuousClock.Instant, micURL: URL) {
        let wallClock = (ContinuousClock.now - startedAt).inSeconds
        guard let index = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        // Excluded from the enclosing stage only if there is one and the run
        // started inside it; a run outside any timed stage has nothing to be
        // taken out of, and charging it to whatever stage comes next would
        // shorten an unrelated event.
        if let stageStart = stageStartByJob[jobID], startedAt >= stageStart {
            excludedSubStageSecondsByJob[jobID, default: 0] += wallClock
        }
        // Same optional chain as `recordEchoRemoved`, for the same reason: a
        // nil `echo` means this number belongs to no measurement.
        jobs[index].echo?.cancellationSeconds = wallClock
        // Normalised by the track the run processed, not by `jobAudioSeconds`:
        // transcription stamps that later, after this run.
        logStageTiming(
            stage: .echoCancelling, wallClock: wallClock, jobID: jobID,
            audioSeconds: Double(AudioMixer.frameCount(of: micURL)) / Double(AudioConstants.targetSampleRate),
        )
    }

    /// Append one stage-timing event, then refresh the cached averages from the
    /// log so the menu reflects the new data point. Append and reload run in one
    /// Task so the reload is ordered strictly after the append (no race that
    /// could miss the just-logged event). `audioSeconds` is evaluated only
    /// when there is a log to write to, since one caller reads a file for it.
    private func logStageTiming(
        stage: StageKind, wallClock: Double, jobID: UUID, audioSeconds: @autoclosure () -> Double,
    ) {
        guard let stageTimingLog else { return }
        let event = StageTimingEvent(
            ts: Date(), jobID: jobID, stage: stage,
            wallClockSeconds: wallClock, audioSeconds: audioSeconds(),
            engine: stage.isEngineScoped ? activeEngineTag : nil,
            diarizerMode: stage.isEngineScoped ? usedDiarizerMode(forJobID: jobID)?.rawValue : nil,
        )
        Task { [weak self] in
            await stageTimingLog.append([event])
            await self?.reloadStageAverages()
        }
    }

    /// Concrete transcription-engine type name, the comparability tag stamped on
    /// logged events; also used to resolve the active config for the menu.
    static func engineTag(of engine: any TranscribingEngine) -> String {
        String(describing: type(of: engine))
    }

    /// The running job's engine, which Settings may have moved on from.
    private var activeEngineTag: String? {
        runningEngineTag ?? engine.map(Self.engineTag)
    }

    /// The historical average for the config a job is running at a given stage —
    /// built the same way `logStageTiming` stamps events (engine + the job's
    /// diarizer mode), so the menu compares like-with-like. nil until that exact
    /// config has logged data.
    package func averageSeconds(forJobID jobID: UUID, stage: StageKind) -> Double? {
        let config = StageConfig(
            stage: stage, engine: activeEngineTag,
            diarizerMode: usedDiarizerMode(forJobID: jobID)?.rawValue,
        )
        return stageAverageByConfig[config]
    }

    /// Reload recent timings and recompute the per-config average wall-clock.
    private func refreshStageAverages() {
        Task { [weak self] in await self?.reloadStageAverages() }
    }

    private func reloadStageAverages() async {
        guard let stageTimingLog else { return }
        let events = await stageTimingLog.loadRecent(within: 30 * 86400)
        // Key by full config (stage + engine + diarizer-mode) so the menu
        // resolves a like-with-like average per active job; see averageSeconds.
        stageAverageByConfig = StageTimingStats.aggregateByConfig(events: events)
            .mapValues(\.avgWallClockSeconds)
    }

    // MARK: - Processing

    /// Kick off processing if not already running and there are waiting jobs.
    /// Internal (not private) because sibling-file extension methods re-trigger
    /// the queue: `processNext` (PipelineQueue+Stages.swift) after finishing a
    /// job, and `loadSnapshot` / `recoverOrphanedRecordings`
    /// (PipelineQueue+Recovery.swift) after restoring or recovering jobs.
    ///
    /// The job first waits for `beforeNextJob`, if that has something to wait
    /// for. It stays `.waiting` meanwhile, and the queue can be replaced.
    func triggerProcessing() {
        guard !isProcessing, !isHoldingJobs, let next = pendingJobs.first else { return }
        // Notes go beside their transcript, so they need no output folder.
        guard next.generatesNotesOnly != true, let preparation = beforeNextJob() else {
            startProcessing()
            return
        }
        isHoldingJobs = true
        Task { [weak self] in
            await preparation.value
            guard let self else { return }
            isHoldingJobs = false
            startProcessing()
        }
    }

    /// Not on a retired queue: its successor has the jobs, and would run them
    /// a second time.
    private func startProcessing() {
        guard !isRetired, !isProcessing, pendingJobs.first != nil else { return }
        isProcessing = true
        processTask = Task { [weak self] in
            await self?.processNext()
        }
    }

    // MARK: - Speaker Naming forwarders

    /// Auto-resolve the pending naming items `restored` that are older than the
    /// user's `staleNamingTimeout` (one day unless changed); does nothing when
    /// it is `.never`. Runs where their data is read back.
    func cleanupStalePending(among restored: Set<UUID>) {
        guard let maxAge = staleNamingMaxAge else { return }
        naming.cleanupStalePending(pendingJobs: pendingSpeakerNamingJobs.filter { restored.contains($0.id) }, maxAge: maxAge)
    }

    /// Auto-resolve pending naming items older than `maxAge`.
    /// Thin forwarder passing the queue's already-filtered
    /// `.speakerNamingPending` list to the session, which generates the protocol
    /// with auto-names, transitions them to .done, and deletes sidecar files.
    func cleanupStalePending(maxAge: TimeInterval) {
        naming.cleanupStalePending(pendingJobs: pendingSpeakerNamingJobs, maxAge: maxAge)
    }

    // MARK: - Log Directory

    private var logDirCreated = false

    private func ensureLogDir() {
        guard !logDirCreated else { return }
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        logDirCreated = true
    }

    /// Persist the current `jobs` array to disk. The write runs off the main
    /// actor through the one `PipelineSnapshotStore` for this `logDir`, which
    /// every queue writing there shares, so a stalled `replaceItemAt` cannot
    /// freeze the UI / RPC / watch loop, rapid successive calls coalesce into
    /// a write of the last state, and the order on disk follows the order of
    /// the saves even across a queue replacement.
    func saveSnapshot() {
        guard !isRetired else {
            logger.info("Snapshot save skipped: this queue was replaced")
            return
        }
        ensureLogDir()
        PipelineSnapshotStore.save(jobs, to: logDir, using: snapshotWriter)
    }

    /// Set by `PipelineController.rebuild()` on the queue it replaced. Its
    /// list stopped being the app's at the swap, so a save from it would put
    /// that list back over the active queue's: the store orders writes by
    /// when they were saved, not by which queue is current. Work that
    /// outlives the swap still runs on it (the staging recovery it started
    /// when it was built holds it until its scan returns); it just no longer
    /// writes the snapshot, starts a job or takes on recovered recordings.
    private(set) var isRetired = false

    /// The queue that took this one's place, for recordings its staging scan
    /// finds after the swap.
    @ObservationIgnored private(set) weak var successor: PipelineQueue?

    package func retire(handingOverTo successor: PipelineQueue? = nil) {
        isRetired = true
        self.successor = successor
    }

    /// Wait until every snapshot write into this queue's `logDir` has landed,
    /// whichever queue saved it, including writes saved while this waited.
    /// The quit path waits through it (`PipelineController.awaitSnapshotFlushes`),
    /// and tests asserting on the file use it too.
    package func awaitSnapshotFlush() async {
        await PipelineSnapshotStore.flush(logDir)
    }

    /// True while a snapshot write into this queue's `logDir` has not landed
    /// yet, whichever queue saved it. The quit path reads it to decide whether
    /// there is anything to wait for; tests read it to assert the writer
    /// drains and clears itself.
    package var isSnapshotWorkerActive: Bool {
        PipelineSnapshotStore.existing(for: logDir) != nil
    }
}

// MARK: - SpeakerNamingSessionDelegate

extension PipelineQueue: SpeakerNamingSessionDelegate {
    /// A value copy of the tracked job, addressed by id (never by a stale index).
    func job(withID id: UUID) -> PipelineJob? {
        jobs.first { $0.id == id }
    }

    /// The naming session accepted the auto-names (a skip, or the wait running
    /// out) and there is no protocol to generate: the transcript carrying them
    /// is the output. When somebody wants its text, it is read first, in the
    /// state a confirm has meanwhile: a restart there goes on from the file.
    func finishWithAcceptedAutoNames(jobID: UUID) {
        markOutputWritten(jobID: jobID, output: job(withID: jobID)?.transcriptPath)
        guard wantsSettledTranscript(of: jobID) else {
            updateJobState(id: jobID, to: .done)
            return
        }
        updateJobState(id: jobID, to: .generatingProtocol)
        naming.startLateWork(jobID: jobID) {
            await self.readSettledTranscript(of: jobID)
            guard self.isStillQueued(jobID) else { return }
            self.updateJobState(id: jobID, to: .done)
        }
    }

    /// Persist the per-job naming metadata on the (queue-owned) job. `nil` for
    /// either field means "leave unchanged". Mutates `jobs` in place (no
    /// snapshot write — matches the previous inline mutations).
    func setNamingMetadata(
        jobID: UUID, slug: String?, usedDiarizerMode: DiarizerMode?, wroteSidecarsIn: URL?,
    ) {
        guard let idx = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        if let slug { jobs[idx].namingSlug = slug }
        if let usedDiarizerMode { jobs[idx].usedDiarizerMode = usedDiarizerMode }
        // Only the folder the caller says it wrote to. Stage 3 records its own,
        // but a run that fails before it would leave the naming data where
        // nothing that reads the job finds it once the setting moves. Recording
        // a folder the write never reached is worse than not recording it: the
        // read trusts this order to find the newest payload, so a folder that
        // holds nothing would take the front of the queue. Records rather than
        // overwrites; see `previousSidecarOutputDirs`.
        if let wroteSidecarsIn { jobs[idx].recordSidecarOutputDir(wroteSidecarsIn) }
    }

    func recordTranscriptHasSpeakers(jobID: UUID) {
        guard let idx = jobs.firstIndex(where: { $0.id == jobID }) else { return }
        jobs[idx].transcriptHasSpeakers = true
    }

    /// How long a late confirm or skip waits for its names to be on disk: the
    /// time a quit gives the same write.
    private static let speakerNamesSaveLimit: Duration = .seconds(2)

    /// `recordNotesSpeakerNames`, returning once the names are on disk. The
    /// late confirm and skip wait for it before they delete the naming sidecar,
    /// the only other place that has them. Bounded, and over at once for a
    /// cancelled job: a write that hangs must not hold back the transcript or
    /// the notes.
    func saveNotesSpeakerNames(id: UUID, _ names: [String]) async {
        recordNotesSpeakerNames(id: id, names)
        _ = await snapshotLandsBriefly()
    }

    /// Whether the saved jobs are on disk, waiting for that no longer than
    /// `speakerNamesSaveLimit`. Asked in the turn the flush ends in, or a save
    /// for another job right after it would read as this one having failed.
    private func snapshotLandsBriefly() async -> Bool {
        let landed = try? await NotionExportDeadline.run(limit: Self.speakerNamesSaveLimit) { @MainActor in
            await self.awaitSnapshotFlush()
            return !self.isSnapshotWorkerActive
        }
        return landed ?? false
    }

    func setLeaveOutAnswer(id: UUID, _ answer: LeaveOutAnswer) {
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[idx].leaveOutAnswer = answer
        jobs[idx].voicesLeftOut = nil
    }

    func recordVoicesLeftOut(id: UUID, speakerNames: [String]) {
        guard let idx = jobs.firstIndex(where: { $0.id == id }) else { return }
        jobs[idx].leaveOutAnswer = nil
        jobs[idx].voicesLeftOut = true
        jobs[idx].notesSpeakerNames = speakerNames
        // Notes of an earlier run have the voices, and would pass for the
        // ones still to be made (`resumeWithoutVoices`).
        jobs[idx].protocolPath = nil
        saveSnapshot()
    }

    func jobsAreOnDisk() async -> Bool {
        // A replaced queue no longer writes its jobs.
        guard !isRetired else { return false }
        return await snapshotLandsBriefly()
    }
}

private extension Duration {
    /// Whole and fractional seconds as one `Double`.
    var inSeconds: TimeInterval {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
