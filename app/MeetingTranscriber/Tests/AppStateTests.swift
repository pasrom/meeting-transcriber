@testable import Audio
@testable import Automation
@testable import Core

// swiftlint:disable file_length
@testable import MeetingTranscriber
@testable import Pipeline
@testable import ProtocolGen
@testable import SpeechProcessing
import XCTest

@MainActor
final class AppStateTests: XCTestCase { // swiftlint:disable:this type_body_length
    // swiftlint:disable:previous balanced_xctest_lifecycle
    // swiftlint:disable implicitly_unwrapped_optional
    private var testLogDir: URL!
    /// Settings over a per-test `UserDefaults` suite, never `.standard`: the
    /// test host's real domain is shared with every other run on the machine.
    private var settings: AppSettings!
    // swiftlint:enable implicitly_unwrapped_optional

    override func setUp() async throws {
        try await super.setUp()
        // Per-test isolated logDir for the PipelineQueue snapshot file.
        // Without it, concurrent test methods (xctest spawns a subprocess
        // per method under `--parallel`) race on the production
        // `AppPaths.ipcDir/pipeline_queue.json`, leaking jobs across
        // tests as `count == 2` where `count == 1` is expected.
        testLogDir = try makeTempDirectory(prefix: "AppStateTests")
        let suite = "AppStateTests-\(getpid())-\(UUID().uuidString)"
        settings = try AppSettings(
            defaults: XCTUnwrap(DefaultsSuite.open(suite)),
            defaultOutputDir: testLogDir.appendingPathComponent("output", isDirectory: true),
        )
        addTeardownBlock { DefaultsSuite.remove(suite) }
    }

    // MARK: - Helpers

    /// An `AppState` over this test's own settings and folders. With the
    /// defaults, its pipeline would build queues on the installed app's logs,
    /// snapshot and recordings folder, and its settings would read and write
    /// the test host's real `UserDefaults` domain.
    /// `queue:` is the queue the pipeline controller starts with, injected
    /// through the environment rather than assigned afterwards.
    private func makeAppState(
        notifier: any AppNotifying = SilentNotifier(),
        logDir: URL? = nil,
        queue: PipelineQueue? = nil,
        permissionHooks: PermissionHooks = .standIn(),
    ) -> AppState {
        let logs: URL = logDir ?? testLogDir
        return AppState(
            pipelineEnvironment: IsolatedQueueEnvironment.make(logDir: logs, initialQueue: queue),
            settings: settings,
            notifier: notifier,
            permissionHooks: permissionHooks,
        )
    }

    private func makeState() -> (AppState, RecordingNotifier) {
        let notifier = RecordingNotifier()
        // A PipelineQueue with mocks + the per-test isolated logDir. The
        // engine != nil arm short-circuits `pipeline.ensureQueue()` so it is
        // not replaced with one wired to the real engine on the first
        // `enqueueFiles` call.
        let state = makeAppState(notifier: notifier, queue: PipelineQueue(
            engine: MockEngine(),
            diarizationFactory: { MockDiarization() },
            protocolGeneratorFactory: { MockProtocolGen() },
            outputDir: testLogDir,
            logDir: testLogDir,
        ))
        return (state, notifier)
    }

    /// AppState with a caller-provided logDir. Use when a test wants to
    /// inspect snapshot contents at a known path; otherwise prefer
    /// `makeState()` which uses the per-test isolated `testLogDir`.
    private func makeIsolatedState(logDir: URL) -> (AppState, RecordingNotifier) {
        let notifier = RecordingNotifier()
        let state = makeAppState(notifier: notifier, logDir: logDir)
        return (state, notifier)
    }

    private func makeJob(title: String = "Sprint Review") -> PipelineJob {
        PipelineJob(
            meetingTitle: title,
            appName: "TestApp",
            mixPath: URL(fileURLWithPath: "/tmp/mix.wav"),
            appPath: nil,
            micPath: nil,
            micDelay: 0,
        )
    }

    // MARK: - Default State

    func testIsWatchingFalseWhenNoWatchLoop() {
        let (state, _) = makeState()
        XCTAssertFalse(state.isWatching)
    }

    func testCurrentStateLabelIdleByDefault() {
        let (state, _) = makeState()
        XCTAssertEqual(state.currentStateLabel, "Idle")
    }

    func testCurrentBadgeInactiveByDefault() {
        let (state, _) = makeState()
        XCTAssertEqual(state.currentBadge, .inactive)
    }

    func testCurrentStatusNilWhenNoWatchLoop() {
        let (state, _) = makeState()
        XCTAssertNil(state.currentStatus)
    }

    // MARK: - isWatching

    func testIsWatchingTrueWhenLoopActiveNotManual() {
        let (state, _) = makeState()
        let (loop, _) = makeTestWatchLoop()
        state.watching.watchLoop = loop
        loop.start()
        defer { loop.stop() }
        XCTAssertTrue(state.isWatching)
    }

    func testIsWatchingFalseWhenLoopNotStarted() {
        let (state, _) = makeState()
        let (loop, _) = makeTestWatchLoop()
        state.watching.watchLoop = loop
        // loop not started → isActive == false
        XCTAssertFalse(state.isWatching)
    }

    func testIsWatchingFalseWhenManualRecording() async throws {
        let (state, _) = makeState()
        let (loop, _) = makeTestWatchLoop()
        state.watching.watchLoop = loop
        try await loop.startManualRecording(pid: 1234, appName: "Chrome", title: "Meeting")
        defer { loop.stop() }
        XCTAssertFalse(state.isWatching)
    }

    // MARK: - Mic mute

    func testMicMuteToggleIsNilWithoutAMutableRecording() {
        let (state, _) = makeState()
        XCTAssertNil(state.micMuteToggle)
        state.watching.watchLoop = makeTestWatchLoop().0
        XCTAssertNil(state.micMuteToggle)
    }

    func testMicMuteToggleMutesTheRecording() async throws {
        let (state, _) = makeState()
        let (loop, recorder) = makeTestWatchLoop()
        recorder.canMuteMic = true
        state.watching.watchLoop = loop
        try await loop.startManualRecording(pid: getpid(), appName: "Chrome", title: "Meeting")
        defer { loop.stop() }

        try XCTUnwrap(state.micMuteToggle)()
        XCTAssertTrue(recorder.isMicMuted)
        XCTAssertTrue(state.isMicMuted)
    }

    func testMicMuteShortcutFollowsTheSetting() {
        let (state, _) = makeState()
        XCTAssertNil(state.micMuteShortcut)
        state.settings.micMuteHotkey = GlobalHotkey(keyCode: 46, modifiers: [.control, .option], characters: "m")
        XCTAssertEqual(state.micMuteShortcut?.modifiers, [.control, .option])
    }

    // MARK: - currentStateLabel

