// swiftlint:disable file_length - at the 600-line cap before `import Detection` was added for
// the module cut; splitting the file is a move, which belongs in a change of its own.
import Audio
import Core
import Detection
import Foundation
import Observation
import Pipeline

// MARK: - WatchingController

/// Owns the watching / recording lifecycle: the active `WatchLoop`, the
/// auto-detect toggle, manual recording start/stop, the per-recording recorder
/// factory (which installs live-transcription sinks), and the state-change
/// handler that drives channel-health monitoring + error notifications.
///
/// Extracted from `AppState` as a concern-specific controller (see the AppState
/// god-class split). Unlike the earlier leaf controllers, watching is a hub: it
/// reaches across the already-extracted siblings — `pipeline` (to rebuild/ensure
/// the queue and pass it to the loop), `channelHealth` (start/stop on state
/// transitions), `permissions` (seed the loop's permission checker), and
/// `liveTranscription` (attach live sinks to each recorder). It holds those
/// siblings as direct references (not an `AppState` back-reference) since they
/// are all constructed before this controller in `AppState.init`.
///
/// Testability seams: `ensureMicAccess` + `makeDetector` are injectable (default
/// to the production `Permissions.ensureMicrophoneAccess` / `PowerAssertionDetector`)
/// so `toggleWatching` can be exercised without real TCC or IOKit. `syncEngines`
/// is wired post-init via `activate(syncEngines:)`: it bridges to
/// `EngineController.syncEngineSettings()` (held by `AppState`, not injected
/// here as a sibling) and the closure must capture `self` after stored-property
/// init — the same post-init wiring idiom the other controllers use.
@Observable
@MainActor
final class WatchingController {
    var watchLoop: WatchLoop? {
        didSet {
            if let watchLoop { adopt(watchLoop) }
            syncMicMuteHotkey()
        }
    }

    /// Registered only while a recording can be muted; otherwise the keys reach the frontmost app.
    let micMuteHotkeyRegistrar: any HotkeyRegistering

    /// Non-nil while `toggleWatching`'s async start is in flight — it awaits mic
    /// access before `watchLoop` is assigned, so without this a second toggle in
    /// that window would launch a duplicate start. Cleared when the start task
    /// finishes.
    private var startTask: Task<Void, Never>?

    /// See `defaultStartJoinTimeout`.
    private let startJoinTimeout: Duration

    /// What `startJoinTimeout` is measured on. The continuous clock in
    /// production; a test passes one it advances itself, so it can let the
    /// bound pass at a point it chooses instead of timing a real wait.
    private let joinClock: any Clock<Duration>

    /// Set while `startManualRecording` is in flight, i.e. from the call until
    /// `watchLoop` holds the manual loop. `startTask`'s counterpart for the
    /// manual path, so `isManualRecording` covers the window before the loop
    /// exists.
    var manualStartTask: Task<ManualRecordingStartResult, Never>?

    /// Set by a manual start that ended meeting watching, for the loop that
    /// brings it back; see `WatchingController+Resume`.
    var watchingToRestore: WatchingToRestore?

    /// The calls running when the user stopped the last manual recording, for
    /// watching asked for only after that.
    var callsAtStop: WatchingToRestore?

    /// Set by `finishForQuit`: a start parked on a permission prompt gives up.
    var isQuitting = false

    /// Shared by every loop built here; see `WatchingController+Quit`.
    let unfinishedRecordingWork = UnfinishedWork()
    /// Every loop `watchLoop` has held that is still alive (weakly); see
    /// `WatchingController+Quit`.
    let builtLoops = NSHashTable<WatchLoop>.weakObjects()

    let settings: AppSettings
    let notifier: any AppNotifying
    let pipeline: PipelineController
    let channelHealth: ChannelHealthController
    let recordingSpace: RecordingSpaceMonitor
    private let permissions: PermissionsController
    let liveTranscription: LiveTranscriptionCoordinator

