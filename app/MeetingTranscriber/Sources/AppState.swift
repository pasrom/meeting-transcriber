import AppKit
import Foundation
import Observation
import os.log
import UserNotifications

// MARK: - AppNotifying

/// Notification abstraction that keeps AppKit out of AppState.
///
/// Real implementation: `NotificationManager` (AppKit, used in menu bar app).
/// Test implementation: `RecordingNotifier` (records calls, no side effects).
protocol AppNotifying {
    /// The urgency is part of the requirement, not a defaulted convenience, so
    /// that a conformer which ignores it has to say so. The reverse shape (a
    /// 2-arg requirement plus a defaulted 3-arg extension) compiles just as
    /// well and silently downgrades every time-sensitive notification a
    /// forgetful conformer receives, which is the exact failure this urgency
    /// exists to prevent. `notify(title:body:)` lives in the extension below.
    func notify(title: String, body: String, urgency: NotificationUrgency)

    /// Ask the user whether to record a just-detected browser meeting (issue
    /// #503); true = record. `@MainActor` — the real prompt is UI. Defaults to
    /// false so a notifier without a prompt never records silently.
    @MainActor
    func askToRecord(title: String, body: String) async -> ConsentAnswer

    /// Resolve a parked `askToRecord` prompt programmatically (the debug-RPC
    /// consent hook, issue #503); returns whether one was waiting. Lives on the
    /// same seam as `askToRecord` so park + resolve share it. Defaults to false
    /// (no prompt) for notifiers without a real coordinator.
    func resolveBrowserConsent(granted: Bool) -> Bool

    /// How a posted notification would be presented. On the same seam as
    /// `askToRecord` because it answers whether that prompt could be SEEN, which
    /// decides whether browser meetings work at all (see
    /// `BrowserConsentReadiness`).
    ///
    /// Here rather than as a probe closure on `PermissionsController` because
    /// `NotificationManager` already owns both the scheduler port and the
    /// `canDeliver` bundle guard this read needs; a separate closure would
    /// re-derive that guard and add a second injection point to every test that
    /// already injects a notifier.
    ///
    /// `@MainActor` for the same reason as `askToRecord`: `AppNotifying` is not
    /// Sendable, so a non-isolated async requirement would force callers to send
    /// the notifier across an actor boundary.
    @MainActor
    func notificationVisibility() async -> NotificationVisibility

    #if !APPSTORE
        /// Recently posted notifications, oldest first, for the debug RPC
        /// `/state.notifications` snapshot. Defaults to empty — only the
        /// production `NotificationManager` keeps a log.
        var recentNotifications: [NotificationRingBuffer.Entry] {
            get
        }
    #endif
}

#if !APPSTORE
    extension AppNotifying {
        var recentNotifications: [NotificationRingBuffer.Entry] {
            []
        }
    }
#endif

extension AppNotifying {
    /// Convenience for the majority of notifications, which have no deadline.
    /// Static dispatch on purpose: it cannot be witnessed, so it can never
    /// become a lossy override of the requirement above.
    func notify(title: String, body: String) {
        notify(title: title, body: body, urgency: .standard)
    }

    // swiftlint:disable async_without_await
    /// Deny by default — only `NotificationManager` shows a real prompt, and
    /// "we could not ask" must never record.
    @MainActor
    func askToRecord(title _: String, body _: String) async -> ConsentAnswer {
        .declined
    }

    /// Nothing to report by default. Notably this keeps
    /// `UNUserNotificationCenter.current()` out of every headless context: it
    /// raises NSInternalInconsistencyException without a real app bundle, so a
    /// default that reached for it would abort any test touching the notifier.
    @MainActor
    func notificationVisibility() async -> NotificationVisibility {
        .unread
    }

    // swiftlint:enable async_without_await

    /// No prompt to resolve by default — only `NotificationManager` parks one.
    func resolveBrowserConsent(granted _: Bool) -> Bool {
        false
    }
}