    func testCurrentStateLabelWatchingWhenLoopActive() {
        let (state, _) = makeState()
        let (loop, _) = makeTestWatchLoop()
        state.watching.watchLoop = loop
        loop.start()
        defer { loop.stop() }
        XCTAssertEqual(state.currentStateLabel, "Watching for Meetings...")
    }

    func testCurrentStateLabelRecordingWhenManualRecording() async throws {
        let (state, _) = makeState()
        let (loop, _) = makeTestWatchLoop()
        state.watching.watchLoop = loop
        try await loop.startManualRecording(pid: 1234, appName: "Chrome", title: "Meeting")
        defer { loop.stop() }
        XCTAssertEqual(state.currentStateLabel, "Recording")
    }

    func testCurrentStateLabelIdleWhenLoopStopped() {
        let (state, _) = makeState()
        let (loop, _) = makeTestWatchLoop()
        state.watching.watchLoop = loop
        loop.start()
        loop.stop()
        state.watching.watchLoop = nil
        XCTAssertEqual(state.currentStateLabel, "Idle")
    }

    // MARK: - currentStatus

    func testCurrentStatusNilWhenLoopNotStarted() {
        let (state, _) = makeState()
        let (loop, _) = makeTestWatchLoop()
        state.watching.watchLoop = loop
        XCTAssertNil(state.currentStatus)
    }

    func testCurrentStatusNotNilWhenLoopActive() {
        let (state, _) = makeState()
        let (loop, _) = makeTestWatchLoop()
        state.watching.watchLoop = loop
        loop.start()
        defer { loop.stop() }
        XCTAssertNotNil(state.currentStatus)
    }

    func testCurrentStatusStateMatchesLoopTranscriberState() {
        let (state, _) = makeState()
        let (loop, _) = makeTestWatchLoop()
        state.watching.watchLoop = loop
        loop.start()
        defer { loop.stop() }
        XCTAssertEqual(state.currentStatus?.state, .watching)
    }

    func testCurrentStatusDetailMatchesLoopDetail() {
        let (state, _) = makeState()
        let (loop, _) = makeTestWatchLoop()
        state.watching.watchLoop = loop
        loop.start()
        defer { loop.stop() }
        XCTAssertEqual(state.currentStatus?.detail, "Polling for meetings...")
    }

    func testCurrentStatusMeetingNilWhenNoActiveMeeting() {
        let (state, _) = makeState()
        let (loop, _) = makeTestWatchLoop()
        state.watching.watchLoop = loop
        loop.start()
        defer { loop.stop() }
        XCTAssertNil(state.currentStatus?.meeting)
    }

    func testCurrentStatusMeetingFromManualRecordingInfo() async throws {
        let (state, _) = makeState()
        let (loop, _) = makeTestWatchLoop()
        state.watching.watchLoop = loop
        try await loop.startManualRecording(pid: 42, appName: "Chrome", title: "Standup")
        defer { loop.stop() }
        let status = try XCTUnwrap(state.currentStatus)
        XCTAssertEqual(status.meeting?.app, "Chrome")
        XCTAssertEqual(status.meeting?.title, "Standup")
        XCTAssertEqual(status.meeting?.pid, 42)
    }

    // MARK: - Update check

    /// The releases it would offer are the Homebrew variant.
    func testOnlyTheHomebrewBuildChecksForUpdates() {
        let (state, _) = makeState()
        #if APPSTORE
            XCTAssertNil(state.updateChecker)
        #else
            XCTAssertNotNil(state.updateChecker)
        #endif
    }

    // MARK: - currentBadge integration

    func testCurrentBadgeUpdateAvailableWithNoActivity() throws {
        let (state, _) = makeState()
        let url = try XCTUnwrap(URL(string: "https://example.com"))
        let checker = UpdateChecker(provider: MockUpdateProvider())
        state.updateChecker = checker
        checker.availableUpdate = ReleaseInfo(
            tagName: "v9.9.9",
            name: "Test Release",
            prerelease: false,
            htmlURL: url,
            dmgURL: nil,
        )
        XCTAssertEqual(state.currentBadge, .updateAvailable)
    }

    func testCurrentBadgeRecordingWhenLoopRecording() async throws {
        let (state, _) = makeState()
        let (loop, _) = makeTestWatchLoop()
        state.watching.watchLoop = loop
        try await loop.startManualRecording(pid: 42, appName: "Chrome", title: "Meeting")
        defer { loop.stop() }
        XCTAssertEqual(state.currentBadge, .recording)
    }

    // MARK: - toggleWatching: stop path

    func testToggleWatchingStopsActiveLoop() {
        let (state, _) = makeState()
        let (loop, _) = makeTestWatchLoop()
        loop.start()
        state.watching.watchLoop = loop
        XCTAssertTrue(state.isWatching)

        state.watching.toggleWatching()

        XCTAssertNil(state.watching.watchLoop)
        XCTAssertFalse(state.isWatching)
    }

    func testToggleWatchingWhileManualRecordingIsNoOp() async throws {
        let (state, _) = makeState()
        let (loop, _) = makeTestWatchLoop()
        state.watching.watchLoop = loop
        try await loop.startManualRecording(pid: 1234, appName: "Chrome", title: "Meeting")
        defer { loop.stop() }

        state.watching.toggleWatching() // must be a no-op

        XCTAssertNotNil(state.watching.watchLoop)
        XCTAssertEqual(state.watching.watchLoop?.isManualRecording, true)
    }

    // MARK: - toggleWatching: start path (async)

    // toggleWatching() spawns a Task { @MainActor }; the tests poll with waitFor until it ran.

    func testToggleWatchingCreatesWatchLoop() async {
        let (state, _) = makeState()
        addTeardownBlock { state.watching.watchLoop?.stop() }

        state.watching.toggleWatching()
        await waitFor(state.watching.watchLoop != nil)

        XCTAssertNotNil(state.watching.watchLoop)
    }

    func testToggleWatchingMakesLoopActive() async {
        let (state, _) = makeState()
        addTeardownBlock { state.watching.watchLoop?.stop() }

        state.watching.toggleWatching(userInitiated: false)
        await waitFor(state.watching.watchLoop?.isActive == true)

        XCTAssertEqual(state.watching.watchLoop?.isActive, true)
    }