    /// Test seam for `startCaptionFlush()`; nil flushes `liveTranscription`.
    let captionFlushOverride: (@MainActor () -> Void)?

    /// Asks for microphone access and returns the answer, which
    /// `askForMicrophone` stores in the permission health. Injectable so tests
    /// skip the real TCC prompt.
    private let ensureMicAccess: () async -> Bool

    /// Screen-Recording request, fired at watch start. Injectable so tests skip
    /// the real TCC prompt.
    ///
    /// Asking is what registers the app in the Screen Recording list at all —
    /// preflighting never does — and until it is listed there is nothing for
    /// the user to switch on. It sits here, next to the microphone gate, rather
    /// than in the health check: that runs on every activation, so the request
    /// would keep arriving while the user is trying to work, and a checker
    /// causing a system prompt is a side effect nothing can inject around.
    ///
    /// The result is ignored, like the microphone gate: the permission only
    /// improves the detected meeting's title (`PowerAssertionDetector` falls
    /// back to a placeholder), so watching proceeds either way and the health
    /// check reports the state.
    private let requestScreenRecording: () -> Void

    /// Accessibility request, fired at watch start. Injectable so tests skip
    /// the real TCC prompt.
    ///
    /// Where the build can use the grant (`PermissionHealthCheck.accessibilityApplies`),
    /// `PermissionHealthCheck` reports a missing one as a problem, a red
    /// menu-bar badge plus a notification, because
    /// `ParticipantReader` needs it to read the Teams roster via
    /// `AXUIElementCreateApplication`. Without this call nothing ever showed the
    /// prompt, so the app diagnosed the problem but never offered the fix and
    /// the user had to find the Accessibility pane unaided.
    ///
    /// It belongs at watch start for the same reason the Screen-Recording
    /// request does: the health check runs on every activation, so prompting
    /// there would interrupt a user who is trying to work.
    ///
    /// Narrower than its two siblings on three axes, because full computer
    /// control is the most invasive grant on macOS and this one only enriches a
    /// recording. It fires only from something the user did, a start or turning
    /// Teams on while watching runs (`observeTeamsChoice`), since auto-watch
    /// otherwise raises a system alert three seconds after every launch with no
    /// click of any kind; only when `watchTeams` is on, since the roster read is
    /// the grant's sole consumer and is itself Teams-gated; and the production
    /// default does nothing in the sandboxed build, where
    /// `PermissionHealthCheck.accessibilityApplies` is false.
    ///
    /// The result is ignored, like the other two gates. Watching, capture and
    /// transcription all work without the grant, so a refusal must not block the
    /// start.
    private let requestAccessibility: () -> Void

    /// Meeting detector factory for the auto-detect path. Injectable so tests can
    /// supply a deterministic detector instead of the IOKit-backed
    /// `PowerAssertionDetector`.
    let makeDetector: () -> any MeetingDetecting

    /// Recorder factory, the `makeDetector` seam's counterpart for capture.
    ///
    /// Injectable so a test can assert that a start succeeded, or make one fail
    /// on demand, without opening the machine's real input device.
    /// `DualSourceRecorder` writes into `AppPaths.recordingsDir`, the production
    /// staging directory that orphan recovery scans, which is not somewhere a
    /// unit test may leave files. (It does start on the hosted CI runners, so
    /// this is about where the bytes land, not about whether capture works.)
    let makeRecorder: @MainActor () -> any RecordingProvider

    /// Called right before a recorder opens its devices, so a test recording that
    /// holds them closes first.
    var willOpenDevices: () -> Void = {}

    /// Engine-sync hook, wired by `activate`. Bridges to
    /// `EngineController.syncEngineSettings()`; nil until `activate` runs, in
    /// which case the up-front sync is skipped (EngineController's own reactive
    /// observer still keeps the engines in line).
    private var syncEngines: (() -> Void)?