// MARK: - AppState

/// Observable ViewModel that composes the app's concern-specific controllers
/// (`engines`, `watching`, `pipeline`, `permissions`, `channelHealth`,
/// `liveTranscription`, `rpcController`) and exposes the derived UI properties
/// (badge, status label) the menu-bar scene binds to. It wires the controllers
/// together rather than owning their state — new concern state belongs in a
/// controller, not here.
///
/// Extracted from `MeetingTranscriberApp` so badge/watching logic and
/// `BadgeKind.compute(...)` are testable without the `@main` App struct.
@Observable
@MainActor
final class AppState {
    // MARK: - Dependencies

    let settings: AppSettings
    // Internal (not private): the RPC snapshot extension (AppState+RPC.swift)
    // reads `notifier.recentNotifications`, and file-private wouldn't reach.
    let notifier: any AppNotifying

    // MARK: - State

    var updateChecker: UpdateChecker
    var selectedNamingJobID: UUID?

    /// Pin the naming selection to the job the naming window shows. Unpinned,
    /// a job reaching naming could switch the window and lose typed names.
    func pinShownNamingJob() {
        let shown = pipeline.queue.namingJobID(preferring: selectedNamingJobID)
        if selectedNamingJobID != shown { selectedNamingJobID = shown }
    }

    /// Transcription-engine concern (the three engine instances, active-engine
    /// selection, and settings → engine language/vocabulary sync), extracted
    /// into its own controller. Read as `engines.activeTranscriptionEngine` by
    /// the pipeline + live-transcription coordinators and `engines.whisperKit`
    /// etc. by the Settings UI + RPC snapshot.
    let engines: EngineController

    /// Watching / recording lifecycle concern (the active `WatchLoop`, the
    /// auto-detect toggle, manual recording start/stop, the recorder factory,
    /// and the state-change handler), extracted into its own controller. It
    /// holds the sibling controllers it reaches across; AppState's derived UI
    /// properties read its `watchLoop`.
    let watching: WatchingController

    /// Post-processing pipeline concern (the `PipelineQueue` instance, its
    /// wiring from settings + active engine, job-state notifications, and the
    /// file-enqueue entry points), extracted into its own controller. Read as
    /// `pipeline.queue` by the menu-bar UI + RPC snapshot. `AppState` supplies
    /// the active engine via `activate(engineProvider:)` post-init.
    let pipeline: PipelineController

    /// Live TCC permission-health concern, extracted into its own controller.
    /// `currentBadge` composes its `health` into the `.error` state.
    let permissions: PermissionsController

    /// Per-channel + symmetric-silence detection that drives the menu-bar
    /// red-tint indicators while recording. Extracted into its own controller;
    /// `WatchingController` wires its `start()` / `stop()` to `WatchLoop` state
    /// transitions, and the menu-bar icon + RPC snapshot read its flags.
    let channelHealth: ChannelHealthController

    /// Observable state for the live caption overlay. Always present (the
    /// `LiveCaptionsOverlay` window observes this); content is only populated
    /// when live transcription is on AND a recording is active. Owned here (read
    /// by the overlay window + RPC snapshot) and injected into `liveTranscription`.
    let liveCaptions: LiveCaptionsState = .init()

    /// Live-transcription controller lifecycle (lazy creation against the active
    /// engine, pre-warm, per-recording sink installation), extracted into its own
    /// coordinator. `WatchingController`'s recorder factory delegates sink
    /// installation to it.
    let liveTranscription: LiveTranscriptionCoordinator

    #if !APPSTORE
        /// Debug RPC server lifecycle (launch gate, settings-driven start/stop,
        /// token rotation), extracted into its own controller. `AppState` supplies
        /// the wired server via `buildDebugRPCServer(token:tokenFile:)` and keeps the state
        /// projection (`rpcStateSnapshot`) + speaker-DB actions.
        let rpcController: RPCServerController