    /// Each hook reaches the controller that asks it, so that a test standing in
    /// for them stands in for all of them.
    func testThePermissionHooksAreTheOnesAsked() async {
        var asked: [String] = []
        let answer = HealthCheckResult(screenRecording: .denied, microphone: .noInputDevice)
        let state = makeAppState(permissionHooks: PermissionHooks(
            check: { _ in
                asked.append("check")
                return answer
            },
            checkScreenRecording: {
                asked.append("screen recording status")
                return .denied
            },
            hasInputDevice: {
                asked.append("input device")
                return false
            },
            ensureMicAccess: {
                asked.append("microphone")
                return true
            },
            requestScreenRecording: {
                asked.append("screen recording")
                return true
            },
            requestAccessibility: {
                asked.append("accessibility")
                return true
            },
        ))
        addTeardownBlock { state.watching.watchLoop?.stop() }

        await state.permissions.check()
        XCTAssertEqual(state.permissions.health, answer)
        _ = await state.permissions.healthForStart()
        state.permissions.noteAppAudioHeard()
        XCTAssertEqual(asked, ["check", "input device", "screen recording status"])

        asked = []
        state.watching.toggleWatching()
        await waitFor(state.watching.watchLoop != nil)
        XCTAssertEqual(asked, ["microphone", "screen recording", "accessibility"])
    }

    // MARK: - stopManualRecording

    func testStopManualRecordingClearsWatchLoop() async throws {
        let (state, _) = makeState()
        let (loop, _) = makeTestWatchLoop()
        state.watching.watchLoop = loop
        try await loop.startManualRecording(pid: 42, appName: "Chrome", title: "Meeting")

        await state.watching.stopManualRecording()

        XCTAssertNil(state.watching.watchLoop)
    }

    func testStopManualRecordingWhenNoLoopIsNoOp() async {
        let (state, _) = makeState()
        await state.watching.stopManualRecording() // must not crash
        XCTAssertNil(state.watching.watchLoop)
    }

    // MARK: - enqueueFiles

    func testEnqueueFilesSingleURL() {
        let (state, _) = makeState()
        let url = URL(fileURLWithPath: "/tmp/sprint-review.wav")

        state.pipeline.enqueueFiles([url])

        XCTAssertEqual(state.pipeline.queue.jobs.count, 1)
    }

    func testEnqueueFilesMultipleURLs() {
        let (state, _) = makeState()
        let urls = (1 ... 3).map { URL(fileURLWithPath: "/tmp/meeting-\($0).wav") }

        state.pipeline.enqueueFiles(urls)

        XCTAssertEqual(state.pipeline.queue.jobs.count, 3)
    }

    func testEnqueueFilesTitleFromLastPathComponent() {
        let (state, _) = makeState()
        let url = URL(fileURLWithPath: "/tmp/sprint-review.wav")

        state.pipeline.enqueueFiles([url])

        XCTAssertEqual(state.pipeline.queue.jobs[0].meetingTitle, "sprint-review")
    }

    func testEnqueueFilesAppNameIsFile() {
        let (state, _) = makeState()
        state.pipeline.enqueueFiles([URL(fileURLWithPath: "/tmp/meeting.wav")])
        XCTAssertEqual(state.pipeline.queue.jobs[0].appName, "File")
    }

    func testEnqueueFilesEmptyArrayIsNoOp() {
        let (state, _) = makeState()
        state.pipeline.enqueueFiles([])
        XCTAssertTrue(state.pipeline.queue.jobs.isEmpty)
    }

    func testEnqueueFilesCreatesJobsWithNilAudioPaths() {
        let (state, _) = makeState()
        state.pipeline.enqueueFiles([URL(fileURLWithPath: "/tmp/meeting.wav")])
        XCTAssertNil(state.pipeline.queue.jobs[0].appPath)
        XCTAssertNil(state.pipeline.queue.jobs[0].micPath)
    }

    func testEnqueueFilesPairsTripletAsOneDualTrackJob() {
        let (state, _) = makeState()
        let urls = [
            URL(fileURLWithPath: "/tmp/standup_app.wav"),
            URL(fileURLWithPath: "/tmp/standup_mic.wav"),
            URL(fileURLWithPath: "/tmp/standup_mix.wav"),
        ]

        state.pipeline.enqueueFiles(urls)

        XCTAssertEqual(state.pipeline.queue.jobs.count, 1)
        let job = state.pipeline.queue.jobs[0]
        XCTAssertEqual(job.mixPath?.lastPathComponent, "standup_mix.wav")
        XCTAssertEqual(job.appPath?.lastPathComponent, "standup_app.wav")
        XCTAssertEqual(job.micPath?.lastPathComponent, "standup_mic.wav")
    }

    func testEnqueueExistingFilesEmptyArrayReturnsZero() {
        let (state, _) = makeState()
        XCTAssertEqual(state.pipeline.enqueueExistingFiles([]), 0)
        XCTAssertTrue(state.pipeline.queue.jobs.isEmpty)
    }

    func testEnqueueExistingFilesAllMissingReturnsZeroAndDoesNotEnqueue() {
        let (state, _) = makeState()
        let urls = [
            URL(fileURLWithPath: "/tmp/never-exists-\(UUID().uuidString).wav"),
            URL(fileURLWithPath: "/tmp/also-missing-\(UUID().uuidString).wav"),
        ]
        XCTAssertEqual(state.pipeline.enqueueExistingFiles(urls), 0)
        XCTAssertTrue(state.pipeline.queue.jobs.isEmpty)
    }

    func testEnqueueExistingFilesPartialExistenceForwardsOnlyExisting() throws {
        let (state, _) = makeState()
        let tmpDir = try makeTempDirectory(prefix: "enqueue-existing")
        let existing = tmpDir.appendingPathComponent("present.wav")
        let missing = tmpDir.appendingPathComponent("absent.wav")
        try Data("RIFF".utf8).write(to: existing)

        let count = state.pipeline.enqueueExistingFiles([existing, missing])

        XCTAssertEqual(count, 1)
        XCTAssertEqual(state.pipeline.queue.jobs.count, 1)
        XCTAssertEqual(state.pipeline.queue.jobs[0].mixPath?.lastPathComponent, "present.wav")
    }

    /// A logs path that cannot be opened must not leave a half-started writer.
    /// The catch logs the failure and keeps `persistentLogStreamer` nil so a
    /// later start against a real folder can still run.
    func testStartingThePersistentLogAgainstAFilePathLeavesTheStreamerNil() throws {
        let state = makeAppState()
        let bogus = makeTempFile(suffix: "-not-a-logs-dir")
        try "not-a-directory".write(to: bogus, atomically: true, encoding: .utf8)
        let since = Date().addingTimeInterval(-1)

        state.startPersistentLogStreamer(in: bogus)

        XCTAssertNil(state.persistentLogStreamer)
        let messages = DiagnosticLogStore.shared.snapshot(since: since).map(\.message)
        XCTAssertTrue(
            messages.contains { $0.hasPrefix("persistent_log_writer_failed_to_start") },
            messages.joined(separator: "\n"),
        )

        let directory = try makeTempDirectory(prefix: "diagnostics-after-failure")
        state.startPersistentLogStreamer(in: directory)
        XCTAssertNotNil(state.persistentLogStreamer)
        state.stopPersistentLogStreamer()
    }