    init(
        settings: AppSettings,
        notifier: any AppNotifying,
        pipeline: PipelineController,
        channelHealth: ChannelHealthController,
        permissions: PermissionsController,
        liveTranscription: LiveTranscriptionCoordinator,
        ensureMicAccess: @escaping () async -> Bool = { await Permissions.ensureMicrophoneAccess() },
        requestScreenRecording: @escaping () -> Void = { Permissions.ensureScreenRecordingAccess() },
        requestAccessibility: @escaping () -> Void = {
            if PermissionHealthCheck.accessibilityApplies {
                Permissions.ensureAccessibilityAccess()
            }
        },
        startJoinTimeout: Duration = WatchingController.defaultStartJoinTimeout,
        joinClock: any Clock<Duration> = ContinuousClock(),
        makeDetector: (() -> any MeetingDetecting)? = nil,
        makeRecorder: @escaping @MainActor () -> any RecordingProvider = { DualSourceRecorder() },
        captionFlushOverride: (@MainActor () -> Void)? = nil,
        micMuteHotkeyRegistrar: any HotkeyRegistering = GlobalHotkeyRegistrar(),
        recordingSpace: RecordingSpaceMonitor? = nil,
    ) {
        self.micMuteHotkeyRegistrar = micMuteHotkeyRegistrar
        self.settings = settings
        self.notifier = notifier
        self.pipeline = pipeline
        self.channelHealth = channelHealth
        self.recordingSpace = recordingSpace ?? RecordingSpaceMonitor(
            notifier: notifier,
            outputFolder: { [settings] in
                .init(bookmark: settings.customOutputDirBookmark, standIn: settings.defaultOutputDir)
            },
            recordOnly: { [settings] in settings.recordOnly },
            read: pipeline.queueEnvironment.readDiskSpace,
        )
        self.permissions = permissions
        self.liveTranscription = liveTranscription
        self.captionFlushOverride = captionFlushOverride
        self.ensureMicAccess = ensureMicAccess
        self.requestScreenRecording = requestScreenRecording
        self.requestAccessibility = requestAccessibility
        self.startJoinTimeout = startJoinTimeout
        self.joinClock = joinClock
        self.makeRecorder = makeRecorder
        // Tests inject a deterministic detector; production defaults to one
        // filtered by the "Apps to Watch" toggles, which it reads on every poll.
        self.makeDetector = makeDetector ?? { [settings] in
            Self.defaultDetector(settings: settings)
        }
        observeTeamsChoice(wasOn: settings.watchTeams)
        channelHealth.screenRecordingIsOn = { [permissions] in permissions.health?.screenRecording == .healthy }
        channelHealth.onAppAudioHeard = { [permissions] in permissions.noteAppAudioHeard() }
        // See `PipelineController.onQueueReplaced`.
        pipeline.onQueueReplaced = { [weak self] queue in
            self?.builtLoops.allObjects.forEach { $0.pipelineQueue = queue }
        }
    }

    /// Wire the engine-sync hook. Called once from `AppState.init` after its
    /// stored-property init, where the `[weak self]` AppState closure is valid.
    func activate(syncEngines: @escaping () -> Void) {
        self.syncEngines = syncEngines
    }

    // MARK: - Derived

    /// Caption flushes still running; ASR stays loaded while any is. Written only
    /// by `flushLiveTranscriptionAfterRecording()` (WatchingController+CaptionFlush).
    var captionFlushesInFlight = 0

    // MARK: - Start / Stop