        /// Background `log stream` subprocess that mirrors our subsystems to
        /// `~/Library/Logs/MeetingTranscriber/diagnostics-YYYY-MM-DD.log`.
        /// Survives longer than OSLogStore retention (~1h for `.info`).
        private(set) var persistentLogStreamer: PersistentDiagnosticLog.Streamer?
    #endif

    // MARK: - Dependency factories

    // These exist purely to keep the dependency-default construction out of
    // `init`'s type-check budget — see the comment at the top of `init`.
    // Each has an explicit return type so the call site resolves to a plain
    // function reference instead of re-solving the dependency's init.

    private static func makeDefaultSettings() -> AppSettings {
        // Runs before the first read of `.standard`: the bundle identifier changed, UserDefaults is
        // scoped per identifier, and an existing user's settings sit in the old domain until this
        // copies them across. This is the only production construction of `AppSettings` — tests
        // inject their own, so none of them touch the real domains.
        LegacyDefaultsMigration.run(into: .standard)
        ProtocolTemplateMigration.run(defaults: .standard, legacyPrompt: AppPaths.customPromptFile, store: .production)
        let settings = AppSettings()
        // Once, here, rather than from `customOutputDir` or
        // `terminologyRulesFile` — those getters are read during view updates,
        // and repairing there would write observed state mid-`body`.
        settings.repairStaleBookmarks()
        return settings
    }

    private static func makeUpdateChecker() -> UpdateChecker {
        // The sandboxed App Store build is never a cask install, so it must
        // never be offered a brew command.
        #if APPSTORE
            UpdateChecker()
        #else
            UpdateChecker(installedCask: UpdateInstallRoute.installedCask())
        #endif
    }

    // MARK: - Init

