#if !APPSTORE
    @testable import Automation
    @testable import Core
    import os
    @testable import Pipeline
    import XCTest

    /// The scripts of the ready-made hooks as they are shipped, started by the
    /// runner the app uses, in a home folder of the test's own.
    final class BuiltInHookRunnerTests: XCTestCase {
        // swiftlint:disable implicitly_unwrapped_optional
        private var dir: URL!
        private var receiver: WebhookReceiver!
        // swiftlint:enable implicitly_unwrapped_optional

        private static let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../..").standardizedFileURL
        private static let scripts = repository.appendingPathComponent("bundled-hooks", isDirectory: true)

        override func setUpWithError() throws {
            try super.setUpWithError()
            dir = try makeTempDirectory(prefix: "built_in_hook").withoutLinks
            for name in ["tmp", "home", "Notes"] {
                try FileManager.default.createDirectory(at: file(name), withIntermediateDirectories: true)
            }
            try Data("# Notes\n".utf8).write(to: file("notes.md"))
            try Data("Speaker A: Hello\n".utf8).write(to: file("transcript.txt"))
            receiver = try WebhookReceiver()
        }

        override func tearDownWithError() throws {
            receiver?.stop()
            if let dir { try? FileManager.default.removeItem(at: dir) }
            try super.tearDownWithError()
        }

        private func file(_ name: String) -> URL {
            dir.appendingPathComponent(name)
        }

        private func names(in folder: String) -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: file(folder).path)) ?? []).sorted()
        }

        private func runner(scripts: URL? = BuiltInHookRunnerTests.scripts) -> HookRunner {
            HookRunner(timeout: 60, temporaryFolder: file("tmp"), scripts: scripts, home: file("home").path)
        }

        private func notes(_ job: UUID = UUID()) -> HookPayload {
            HookPayload(FinishedNotes(
                jobID: job, title: MeetingTitle(text: "Weekly planning", origin: .meeting), capture: nil,
                notesPath: file("sync.md"), transcriptPath: file("sync.txt"),
                notesSource: file("notes.md"), transcriptSource: file("transcript.txt"),
            ))
        }

        private func hook(_ settings: BuiltInHookSettings) -> BuiltInHook {
            BuiltInHook(settings, events: settings.kind.events)
        }

        private func run(
            _ hook: BuiltInHook, to destination: HookDestination? = nil, _ payload: HookPayload? = nil,
            runner: HookRunner? = nil,
        ) async throws -> HookRun {
            let payload = payload ?? notes()
            let keychain = StandInKeychain()
            keychain["hook"] = destination?.entry
            let entry = StoredAPIKey(account: "hook", store: APIKeyStore(keychain: keychain.access))
            return try await (runner ?? self.runner()).run(
                .builtIn(BuiltInHookProgram(hook, destination: entry)), input: payload.line(), copies: payload.copies,
            )
        }

        private var address: HookDestination {
            HookDestination(url: receiver.url, secret: "s3cret")
        }

        // MARK: - The contract with the scripts

        /// Whoever changes the version of the contract, or a sample, sees here
        /// whether the scripts still go with it.
        func testEveryScriptTakesEverySample() async throws {
            let samples = Self.repository.appendingPathComponent("docs/hooks")
            let files = try FileManager.default.contentsOfDirectory(atPath: samples.path).filter { $0.hasSuffix(".json") }
            XCTAssertGreaterThanOrEqual(files.count, 4, "test premise")
            let all: [BuiltInHookSettings] = [
                .copyNotes(folder: file("Notes").path, transcript: false), .obsidian(folder: file("Notes").path),
                .webhook(notes: true, transcript: true),
            ]
            XCTAssertEqual(all.map(\.kind), BuiltInHookKind.allCases, "test premise")
            let copies = [
                HookFileCopy(path: "input/notes.md", source: file("notes.md"), label: "notes file"),
                HookFileCopy(path: "input/transcript.txt", source: file("transcript.txt"), label: "transcript"),
            ]
            for name in files {
                let input = try Data(contentsOf: samples.appendingPathComponent(name))
                let event = try XCTUnwrap((JSONSerialization.jsonObject(with: input) as? [String: Any])?["event"] as? String)
                for settings in all {
                    let (written, sent) = (names(in: "Notes").count, receiver.requests.count)
                    let keychain = StandInKeychain()
                    keychain["hook"] = address.entry
                    let program = BuiltInHookProgram(
                        hook(settings), destination: StoredAPIKey(account: "hook", store: APIKeyStore(keychain: keychain.access)),
                    )
                    let result = await runner().run(.builtIn(program), input: input, copies: copies)

                    let what = "\(settings.kind) \(name)"
                    XCTAssertEqual(result.outcome, .succeeded, "\(what): \(result.errorOutput)")
                    let acted = names(in: "Notes").count + receiver.requests.count > written + sent
                    XCTAssertEqual(acted, settings.kind.events.contains(event), what)
                }
            }
        }

        func testTheFolderHooksWriteTheNotes() async throws {
            let folder = file("Notes").path
            let copied = try await run(hook(.copyNotes(folder: folder, transcript: true)))
            XCTAssertEqual(copied.outcome, .succeeded, copied.errorOutput)
            XCTAssertEqual(names(in: "Notes"), ["sync.md", "sync.txt"])

            let vault = try await run(hook(.obsidian(folder: folder)))
            XCTAssertEqual(vault.outcome, .succeeded, vault.errorOutput)
            XCTAssertEqual(names(in: "Notes").count, 3)
            XCTAssertTrue(names(in: "Notes").contains { $0.contains("Weekly planning") })
        }

        func testTheWebhookGetsAddressSecretAndSwitches() async throws {
            let result = try await run(hook(.webhook(notes: true, transcript: false)), to: address)

            XCTAssertEqual(result.outcome, .succeeded, result.errorOutput)
            let request = try XCTUnwrap(receiver.requests.first)
            XCTAssertEqual(request.headers["authorization"], "Bearer s3cret")
            let json = try request.json()
            XCTAssertEqual((json["notes"] as? [String: Any])?["text"] as? String, "# Notes")
            XCTAssertTrue(json["transcript"] is NSNull)
        }

        /// The script refuses an empty secret, so without one there is no line.
        func testAWebhookWithoutASecretSendsNone() async throws {
            let result = try await run(hook(.webhook(notes: false, transcript: false)), to: HookDestination(url: receiver.url))

            XCTAssertEqual(result.outcome, .succeeded, result.errorOutput)
            XCTAssertEqual(receiver.requests.count, 1)
            XCTAssertNil(receiver.requests.first?.headers["authorization"])
        }

        /// Each remembers its events for itself, in the home it was given.
        func testAnInstanceRemembersItsOwnEvents() async throws {
            let payload = notes()
            let (first, second) = (hook(.webhook(notes: false, transcript: false)), hook(.webhook(notes: false, transcript: false)))
            for (hook, count) in [(first, 1), (first, 1), (second, 2)] {
                let result = try await run(hook, to: address, payload)
                XCTAssertEqual(result.outcome, .succeeded, result.errorOutput)
                XCTAssertEqual(receiver.requests.count, count)
            }
            XCTAssertEqual(
                names(in: "home/.local/state/meeting-transcriber-hooks"),
                [first, second].map { "webhook-\($0.instance.uuidString)" }.sorted(),
            )
        }

        /// What the app refuses to save is what the scripts refuse, asked of the
        /// scripts themselves. The app refuses more in one case: a control
        /// character that has two bytes in UTF-8, which they do not notice.
        func testTheAppRefusesWhatTheScriptsRefuse() async throws {
            let folder = file("Notes").path
            let port = receiver.port
            let secrets = ["a", "a b", "\"", "a\"b", "=", "# no comment", "p\u{E4}ss", "\"a\"", "'a'", " a", "a\t", "a\nb", "a\u{7}b"]
            let addresses = [
                "https://127.0.0.1:1/a", "https://127.0.0.1:1/@", "https://127.0.0.1:1?a=b#c", "http://localhost:\(port)", "http://127.0.0.1:/",
                "http://[::1]:\(port)/",
                "http://127.0.0.1", "HTTPS://127.0.0.1:1", "https://", "https:///a", "https://me@127.0.0.1:1", "https://127.0.0.1:1/a b",
                "https://127.0.0.1:1/\"",
                "https://127.0.0.1:1/\\", "http://127.0.0.1.example.com", "http://127.0.0.1:1x", "http://192.0.2.1", "ftp://127.0.0.1", "127.0.0.1",
                "\"https://127.0.0.1:1\"", "https://127.0.0.1:1/a\nnotes = yes",
            ]
            let folders = [folder, "\(folder)/", "Notes", "'\(folder)'", " \(folder)", "\(folder) ", "\(folder)\ntranscript = yes"]
            var attempts: [(BuiltInHookSettings, HookDestination?)] = folders.map { (.obsidian(folder: $0), nil) }
            attempts += secrets.map { (.webhook(notes: false, transcript: false), HookDestination(url: receiver.url, secret: $0)) }
            attempts += addresses.map { (.webhook(notes: false, transcript: false), HookDestination(url: $0)) }
            var refusals = 0
            for (settings, destination) in attempts {
                let program = BuiltInHookProgram(testing: settings, to: destination)
                let result = try await runner().run(.builtIn(program), input: notes().line())

                // Reached or not, an address it tried is one it accepts.
                let isRefused = result.outcome != .succeeded && !result.errorOutput.contains("not delivered") && !result.errorOutput.contains("curl error")
                let what = "\(settings) \(destination?.url ?? "") \(destination?.secret ?? ""): \(result.outcome) \(result.errorOutput)"
                // The scripts cut a space off and go on, with another value than was meant.
                let isCut = [settings.folder, destination?.secret].contains { value in
                    value.map { $0 != $0.trimmingCharacters(in: .whitespacesAndNewlines) } ?? false
                }
                XCTAssertEqual((settings.problem ?? destination?.problem) != nil, isRefused || isCut, what)
                if isRefused { refusals += 1 }
            }
            XCTAssertGreaterThan(refusals, 15, "test premise")
            XCTAssertEqual(HookDestination(url: "https://a", secret: "a\u{85}").problem, .secret)
        }

        /// Also in the failures, which the user can copy out of the window.
        func testWhatTheWebhookSaysHoldsNoAddressAndNoSecret() async throws {
            let refusing = try WebhookReceiver(status: 401)
            defer { refusing.stop() }
            let destination = HookDestination(url: refusing.url + "/T0K3N", secret: "s3cret")

            let result = try await run(hook(.webhook(notes: false, transcript: false)), to: destination)

            XCTAssertEqual(result.outcome, .exited(1))
            XCTAssertTrue(result.errorOutput.contains("401"), result.errorOutput)
            for text in ["127.0.0.1", "T0K3N", "s3cret"] {
                XCTAssertFalse("\(result)".contains(text), "\(result)")
            }
        }

        // MARK: - What the app does before the start

        func testWithoutAnAddressAWebhookIsNotStarted() async throws {
            for bad in [nil, HookDestination(url: "http://example.com")] {
                let result = try await run(hook(.webhook(notes: false, transcript: false)), to: bad)
                XCTAssertEqual(result.outcome, .noAddress)
                XCTAssertEqual(result.outcome.summary, "not started: the Keychain did not give the address")
            }
            XCTAssertEqual(names(in: "home"), [])
        }

        /// macOS can ask the user before it saves, and a run does not begin with
        /// what may be refused: it waits, and has the new one if there is one.
        @MainActor
        func testARunWaitsForASecretThatIsBeingSaved() async throws {
            for (isRefused, secret) in [(true, "s3cret"), (false, "new")] {
                let store = BuiltInHookStore()
                let settings = store.reload()
                let hook = try await store.addWebhook(settings)
                let program = BuiltInHookProgram(hook, destination: settings.storedDestination(hook.instance))
                store.keychain.ask(about: store.account(hook), for: [.write])
                let change = store.startChange(settings, hook, to: HookDestination(url: store.address.url, secret: "new"))
                await waitFor { store.keychain.waiting > 0 }

                let asked = expectation(description: "a run asked for the secret")
                let lines = Task.detached {
                    asked.fulfill()
                    return program.lines()
                }
                await fulfillment(of: [asked], timeout: 60)
                try await Task.sleep(for: .milliseconds(100))
                store.keychain.refuse(writes: isRefused)
                store.keychain.answer(about: store.account(hook))

                let text = await lines.value.flatMap { String(bytes: $0, encoding: .utf8) } ?? ""
                XCTAssertTrue(text.contains("secret = \(secret)\n"), text)
                let problem = await change.value
                XCTAssertEqual(problem, isRefused ? .keychain : nil)
                XCTAssertEqual(settings.builtInHooks.hooks, [hook])
                let destination = await settings.destination(of: hook)
                XCTAssertEqual(destination?.secret, secret)
            }
        }

        /// macOS can wait for the user's answer before it gives the address, and
        /// taking the hook away does not wait for that.
        func testAQuestionAboutTheKeychainDoesNotKeepARunFromBeingStopped() async throws {
            let keychain = StandInKeychain()
            keychain["hook"] = address.entry
            keychain.ask(about: "hook")
            let entry = StoredAPIKey(account: "hook", store: APIKeyStore(keychain: keychain.access))
            let program = BuiltInHookProgram(hook(.webhook(notes: false, transcript: false)), destination: entry)
            let (runner, input) = try (runner(), notes().line())
            let run = Task { await runner.run(.builtIn(program), input: input) }
            await waitForQuestion(keychain)

            run.cancel()
            let result = await run.value
            XCTAssertEqual(result.outcome, .stopped)
            XCTAssertEqual(keychain.waiting, 1, "it waited for the answer")
            keychain.answer(about: "hook")
            XCTAssertEqual(receiver.requests.count, 0)
        }

        /// Not that the files could not be copied, which the user would look at.
        func testAnUnansweredQuestionAboutTheKeychainIsWhatTheStatusSays() async throws {
            let keychain = StandInKeychain()
            keychain.ask(about: "hook")
            defer { keychain.answer(about: "hook") }
            let entry = StoredAPIKey(account: "hook", store: APIKeyStore(keychain: keychain.access))
            let program = BuiltInHookProgram(hook(.webhook(notes: true, transcript: false)), destination: entry)
            let payload = notes()
            let clock = ManualClock()
            let runner = HookRunner(temporaryFolder: file("tmp"), clock: clock, scripts: Self.scripts, home: file("home").path)
            let input = try payload.line()
            let run = Task { await runner.run(.builtIn(program), input: input, copies: payload.copies) }
            // The files are copied by then.
            await waitForQuestion(keychain)

            await clock.advance(by: .seconds(HookRunner.defaultTimeout))
            let result = await run.value

            XCTAssertEqual(result.outcome, .keychainTimedOut)
            XCTAssertEqual(result.outcome.summary, "not started: the Keychain did not give the address within 10 minutes")
        }

        private func waitForQuestion(_ keychain: StandInKeychain) async {
            for _ in 0 ..< 1000 where keychain.waiting == 0 {
                try? await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(keychain.waiting, 1)
        }

        /// A script of the test's own in the place of a ready-made one.
        private func makeScripts(_ body: String) throws -> URL {
            let folder = file("scripts/webhook")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            _ = try makeExecutableScript(in: folder, name: "webhook.sh", body: body)
            return file("scripts")
        }

        func testTheSettingsComeOnDescriptorThree() async throws {
            let hook = hook(.webhook(notes: true, transcript: false))
            let scripts = try makeScripts("""
            [ "$MEETING_TRANSCRIBER_HOOK_SETTINGS_FD" = 3 ] || exit 2
            [ "$(stat -f %HT <&3)" = 'Fifo File' ] || exit 3
            cat <&3 >&2
            ls -A >&2
            exit 1
            """)

            let result = try await run(hook, to: address, runner: runner(scripts: scripts))

            XCTAssertEqual(result.outcome, .exited(1))
            XCTAssertEqual(result.errorOutput, """
            instance = \(hook.instance.uuidString)
            notes = yes
            secret = s3cret
            transcript = no
            url = \(receiver.url)
            input

            """, "or something else lies in its folder")
        }

        /// The app can have the file itself as the descriptor the program finds
        /// it on. Asked with another number than 3, which in a test process can
        /// belong to the system, and touching that ends the process.
        func testTheSettingsArriveWhicheverDescriptorTheAppHasThemOn() async throws {
            let workspace = try HookWorkspace(in: file("tmp"), input: Data(), hasSettings: true)
            defer { workspace.remove() }
            try workspace.handOver(Data("a = b\n".utf8))
            let settings = try XCTUnwrap(workspace.settings).fileHandleForReading
            XCTAssertEqual(fcntl(settings.fileDescriptor, F_GETFD) & FD_CLOEXEC, FD_CLOEXEC, "test premise")
            let script = try makeExecutableScript(in: dir, name: "hook", body: "[ \"$(cat <&\(settings.fileDescriptor))\" = 'a = b' ]")
            let process = DisclaimedProcess(
                path: script, environment: [:], folder: dir, input: workspace.input, errorOutput: workspace.errorOutput,
                settings: settings, settingsDescriptor: settings.fileDescriptor,
            )

            _ = try await BoundedProcess(process).run(timeout: 60)

            XCTAssertEqual(process.end, .exited(0))
        }

        /// Not in a file, and not by another program the app starts meanwhile.
        func testNobodyElseCanOpenTheSettings() throws {
            let workspace = try HookWorkspace(in: file("tmp"), input: Data(), hasSettings: true)
            defer { workspace.remove() }
            try workspace.handOver(Data("a = b\n".utf8))
            let pipe = try XCTUnwrap(workspace.settings)
            let settings = pipe.fileHandleForReading

            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: workspace.folder.path), [])
            var info = stat()
            XCTAssertEqual(fstat(settings.fileDescriptor, &info), 0)
            XCTAssertEqual(info.st_mode & S_IFMT, S_IFIFO)
            XCTAssertEqual(fcntl(settings.fileDescriptor, F_GETFD) & FD_CLOEXEC, FD_CLOEXEC)
            // Returns only when the other end is closed.
            XCTAssertEqual(try settings.readToEnd(), Data("a = b\n".utf8))

            let tooMuch = try HookWorkspace(in: file("tmp"), input: Data(), hasSettings: true)
            defer { tooMuch.remove() }
            XCTAssertEqual(try fcntl(XCTUnwrap(tooMuch.settings).fileHandleForWriting.fileDescriptor, F_GETFD) & FD_CLOEXEC, FD_CLOEXEC)
            XCTAssertThrowsError(try tooMuch.handOver(Data(count: 1_000_000)), "it would wait for a reader that comes later")
        }

        /// The longest the app takes, through the pipe and the script to the server.
        func testTheLongestAddressAndSecretArriveWhole() async throws {
            func filled(_ start: String, to count: Int) -> String {
                start + String(repeating: "x", count: count - start.utf8.count)
            }
            let longest = HookDestination(url: filled("\(receiver.url)/", to: 4096), secret: filled("s", to: 4096))
            XCTAssertNil(longest.problem)
            XCTAssertEqual(HookDestination(url: longest.url + "x").problem, .address)
            XCTAssertEqual(HookDestination(url: "https://a", secret: filled("s", to: 4097)).problem, .secret)

            let result = try await run(hook(.webhook(notes: true, transcript: true)), to: longest)

            XCTAssertEqual(result.outcome, .succeeded, result.errorOutput)
            let request = try XCTUnwrap(receiver.requests.first)
            XCTAssertEqual(request.headers["authorization"], "Bearer \(longest.secret ?? "")")
            XCTAssertTrue(longest.url.hasSuffix(request.path) && request.path.utf8.count > 4000, request.path)
        }

        func testAHookOfTheUsersOwnGetsNoSettings() async throws {
            let hook = try makeExecutableScript(in: dir, name: "hook", body: """
            [ -z "${MEETING_TRANSCRIBER_HOOK_SETTINGS_FD+set}" ] || exit 1
            (: <&3) 2>/dev/null && exit 2
            exit 0
            """)
            let result = await runner().run(.file(hook), input: Data())
            XCTAssertEqual(result.outcome, .succeeded)
        }

        /// What a script does not open is not copied: the copies lie open to the
        /// user's other programs while it runs.
        func testOnlyTheNeededFilesAreCopied() async throws {
            let expected: [(BuiltInHookSettings, String)] = [
                (.webhook(notes: false, transcript: false), ""), (.webhook(notes: true, transcript: false), "notes.md\n"),
                (.webhook(notes: false, transcript: true), "transcript.txt\n"), (.webhook(notes: true, transcript: true), "notes.md\ntranscript.txt\n"),
            ]
            let runner = try runner(scripts: makeScripts("ls input >&2 2>/dev/null; exit 1"))
            var copies = notes().copies
            copies.append(HookFileCopy(path: "input/mix.wav", source: file("notes.md"), label: "recording", mayBeCloned: true))
            for (settings, files) in expected {
                let program = BuiltInHookProgram(testing: settings, to: address)
                let inTest = await runner.run(.builtIn(program), input: Data(), copies: copies)
                XCTAssertEqual(inTest.errorOutput, "", "a test has no files")

                let result = try await run(hook(settings), to: address, runner: runner)
                XCTAssertEqual(result.errorOutput, files, "\(settings)")
            }
            XCTAssertEqual(BuiltInHookSettings.copyNotes(folder: "/a", transcript: true).neededCopies, ["notes", "transcript"])
            XCTAssertEqual(BuiltInHookSettings.copyNotes(folder: "/a", transcript: false).neededCopies, ["notes"])
            XCTAssertEqual(BuiltInHookSettings.obsidian(folder: "/a").neededCopies, ["notes"])
        }

        // MARK: - The script file

        func testAReplacedScriptIsNotStarted() async throws {
            let ran = file("ran")
            let scripts = try makeScripts("touch '\(ran.path)'")
            let script = scripts.appendingPathComponent("webhook/webhook.sh")
            let hook = hook(.webhook(notes: false, transcript: false))
            func outcome() async throws -> HookRun.Outcome {
                try await run(hook, to: address, runner: runner(scripts: scripts)).outcome
            }

            try FileManager.default.setAttributes([.posixPermissions: 0o775], ofItemAtPath: script.path)
            var result = try await outcome()
            XCTAssertEqual(result, .refused(.writableByOthers))
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

            let elsewhere = file("elsewhere.sh")
            try FileManager.default.moveItem(at: script, to: elsewhere)
            result = try await outcome()
            XCTAssertEqual(result, .refused(.missing))
            try FileManager.default.createSymbolicLink(at: script, withDestinationURL: elsewhere)
            result = try await outcome()
            XCTAssertEqual(result, .refused(.link))
            XCTAssertFalse(FileManager.default.fileExists(atPath: ran.path))

            try FileManager.default.removeItem(at: script)
            try FileManager.default.moveItem(at: elsewhere, to: script)
            // Nor through a folder that is one.
            for folder in [script.deletingLastPathComponent(), scripts] {
                try FileManager.default.moveItem(at: folder, to: elsewhere)
                try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: elsewhere)
                result = try await outcome()
                XCTAssertEqual(result, .refused(.link), folder.lastPathComponent)
                try FileManager.default.removeItem(at: folder)
                try FileManager.default.moveItem(at: elsewhere, to: folder)
            }
            result = try await outcome()
            XCTAssertEqual(result, .succeeded, "test premise")
        }

        /// The app can belong to another account of the Mac, or to root.
        func testTheOwnerOfAScriptInTheAppDoesNotCount() {
            // Comes with macOS, and is neither the user's nor root's.
            let path = "/usr/bin/cu"
            XCTAssertEqual(HookFileProblem.check(path), .foreignOwner, "test premise")
            XCTAssertNil(HookFileProblem.checkBuiltIn(path))
        }

        /// Where the builds put them.
        func testTheScriptsAreLookedForInTheApp() throws {
            let build = try String(contentsOf: Self.repository.appendingPathComponent("scripts/lib/bundled-hooks.sh"), encoding: .utf8)
            let folder = try XCTUnwrap(build.firstMatch(of: /BUNDLED_HOOKS_IN_APP="Contents\/Resources\/([^"]+)"/)?.1)
            let resources = try XCTUnwrap(Bundle.main.resourceURL)
            XCTAssertEqual(HookRunner.bundledScripts?.path, resources.appendingPathComponent(String(folder)).path)
        }
    }
#endif