    #if !APPSTORE
        /// The persistent log writer writes the user's diagnostics folder, so
        /// it is the app's entry point that starts it, not `init`, which every
        /// test that needs an `AppState` runs.
        func testConstructionStartsNoPersistentLogStreamer() {
            let state = makeAppState()
            XCTAssertNil(state.persistentLogStreamer)
        }

        func testBuildDebugRPCServerReturnsWiredServer() {
            let (state, _) = makeState()
            // Exercises buildDebugRPCServer's wiring, including the /v1 automation
            // closures (enqueueReturningIDs + jobStatus). Construction does not
            // start a listener, so boundPort is nil until start() is called.
            let server = state.buildDebugRPCServer(token: "test-token", tokenFile: nil)
            XCTAssertNil(server.boundPort)
        }

        /// The token file handed to `buildDebugRPCServer` reaches the server, so
        /// the `AppState`-built server publishes its token where clients read it.
        func testBuildDebugRPCServerPublishesItsTokenToTheGivenFile() async throws {
            let (state, _) = makeState()
            let url = makeTempFile(suffix: "-rpc-token")
            // The server writes the file before it reports its port, so once
            // this returns the file must hold the token.
            _ = try await startWiredServer(state, token: "wired-token", tokenFile: url)
            XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "wired-token")
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTAssertEqual((attrs[.posixPermissions] as? Int) ?? -1, 0o600)
        }

        /// Boots the `AppState`-wired server on an OS-assigned port and returns
        /// its base URL. Shared by the socket tests around it.
        /// `DebugRPCServerIntegrationTests.startServer` cannot stand in: it
        /// builds a bare `DebugRPCServer`, and driving the `AppState`-built one
        /// is the whole point here.
        private func startWiredServer(
            _ state: AppState, token: String, tokenFile: URL?,
        ) async throws -> (server: DebugRPCServer, baseURL: URL) {
            let server = state.buildDebugRPCServer(token: token, tokenFile: tokenFile, port: 0)
            server.start()
            addTeardownBlock { await server.stop() }
            for _ in 0 ..< 50 {
                if let p = server.boundPort, let url = URL(string: "http://127.0.0.1:\(p)") {
                    return (server, url)
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw XCTestError(.timeoutWhileWaiting)
        }

        /// `/v1/captions` reaches the app's standalone captions: a `stop` while they
        /// are off is already satisfied (200), where an unwired server answers 503,
        /// and a `start` with no app chosen answers 412 with the reason.
        func testBuildDebugRPCServerWiresCaptions() async throws {
            let (state, _) = makeState()
            let token = "appstate-rpc-captions-token"
            let baseURL = try await startWiredServer(state, token: token, tokenFile: nil).baseURL
            var request = URLRequest(url: baseURL.appendingPathComponent("v1/captions"))
            request.httpMethod = "POST"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

            let (data, response) = try await URLSession.shared.upload(for: request, from: Data(#"{"action":"stop"}"#.utf8))

            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertFalse(try JSONDecoder().decode(CaptionsStatusDTO.self, from: data).on)

            let (startData, startResponse) = try await URLSession.shared.upload(for: request, from: Data(#"{"action":"start"}"#.utf8))
            XCTAssertEqual((startResponse as? HTTPURLResponse)?.statusCode, 412)
            let status = try JSONDecoder().decode(CaptionsStatusDTO.self, from: startData)
            XCTAssertFalse(status.on)
            XCTAssertEqual(status.failure, StandaloneCaptionsController.noAppChosenMessage)
        }

        /// End-to-end over a real socket: every /v1 closure buildDebugRPCServer
        /// wires (enqueueReturningIDs, jobStatus, namingStatus, confirmNaming,
        /// skipJobNaming) is exercised through the actual AppState → pipeline path.
        func testBuildDebugRPCServerServesV1OverSocket() async throws {
            let (state, _) = makeState()
            let token = "appstate-rpc-e2e-token"
            let baseURL = try await startWiredServer(state, token: token, tokenFile: nil).baseURL

            func send(_ method: String, _ path: String, body: Data? = nil) async throws -> Int {
                var req = URLRequest(url: baseURL.appendingPathComponent(path))
                req.httpMethod = method
                req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                req.httpBody = body
                if let body { let (_, r) = try await URLSession.shared.upload(for: req, from: body); return code(r) }
                let (_, r) = try await URLSession.shared.data(for: req)
                return code(r)
            }
            func code(_ r: URLResponse) -> Int {
                (r as? HTTPURLResponse)?.statusCode ?? 0
            }

            // Enqueue a real file through the AppState pipeline (enqueueReturningIDs).
            let tmp = testLogDir.appendingPathComponent("e2e.wav")
            try Data("RIFF".utf8).write(to: tmp)
            var enqReq = URLRequest(url: baseURL.appendingPathComponent("v1/jobs"))
            enqReq.httpMethod = "POST"
            enqReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let enqBody = Data(#"{"paths":["\#(tmp.path)"]}"#.utf8)
            let (enqData, enqResp) = try await URLSession.shared.upload(for: enqReq, from: enqBody)
            XCTAssertEqual(code(enqResp), 200)
            struct EnqueueResult: Decodable { let jobIDs: [String] }
            let jobID = try XCTUnwrap(try JSONDecoder().decode(EnqueueResult.self, from: enqData).jobIDs.first)

            // jobStatus closure: the just-enqueued job is live → 200.
            let statusCode = try await send("GET", "v1/jobs/\(jobID)")
            XCTAssertEqual(statusCode, 200)

            // The job exists but isn't awaiting naming, so the AppState closures
            // run and: GET naming has nothing to return (404), while the
            // state-changing confirm/skip are a conflict on a live job (409).
            let naming = try await send("GET", "v1/jobs/\(jobID)/naming")
            XCTAssertEqual(naming, 404)
            let confirm = try await send("POST", "v1/jobs/\(jobID)/naming", body: Data(#"{"mapping":{}}"#.utf8))
            XCTAssertEqual(confirm, 409)
            let skip = try await send("POST", "v1/jobs/\(jobID)/naming/skip")
            XCTAssertEqual(skip, 409)

            // transcribe closure (blocking one-call): maxWaitSeconds 0 leaves the
            // just-enqueued job in-flight at the deadline → 202, exercising the
            // AppState closure's delegation to pipeline.transcribeAndWait.
            let txFile = testLogDir.appendingPathComponent("e2e-transcribe.wav")
            try Data("RIFF".utf8).write(to: txFile)
            let txBody = Data(#"{"path":"\#(txFile.path)","maxWaitSeconds":0}"#.utf8)
            let tx = try await send("POST", "v1/transcribe", body: txBody)
            XCTAssertEqual(tx, 202)

            // watch closures: the route tests stub these, and `DebugRPCServer.init`
            // declares defaults for both, so deleting the wiring arguments at the
            // `AppState` call site still compiles and leaves those tests green.
            // Driving the real closures over the socket is what pins them.
            let watchGet = try await send("GET", "v1/watch")
            XCTAssertEqual(watchGet, 200)
            let watchBad = try await send("POST", "v1/watch", body: Data(#"{"action":"nope"}"#.utf8))
            XCTAssertEqual(watchBad, 400, "an unknown verb must not reach the controller")

            // `stop` while not watching is a satisfied request, and reaching
            // `.unchanged` proves the control closure ran rather than a default.
            var stopReq = URLRequest(url: baseURL.appendingPathComponent("v1/watch"))
            stopReq.httpMethod = "POST"
            stopReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let stopBody = Data(#"{"action":"stop"}"#.utf8)
            let (stopData, stopResp) = try await URLSession.shared.upload(for: stopReq, from: stopBody)
            XCTAssertEqual(code(stopResp), 200)
            let dto = try JSONDecoder().decode(WatchStatusDTO.self, from: stopData)
            XCTAssertFalse(dto.watching)
            XCTAssertFalse(dto.manualRecording)
        }

        /// The `/v1/record` half of the same job, in its own test because the one
        /// above is at the function-length cap.
        ///
        /// One assertion, deliberately. `DebugRPCServer.init` defaults the record
        /// closures, so deleting the wiring arguments at the `AppState` call site
        /// would still compile and leave every route test green — and a `stop`
        /// with nothing recording is the one call that tells the two apart, since
        /// the real closure answers 200 (`unchanged`) where the default answers
        /// `.failed`, which the route renders as 503. A `GET` would pass against
        /// the default too, and the 400 is decided by `JSONDecoder` before any
        /// closure is reached.
        func testBuildDebugRPCServerServesV1RecordOverSocket() async throws {
            let (state, _) = makeState()
            // A verdict the default `.notRecording` projection cannot produce,
            // so the body distinguishes the wired status closure from it just as
            // the 200 distinguishes the wired control closure from `.failed`.
            state.permissions.handle(HealthCheckResult(screenRecording: .healthy, microphone: .denied))
            let token = "appstate-rpc-record-token"
            let baseURL = try await startWiredServer(state, token: token, tokenFile: nil).baseURL

            var req = URLRequest(url: baseURL.appendingPathComponent("v1/record"))
            req.httpMethod = "POST"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let body = Data(#"{"action":"stop"}"#.utf8)
            let (data, response) = try await URLSession.shared.upload(for: req, from: body)

            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let dto = try JSONDecoder().decode(RecordStatusDTO.self, from: data)
            XCTAssertFalse(dto.microphoneHealthy, "the wired status closure, not the init default")
        }
    #endif

    func testEnqueueFilesAppPlusMicWithoutMixHasNilMixPath() {
        // No `_mix.wav` in selection — job carries nil mixPath; the pipeline
        // mixes app+mic into the workdir cache on the fly, no persistent mix
        // is written to recordings/.
        let (state, _) = makeState()
        let urls = [
            URL(fileURLWithPath: "/tmp/20260311_143000_app.wav"),
            URL(fileURLWithPath: "/tmp/20260311_143000_mic.wav"),
        ]

        state.pipeline.enqueueFiles(urls)

        XCTAssertEqual(state.pipeline.queue.jobs.count, 1)
        let job = state.pipeline.queue.jobs[0]
        XCTAssertNil(job.mixPath, "paired without mix → nil mixPath")
        XCTAssertEqual(job.appPath?.lastPathComponent, "20260311_143000_app.wav")
        XCTAssertEqual(job.micPath?.lastPathComponent, "20260311_143000_mic.wav")
    }

    func testEnqueueFilesLoneAppFallsBackToSingleton() {
        let (state, _) = makeState()
        let urls = [URL(fileURLWithPath: "/tmp/orphan_app.wav")]

        state.pipeline.enqueueFiles(urls)

        XCTAssertEqual(state.pipeline.queue.jobs.count, 1)
        let job = state.pipeline.queue.jobs[0]
        XCTAssertEqual(job.mixPath?.lastPathComponent, "orphan_app.wav")
        XCTAssertNil(job.appPath)
        XCTAssertNil(job.micPath)
    }

    func testEnqueueFilesMixedPairAndSingleton() {
        let (state, _) = makeState()
        let urls = [
            URL(fileURLWithPath: "/tmp/meeting_app.wav"),
            URL(fileURLWithPath: "/tmp/meeting_mic.wav"),
            URL(fileURLWithPath: "/tmp/meeting_mix.wav"),
            URL(fileURLWithPath: "/tmp/podcast.mp3"),
        ]

        state.pipeline.enqueueFiles(urls)

        XCTAssertEqual(state.pipeline.queue.jobs.count, 2)
        let paired = state.pipeline.queue.jobs.first { $0.appPath != nil }
        let single = state.pipeline.queue.jobs.first { $0.appPath == nil }
        XCTAssertEqual(paired?.meetingTitle, "meeting")
        XCTAssertEqual(single?.meetingTitle, "podcast")
    }

    func testEnqueueFilesUsesSidecarMetadataWhenPresent() throws {
        let (state, _) = makeState()
        let tmpDir = try makeTempDirectory(prefix: "enqueue-sidecar")
        let basename = "20260311_143000"

        try RecordingSidecar(
            title: "Sprint Review",
            appName: "Microsoft Teams",
            startedAt: Date(timeIntervalSince1970: 1_777_000_000),
            stoppedAt: Date(timeIntervalSince1970: 1_777_001_800),
            participants: ["Speaker A", "Speaker B"],
            micDelaySeconds: 0.25,
            trigger: .auto,
            mixFilename: "\(basename)_mix.wav",
            appFilename: "\(basename)_app.wav",
            micFilename: "\(basename)_mic.wav",
        ).write(toDirectory: tmpDir, basename: basename)

        state.pipeline.enqueueFiles([
            tmpDir.appendingPathComponent("\(basename)_app.wav"),
            tmpDir.appendingPathComponent("\(basename)_mic.wav"),
            tmpDir.appendingPathComponent("\(basename)_mix.wav"),
        ])

        XCTAssertEqual(state.pipeline.queue.jobs.count, 1)
        let job = state.pipeline.queue.jobs[0]
        XCTAssertEqual(job.meetingTitle, "Sprint Review")
        XCTAssertEqual(job.appName, "Microsoft Teams")
        XCTAssertEqual(job.participants, ["Speaker A", "Speaker B"])
        XCTAssertEqual(job.micDelay, 0.25, accuracy: 0.0001)
    }

    // MARK: - Isolation from the installed app's data

    /// A state from `makeState()` stays out of the installed app's data even
    /// where it builds a real queue: a watch start rebuilds the pipeline queue,
    /// and with the production wiring that queue loads and rewrites the app's
    /// own snapshot in `AppPaths.ipcDir` and runs the staging recovery over
    /// its recordings folder. A rename of that snapshot has been seen to wedge
    /// in the kernel, leaving the test process unable to exit.
    func testMakeStateKeepsTheRebuiltQueueOutOfTheAppsData() async {
        let (state, _) = makeState()
        // Checked before the watch start below, so that a failing run stops
        // before it can write the real snapshot.
        guard state.settings === settings else {
            XCTFail("makeState() uses the real UserDefaults domain")
            return
        }
        let injected = state.pipeline.queue
        addTeardownBlock { state.watching.watchLoop?.stop() }

        state.watching.toggleWatching(userInitiated: false)
        await waitFor(state.pipeline.queue !== injected)

        let rebuilt = state.pipeline.queue
        XCTAssertNotIdentical(rebuilt, injected, "test premise: the watch start rebuilt the queue")
        let root = testLogDir.resolvingSymlinksInPath().path + "/"
        for (name, url) in [("logs", rebuilt.logDir), ("staging", rebuilt.stagingDir)] {
            XCTAssertTrue(
                (url.resolvingSymlinksInPath().path + "/").hasPrefix(root),
                "the rebuilt queue's \(name) folder is outside the test's own directory: \(url.path)",
            )
        }
    }

    // MARK: - pipeline.ensureQueue

    func testEnsureQueueReplacesBareQueue() {
        // Bare queue (no engine), so ensureQueue() builds a real one, on the
        // test's own folders (see `makeAppState`).
        let notifier = RecordingNotifier()
        let state = makeAppState(notifier: notifier)
        XCTAssertNil(state.pipeline.queue.engine, "Precondition: fresh queue has no engine")

        state.pipeline.ensureQueue()

        XCTAssertNotNil(state.pipeline.queue.engine)
    }

    func testEnsureQueueIdempotent() {
        let (state, _) = makeState()
        state.pipeline.ensureQueue()
        let firstID = ObjectIdentifier(state.pipeline.queue)

        state.pipeline.ensureQueue()

        XCTAssertEqual(ObjectIdentifier(state.pipeline.queue), firstID)
    }

    // MARK: - pipeline.makeQueue

    // `makeQueue` always passes both factories, so what is worth pinning is
    // what they produce. The output folder is pinned in
    // `PipelineControllerOutputFolderTests`.

    func testMakeQueueDiarizesInTheConfiguredMode() throws {
        let (state, _) = makeState()
        let queue = try XCTUnwrap(state.pipeline.makeQueue())
        settings.diarizerMode = .sortformer
        XCTAssertEqual(try XCTUnwrap(queue.diarizationFactory)().mode, .sortformer)
    }

    func testMakeQueueBuildsTheConfiguredProtocolGenerator() throws {
        let (state, _) = makeState()
        let queue = try XCTUnwrap(state.pipeline.makeQueue())
        let factory = try XCTUnwrap(queue.protocolGeneratorFactory)
        settings.protocolProvider = .openAICompatible
        XCTAssertTrue(provider(of: factory()) is OpenAIProtocolGenerator)
        settings.protocolProvider = .none
        XCTAssertNil(factory(), "no provider must mean no protocol generation")
    }

    // MARK: - makeProtocolGenerator

    /// The generator behind the one that reads its key from the Keychain.
    private func provider(of generator: (any ProtocolGenerating)?) -> (any ProtocolGenerating)? {
        (generator as? StoredKeyProtocolGenerator)?.generator(nil)
    }

    func testMakeProtocolGeneratorOpenAI() {
        settings.protocolProvider = .openAICompatible
        let state = makeAppState()
        XCTAssertTrue(provider(of: state.pipeline.makeProtocolGenerator()) is OpenAIProtocolGenerator)
    }

    func testMakeProtocolGeneratorOpenAIPassesAPIKeyPlacementFromSettings() throws {
        settings.protocolProvider = .openAICompatible
        settings.openAIAPIKeyPlacement = .customHeader
        settings.openAIAPIKeyHeaderName = "x-api-key"
        let state = makeAppState()

        let generator = try XCTUnwrap(provider(of: state.pipeline.makeProtocolGenerator()) as? OpenAIProtocolGenerator)
        XCTAssertEqual(generator.apiKeyPlacement, .customHeader)
        XCTAssertEqual(generator.apiKeyHeaderName, "x-api-key")
    }

    func testMakeProtocolGeneratorOpenAIPassesSamplingOverridesFromSettings() throws {
        settings.protocolProvider = .openAICompatible
        settings.openAITemperature = 0.3
        let state = makeAppState()

        let generator = try XCTUnwrap(provider(of: state.pipeline.makeProtocolGenerator()) as? OpenAIProtocolGenerator)
        XCTAssertEqual(generator.temperature, 0.3)
        XCTAssertNil(generator.topP, "an unset override must reach the generator as nil")
    }

    #if !APPSTORE
        func testMakeProtocolGeneratorClaudeCLI() {
            settings.protocolProvider = .claudeCLI
            let state = makeAppState()
            XCTAssertTrue(provider(of: state.pipeline.makeProtocolGenerator()) is ClaudeCLIProtocolGenerator)
        }
    #endif

    func testMakeProtocolGeneratorReturnsNilForNoneProvider() {
        settings.protocolProvider = .none
        let state = makeAppState()
        XCTAssertNil(state.pipeline.makeProtocolGenerator())
    }

    // MARK: - pipeline.configureCallbacks

    func testConfigureCallbacksDoneFiresNotification() throws {
        let tmpDir = try makeTempDirectory(prefix: "appstate_callbacks")

        let (state, notifier) = makeIsolatedState(logDir: tmpDir)
        state.pipeline.configureCallbacks()

        var job = makeJob(title: "Sprint Review")
        job.protocolPath = URL(fileURLWithPath: "/tmp/protocol.md")
        state.pipeline.queue.onJobStateChange?(job, .transcribing, .done)

        XCTAssertEqual(notifier.calls.count, 1)
        XCTAssertEqual(notifier.calls[0].title, "Meeting Notes Ready")
        XCTAssertEqual(notifier.calls[0].body, "Sprint Review")
    }

    /// With auto-open off this notification is the only prompt for a meeting
    /// waiting for names.
    func testConfigureCallbacksSpeakerNamesWaitingFiresNotification() throws {
        let tmpDir = try makeTempDirectory(prefix: "appstate_names_waiting")
        let (state, notifier) = makeIsolatedState(logDir: tmpDir)
        state.pipeline.configureCallbacks()

        state.pipeline.queue.onSpeakerNamesWaiting?([makeJob(title: "Sprint Review")])
        state.pipeline.queue.onSpeakerNamesWaiting?([makeJob(title: "Sprint Review"), makeJob(title: "Standup")])

        XCTAssertEqual(notifier.calls.map(\.title), ["Name Speakers", "Name Speakers"])
        guard notifier.calls.count == 2 else { return }
        XCTAssertEqual(
            notifier.calls[0].body,
            "\"Sprint Review\" is waiting for speaker names. Open Name Speakers... in the menu bar.",
        )
        XCTAssertEqual(notifier.calls[1].body, "2 meetings are waiting for speaker names. Open Name Speakers... in the menu bar.")
    }

    func testConfigureCallbacksFailedNotesFireTheFailedNotification() throws {
        let tmpDir = try makeTempDirectory(prefix: "appstate_notes_failed")
        let (state, notifier) = makeIsolatedState(logDir: tmpDir)
        state.pipeline.configureCallbacks()
        var job = makeJob(title: "Sprint Review")
        job.notesFailure = .timedOut

        state.pipeline.queue.onJobStateChange?(job, .generatingProtocol, .done)

        XCTAssertEqual(notifier.calls.map(\.title), ["Meeting Notes Failed"])
    }

    /// Off, the value other than the default: with the default this would pass
    /// even if the callback ignored the setting.
    func testConfigureCallbacksFailedNotesWithTheSettingOffFireTranscriptSaved() throws {
        let tmpDir = try makeTempDirectory(prefix: "appstate_notes_failed_off")
        let (state, notifier) = makeIsolatedState(logDir: tmpDir)
        state.settings.notifyOnMeetingNotesFailure = false
        state.pipeline.configureCallbacks()
        var job = makeJob(title: "Sprint Review")
        job.notesFailure = .timedOut

        state.pipeline.queue.onJobStateChange?(job, .generatingProtocol, .done)

        XCTAssertEqual(notifier.calls.map(\.title), ["Transcript Saved"])
    }

    func testConfigureCallbacksNotionOnlyProtocolFiresProtocolNotification() throws {
        let tmpDir = try makeTempDirectory(prefix: "appstate_notion_callbacks")
        let (state, notifier) = makeIsolatedState(logDir: tmpDir)
        state.pipeline.configureCallbacks()
        var job = makeJob(title: "Sprint Review")
        job.recordNotionPage(
            NotionPageResult(pageID: "page-1", url: "https://www.notion.so/page-1"),
            databaseID: "database-1",
        )
        job.finishNotionExport(succeeded: true)

        state.pipeline.queue.onJobStateChange?(job, .generatingProtocol, .done)

        XCTAssertEqual(notifier.calls.count, 1)
        XCTAssertEqual(notifier.calls[0].title, "Meeting Notes Ready")
    }

    /// A voice whose embedding is NaN/Inf is left out of the speaker DB. The
    /// user named that speaker, so they need telling the voice was not kept,
    /// once per job however often the job is confirmed again.
    func testUnusableVoiceIsNotifiedOncePerJob() throws {
        let tmpDir = try makeTempDirectory(prefix: "appstate_callbacks")
        let (state, notifier) = makeIsolatedState(logDir: tmpDir)
        state.pipeline.configureCallbacks()
        let queue = state.pipeline.queue
        let job = makeJob(title: "Sprint Review")
        queue.insertJobForTesting(job)
        let matcher = SpeakerMatcher(dbPath: tmpDir.appendingPathComponent("speakers.json"))
        let confirm = {
            queue.updateSpeakerDB(
                matcher: matcher,
                mapping: ["SPEAKER_0": "Alice", "SPEAKER_1": "Bob"],
                embeddings: ["SPEAKER_0": [1, 0, 0], "SPEAKER_1": [.nan, 0, 0]],
                speakingTimes: [:],
                jobID: job.id,
            )
        }

        confirm()
        confirm()

        XCTAssertEqual(notifier.calls.map(\.title), ["Voice not saved"])
        XCTAssertTrue(notifier.calls[0].body.contains("Bob"), notifier.calls[0].body)
        XCTAssertFalse(notifier.calls[0].body.contains("Alice"), notifier.calls[0].body)
        XCTAssertTrue(notifier.calls[0].body.contains("Sprint Review"), notifier.calls[0].body)
    }

    /// A later confirmation of the same job (late naming, a re-run) can leave
    /// out a different name; that one has not been reported yet.
    func testANewlyUnusableVoiceOfTheSameJobIsStillNotified() throws {
        let tmpDir = try makeTempDirectory(prefix: "appstate_callbacks")
        let (state, notifier) = makeIsolatedState(logDir: tmpDir)
        state.pipeline.configureCallbacks()
        let queue = state.pipeline.queue
        let job = makeJob()
        queue.insertJobForTesting(job)
        let matcher = SpeakerMatcher(dbPath: tmpDir.appendingPathComponent("speakers.json"))
        let confirm = { (unusable: String) in
            queue.updateSpeakerDB(
                matcher: matcher,
                mapping: ["SPEAKER_0": "Alice", "SPEAKER_1": unusable],
                embeddings: ["SPEAKER_0": [1, 0, 0], "SPEAKER_1": [.nan, 0, 0]],
                speakingTimes: [:],
                jobID: job.id,
            )
        }

        confirm("Bob")
        confirm("Carol")
        confirm("Bob")

        XCTAssertEqual(notifier.calls.count, 2)
        XCTAssertTrue(notifier.calls[0].body.contains("Bob"))
        XCTAssertTrue(notifier.calls[1].body.contains("Carol") && !notifier.calls[1].body.contains("Bob"))
    }

    /// With nothing saved the matcher already reports the DB; a per-voice
    /// notice on top would imply the other names were kept.
    func testUnusableVoiceIsNotNotifiedWhenNothingWasSaved() throws {
        let tmpDir = try makeTempDirectory(prefix: "appstate_callbacks")
        let (state, notifier) = makeIsolatedState(logDir: tmpDir)
        state.pipeline.configureCallbacks()
        let job = makeJob()
        state.pipeline.queue.insertJobForTesting(job)
        let dbPath = tmpDir.appendingPathComponent("speakers.json")
        try Data("[]".utf8).write(to: dbPath)
        try makeUnreadable(dbPath)

        state.pipeline.queue.updateSpeakerDB(
            matcher: SpeakerMatcher(dbPath: dbPath) { _ in },
            mapping: ["SPEAKER_0": "Alice", "SPEAKER_1": "Bob"],
            embeddings: ["SPEAKER_0": [1, 0, 0], "SPEAKER_1": [.nan, 0, 0]],
            speakingTimes: [:],
            jobID: job.id,
        )

        XCTAssertTrue(notifier.calls.isEmpty)
    }

    func testUsableVoicesAreNotNotified() throws {
        let tmpDir = try makeTempDirectory(prefix: "appstate_callbacks")
        let (state, notifier) = makeIsolatedState(logDir: tmpDir)
        state.pipeline.configureCallbacks()
        let job = makeJob()
        state.pipeline.queue.insertJobForTesting(job)

        state.pipeline.queue.updateSpeakerDB(
            matcher: SpeakerMatcher(dbPath: tmpDir.appendingPathComponent("speakers.json")),
            mapping: ["SPEAKER_0": "Alice"],
            embeddings: ["SPEAKER_0": [1, 0, 0]],
            speakingTimes: [:],
            jobID: job.id,
        )

        XCTAssertTrue(notifier.calls.isEmpty)
    }

    func testConfigureCallbacksErrorFiresNotification() throws {
        let tmpDir = try makeTempDirectory(prefix: "appstate_callbacks")

        let (state, notifier) = makeIsolatedState(logDir: tmpDir)
        state.pipeline.configureCallbacks()

        // Simulate a job with an error string
        let errorJob = jobWithError(makeJob(), message: "Transcription failed")
        state.pipeline.queue.onJobStateChange?(errorJob, .transcribing, .error)

        XCTAssertEqual(notifier.calls.count, 1)
        XCTAssertEqual(notifier.calls[0].title, "Processing Failed")
        XCTAssertEqual(notifier.calls[0].body, "\"Sprint Review\": Transcription failed")
    }

    func testAFailedJobWithoutATitleIsReportedWithTheReasonAlone() {
        let job = jobWithError(makeJob(title: " "), message: "Transcription failed")
        XCTAssertEqual(PipelineQueue.failureMessage(for: job), "Transcription failed")
    }

    func testConfigureCallbacksTranscribingNoNotification() throws {
        let tmpDir = try makeTempDirectory(prefix: "appstate_callbacks")

        let (state, notifier) = makeIsolatedState(logDir: tmpDir)
        state.pipeline.configureCallbacks()

        state.pipeline.queue.onJobStateChange?(makeJob(), .waiting, .transcribing)

        XCTAssertTrue(notifier.calls.isEmpty)
    }

    // MARK: - Engine Switching

    func testActiveTranscriptionEngineDefaultsToWhisperKit() {
        settings.transcriptionEngine = .whisperKit
        let state = makeAppState()
        XCTAssertTrue(state.engines.activeTranscriptionEngine is WhisperKitEngine)
    }

    func testActiveTranscriptionEngineReturnsParakeetWhenSet() {
        settings.transcriptionEngine = .parakeet
        let state = makeAppState()
        XCTAssertTrue(state.engines.activeTranscriptionEngine is ParakeetEngine)
    }

    func testActiveTranscriptionEngineSwitchesBack() {
        settings.transcriptionEngine = .parakeet
        let state = makeAppState()
        XCTAssertTrue(state.engines.activeTranscriptionEngine is ParakeetEngine)

        settings.transcriptionEngine = .whisperKit
        XCTAssertTrue(state.engines.activeTranscriptionEngine is WhisperKitEngine)
    }

    /// Asserted on the engine's type, not on it being non-nil: `makeQueue` hands
    /// the provider's engine to a non-optional initialiser parameter, so a queue
    /// that exists always has one and `XCTAssertNotNil` on it could not fail.
    /// The claim worth pinning is which engine the setting selects, which is
    /// what the messages said all along.
    func testMakeQueueUsesActiveEngine() throws {
        let (state, _) = makeState()
        XCTAssertTrue(
            try XCTUnwrap(state.pipeline.makeQueue()).engine is WhisperKitEngine,
            "WhisperKit engine should be set",
        )

        state.settings.transcriptionEngine = .parakeet
        XCTAssertTrue(
            try XCTUnwrap(state.pipeline.makeQueue()).engine is ParakeetEngine,
            "Parakeet engine should be set",
        )
    }

    func testEnsureQueueWithParakeet() {
        settings.transcriptionEngine = .parakeet
        let state = makeAppState()

        state.pipeline.ensureQueue()

        XCTAssertNotNil(state.pipeline.queue.engine)
    }

    // MARK: - makeQueue settings

    func testMakeQueueUsesDiarizeSettingFromSettings() throws {
        let (state, _) = makeState()
        state.settings.diarize = true
        let queue = try XCTUnwrap(state.pipeline.makeQueue())
        XCTAssertEqual(queue.processingSettings?.diarizeEnabled, true)
    }

    /// Off, the value other than the default: with the default this would pass
    /// even if `makeQueue()` dropped the setting.
    func testMakeQueueUsesAutoOpenSpeakerNamingFromSettings() throws {
        let (state, _) = makeState()
        state.settings.autoOpenSpeakerNaming = false
        XCTAssertFalse(try XCTUnwrap(state.pipeline.makeQueue()).autoOpensSpeakerNaming)
    }

    func testMakeQueueUsesMicLabelFromSettings() throws {
        let (state, _) = makeState()
        state.settings.micName = "Speaker A"
        let queue = try XCTUnwrap(state.pipeline.makeQueue())
        XCTAssertEqual(queue.micLabel, "Speaker A")
    }

    /// An empty name is what the Settings caption advised; the stored
    /// value stays as it is, the queue resolves it to the default label.
    func testMakeQueueFallsBackToMeForEmptyMicName() throws {
        let (state, _) = makeState()
        state.settings.micName = ""
        let queue = try XCTUnwrap(state.pipeline.makeQueue())
        XCTAssertEqual(queue.micLabel, "Me")
        XCTAssertEqual(state.settings.micName, "", "the stored setting is not rewritten")
    }

    func testMakeQueueUsesSpeakerRangeFromSettings() throws {
        let (state, _) = makeState()
        state.settings.speakerRange = SpeakerCountRange(min: 12, max: 16)
        let queue = try XCTUnwrap(state.pipeline.makeQueue())
        XCTAssertEqual(queue.processingSettings?.speakerRange, SpeakerCountRange(min: 12, max: 16))
    }

    /// Values other than the one-day default: with the default this would pass
    /// even if `makeQueue()` dropped the setting and the queue fell back to it.
    func testMakeQueueUsesStaleNamingTimeoutFromSettings() throws {
        let (state, _) = makeState()
        state.settings.staleNamingTimeout = .never
        XCTAssertNil(try XCTUnwrap(state.pipeline.makeQueue()).staleNamingMaxAge)

        state.settings.staleNamingTimeout = .sevenDays
        XCTAssertEqual(try XCTUnwrap(state.pipeline.makeQueue()).staleNamingMaxAge, 7 * 86400)
    }
}

// MARK: - Private helpers

/// Returns a copy of `job` with its error set, as the queue sets it on a
/// failed job.
@MainActor
private func jobWithError(_ job: PipelineJob, message: String) -> PipelineJob {
    var copy = job
    copy.error = message
    return copy
}