    /// `liveControllerFactory` builds the controller the live-caption prewarm
    /// loads. Tests with live captions on pass one that loads no models: the real
    /// load outlives the test, and its CoreML compiles can crash a later class.
    init(
        pipelineEnvironment: PipelineController.QueueEnvironment,
        settings: AppSettings = AppState.makeDefaultSettings(),
        notifier: any AppNotifying = SilentNotifier(), updateChecker: UpdateChecker? = nil,
        liveTranscriptDirectory: URL = AppPaths.liveTranscriptsDir,
        liveControllerFactory: @escaping LiveTranscriptionCoordinator.ControllerFactory = LiveTranscriptionCoordinator.makeDefaultController,
    ) {
        // Dependency defaults are resolved through explicitly-typed factory
        // helpers (above) rather than inline `?? SomeType()` expressions (and an
        // inline `AppSettings()` default argument). An inline `@Observable`
        // constructor forces the type-checker to re-solve the dependency's own
        // init constraints at this call site, which pushed this init's
        // body-type-check time toward the 300 ms hard limit enforced in
        // Package.swift. A factory with a declared return type collapses the
        // inference here to a plain function reference. Behaviour is identical.
        self.settings = settings
        self.notifier = notifier
        // One shared serial warm-up queue: the ASR engine preload and the
        // live-caption model prewarm both route their loads through it so the
        // two big CoreML loads don't compile concurrently at launch (the
        // simultaneous ANE / compiler peak that starves the system on a join).
        let warmupQueue = ModelWarmupQueue()
        self.engines = EngineController(settings: settings, warmupQueue: warmupQueue)
        self.permissions = PermissionsController(notifier: notifier)
        self.updateChecker = updateChecker ?? Self.makeUpdateChecker()
        self.pipeline = PipelineController(
            settings: settings, notifier: notifier, queueEnvironment: pipelineEnvironment,
        )
        self.channelHealth = ChannelHealthController(
            notifier: notifier,
            debounceSeconds: { [settings] in settings.asymmetricSilenceWarningSeconds },
            indicatorEnabled: { [settings] in settings.perChannelIndicatorEnabled },
        )
        self.liveTranscription = LiveTranscriptionCoordinator(
            captions: liveCaptions,
            liveEnabled: { [settings] in settings.liveTranscriptionEnabled },
            engineSupportsLive: { [settings] in settings.transcriptionEngine.supportsLiveTranscription },
            engineLanguage: { [settings] in settings.activeEngineLanguageOrNil },
            verboseDiagnostics: { [settings] in settings.verboseDiagnostics },
            echoCancellationEnabled: { [settings] in settings.echoCancellationEnabled },
            transcriptFileEnabled: { [settings] in settings.liveTranscriptFileEnabled }, transcriptDirectory: liveTranscriptDirectory,
            overlayEnabled: { [settings] in settings.liveCaptionsOverlayEnabled }, makeController: liveControllerFactory, warmupQueue: warmupQueue,
        )
        self.watching = WatchingController(
            settings: settings,
            notifier: notifier,
            pipeline: pipeline,
            channelHealth: channelHealth,
            permissions: permissions,
            liveTranscription: liveTranscription,
        )

        #if !APPSTORE
            // Not trailing-closure: `isEnabled` is the first param (the other two
            // have defaults), so a trailing closure would bind to `makeToken`.
            // swiftlint:disable:next trailing_closure
            self.rpcController = RPCServerController(isEnabled: { [settings] in settings.debugRPCEnabled })
        #endif

        // Wire engine, pipeline and recording probes after stored-property init.
        // The lifetime probe includes the caption tail after recording stops.
        liveTranscription.beginPrewarm(
            engineProvider: { [weak self] in self?.engines.activeTranscriptionEngine },
            isRecording: { [weak self] in self?.watching.isRecording == true },
        )
        pipeline.activate { [weak self] in self?.engines.activeTranscriptionEngine }
        watching.activate { [weak self] in self?.engines.syncEngineSettings() }
        engines.activateModelLifetime(
            queue: { [weak self] in self?.pipeline.queue },
            isRecording: { [weak self] in self?.watching.isRecording == true || (self?.watching.captionFlushesInFlight ?? 0) > 0 },
            captionsUseEngine: { [weak self] in self?.liveTranscription.captionsUseEngine == true },
        )

        #if !APPSTORE
            applyForcedChannelFlagsFromEnvironment()

            // Launch gate (env var OR setting) + the settings observer now live
            // in RPCServerController.activate; AppState only supplies the wired
            // server. The closure is set here (post stored-property init) so it
            // can capture self.
            rpcController.activate { [weak self] in self?.buildDebugRPCServer(token: $0, tokenFile: DebugRPCServer.tokenFileURL) }
            // The diagnostic log's launch steps (cleanup of expired files, the
            // orphan reap and `startPersistentLogStreamer`) run from the app's
            // entry point, not here: tests construct `AppState` too, and those
            // steps touch the user's diagnostics folder and spawn `log stream`.
        #endif
    }

    #if !APPSTORE
        /// Start mirroring the app's log into `directory`. Stopped on the quit
        /// path (`tearDownBeforeExit`). A running streamer is kept: replacing it
        /// would leave its `log stream` child writing on with nothing to stop it.
        func startPersistentLogStreamer(in directory: URL = PersistentDiagnosticLog.logDirectory) {
            guard persistentLogStreamer == nil else { return }
            do {
                persistentLogStreamer = try PersistentDiagnosticLog.startForToday(in: directory)
            } catch {
                Logger(subsystem: AppPaths.logSubsystem, category: "AppState")
                    .error("persistent_log_streamer_failed_to_start error=\(error.localizedDescription, privacy: .public)")
                persistentLogStreamer = nil
            }
        }
    #endif

