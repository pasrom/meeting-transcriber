#if !APPSTORE
    @testable import Automation
    @testable import Core
    @testable import MeetingTranscriber
    @testable import Pipeline
    import XCTest

    /// `recording.finished` from a watch loop to the program, and what it waits
    /// for on the way.
    @MainActor
    final class RecordingHookTests: XCTestCase {
        /// Holds every write of the job list until the test lets it go.
        private final class HeldWrites: Sendable {
            private let gate = DispatchSemaphore(value: 0)

            func write(_ jobs: [PipelineJob], to directory: URL) throws {
                gate.wait()
                gate.signal()
                try PipelineSnapshot.save(jobs, to: directory)
            }

            func release() {
                gate.signal()
            }
        }

        private let programs = FakeHookPrograms()
        private let writes = HeldWrites()
        private let event = HookPayload.Event.recordingFinished.rawValue

        /// An app whose hook gets the event, and whose job list cannot be
        /// written before the test says so.
        private func makeApp(jobListWait: Duration = .seconds(60), subscribed: Bool = true) throws -> AppState {
            let settings = try makeIsolatedSettings()
            settings.addHook(at: "/hooks/archive")
            try settings.setHook(XCTUnwrap(settings.hooks.first?.id), gets: event, subscribed)
            let dir = try makeTempDirectory(prefix: "recording_hook")
            // swiftlint:disable:next trailing_closure
            let queue = PipelineQueue(logDir: dir, snapshotWriter: { [writes] in try writes.write($0, to: $1) })
            var environment = IsolatedQueueEnvironment.make(logDir: dir, initialQueue: queue)
            environment.runHook = programs.run
            environment.hookJobListWait = jobListWait
            addTeardownBlock { [writes] in writes.release() }
            return AppState(pipelineEnvironment: environment, settings: settings)
        }

        private func recording(_ outcome: FinishedRecording.Outcome) -> FinishedRecording {
            FinishedRecording(
                title: MeetingTitle(text: "Standup", origin: .meeting), appName: "Teams",
                capture: CaptureWindow(startedAt: Date(), endedAt: Date()), outcome: outcome,
            )
        }

        private let recordOnly = FinishedRecording.Outcome.recordOnly(RecordOnlyOutput(
            mix: URL(fileURLWithPath: "/a_mix.wav"), app: nil, mic: nil, sidecar: URL(fileURLWithPath: "/a_meta.json"),
        ))

        private func received() throws -> [[String: Any]] {
            try programs.started.map { try XCTUnwrap(JSONSerialization.jsonObject(with: $0.input) as? [String: Any]) }
        }

        // MARK: - Tests

        /// With the real runner: the script reads the recording in its own folder.
        func testAHookGetsCopiesOfARecordOnlyRecording() async throws {
            let dir = try makeTempDirectory(prefix: "recording_hook").withoutLinks
            let hook = try makeExecutableScript(
                in: dir,
                name: "hook",
                body: "cat input/*.wav input/sidecar.json >'\(dir.path)/part'; mv '\(dir.path)/part' '\(dir.path)/got'",
            )
            func file(_ name: String, _ text: String) throws -> URL {
                let url = dir.appendingPathComponent(name)
                try Data(text.utf8).write(to: url)
                return url
            }
            let output = try RecordOnlyOutput(
                mix: file("a_mix.wav", "mix,"), app: file("a_app.wav", "app,"), mic: file("a_mic.wav", "mic,"),
                sidecar: file("a_meta.json", "meta"),
            )
            let settings = try makeIsolatedSettings()
            settings.addHook(at: hook)
            try settings.setHook(XCTUnwrap(settings.hooks.first?.id), gets: event, true)
            var environment = IsolatedQueueEnvironment.make(logDir: dir)
            environment.runHook = HookDispatcher.runProgram
            let app = AppState(pipelineEnvironment: environment, settings: settings)

            app.pipeline.recordingFinished(recording(.recordOnly(output)))
            let got = dir.appendingPathComponent("got")
            await waitFor({ FileManager.default.fileExists(atPath: got.path) }, timeout: .seconds(20))

            XCTAssertEqual(try String(contentsOf: got, encoding: .utf8), "app,mic,mix,meta")
        }

        /// From the loop to the program, with a job that is on disk by then.
        func testARecordingStartsTheHookOnceItsJobIsOnDisk() async throws {
            let app = try makeApp()
            let queue = app.pipeline.queue
            let (loop, _) = makeTestWatchLoop(pipelineQueue: queue)
            app.watching.watchLoop = loop

            try await loop.startManualRecording(pid: 42, appName: "Teams", title: "Standup")
            await loop.stopManualRecording()
            let job = try XCTUnwrap(queue.jobs.first)
            XCTAssertFalse(app.pipeline.recordingHooks.isEmpty)
            for _ in 0 ..< 50 {
                await Task.yield()
            }
            XCTAssertEqual(programs.started.count, 0, "the job it names is not on disk yet")

            writes.release()
            await programs.waitForStarts(1)

            XCTAssertEqual(try received().map { $0["event"] as? String }, [event])
            XCTAssertEqual(try received().first?["job_id"] as? String, job.id.uuidString)
            XCTAssertEqual(try PipelineSnapshot.load(from: queue.logDir)?.map(\.id), [job.id])
        }

        func testAJobListThatCannotBeWrittenDoesNotKeepTheEventBack() async throws {
            let app = try makeApp(jobListWait: .milliseconds(50))
            let job = PipelineJob(meetingTitle: "a", appName: "Teams", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0)
            app.pipeline.queue.enqueue(job)
            XCTAssertTrue(app.pipeline.hasPendingSnapshotWrites, "test premise")

            app.pipeline.recordingFinished(recording(.queued(jobID: job.id)))
            await programs.waitForStarts(1)

            XCTAssertTrue(app.pipeline.hasPendingSnapshotWrites, "test premise: nothing was written")
        }

        /// While the job list is written, the user can change where a hook sends.
        /// This recording was made before that.
        func testARecordingGoesOnlyToTheHooksOfItsTime() async throws {
            let app = try makeApp()
            let settings = app.settings
            let web = BuiltInHookSettings.webhook(notes: false, transcript: false)
            let id = try await settings.addBuiltInHook(web, events: [event], to: HookDestination(url: "https://a"))
            let job = PipelineJob(meetingTitle: "a", appName: "Teams", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0)
            app.pipeline.queue.enqueue(job)
            app.pipeline.recordingFinished(recording(.queued(jobID: job.id)))

            try await settings.changeBuiltInHook(id, to: web, events: [event], destination: HookDestination(url: "https://b"))
            settings.addHook(at: "/hooks/later")
            try settings.setHook(XCTUnwrap(settings.hooks.last?.id), gets: event, true)
            XCTAssertEqual(programs.started.count, 0, "test premise")
            writes.release()
            await programs.waitForStarts(1)
            await waitFor { app.pipeline.recordingHooks.isEmpty }

            XCTAssertEqual(programs.startedPrograms, [.file("/hooks/archive")])
        }

        /// It names no job, so there is nothing to wait for.
        func testARecordOnlyRecordingDoesNotWaitForTheJobList() async throws {
            let app = try makeApp()
            app.pipeline.queue.enqueue(
                PipelineJob(meetingTitle: "a", appName: "Teams", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0),
            )

            app.pipeline.recordingFinished(recording(recordOnly))
            await programs.waitForStarts(1)

            XCTAssertTrue(app.pipeline.hasPendingSnapshotWrites, "test premise: nothing was written")
        }

        // MARK: - Quit

        /// A quit in the middle of a recording: it is finished, its hook is
        /// started, and the quit waits for the start but not for the program.
        func testAQuitWaitsUntilTheHookHasBeenStarted() async throws {
            let app = try makeApp()
            writes.release()
            programs.holdsStarts = true
            let (loop, _) = makeTestWatchLoop(pipelineQueue: app.pipeline.queue)
            app.watching.watchLoop = loop
            try await loop.startManualRecording(pid: 42, appName: "Teams", title: "Standup")
            var isFinished = false
            let quit = Task {
                await app.finishRecordingBeforeQuit()
                isFinished = true
            }
            await programs.waitForStarts(1)
            for _ in 0 ..< 50 {
                await Task.yield()
            }
            XCTAssertFalse(isFinished, "the quit did not wait for the start")
            XCTAssertTrue(app.hasWorkBeforeQuit)

            programs.letStartsThrough()
            // Not the task's value: a quit that waits for too much would hang
            // the test instead of failing it.
            await waitFor { isFinished }

            XCTAssertTrue(isFinished, "the quit waits for more than the start")
            quit.cancel()
            XCTAssertEqual(programs.running, 1, "a program outlives the app, so the quit does not wait for its end")
            XCTAssertTrue(app.pipeline.recordingHooks.isEmpty)
        }

        /// A quit right after the recording ended has the event to wait for.
        func testARecordingThatJustEndedHoldsTheQuit() async throws {
            let app = try makeApp()
            XCTAssertFalse(app.hasWorkBeforeQuit, "test premise")
            programs.holdsStarts = true
            app.pipeline.recordingFinished(recording(recordOnly))
            XCTAssertTrue(app.hasWorkBeforeQuit)
            await programs.waitForStarts(1)
            programs.letStartsThrough()
            await waitFor { !app.hasWorkBeforeQuit }
            XCTAssertFalse(app.hasWorkBeforeQuit, "a running program holds no quit")
        }

        /// Behind a program that runs, the event is dropped rather than waited for.
        func testAQuitDropsWhatWaitsBehindABusyHook() async throws {
            let app = try makeApp()
            app.pipeline.recordingFinished(recording(recordOnly))
            await programs.waitForStarts(1)
            app.pipeline.recordingFinished(recording(recordOnly))
            await waitFor { app.pipeline.recordingHooks.isEmpty }
            XCTAssertTrue(app.pipeline.recordingHooks.isEmpty, "an event behind a busy hook must not hold the quit")
            XCTAssertEqual(app.pipeline.hooks.counts.waiting, 1, "test premise")

            app.tearDownBeforeExit()

            XCTAssertEqual(app.pipeline.hooks.counts.waiting, 0)
            XCTAssertEqual(programs.running, 1)
        }

        /// The real runner reports the start while the program still runs.
        func testTheRunnerReportsTheStartOfAProgram() async throws {
            let dir = try makeTempDirectory(prefix: "recording_hook")
            let go = dir.appendingPathComponent("go")
            let path = try makeExecutableScript(
                in: dir, name: "hook", body: "while [ ! -e '\(go.path)' ]; do sleep 0.02; done",
            )
            let started = expectation(description: "started")
            let run = Task { await HookDispatcher.runProgram(.file(path), Data(), []) { started.fulfill() } }
            await fulfillment(of: [started], timeout: 60)
            try Data().write(to: go)
            let result = await run.value
            XCTAssertEqual(result.outcome, .succeeded)
        }

        /// A program that cannot be started must not hold the quit.
        func testAHookThatCannotBeStartedDoesNotHoldTheQuit() async throws {
            let app = try makeApp()
            programs.holdsStarts = true
            app.pipeline.recordingFinished(recording(recordOnly))
            await programs.waitForStarts(1)
            programs.endNext(.notStarted(nil))
            await waitFor { !app.hasWorkBeforeQuit }
            XCTAssertFalse(app.hasWorkBeforeQuit)
        }

        /// A quit asks this before it lets the app go.
        func testWithoutASubscriberNothingIsLeftToDo() throws {
            let app = try makeApp(subscribed: false)
            app.pipeline.recordingFinished(recording(recordOnly))
            XCTAssertTrue(app.pipeline.recordingHooks.isEmpty)
        }
    }
#endif
