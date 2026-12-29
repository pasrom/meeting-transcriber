#if !APPSTORE
    @testable import Automation
    @testable import Core
    @testable import MeetingTranscriber
    import os
    @testable import Pipeline
    import XCTest

    /// That the app starts the ready-made hooks as it starts the user's own, and
    /// what a change of one does to its events: from the settings through the
    /// controller to the program.
    @MainActor
    final class BuiltInHookWiringTests: XCTestCase {
        private let programs = FakeHookPrograms()
        // swiftlint:disable implicitly_unwrapped_optional
        private var settings: AppSettings!
        private var dir: URL!
        // swiftlint:enable implicitly_unwrapped_optional

        private let notes: Set<String> = ["notes.finished"]

        override func setUp() async throws {
            try await super.setUp()
            settings = try makeIsolatedSettings()
            dir = try makeTempDirectory(prefix: "built_in_wiring").withoutLinks
        }

        override func tearDown() async throws {
            settings = nil
            dir = nil
            try await super.tearDown()
        }

        private func file(_ name: String) -> URL {
            dir.appendingPathComponent(name)
        }

        private func makeController(
            _ change: (inout PipelineController.QueueEnvironment) -> Void = { _ in },
        ) -> PipelineController {
            var environment = IsolatedQueueEnvironment.make(logDir: dir)
            environment.runHook = programs.run
            change(&environment)
            let controller = PipelineController(settings: settings, notifier: SilentNotifier(), queueEnvironment: environment)
            let engine = MockEngine()
            controller.activate { engine }
            controller.rebuild()
            return controller
        }

        /// As the queue reports it when a job has saved its notes.
        private func finishNotes(_ controller: PipelineController, title: String = "Weekly planning") {
            _ = controller.queue.onNotesFinished?(FinishedNotes(
                jobID: UUID(), title: MeetingTitle(text: title, origin: .meeting), capture: nil,
                notesPath: file("sync.md"), transcriptPath: nil, notesSource: file("sync.md"),
            ))
        }

        private func hook(_ id: UUID) throws -> BuiltInHook {
            try XCTUnwrap(settings.builtInHooks.hooks.first { $0.id == id })
        }

        /// What the script is told.
        private func lines(_ program: HookProgram?) throws -> String {
            guard case let .builtIn(hook) = program else { throw XCTestError(.failureWhileWaiting) }
            return try XCTUnwrap(String(bytes: XCTUnwrap(hook.lines()), encoding: .utf8))
        }

        // MARK: - Start

        /// The whole way with the shipped script: from the finished job to the
        /// file in the folder.
        func testFinishedNotesReachTheFolder() async throws {
            let (temporary, home, folder) = (file("tmp"), file("home"), file("Notes"))
            for folder in [temporary, home, folder] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            }
            try Data("# Notes\n".utf8).write(to: file("sync.md"))
            let scripts = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("../../../bundled-hooks").standardizedFileURL
            let controller = makeController { environment in
                environment.runHook = { program, input, copies, onStart in
                    await HookRunner(temporaryFolder: temporary, scripts: scripts, home: home.path)
                        .run(program, input: input, copies: copies, onStart: onStart)
                }
            }
            XCTAssertFalse(controller.queue.wantsFinishedNotes())
            try await settings.addBuiltInHook(.copyNotes(folder: folder.path, transcript: false), events: notes)
            XCTAssertTrue(controller.queue.wantsFinishedNotes())

            finishNotes(controller)
            XCTAssertEqual(controller.hooks.counts.running, 1)
            await waitFor({ controller.hooks.counts.running == 0 }, timeout: .seconds(HeldFake.noLimit))

            XCTAssertEqual(controller.hooks.counts, HookDispatcher.Counts())
            XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("sync.md"), encoding: .utf8), "# Notes\n")
        }

        /// The address is read from the Keychain for the start and is nowhere else.
        func testAWebhookIsStartedWithItsAddress() async throws {
            let address = HookDestination(url: "https://hooks.example.com/T0K3N", secret: "s3cret")
            let id = try await settings.addBuiltInHook(.webhook(notes: true, transcript: false), events: notes, to: address)
            let state = try AppState(
                pipelineEnvironment: { var environment = try makeIsolatedPipelineEnvironment(); environment.runHook = programs.run; return environment }(),
                settings: settings, notifier: NotificationManager(), permissionHooks: .standIn(),
            )
            state.pipeline.rebuild()
            finishNotes(state.pipeline)
            await programs.waitForStarts(1)

            let text = try lines(programs.startedPrograms.first)
            XCTAssertTrue(try text.contains("instance = \(hook(id).instance.uuidString)\n"), text)
            XCTAssertTrue(text.contains("url = \(address.url)\n") && text.contains("secret = s3cret\n"), text)

            programs.endNext(.exited(1))
            await waitFor { state.pipeline.hooks.counts.failed == 1 }
            let json = try XCTUnwrap(String(bytes: state.rpcStateSnapshot().jsonData(), encoding: .utf8))
            XCTAssertTrue(json.contains("A hook failed"), "test premise")
            for secret in ["hooks.example.com", "T0K3N", "s3cret"] {
                XCTAssertFalse(json.contains(secret), secret)
                XCTAssertFalse("\(programs.startedPrograms) \(state.pipeline.hooks.status(of: id))".contains(secret), secret)
            }
        }

        // MARK: - Changes

        /// Set up with a program that runs, one that failed and one that waits.
        private func makeBusyWebhook() async throws -> (PipelineController, UUID, HookDestination) {
            let before = programs.started.count
            let address = HookDestination(url: "https://a.example.com", secret: "old")
            let id = try await settings.addBuiltInHook(.webhook(notes: false, transcript: false), events: notes, to: address)
            let controller = makeController()
            for title in ["a", "b", "c"] {
                finishNotes(controller, title: title)
            }
            await programs.waitForStarts(before + 1)
            programs.endNext(.exited(1))
            await programs.waitForStarts(before + 2)
            XCTAssertEqual(controller.hooks.counts.waiting, 1, "test premise")
            XCTAssertEqual(controller.hooks.counts.failed, 1, "test premise")
            return (controller, id, address)
        }

        func testWhateverChangesWhatIsSentEndsWhatWasQueued() async throws {
            let other = HookDestination(url: "https://b.example.com")
            let changes: [(String, @MainActor (AppSettings, UUID, HookDestination) async throws -> Void)] = [
                ("more is sent", { [notes] settings, id, address in
                    try await settings.changeBuiltInHook(id, to: .webhook(notes: true, transcript: false), events: notes, destination: address)
                }),
                ("another address", { [notes] settings, id, _ in
                    try await settings.changeBuiltInHook(id, to: .webhook(notes: false, transcript: false), events: notes, destination: other)
                }),
                ("switched off", { settings, id, _ in settings.setBuiltInHook(id, enabled: false) }),
                ("removed", { settings, id, _ in settings.removeBuiltInHook(id) }),
            ]
            for (name, change) in changes {
                let (controller, id, address) = try await makeBusyWebhook()
                let started = programs.started.count

                try await change(settings, id, address)
                await waitFor { controller.hooks.counts.running == 0 }

                XCTAssertEqual(programs.running, 0, name)
                XCTAssertEqual(programs.started.count, started, name)
                XCTAssertEqual(controller.hooks.counts.waiting, 0, name)
                XCTAssertEqual(controller.hooks.status(of: id).failures.count, name == "removed" ? 0 : 1, name)
                settings = try makeIsolatedSettings()
            }
        }

        /// The usual reason to run failed events again.
        func testANewSecretAloneEndsNothing() async throws {
            let (controller, id, address) = try await makeBusyWebhook()

            try await settings.changeBuiltInHook(
                id, to: .webhook(notes: false, transcript: false), events: notes, destination: HookDestination(url: address.url, secret: "new"),
            )

            XCTAssertEqual(controller.hooks.counts.waiting, 1)
            XCTAssertEqual(programs.running, 1)
            XCTAssertEqual(controller.hooks.status(of: id).failures.map(\.isFromBeforeChange), [false])
            programs.endNext(.succeeded)
            await programs.waitForStarts(3)
            let text = try lines(programs.startedPrograms.last)
            XCTAssertTrue(text.contains("secret = new\n"), text)
        }

        /// A run that goes on with the old settings while the change is saved
        /// must not get the new secret.
        func testANewSecretWithOtherSettingsIsNotReadByTheOldOnes() async throws {
            let address = HookDestination(url: "https://a.example.com", secret: "old")
            let id = try await settings.addBuiltInHook(.webhook(notes: false, transcript: false), events: notes, to: address)
            let old = settings.hookSubscribers.first?.program

            try await settings.changeBuiltInHook(
                id, to: .webhook(notes: true, transcript: false), events: notes, destination: HookDestination(url: address.url, secret: "new"),
            )

            guard case let .builtIn(program) = old else { throw XCTestError(.failureWhileWaiting) }
            let text = program.lines().flatMap { String(bytes: $0, encoding: .utf8) } ?? ""
            XCTAssertFalse(text.contains("secret = new"), text)
            let now = try lines(settings.hookSubscribers.first?.program)
            XCTAssertTrue(now.contains("notes = yes\n") && now.contains("secret = new\n"), now)
        }

        /// A failed event may only go to the new address when the user says so.
        func testAFailureFromBeforeAChangeIsNotSentAgainByMistake() async throws {
            let (controller, id, _) = try await makeBusyWebhook()
            XCTAssertEqual(controller.hooks.status(of: id).failures.map(\.isFromBeforeChange), [false])
            try await settings.changeBuiltInHook(
                id, to: .webhook(notes: false, transcript: false), events: notes, destination: HookDestination(url: "https://b.example.com"),
            )
            await waitFor { controller.hooks.counts.running == 0 }
            let (input, count) = try (XCTUnwrap(programs.started.first?.input), programs.started.count)
            XCTAssertEqual(controller.hooks.status(of: id).failures.map(\.isFromBeforeChange), [true])

            controller.hooks.runAgain(id)
            XCTAssertEqual(controller.hooks.status(of: id).failures.count, 1)
            XCTAssertEqual(controller.hooks.counts.running, 0)

            controller.hooks.runAgain(id, includingOlder: true)
            await programs.waitForStarts(count + 1)
            XCTAssertEqual(programs.started.last?.input, input)
            XCTAssertEqual(programs.startedPrograms.last, settings.hookSubscribers.first?.program)
            XCTAssertEqual(controller.hooks.counts.failed, 0)
        }

        // MARK: - Quit

        /// Otherwise it goes on to an address the user may change after the next
        /// launch, and nobody could stop it then.
        /// Also one that ignores the request, before the app is gone.
        func testAQuitEndsAReadyMadeHookAndLeavesTheUsersOwn() async throws {
            let (scripts, temporary) = (file("scripts"), file("tmp"))
            for folder in [scripts.appendingPathComponent("obsidian"), temporary] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            func body(_ name: String) -> String {
                "\(name == "ready-made" ? "trap '' TERM; " : "")sleep 60 & echo \"$$ $!\" >'\(file(name).path).part'; mv '\(file(name).path).part' '\(file(name).path)'; wait"
            }
            _ = try makeExecutableScript(in: scripts.appendingPathComponent("obsidian"), name: "obsidian.sh", body: body("ready-made"))
            let own = try makeExecutableScript(in: dir, name: "own", body: body("own-pids"))
            try Data("# Notes\n".utf8).write(to: file("sync.md"))
            var environment = IsolatedQueueEnvironment.make(logDir: dir)
            environment.runHook = { program, input, copies, onStart in
                await HookRunner(temporaryFolder: temporary, scripts: scripts, home: temporary.path)
                    .run(program, input: input, copies: copies, onStart: onStart)
            }
            let state = AppState(pipelineEnvironment: environment, settings: settings)
            state.pipeline.rebuild()
            try await settings.addBuiltInHook(.obsidian(folder: "/a"), events: notes)
            settings.addHook(at: own)
            try settings.setHook(XCTUnwrap(settings.hooks.first?.id), gets: "notes.finished", true)
            finishNotes(state.pipeline)
            func pids(_ name: String) async throws -> [pid_t] {
                await waitFor({ FileManager.default.fileExists(atPath: self.file(name).path) }, timeout: .seconds(HeldFake.noLimit))
                return try String(contentsOf: file(name), encoding: .utf8).split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) }
            }
            let (readyMade, users) = try await (pids("ready-made"), pids("own-pids"))
            XCTAssertEqual([readyMade.count, users.count], [2, 2], "test premise")
            defer { users.forEach { kill($0, SIGKILL) } }

            let delegate = AppDelegate()
            delegate.termination = state
            delegate.recordingBudget = .milliseconds(100)
            // The script always takes the second until it is killed.
            delegate.flushBudget = .seconds(30)
            delegate.log = { _ in }
            let sender = QuitTestSender()
            let replied = expectation(description: "reply")
            var hasEndedByTheReply = false
            sender.onReply = {
                hasEndedByTheReply = kill(readyMade[0], 0) != 0
                replied.fulfill()
            }
            XCTAssertEqual(delegate.shouldTerminate(replyingTo: sender), .terminateLater)
            await fulfillment(of: [replied], timeout: HeldFake.noLimit)

            XCTAssertTrue(hasEndedByTheReply, "it goes on after the app")
            // Its child got the same signal, and is gone once the system has cleared it away.
            await waitFor({ kill(readyMade[1], 0) != 0 }, timeout: .seconds(HeldFake.noLimit))
            XCTAssertEqual(kill(readyMade[1], 0), -1)
            XCTAssertEqual(users.map { kill($0, 0) }, [0, 0])
        }

        /// As one that writes to a network folder that does not answer. The job
        /// list has nothing to do with it.
        func testAHookThatCannotBeKilledIsNotTakenForTheJobList() async throws {
            let (held, end) = AsyncStream.makeStream(of: Never.self)
            defer { end.finish() }
            var environment = IsolatedQueueEnvironment.make(logDir: dir)
            environment.runHook = { _, _, _, onStart in
                onStart()
                await Task.detached { for await _ in held {} }.value
                return HookRun(outcome: .stopped)
            }
            let state = AppState(pipelineEnvironment: environment, settings: settings)
            state.pipeline.rebuild()
            try await settings.addBuiltInHook(.obsidian(folder: "/a"), events: notes)
            finishNotes(state.pipeline)
            let delegate = AppDelegate()
            delegate.termination = state
            delegate.recordingBudget = .milliseconds(50)
            // Also the limit of the real flush, which must not run out.
            delegate.flushBudget = .milliseconds(2500)
            var lines: [String] = []
            delegate.log = { lines.append($0) }
            let sender = QuitTestSender()
            let replied = expectation(description: "reply")
            sender.onReply = { replied.fulfill() }

            XCTAssertEqual(delegate.shouldTerminate(replyingTo: sender), .terminateLater)
            await fulfillment(of: [replied], timeout: HeldFake.noLimit)

            XCTAssertEqual(lines.count, 2, "\(lines)")
            XCTAssertEqual(lines.last?.contains("flush"), false, "\(lines)")
            XCTAssertEqual(lines.last?.contains("hook"), true, "\(lines)")
        }

        /// It is stopped at the end, so it gets the time a quit has.
        func testAQuitWaitsForAReadyMadeHook() async throws {
            var environment = IsolatedQueueEnvironment.make(logDir: dir)
            environment.runHook = programs.run
            let state = AppState(pipelineEnvironment: environment, settings: settings)
            state.pipeline.rebuild()
            try await settings.addBuiltInHook(.obsidian(folder: "/a"), events: notes)
            XCTAssertFalse(state.hasWorkBeforeQuit)
            finishNotes(state.pipeline)
            finishNotes(state.pipeline)
            await programs.waitForStarts(1)
            XCTAssertTrue(state.hasWorkBeforeQuit)

            var ended = 0
            let quit = Task {
                await state.finishRecordingBeforeQuit()
                return ended
            }
            for count in 1 ... 2 {
                await programs.waitForStarts(count)
                // Time for a quit that does not wait to be done too early.
                try await Task.sleep(for: .milliseconds(100))
                ended = count
                programs.endNext(.succeeded)
            }
            let endedBefore = await quit.value
            XCTAssertEqual(endedBefore, 2)
            XCTAssertFalse(state.hasWorkBeforeQuit)
        }

        /// A mix that outlasts the quit's time can still end a recording, and
        /// what is started then has nobody to stop it.
        func testNoReadyMadeHookStartsAfterTheQuitStoppedThem() async throws {
            var environment = IsolatedQueueEnvironment.make(logDir: dir)
            environment.runHook = programs.run
            let state = AppState(pipelineEnvironment: environment, settings: settings)
            state.pipeline.rebuild()
            let id = try await settings.addBuiltInHook(.obsidian(folder: "/a"), events: notes)
            finishNotes(state.pipeline)
            finishNotes(state.pipeline)
            await programs.waitForStarts(1)

            let isDone = await TerminationFlush.run(within: .seconds(10)) { await state.stopHooksBeforeQuit() }
            XCTAssertTrue(isDone, "the next one was started")
            XCTAssertFalse(state.hasWorkBeforeQuit)
            XCTAssertEqual(programs.running, 0)
            state.tearDownBeforeExit()
            let own = try makeExecutableScript(in: dir, name: "own", body: "exit 0")
            settings.addHook(at: own)
            try settings.setHook(XCTUnwrap(settings.hooks.first?.id), gets: "notes.finished", true)
            finishNotes(state.pipeline)
            await programs.waitForStarts(2)

            XCTAssertFalse(state.pipeline.hooks.isBuiltInRunning)
            XCTAssertEqual(state.pipeline.hooks.status(of: id).waiting, 0)
            XCTAssertEqual(programs.started.map(\.path), ["obsidian", own])
            programs.endNext(.succeeded)
        }

        func testNoReadyMadeHookStartsAfterAQuitThatHadNothingToWaitFor() async throws {
            var environment = IsolatedQueueEnvironment.make(logDir: dir)
            environment.runHook = programs.run
            let state = AppState(pipelineEnvironment: environment, settings: settings)
            state.pipeline.rebuild()
            try await settings.addBuiltInHook(.obsidian(folder: "/a"), events: notes)

            state.tearDownBeforeExit()
            finishNotes(state.pipeline)

            XCTAssertFalse(state.pipeline.hooks.isBuiltInRunning)
            XCTAssertEqual(state.pipeline.hooks.counts, HookDispatcher.Counts())
        }

        // MARK: - What the scripts remember

        /// The program is told to stop and still writes: its folder goes after that.
        func testTheStateOfAnOldInstanceIsRemovedOnceItsProgramHasEnded() async throws {
            let (scripts, home, temporary) = (file("scripts"), file("home"), file("tmp"))
            for folder in [scripts.appendingPathComponent("obsidian"), home, temporary] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            let started = file("started")
            let body = """
            instance=$(sed -n 's/^instance = //p' <&3)
            state=$HOME/.local/state/meeting-transcriber-hooks/obsidian-$instance
            trap 'sleep 0.5; mkdir -p "$state"; echo late >"$state/done"; exit 0' TERM
            mkdir -p "$state"
            touch '\(started.path)'
            while :; do sleep 0.05; done
            """
            _ = try makeExecutableScript(in: scripts.appendingPathComponent("obsidian"), name: "obsidian.sh", body: body)
            try Data("# Notes\n".utf8).write(to: file("sync.md"))
            let removed = expectation(description: "the state was removed")
            let controller = makeController { environment in
                environment.runHook = { program, input, copies, onStart in
                    await HookRunner(temporaryFolder: temporary, scripts: scripts, home: home.path)
                        .run(program, input: input, copies: copies, onStart: onStart)
                }
                environment.removeHookState = { instance in
                    XCTAssertFalse(Thread.isMainThread)
                    BuiltInHookState.remove(instance, home: home.path)
                    removed.fulfill()
                }
            }
            let id = try await settings.addBuiltInHook(.obsidian(folder: "/a"), events: notes)
            finishNotes(controller)
            await waitFor({ FileManager.default.fileExists(atPath: started.path) }, timeout: .seconds(HeldFake.noLimit))
            let state = home.appendingPathComponent(".local/state/meeting-transcriber-hooks")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: state.path).count, 1, "test premise")

            try await settings.changeBuiltInHook(id, to: .obsidian(folder: "/b"), events: notes)
            await fulfillment(of: [removed], timeout: HeldFake.noLimit)
            await waitFor({ controller.hooks.counts.running == 0 }, timeout: .seconds(HeldFake.noLimit))

            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: state.path), [])
        }

        /// Removed together with an entry that repeats it, the hook is gone from
        /// the list when its state may go, and its program still runs.
        func testTheStateOutlivesTheProgramAlsoWhenARepeatedEntryGoesLast() async throws {
            let (held, end) = AsyncStream.makeStream(of: Never.self)
            let hasEnded = OSAllocatedUnfairLock(initialState: false)
            let removed = expectation(description: "the state was removed")
            let controller = makeController { environment in
                environment.runHook = { _, _, _, onStart in
                    onStart()
                    // Told to stop, it takes its time.
                    await Task.detached { for await _ in held {} }.value
                    hasEnded.withLock { $0 = true }
                    return HookRun(outcome: .stopped)
                }
                environment.removeHookState = { _ in
                    XCTAssertTrue(hasEnded.withLock(\.self), "the program still writes there")
                    removed.fulfill()
                }
            }
            let id = try await settings.addBuiltInHook(.obsidian(folder: "/a"), events: notes)
            let repeated = try BuiltInHookList.Unreadable(json: JSONEncoder().encode(hook(id)))
            settings.builtInHooks.unreadable = [repeated]
            finishNotes(controller)
            await controller.hooks.waitForStarts()

            settings.removeBuiltInHook(id)
            settings.removeUnreadableBuiltInHook(repeated)
            try await Task.sleep(for: .milliseconds(100))
            end.finish()
            await fulfillment(of: [removed], timeout: HeldFake.noLimit)
        }

        /// What the app does unless a test replaces it. Only in a scratch home.
        func testProductionRemovesTheState() throws {
            try XCTSkipIf(ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] == nil, "the home folder is the user's own")
            let instance = UUID()
            let folder = URL(fileURLWithPath: NSHomeDirectory())
                .appendingPathComponent(".local/state/meeting-transcriber-hooks/webhook-\(instance.uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

            PipelineController.QueueEnvironment.production.removeHookState(instance)

            XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        }
    }
#endif