    /// - Parameter userInitiated: True for a deliberate Start/Stop press, which
    ///   is the one moment where asking for an optional permission is warranted.
    ///   The auto-watch path passes false so an unattended launch raises no
    ///   system alert — including on the e2e runners, which force auto-watch on
    ///   and where a stray dialog can swallow the keystroke a lane sends.
    func toggleWatching(userInitiated: Bool = true) {
        if let loop = watchLoop, loop.isActive {
            // Refuse only for a *manual* loop. Stopping a live auto loop is safe
            // even while a manual start is registered, and the order matters:
            // between registration and the manual task stopping that loop
            // itself, a blanket refusal would turn a stop into an instant
            // `.failed` — a 503 the docs describe as "did not settle within 20
            // seconds" — and silently no-op the menu-bar toggle.
            guard !loop.isManualRecording else { return }
            loop.stop()
            watchLoop = nil
        } else {
            guard !isManualRecording else { return }
            // The start is async — mic access is awaited before `watchLoop` is
            // assigned — so a second toggle in that window would otherwise launch
            // a duplicate WatchLoop and rebuild the queue twice. Ignore it while
            // a start is already in flight.
            guard startTask == nil else { return }
            startTask = Task { @MainActor in
                defer { startTask = nil }
                await requestStartPermissions(userInitiated: userInitiated)

                // A manual start can register while this task is parked on the
                // permission gate, and nothing below re-checks. Whichever side
                // assigned `watchLoop` last would win and orphan the other loop
                // — still running, with no reference left to stop it. Bailing
                // here rather than at the assignment also keeps `pipeline.rebuild()`
                // from replacing the queue the manual loop is already wired to.
                // Nothing leaks: `loop.start()` has not run, so there is no
                // self-retaining watch task yet.
                guard !isManualRecording, !isQuitting else { return }

                guard await waitForStoppedLoopsBeforeRebuild() else { return }

                syncEngines?()
                pipeline.rebuild()

                let loop = WatchLoop(
                    detector: makeDetector(),
                    recorderFactory: makeRecorderFactory(),
                    pipelineQueue: pipeline.queue,
                    pollInterval: settings.pollInterval,
                    endGracePeriod: settings.endGrace,
                    noMic: { [settings] in settings.noMic },
                    micDeviceUID: { [settings] in settings.micDeviceUIDOrNil },
                    verboseDiagnostics: { [settings] in settings.verboseDiagnostics },
                    recordOnly: { [settings] in settings.recordOnly },
                    // Decided per write, not per poll: the loop calls this once
                    // when a record-only recording is persisted, so a folder that
                    // cannot be reached is reported there (see the resolver).
                    recordOnlyDestination: { [pipeline] in await pipeline.recordOnlyDestination() },
                    notifier: notifier,
                    denyListStore: ConsentDenyListStore(settings: settings),
                    unfinishedWork: unfinishedRecordingWork,
                )

                attachStateChangeHandler(to: loop, isManual: false)

                if let health = permissions.health {
                    loop.permissionChecker = { health }
                }

                watchLoop = loop
                loop.start(knowing: handOverWatchingToRestore(to: loop))
            }
        }
    }

    /// The permissions a watch start asks for, in the order the user meets
    /// them. Only the mic gate is awaited, because capture cannot begin without
    /// it; the other two register the app in their System Settings pane and are
    /// reported by `PermissionHealthCheck` afterwards, so a refusal delays
    /// nothing here.
    ///
    /// - Parameter userInitiated: see `toggleWatching`.
    private func requestStartPermissions(userInitiated: Bool) async {
        if await askForMicrophone().isJustRefused {
            notifier.notify(
                title: "Microphone Off",
                body: "Microphone access was refused, so meetings are recorded without your side. "
                    + "Allow it in System Settings → Privacy & Security → Microphone.",
            )
        }
        requestScreenRecording()
        if userInitiated, settings.watchTeams {
            requestAccessibility()
        }
    }