    #if !APPSTORE
        /// Stop the persistent log streamer cleanly, so the file handle
        /// flushes and the child `log` process exits. Called by the
        /// application delegate right before a quit is let through. It used
        /// to run from a `willTerminateNotification` observer that hopped
        /// onto the main actor through a `Task`, and `terminate` calls `exit`
        /// right after posting that notification, so the hop never ran.
        func stopPersistentLogStreamer() {
            persistentLogStreamer?.stop()
            persistentLogStreamer = nil
        }

        /// E2E hook: force a per-channel silence flag on at launch so a driver
        /// script can assert the menu-bar red-tint pipeline end-to-end without
        /// orchestrating real audio. Only honoured in non-AppStore builds and
        /// only when explicitly enabled via env var. The driver is also expected
        /// to set `MEETINGTRANSCRIBER_DEBUG_SUPPRESS_AUTOWATCH=1` so an auto-watch
        /// state transition doesn't clear the flag at +3 s through the regular
        /// `channelHealth.stop()` path.
        private func applyForcedChannelFlagsFromEnvironment() {
            let env = ProcessInfo.processInfo.environment
            channelHealth.applyForcedFlagsForE2E(
                micSilent: env["MEETINGTRANSCRIBER_DEBUG_FORCE_MIC_SILENT"] == "1",
                appSilent: env["MEETINGTRANSCRIBER_DEBUG_FORCE_APP_SILENT"] == "1",
                recordingSilent: env["MEETINGTRANSCRIBER_DEBUG_FORCE_RECORDING_SILENT"] == "1",
            )
        }
    #endif

