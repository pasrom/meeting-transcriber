#if !APPSTORE
    @testable import Automation
    @testable import Core
    @testable import MeetingTranscriber
    import os
    @testable import Pipeline
    import XCTest

    /// That the app starts the user's hooks: from a queue `PipelineController`
    /// built, through the settings, to the program and to `/state`.
    @MainActor
    final class HookWiringTests: XCTestCase {
        private let programs = FakeHookPrograms()
        // swiftlint:disable implicitly_unwrapped_optional
        private var settings: AppSettings!
        private var dir: URL!
        // swiftlint:enable implicitly_unwrapped_optional

        override func setUp() async throws {
            try await super.setUp()
            settings = try makeIsolatedSettings()
            dir = try makeTempDirectory(prefix: "hook_wiring")
        }

        override func tearDown() async throws {
            settings = nil
            dir = nil
            try await super.tearDown()
        }

        private func environment() -> PipelineController.QueueEnvironment {
            var environment = IsolatedQueueEnvironment.make(logDir: dir)
            environment.runHook = programs.run
            return environment
        }

        private func makeController(_ environment: PipelineController.QueueEnvironment? = nil) -> PipelineController {
            let controller = PipelineController(
                settings: settings, notifier: SilentNotifier(), queueEnvironment: environment ?? self.environment(),
            )
            let engine = MockEngine()
            controller.activate { engine }
            return controller
        }

        @discardableResult
        private func addHook(_ path: String = "/hooks/archive") throws -> HookConfiguration.ID {
            settings.addHook(at: path)
            let id = try XCTUnwrap(settings.hooks.last?.id)
            settings.setHook(id, gets: "notes.finished", true)
            return id
        }

        /// A job killed in its notes step after the notes were written: the
        /// restore only has to finish it, so its notes are the earliest a queue
        /// can report.
        private func saveInterruptedJob(_ stem: String = "20260115_1100_sync") throws -> PipelineJob {
            let mix = dir.appendingPathComponent("\(stem)_mix.wav")
            try Data().write(to: mix)
            var job = PipelineJob(
                meetingTitle: "Sync", appName: "Teams", mixPath: mix, appPath: nil, micPath: nil, micDelay: 0,
            )
            job.state = .generatingProtocol
            job.namingSlug = stem
            let transcript = dir.appendingPathComponent("\(stem).txt")
            let notes = dir.appendingPathComponent("\(stem).md")
            try Data("[Me] Hello".utf8).write(to: transcript)
            try Data("# Notes".utf8).write(to: notes)
            job.transcriptPath = transcript
            job.protocolPath = notes
            try JSONEncoder().encode([job]).write(to: dir.appendingPathComponent(PipelineSnapshot.snapshotFilename))
            return job
        }

        private func jobIDs() throws -> [String?] {
            try programs.started.map { start in
                try (JSONSerialization.jsonObject(with: start.input) as? [String: Any])?["job_id"] as? String
            }
        }

        // MARK: - Tests

        func testARestoredJobStartsTheHookOnce() async throws {
            let job = try saveInterruptedJob()
            try addHook()
            let controller = makeController()

            controller.rebuild()
            await controller.queue.awaitProcessing()
            await programs.waitForStarts(1)

            XCTAssertEqual(controller.queue.jobs.first?.state, .done, "test premise")
            XCTAssertEqual(try jobIDs(), [job.id.uuidString])
            XCTAssertEqual(controller.queue.jobs.first?.notesFileInUse, true, "the queue was not told that a hook took it")
        }

        func testAQueueAsksWhetherAHookWantsTheNotes() throws {
            let controller = makeController()
            controller.rebuild()
            XCTAssertFalse(controller.queue.wantsFinishedNotes())
            try addHook()
            XCTAssertTrue(controller.queue.wantsFinishedNotes())
        }

        /// Through the settings to the program, from a transcript that is not
        /// kept: it is gone when the program starts.
        func testAFinishedTranscriptStartsTheHookThatWantsIt() async throws {
            settings.saveRawTranscriptSeparately = false
            var job = try saveInterruptedJob()
            job.saveRawTranscriptSeparately = false
            try JSONEncoder().encode([job]).write(to: dir.appendingPathComponent(PipelineSnapshot.snapshotFilename))
            let (event, text) = (dir.appendingPathComponent("event"), dir.appendingPathComponent("text"))
            let notesOnly = try makeExecutableScript(in: dir, name: "notes-only", body: "grep -q notes.finished || touch '\(dir.path)/wrong'")
            try addHook(notesOnly)
            let hook = try makeExecutableScript(
                in: dir, name: "hook", body: "cat > '\(event.path)'; cat input/transcript.txt > '\(text.path)'",
            )
            settings.addHook(at: hook)
            try settings.setHook(XCTUnwrap(settings.hooks.last?.id), gets: "transcript.finished", true)
            let controller = makeController(IsolatedQueueEnvironment.make(logDir: dir))
            controller.rebuild()
            let queue = controller.queue
            XCTAssertTrue(queue.wantsFinishedTranscript())
            // A file of the test's own folder is none the restore takes for the app's.
            let transcript = try XCTUnwrap(job.transcriptPath)
            queue.noteKnownFile(transcript, in: dir.withoutLinks, of: job.id)

            await queue.awaitProcessing()
            await waitFor({
                FileManager.default.fileExists(atPath: text.path) && controller.hooks.counts.running == 0
            }, timeout: .seconds(HeldFake.noLimit))

            XCTAssertFalse(FileManager.default.fileExists(atPath: transcript.path), "test premise: it is not kept")
            XCTAssertEqual(controller.hooks.counts, .empty)
            let received = try JSONSerialization.jsonObject(with: Data(contentsOf: event)) as? [String: Any]
            XCTAssertEqual(received?["event"] as? String, "transcript.finished")
            XCTAssertEqual(received?["job_id"] as? String, job.id.uuidString)
            XCTAssertEqual(try String(contentsOf: text, encoding: .utf8), "[Me] Hello")
            XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("wrong").path))
        }

        func testAQueueAsksWhetherAHookWantsTheTranscript() throws {
            let controller = makeController()
            controller.rebuild()
            try addHook()
            XCTAssertFalse(controller.queue.wantsFinishedTranscript(), "a hook for notes is none for transcripts")
            try settings.setHook(XCTUnwrap(settings.hooks.last?.id), gets: "transcript.finished", true)
            XCTAssertTrue(controller.queue.wantsFinishedTranscript())
        }

        /// A new queue reports to the same dispatcher, which kept what it had.
        func testAQueueThatReplacesAnotherStillStartsTheHook() async throws {
            let hook = try addHook()
            let controller = makeController()
            controller.rebuild()
            let first = controller.queue
            controller.rebuild()
            XCTAssertNotIdentical(controller.queue, first, "test premise: the queue was replaced")

            for queue in [first, controller.queue] {
                _ = queue.onNotesFinished?(FinishedNotes(
                    jobID: UUID(), title: MeetingTitle(text: "a", origin: .meeting), capture: nil, notesPath: dir, transcriptPath: nil,
                ))
            }
            await programs.waitForStarts(1)

            XCTAssertEqual(controller.hooks.status(of: hook).waiting, 1)
        }

        /// Without a call of anybody: changing the setting is enough.
        func testSwitchingAHookOffInSettingsStopsItsProgram() async throws {
            let job = try saveInterruptedJob()
            let hook = try addHook()
            let controller = makeController()
            controller.rebuild()
            await programs.waitForStarts(1)
            XCTAssertEqual(try jobIDs(), [job.id.uuidString])

            settings.setHook(hook, enabled: false)
            await waitFor { !controller.hooks.status(of: hook).isRunning }

            XCTAssertEqual(programs.running, 0)
        }

        func testTheLaunchRemovesAbandonedFoldersOnce() async {
            let calls = OSAllocatedUnfairLock(initialState: [URL]())
            var environment = environment()
            environment.removeAbandonedHookFolders = { folder in
                XCTAssertFalse(Thread.isMainThread)
                calls.withLock { $0.append(folder) }
            }

            _ = makeController(environment)
            await waitFor({ !calls.withLock(\.isEmpty) }, timeout: .seconds(5))

            XCTAssertEqual(calls.withLock(\.self), [FileManager.default.temporaryDirectory])
        }

        /// What the launch does unless a test replaces it. In a folder of the
        /// test's own, not in the user's.
        func testProductionRemovesAbandonedFolders() throws {
            let folder = dir.appendingPathComponent("meeting-transcriber-hook-1", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -2 * 3600)], ofItemAtPath: folder.path)

            PipelineController.QueueEnvironment.production.removeAbandonedHookFolders(dir)

            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        }

        /// With the environment production uses: a real program gets the real
        /// payload.
        func testTheProductionEnvironmentRunsTheProgram() async throws {
            let job = try saveInterruptedJob()
            let copy = dir.appendingPathComponent("copy")
            try addHook(makeExecutableScript(in: dir, name: "hook", body: "cat > '\(copy.path)'"))
            let controller = makeController(IsolatedQueueEnvironment.make(logDir: dir))

            controller.rebuild()
            // The file shows that the program was started, however briefly it ran.
            await waitFor({
                FileManager.default.fileExists(atPath: copy.path) && controller.hooks.counts.running == 0
            }, timeout: .seconds(HeldFake.noLimit))

            XCTAssertEqual(controller.hooks.counts.running, 0, "the program never ended")
            XCTAssertEqual(controller.hooks.counts.failed, 0)
            let received = try JSONSerialization.jsonObject(with: Data(contentsOf: copy)) as? [String: Any]
            XCTAssertEqual(received?["job_id"] as? String, job.id.uuidString)
        }

        /// And names none of them, also not in the notification of a failure,
        /// which is in `/state` with its title and its body.
        func testStateCountsTheHooks() async throws {
            _ = try saveInterruptedJob()
            try addHook("/hooks/archive-notes")
            try addHook("/hooks/b")
            let state = AppState(pipelineEnvironment: environment(), settings: settings, notifier: NotificationManager())
            state.pipeline.rebuild()
            await programs.waitForStarts(2)
            programs.endNext(.exited(1), path: "/hooks/archive-notes")
            await waitFor { state.pipeline.hooks.counts.failed == 1 }

            let data = try state.rpcStateSnapshot().jsonData()
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]

            XCTAssertEqual(json?["hooks"] as? [String: Int], ["waiting": 0, "running": 1, "failed": 1])
            let titles = (json?["notifications"] as? [[String: Any]])?.compactMap { $0["title"] as? String }
            XCTAssertEqual(titles?.contains("A hook failed"), true, "test premise: \(titles ?? [])")
            XCTAssertFalse(try XCTUnwrap(String(bytes: data, encoding: .utf8)).contains("archive-notes"))
        }
    }
#endif