    /// Turning Teams on while watching runs, or is about to, asks for
    /// Accessibility as a start with Teams on does.
    private func observeTeamsChoice(wasOn: Bool) {
        withObservationTracking {
            _ = settings.watchTeams
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let isOn = settings.watchTeams
                if isOn, !wasOn, isWatching || startTask != nil { requestAccessibility() }
                observeTeamsChoice(wasOn: isOn)
            }
        }
    }

    /// Ask for the microphone and let the permission state know the answer: the
    /// health check ran before it and nothing else would correct it until the
    /// next activation. `isJustRefused` for a refusal that is news.
    ///
    /// Not with "No microphone": the start does without it and says nothing, so
    /// a refusal stored here would be known without anyone having been told, and
    /// the next check, and the start after the setting is off, would stay silent.
    private func askForMicrophone() async -> (isGranted: Bool, isJustRefused: Bool) {
        let isGranted = await ensureMicAccess()
        return (isGranted, !settings.noMic && permissions.noteMicrophoneAnswer(granted: isGranted))
    }

    /// The one notice a manual recording starts with. Without access to the
    /// microphone it says so every time: nothing in the recording itself tells
    /// that one side is missing. Not with "No microphone", which is a choice.
    private func reportManualRecording(of request: ManualRecordingRequest, title: String, micIsGranted: Bool) {
        if case .app = request, !micIsGranted, !settings.noMic {
            notifier.notify(
                title: "Recording Without Microphone",
                body: "Recording: \(title). Your side is not recorded. "
                    + "Allow the microphone in System Settings → Privacy & Security → Microphone.",
            )
        } else {
            notifier.notify(title: "Manual Recording", body: "Recording: \(title)")
        }
    }

    // MARK: - Settling in-flight starts (shared by both control surfaces)

    /// How long a control call waits for an in-flight start before giving up.
    /// Generous against the ~2 s warm start, short enough that a wedged request
    /// still answers well inside a polling controller's patience. Injectable so
    /// a test can pin the give-up path without waiting it out.
    static let defaultStartJoinTimeout: Duration = .seconds(20)

    /// Join an in-flight start, giving up after `startJoinTimeout`. True when
    /// the start settled, false on expiry.
    ///
    /// The bound is the point. On a fresh install `toggleWatching` awaits
    /// `AVCaptureDevice.requestAccess`, which does not return until the dialog
    /// is answered — and on an `LSUIElement` app that dialog can sit unnoticed
    /// behind other windows. An unbounded join would hold the HTTP handler and
    /// its connection open for as long as the prompt is up, and because every
    /// verb joins the same task, each later POST would park and leak another
    /// connection.
    ///
    /// Polls `startTask` rather than racing `await startTask?.value` in a task
    /// group. Two things rule the group out: `Task.value` ignores cancellation,
    /// so the losing child keeps waiting, and a group awaits every child before
    /// it returns — the join would outlive its own timeout. Giving up must also
    /// not cancel the start itself, which is a user action already in progress.
    ///
    func joinStart() async -> Bool {
        await join(within: startJoinTimeout) { self.startTask != nil } != nil
    }

    /// Bounded wait for the manual start alone, for a caller that just launched
    /// one and has to answer for how it went.
    ///
    /// The task parks on the microphone TCC prompt, which on a menu-bar app can
    /// sit unanswered behind other windows for as long as nobody looks. Awaiting
    /// its value directly would hold an HTTP handler and its connection open for
    /// exactly that long — the leak `joinStart` above exists to prevent. The task
    /// clears `manualStartTask` once it has its result, so polling that is polling
    /// its completion, and giving up here does not cancel a start the user may
    /// still be about to answer.
    ///
    /// `limit` is what `joinStarts` left of the one bound a request has.
    func joinManualStart(within limit: Duration) async -> Bool {
        await join(within: limit) { self.manualStartTask != nil } != nil
    }

    /// Settle *both* in-flight starts, auto and manual, under one deadline.
    ///
    /// `/v1/record` waits for a quiet moment before deciding what a request
    /// means: reading the loop mid-launch reports "nothing is recording", and
    /// the start that follows would then be a second one.
    ///
    /// One predicate rather than two joins in sequence, for two reasons. The
    /// bound stays the 20 seconds the API documents instead of doubling to 40,
    /// which would put it above the client's own timeout and report a start that
    /// then succeeds as a failure. And it is the stricter question: waiting for
    /// one and then the other can watch the auto start finish, spend the second
    /// wait on the manual one, and return true while a fresh auto start is
    /// already in flight again.
    ///
    /// Returns what is left of the bound, for the start the request then
    /// launches itself (`joinManualStart`), or nil when they did not settle.
    func joinStarts() async -> Duration? {
        await join(within: startJoinTimeout) { self.startTask != nil || self.manualStartTask != nil }
    }

    /// Bounded wait for an in-flight start, shared by the joins. What is left
    /// of `limit` when it settled, nil on expiry or cancellation. See
    /// `joinStart` for why the bound and the polling shape are what they are.
    private func join(within limit: Duration, while inFlight: () -> Bool) async -> Duration? {
        // Opens the existential so the deadline is an instant of that clock.
        func wait(on clock: some Clock<Duration>) async -> Duration? {
            let deadline = clock.now.advanced(by: limit)
            while inFlight() {
                if Task.isCancelled { return nil }
                if clock.now >= deadline { return nil }
                try? await clock.sleep(for: Self.joinPollInterval)
            }
            return clock.now.duration(to: deadline)
        }
        return await wait(on: joinClock)
    }

    /// How often a join rechecks whether the start it waits for has settled.
    static let joinPollInterval: Duration = .milliseconds(50)

    // MARK: - Manual recording

    func startManualRecording(pid: pid_t, appName: String, title: String) {
        beginManualRecording(.app(pid: pid, appName: appName, title: title))
    }

    /// Record the system microphone with no app audio, for a meeting happening
    /// in the room (issue #633). Same ownership rules as the app path.
    ///
    /// Refused outright while "No microphone (app audio only)" is set. The menu
    /// disables the item for the same reason, but a disabled control cannot be
    /// the enforcement: every other entry point onto this path (the automation
    /// API, a future shortcut) would otherwise record the one thing that setting
    /// exists to keep off tape, with no compile error and nothing failing.
    func startMicrophoneRecording() {
        guard !refusedByNoMicSetting(.microphone) else { return }
        beginManualRecording(.microphone)
    }

    /// Whether No microphone rules `request` out, telling the user when it does.
    private func refusedByNoMicSetting(_ request: ManualRecordingRequest) -> Bool {
        guard case .microphone = request, settings.noMic else { return false }
        notifier.notify(
            title: "Microphone Recording Refused",
            body: MicrophoneRecordingAvailability.blockedByNoMicSetting.disabledReason ?? "",
        )
        return true
    }

    /// Start a manual recording, or refuse. Returns the start's task so a caller
    /// that has to answer for the outcome can await it; nil means one of the two
    /// ownership guards below refused before anything began.
    @discardableResult
    func beginManualRecording(
        _ request: ManualRecordingRequest,
    ) -> Task<ManualRecordingStartResult, Never>? {
        // `toggleWatching`'s counterpart. The correctness added here rests on
        // `manualStartTask` being accurate, and without this a second start
        // replaces the field while the first is still in flight, whose `defer`
        // then clears the second's registration and reopens the window.
        guard manualStartTask == nil else { return nil }
        // Refuse while one is already recording. Without this the assignment
        // below replaces `watchLoop` without stopping the live loop, so its
        // recording is never enqueued while its recorder keeps capturing,
        // retained by its own monitor task and reachable by nothing (#624).
        // The picker disables Start for the same reason, but it cannot be the
        // enforcement: a recording can begin between opening it and pressing.
        guard watchLoop?.isManualRecording != true else { return nil }
        // A watch start still waiting for the microphone's answer gives way to
        // this one, so it is ended by it just like a running loop.
        watchingToRestore = startTask == nil ? nil : watchingToRestore ?? WatchingToRestore()
        callsAtStop = nil
        let task = Task { @MainActor in
            let result = await performManualRecording(request)
            manualStartTask = nil
            await restoreWatching(after: result)
            return result
        }
        // Assigned after construction, not inline: the body is `@MainActor` and
        // so is this, so it cannot run before we return, and the field is set
        // for the whole window either way.
        manualStartTask = task
        return task
    }

    /// Body of `beginManualRecording`, split out so the task closure stays a
    /// two-liner and the work is readable on its own.
    private func performManualRecording(
        _ request: ManualRecordingRequest,
    ) async -> ManualRecordingStartResult {
        // Settle an auto start before reading `watchLoop`. Mid-flight it is
        // still nil, so the stop below would find nothing and the auto task
        // would later assign over the manual loop, orphaning a live recording
        // with no way to stop it.
        _ = await joinStart()

        // Stop auto-watch if active
        if let loop = watchLoop, loop.isActive, !loop.isManualRecording {
            // Re-checked here, and not only wherever the caller checked it: that
            // check ran before this task was scheduled, and the poll loop can
            // have entered a meeting in the meantime. Stopping the loop then
            // truncates a recording in progress, which is the loss #624 was
            // about, reachable from the app picker (its window outlives the
            // state it was opened in) and from the automation API alike.
            guard Self.mayTakeOverLoop(in: loop.state) else {
                notifier.notify(
                    title: "Recording Refused",
                    body: "A meeting is already being recorded",
                )
                return .blockedByActiveRecording
            }
            watchingToRestore = WatchingToRestore(stoppedLoop: loop, callsLeftAlone: loop.callsLeftAlone)
            loop.stop()
            loop.followAnsweredCalls()
            watchLoop = nil
        }

        // A microphone recording is refused by the gate inside the loop, which
        // reads the health below.
        let micIsGranted = await askForMicrophone().isGranted
        guard !isQuitting else { return .failed }
        // The callers checked this before the wait; No microphone may have been
        // picked while the permission dialog was open.
        if refusedByNoMicSetting(request) { return .permissionRefused }

        pipeline.ensureQueue()

        // Manual recording never polls the detector, so WatchLoop's default
        // (unfiltered) detector here is inert, and so is the consent gate
        // that hangs off it: no detection means no prompt, hence no deny
        // list to consult, hence the default in-memory store. If this path
        // ever gains auto-detection, route it through `makeDetector()` like
        // toggleWatching so the "Apps to Watch" filter still applies, and
        // pass `denyListStore:` so a "Never for this app" is honoured here
        // too.
        let loop = WatchLoop(
            recorderFactory: makeRecorderFactory(),
            pipelineQueue: pipeline.queue,
            pollInterval: settings.pollInterval,
            noMic: { [settings] in settings.noMic || !micIsGranted },
            micDeviceUID: { [settings] in settings.micDeviceUIDOrNil },
            verboseDiagnostics: { [settings] in settings.verboseDiagnostics },
            recordOnly: { [settings] in settings.recordOnly },
            // Same seam as the auto-watch loop above: per write, through the
            // shared resolver.
            recordOnlyDestination: { [pipeline] in await pipeline.recordOnlyDestination() },
            notifier: notifier,
            unfinishedWork: unfinishedRecordingWork,
        )
        watchLoop = loop

        // Wire channel-health monitoring + error notification on state
        // transitions — same hook the auto-detect path installs, so the
        // red-tint indicator and asymmetric-silence notification work
        // for manual recordings too.
        attachStateChangeHandler(to: loop, isManual: true)

        // The stored result, or the launch check that is still out, instead of
        // a second one that would hold the recording up for as long again.
        loop.permissionChecker = { [permissions] in await permissions.healthForStart() }
        loop.appAudioWasHeard = { [permissions] in permissions.appAudioWasHeard }

        do {
            switch request {
            case let .app(pid, appName, title):
                try await loop.startManualRecording(pid: pid, appName: appName, title: title)

            case .microphone:
                try await loop.startMicrophoneRecording()
            }
            // Read the title back off the loop rather than re-deriving it here:
            // the loop stamps it into `manualRecordingInfo`, and that is the
            // same value the job and the record-only sidecar get, so the
            // notification cannot end up naming the recording something else.
            reportManualRecording(of: request, title: loop.manualRecordingInfo?.title ?? "", micIsGranted: micIsGranted)
            return .started
        } catch is CancellationError {
            watchLoop = nil // a quit began while the recorder was built: not an error
            return .failed
        } catch {
            notifier.notify(title: "Recording Not Started", body: error.localizedDescription)
            watchLoop = nil
            // The permission arm is told apart by the error the gate raises, not
            // by re-asking the health check here: only the loop knows which
            // source it was about to record, and the whole point of that gate is
            // that the answer differs per source.
            guard let recorderError = error as? RecorderError,
                  case .permissionDenied = recorderError
            else { return .failed }
            return .permissionRefused
        }
    }

    /// Returns once the recording is enqueued. The loop is held until then, so
    /// the menu and `/v1` go on showing the recording while it mixes.
    func stopManualRecording() async {
        let loop = watchLoop
        leaveRunningCallsAlone()
        await loop?.stopManualRecording()
        if watchLoop === loop { watchLoop = nil }
    }

    // MARK: - State-change handler

    /// Attaches the state-change callback that drives channel-health monitoring
    /// and post-`.error` notifications. Shared between the auto-detect path
    /// (`toggleWatching`) and the manual-recording path (`startManualRecording`)
    /// so the red-tint indicator + asymmetric-silence notification fire in both.
    /// Only the auto-detect path notifies "Meeting Detected" here, since a manual
    /// recording emits its own start notification, and only the end of a manual
    /// recording puts watching back.
    private func attachStateChangeHandler(to loop: WatchLoop, isManual: Bool) {
        loop.onStateChange = { [weak self, weak loop, notifier] oldState, newState, cause in
            // Leaving `.recording` (natural meeting end, manual stop, or
            // mid-recording cancel — all route through this transition) is the
            // unified stop signal for both the auto-detect and manual paths.
            // Flush the live pipeline here so the pending tail utterance is
            // committed before the next recording's prepareForNextRecording() clears state. The
            // flush runs after `recorder.stop()` (WatchLoop stops the recorder
            // before this transition fires); the buffered tail lives in the
            // streaming actors, not the recorder, so it survives the stop.
            if oldState == .recording, cause != .callSplit {
                self?.startCaptionFlush()
            }
            if newState == .error, let err = loop?.lastError {
                notifier.notify(title: "Recording Failed", body: err)
            }
            // A loop Stop Watching let go of still changes state when its mix
            // ends, maybe during a newer recording: the monitor is not its own.
            guard let self, let loop, self.watchLoop === loop else { return }
            switch newState {
            case .recording:
                if !isManual, let meeting = loop.currentMeeting {
                    notifier.notify(
                        title: "Meeting Detected",
                        body: "Recording: \(meeting.windowTitle)",
                    )
                }
                // No source means no live recording, so there are no channels to
                // watch and starting the monitor would only assume a topology.
                if let source = loop.activeRecordingSource {
                    recordingSpace.start(channels: source.capturedChannels) { [weak self] in
                        self?.watchLoop?.activeRecorder != nil
                    }
                    channelHealth.start(
                        source: source, isCallMissing: { [weak self] in self?.watchLoop?.isCallMissing == true },
                        recorderProvider: { [weak self] in self?.watchLoop?.activeRecorder },
                    )
                }

            default:
                recordingSpace.stop()
                channelHealth.stop()
                if isManual { manualRecordingEnded() }
            }
        }
    }
}