    #if !APPSTORE
        /// Build a fully-wired debug RPC server (state snapshot + speaker-DB
        /// actions + skip-naming + file-enqueue closures). `RPCServerController`
        /// owns when to start/stop it and hands in a fresh token for each start.
        /// Every caller names the token file (nil publishes none); tests that start it use port 0.
        func buildDebugRPCServer(
            token: String,
            tokenFile: URL?,
            port: UInt16 = DebugRPCServer.defaultPort,
        ) -> DebugRPCServer {
            let snapshot: () -> RPCStateSnapshot = { [weak self] in
                self?.rpcStateSnapshot() ?? RPCStateSnapshot.empty
            }
            let skipNaming: () -> Void = { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    // Snapshot the pending job IDs and iterate the snapshot.
                    // Avoids infinite-loop hazard if completeSpeakerNaming
                    // ever short-circuits without transitioning state (e.g.
                    // missing speakerNamingDataByJob entry → early return,
                    // pending list unchanged) — observed live during E2E
                    // when the data dictionary was already cleared by an
                    // earlier skip race.
                    let pendingIDs = self.pipeline.queue.pendingSpeakerNamingJobs.map(\.id)
                    for jobID in pendingIDs {
                        self.pipeline.queue.completeSpeakerNaming(
                            jobID: jobID, result: .skipped, source: .rpc,
                        )
                    }
                }
            }
            // Answers a parked browser-meeting consent prompt (issue #503) so an
            // e2e driver can confirm recording without a clickable notification.
            // Rides the injected `notifier` seam — the same one `askToRecord`
            // parks in (WatchLoop+Consent) — so park + resolve stay symmetric.
            let confirmBrowserConsent: (Bool) -> Bool = { [weak self] granted in
                self?.notifier.resolveBrowserConsent(granted: granted) ?? false
            }
            // RPC counterpart to the NSOpenPanel "Open from Recording" flow.
            // Validates the file exists (RPC layer returns 400 on `false`),
            // then routes through the same `enqueueFiles` entry point the
            // menu uses, so the import code path is identical.
            let enqueueFile: (URL) -> Bool = { [weak self] url in
                guard let self, FileManager.default.fileExists(atPath: url.path) else { return false }
                Task { @MainActor in self.pipeline.enqueueFiles([url]) }
                return true
            }
            let enqueueFilesRPC: ([URL]) -> Int = { [weak self] urls in
                self?.pipeline.enqueueExistingFiles(urls) ?? 0
            }
            // `/v1/jobs` automation surface: enqueue returning the created job
            // IDs, and per-job status lookup (live job or persisted terminal
            // record) so a headless client can poll a specific job.
            let enqueueReturningIDs: ([URL]) -> [UUID] = { [weak self] urls in
                self?.pipeline.enqueueExistingFilesReturningIDs(urls) ?? []
            }
            let jobStatus: (UUID) -> JobStatusDTO? = { [weak self] id in
                self?.pipeline.jobStatus(forID: id)
            }
            // Per-job speaker-naming over the API: read the pending choice, then
            // confirm names or skip (accept auto-names) for that one job.
            let naming = namingRPCClosures()
            // Blocking one-call: enqueue + wait until terminal (auto-skipping
            // the headless naming pause), returning the final status inline.
            let transcribe: BlockingTranscribe = { [weak self] url, maxWait, onEnqueued in
                guard let self else { return .noFile }
                return await pipeline.transcribeAndWait(path: url, maxWaitSeconds: maxWait, onEnqueued: onEnqueued)
            }
            let watch = watchRPCClosures()
            let record = recordRPCClosures()
            return DebugRPCServer(
                port: port,
                token: token,
                tokenFile: tokenFile,
                snapshot: snapshot,
                speakerActions: makeSpeakerDBActions(),
                skipNaming: skipNaming,
                confirmBrowserConsent: confirmBrowserConsent,
                enqueueFile: enqueueFile,
                enqueueFiles: enqueueFilesRPC,
                enqueueReturningIDs: enqueueReturningIDs,
                jobStatus: jobStatus,
                namingStatus: naming.status,
                confirmNaming: naming.confirm,
                skipJobNaming: naming.skip,
                transcribe: transcribe,
                watchStatus: watch.status,
                watchControl: watch.control,
                recordStatus: record.status,
                recordControl: record.control,
                meetingNotes: meetingNotesRPCActions(),
            )
        }
    #endif

    // MARK: - Derived properties

    /// Whether the auto-detect watch loop is active (not a manual recording).
    /// Delegates to `watching`; exposed here as a single-member accessor so the
    /// menu-bar body that reads `appState.isWatching` stays cheap to type-check.
    var isWatching: Bool {
        watching.isWatching
    }

    /// True when the caption-bar overlay should be visible: captions are
    /// available per the shared gate (master toggle on, and either the engine
    /// implements `transcribeSamples` or a language-driven streaming backend
    /// is selected) AND an actual recording is in progress AND the overlay
    /// toggle is on. A hidden bar can also pause the captions (`LiveTranscriptionCoordinator.applyPause`).
    var shouldShowLiveCaptions: Bool {
        LiveCaptionsGate.overlayVisible(
            liveEnabled: settings.liveTranscriptionEnabled,
            engineLanguage: settings.activeEngineLanguageOrNil,
            engineSupportsLive: settings.transcriptionEngine.supportsLiveTranscription,
            isRecording: watching.isRecording,
            overlayEnabled: settings.liveCaptionsOverlayEnabled,
        )
    }

    var currentBadge: BadgeKind {
        let loop = watching.watchLoop
        return BadgeKind.compute(
            watchLoopActive: loop?.isActive == true,
            watchLoopState: loop?.state ?? .idle,
            transcriberState: loop?.transcriberState ?? .idle,
            activeJobState: pipeline.queue.activeJobs.first?.state,
            updateAvailable: updateChecker.availableUpdate != nil,
            permissionProblem: permissions.health?.isHealthy == false,
            consentPending: loop?.pendingConsentApp != nil,
        )
    }

    var currentStateLabel: String {
        if let loop = watching.watchLoop, loop.isActive {
            return loop.transcriberState.label
        }
        return "Idle"
    }

    /// Whether the live permission health check currently reports a problem.
    /// Hoisted out of the SwiftUI menu-bar body: resolving the
    /// `permissions.health?.isHealthy == false` chain inline pushed that body's
    /// type-check over the 300 ms budget on slower CI runners. Reading it as a
    /// named `Bool` property keeps the body cheap.
    var hasPermissionProblem: Bool {
        permissions.health?.isHealthy == false
    }

    /// Single-member accessors that keep the menu-bar body's type-check cheap.
    /// Reading `pipeline.queue.…` directly in that body adds a member-resolution
    /// layer per use that pushed its type-check over budget on slower CI runners
    /// (the same footgun `hasPermissionProblem` / `micSilentOverlay` address).
    /// The body reads these named props instead; the chains resolve here.
    var pipelineQueue: PipelineQueue {
        pipeline.queue
    }

    var hasPendingSpeakerNamingJobs: Bool {
        !pipeline.queue.pendingSpeakerNamingJobs.isEmpty
    }

    /// Whether the active loop is a manual recording (vs. auto-detect). Drives
    /// the menu-bar "Stop Recording" item; hoisted to a single-member accessor
    /// so the body reading it through `watching.watchLoop` stays cheap.
    ///
    /// Deliberately the loop-only predicate, not the controller's wider one.
    /// The menu item asks "is there a recording I can stop", and during a
    /// manual start that has registered but not yet built its loop the honest
    /// answer is no: `stopManualRecording()` would find no loop, stop nothing,
    /// and the recording would begin a moment later regardless. The wider
    /// predicate belongs to the automation API, which asks the different
    /// question of whether a manual recording owns *or is about to own* the
    /// loop; see `watchStatusDTO()`.
    var isManualRecording: Bool {
        watching.watchLoop?.isManualRecording == true
    }

    /// The browser whose consent prompt is open, for the menu-bar item that
    /// mirrors it. Hoisted for the same type-check-budget reason as
    /// `isManualRecording`.
    var pendingConsentApp: String? {
        watching.watchLoop?.pendingConsentApp
    }

    /// Answer the open consent prompt from the menu bar.
    func answerPendingConsent(granted: Bool) {
        watching.watchLoop?.answerParkedConsent(granted: granted)
    }

    /// Menu-bar **top-half** red tint: mic channel silent, OR both channels
    /// silent (`recordingSilentActive` paints both halves). Hoisted out of the
    /// menu-bar body for the same type-check-budget reason as
    /// `hasPermissionProblem` — reading two `channelHealth.*` flags through the
    /// sub-controller inline is more than the body can afford on slow CI.
    var micSilentOverlay: Bool {
        channelHealth.micSilentOverlay && !isMicMuted
    }

    /// Menu-bar **bottom-half** red tint: app-audio channel silent, OR both
    /// channels silent. See `micSilentOverlay`.
    var appSilentOverlay: Bool {
        channelHealth.appSilentOverlay
    }

    // Internal (not private): also formats `postedAt` in the RPC snapshot
    // extension (AppState+RPC.swift), where file-private wouldn't reach.
    static let isoFormatter = ISO8601DateFormatter()

    var currentStatus: TranscriberStatus? {
        guard let loop = watching.watchLoop, loop.isActive else { return nil }

        let meeting: MeetingInfo? = if let manual = loop.manualRecordingInfo {
            MeetingInfo(
                app: manual.appName,
                title: manual.title,
                pid: manual.pid.map(Int.init),
            )
        } else {
            loop.currentMeeting.map { meeting in
                MeetingInfo(
                    app: meeting.pattern.appName,
                    title: meeting.windowTitle,
                    pid: Int(meeting.windowPID),
                )
            }
        }

        return TranscriberStatus(
            version: 1,
            timestamp: Self.isoFormatter.string(from: Date()),
            state: loop.transcriberState,
            detail: loop.detail,
            meeting: meeting,
            protocolPath: nil,
            error: loop.lastError,
            audioPath: nil,
            pid: Int(ProcessInfo.processInfo.processIdentifier),
        )
    }
}
