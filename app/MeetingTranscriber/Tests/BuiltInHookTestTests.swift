#if !APPSTORE
    @testable import Automation
    @testable import Core
    import XCTest

    /// The test of a ready-made hook with the shipped scripts, in a home folder of the test's own.
    @MainActor
    final class BuiltInHookTestTests: XCTestCase {
        private static let scripts = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../bundled-hooks", isDirectory: true).standardizedFileURL
        private let webhook = BuiltInHookSettings.webhook(notes: true, transcript: true)

        // swiftlint:disable:next implicitly_unwrapped_optional
        private var dir: URL!

        override func setUpWithError() throws {
            try super.setUpWithError()
            dir = try makeTempDirectory(prefix: "built_in_hook_test").withoutLinks
            for name in ["tmp", "home", "Notes"] {
                try FileManager.default.createDirectory(at: dir.appendingPathComponent(name), withIntermediateDirectories: false)
            }
        }

        override func tearDownWithError() throws {
            if let dir { try? FileManager.default.removeItem(at: dir) }
            try super.tearDownWithError()
        }

        private func runner(clock: any Clock<Duration> = SuspendingClock(), scripts: URL = BuiltInHookTestTests.scripts) -> HookRunner {
            HookRunner(
                temporaryFolder: dir.appendingPathComponent("tmp"), clock: clock, scripts: scripts,
                home: dir.appendingPathComponent("home").path,
            )
        }

        private func names(in folder: String) throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent(folder).path)
        }

        private func assertWorked(_ result: BuiltInHookTest.Result, line: UInt = #line) {
            if case .worked = result { return }
            XCTFail("\(result)", line: line)
        }

        /// Marked as tests where they arrive, and nothing is remembered: the
        /// second one does its work again, with an ID of its own.
        func testATestArrivesAsOneAndIsNotRemembered() async throws {
            let receiver = try WebhookReceiver()
            defer { receiver.stop() }
            for count in 1 ... 2 {
                let result = await BuiltInHookTest.send(webhook, to: HookDestination(url: receiver.url, secret: "s3cret"), with: runner())
                assertWorked(result)
                XCTAssertEqual(receiver.requests.count, count)
            }
            let bodies = try receiver.requests.map { try $0.json() }
            XCTAssertEqual(bodies.map { $0["test"] as? Bool }, [true, true])
            XCTAssertEqual(Set(bodies.compactMap { $0["event_id"] as? String }).count, 2)
            XCTAssertEqual(receiver.requests.first?.headers["authorization"], "Bearer s3cret")

            let folder = dir.appendingPathComponent("Notes").path
            for (settings, count) in [(BuiltInHookSettings.copyNotes(folder: folder, transcript: true), 1), (.obsidian(folder: folder), 2)] {
                let result = await BuiltInHookTest.send(settings, to: nil, with: runner())
                assertWorked(result)
                XCTAssertEqual(try names(in: "Notes").count, count)
            }
            XCTAssertTrue(try names(in: "Notes").allSatisfy { $0.hasPrefix("Meeting Transcriber test") })
            XCTAssertEqual(try names(in: "home"), [])
        }

        /// One attempt, where a real event would be tried again for minutes.
        func testAFailureSaysWhatFailed() async throws {
            for (status, reason) in [
                (500, "not delivered: the server answered HTTP 500"),
                (401, "the server answered HTTP 401, so this was not tried again"),
            ] {
                let receiver = try WebhookReceiver(status: status)
                defer { receiver.stop() }
                let result = await BuiltInHookTest.send(webhook, to: HookDestination(url: receiver.url), with: runner())
                XCTAssertEqual(result, .failed(reason: reason))
                XCTAssertEqual(receiver.requests.count, 1)
            }
            let gone = await BuiltInHookTest.send(.obsidian(folder: "/nowhere"), to: nil, with: runner())
            XCTAssertEqual(gone, .failed(reason: "the settings name a folder that is not there (a comment needs a line of its own)"))
            let missing = await BuiltInHookTest.send(webhook, to: HookDestination(url: "https://a"), with: runner(scripts: dir))
            XCTAssertEqual(missing, .failed(reason: "not started: the file is gone"))
        }

        func testWhatTheScriptWouldRefuseIsNotTried() async {
            let attempts: [(BuiltInHookSettings, HookDestination?, BuiltInHookProblem)] = [
                (.obsidian(folder: "Notes"), nil, .folder), (webhook, nil, .address),
                (webhook, HookDestination(url: "http://a"), .address), (webhook, HookDestination(url: "https://a", secret: "a "), .secret),
            ]
            for (settings, destination, problem) in attempts {
                let result = await BuiltInHookTest.send(settings, to: destination, with: runner())
                XCTAssertEqual(result, .invalid(problem))
            }
        }

        /// The script adds to it, so this looks at what the app sends.
        func testEachTestHasAnEventIDOfItsOwn() async throws {
            let folder = dir.appendingPathComponent("scripts/webhook")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            _ = try makeExecutableScript(in: folder, name: "webhook.sh", body: "plutil -extract event_id raw -o - - >&2; exit 1")
            var ids: Set<String> = []
            for _ in 1 ... 2 {
                let result = await BuiltInHookTest.send(
                    webhook, to: HookDestination(url: "https://a"), with: runner(scripts: folder.deletingLastPathComponent()),
                )
                guard case let .failed(id) = result, id.hasSuffix(":notes.finished") else { throw XCTestError(.failureWhileWaiting) }
                ids.insert(id)
            }
            XCTAssertEqual(ids.count, 2)
        }

        func testOneThatHangsEndsAtTheLimit() async throws {
            let clock = ManualClock()
            let (runner, started) = try (hangingRunner(clock: clock), dir.appendingPathComponent("started"))
            let test = Task { [webhook] in await BuiltInHookTest.send(webhook, to: HookDestination(url: "https://a"), with: runner) }
            await waitFor({ FileManager.default.fileExists(atPath: started.path) }, timeout: .seconds(HeldFake.noLimit))
            await clock.advance(by: .seconds(30))

            let result = await test.value
            XCTAssertEqual(result, .failed(reason: "still running after 30 seconds"))
        }

        /// The script has to be the one that gives up first, or its reason is lost.
        func testTheLimitIsLongerThanThatOfTheScript() throws {
            let script = try String(contentsOf: Self.scripts.appendingPathComponent("webhook/webhook.sh"), encoding: .utf8)
            let limit = try XCTUnwrap(script.split(separator: "\n").compactMap { line in
                line.hasPrefix("    time_limit=") ? TimeInterval(line.dropFirst("    time_limit=".count)) : nil
            }.first)
            XCTAssertEqual(limit, 25, "test premise")
            XCTAssertGreaterThan(BuiltInHookTest.timeout, limit)
        }

        /// A test process has no scripts in its app, so where they are looked for
        /// is read off the dispatcher as the app makes it. That a test uses this
        /// runner is what the tests below show, with one of their own.
        func testATestLooksForTheScriptInTheApp() throws {
            let hooks = HookDispatcher(hooks: { [] }, notifier: SilentNotifier())
            let runner = try XCTUnwrap(Mirror(reflecting: hooks).descendant("testRunner") as? HookRunner)
            let scripts = Mirror(reflecting: runner).descendant("scripts") as? URL
            XCTAssertEqual(try XCTUnwrap(scripts), HookRunner.bundledScripts)
        }

        /// It would send for up to half a minute, with nobody to stop it.
        func testAQuitEndsATestAndStartsNoOther() async throws {
            let (hooks, started) = try (makeDispatcher(testRunner: hangingRunner()), dir.appendingPathComponent("started"))
            let destination = HookDestination(url: "https://a")
            let test = Task { [webhook] in await hooks.sendTest(webhook, to: destination) }
            await waitFor({ FileManager.default.fileExists(atPath: started.path) }, timeout: .seconds(HeldFake.noLimit))
            XCTAssertTrue(hooks.isBuiltInRunning)

            await hooks.stopBuiltIns()

            XCTAssertFalse(hooks.isBuiltInRunning)
            let result = await test.value
            XCTAssertEqual(result, .failed(reason: "working"))
            try FileManager.default.removeItem(at: started)
            let next = await hooks.sendTest(webhook, to: destination)
            XCTAssertEqual(next, .failed(reason: "stopped"))
            XCTAssertFalse(FileManager.default.fileExists(atPath: started.path))
        }

        func testATestEndsWithTheTaskThatWaitsForIt() async throws {
            let (hooks, started) = try (makeDispatcher(testRunner: hangingRunner()), dir.appendingPathComponent("started"))
            let test = Task { [webhook] in await hooks.sendTest(webhook, to: HookDestination(url: "https://a")) }
            await waitFor({ FileManager.default.fileExists(atPath: started.path) }, timeout: .seconds(HeldFake.noLimit))

            test.cancel()

            let result = await test.value
            XCTAssertEqual(result, .failed(reason: "working"))
            XCTAssertFalse(hooks.isBuiltInRunning)
        }

        private func makeDispatcher(testRunner: HookRunner) -> HookDispatcher {
            HookDispatcher(hooks: { [] }, notifier: SilentNotifier(), run: HookDispatcher.runProgram, testRunner: testRunner)
        }

        /// Its script says "working", creates `started` and goes on for a minute.
        private func hangingRunner(clock: any Clock<Duration> = SuspendingClock()) throws -> HookRunner {
            let folder = dir.appendingPathComponent("scripts/webhook")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let started = dir.appendingPathComponent("started")
            _ = try makeExecutableScript(in: folder, name: "webhook.sh", body: "echo working >&2; touch '\(started.path)'; exec sleep 60")
            return runner(clock: clock, scripts: folder.deletingLastPathComponent())
        }
    }
#endif
