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

        /// A quit asks this before it lets the app go.
        func testWithoutASubscriberNothingIsLeftToDo() throws {
            let app = try makeApp(subscribed: false)
            app.pipeline.recordingFinished(recording(recordOnly))
            XCTAssertTrue(app.pipeline.recordingHooks.isEmpty)
        }
    }
#endif
