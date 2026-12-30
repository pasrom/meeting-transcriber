#if !APPSTORE
    @testable import Automation
    @testable import Core
    @testable import MeetingTranscriber
    import os
    import XCTest

    /// Why a ready-made hook failed, in the words of its script, and what is
    /// known about a folder before one writes into it.
    final class HookFailureReasonTests: XCTestCase {
        private static let scripts = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../bundled-hooks", isDirectory: true).standardizedFileURL

        private func makeFolder() throws -> URL {
            try makeTempDirectory(prefix: "hook_folder").withoutLinks
        }

        func testTheReasonIsTheLastLineOfTheScript() {
            func reason(_ output: String, _ outcome: HookRun.Outcome = .exited(1)) -> String {
                HookFailureReason.text(HookRun(outcome: outcome, errorOutput: output), of: .webhook, home: "/Users/me")
            }
            XCTAssertEqual(reason("webhook: one\nwebhook: two\n\n"), "two")
            XCTAssertEqual(reason("webhook: cannot lock /Users/me/.local/lock"), "cannot lock ~/.local/lock")
            XCTAssertEqual(reason("webhook: a\u{1B}[31m\u{202E}b"), "a [31m b")
            let long = reason("webhook: " + String(repeating: "a", count: 500))
            XCTAssertEqual(long.count, 160)
            XCTAssertTrue(long.hasSuffix("a\u{2026}"))
            // Not by the script, so it can name a file, and so can a killed one.
            XCTAssertEqual(reason("cat: /Users/me/Vault/Weekly planning.md: No space left"), "exit code 1")
            XCTAssertEqual(reason("webhook: two", .timedOut), "still running after 10 minutes")
            XCTAssertEqual(reason("", .noAddress), "not started: the Keychain did not give the address")
            XCTAssertEqual(HookFailureReason.sentence("does macOS protect it?"), "Does macOS protect it?")
        }

        /// Whoever changes the words of a script sees here what goes by them.
        func testTheAdviceGoesByTheWordsOfTheScripts() throws {
            let scripts = try BuiltInHookKind.allCases.map { kind in
                try String(contentsOf: Self.scripts.appendingPathComponent("\(kind.rawValue)/\(kind.rawValue).sh"), encoding: .utf8)
            }.joined()
            let own = [HookRun.Outcome.noAddress, .keychainTimedOut].map(\.summary)
            for (wording, _) in HookFailureReason.help where !own.allSatisfy({ $0.contains(wording) }) {
                let template = wording.replacing(/HTTP \d+/, with: "HTTP $status")
                XCTAssertTrue(scripts.contains(template), wording)
            }
            let hint = try XCTUnwrap(scripts.firstMatch(of: /hint='([^']*)'/))
            XCTAssertEqual(HookFailureReason.hintForFiles, " (\(hint.1))")
        }

        // MARK: - The folder

        func testWhatTheFormFindsAboutAFolder() throws {
            let dir = try makeFolder()
            func file(_ name: String) -> URL {
                dir.appendingPathComponent(name)
            }
            try FileManager.default.createDirectory(at: file("Notes"), withIntermediateDirectories: false)
            try Data().write(to: file("notes.md"))
            XCTAssertNil(HookFolderFinding.look(at: file("Notes").path))
            XCTAssertEqual(HookFolderFinding.look(at: file("gone").path), .missing)
            XCTAssertEqual(HookFolderFinding.look(at: file("notes.md").path), .missing)
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: file("Notes").path)
            XCTAssertEqual(HookFolderFinding.look(at: file("Notes").path), .notWritable)
            let cloud = file("Library/Mobile Documents/iCloud~md~obsidian/Vault")
            try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
            XCTAssertEqual(HookFolderFinding.look(at: cloud.path), .iCloudDrive)
        }

        /// Not "missing": the folder can be there.
        func testAFolderTheAppMayNotLookAtIsSaidSo() throws {
            let dir = try makeFolder()
            let inside = dir.appendingPathComponent("closed/Notes")
            try FileManager.default.createDirectory(at: inside, withIntermediateDirectories: true)
            let closed = inside.deletingLastPathComponent().path
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: closed)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: closed) }
            XCTAssertEqual(HookFolderFinding.look(at: inside.path), .unknown)
        }

        /// Each look can hold a thread for as long as the disk hangs.
        @MainActor
        func testAFolderIsLookedAtOnceAtATime() async {
            let (looks, disk) = (HookFolderLooks(), DispatchSemaphore(value: 0))
            let paths = OSAllocatedUnfairLock(initialState: [String]())
            let look: @Sendable (String) -> HookFolderFinding? = { path in
                paths.withLock { $0.append(path) }
                disk.wait()
                return .notWritable
            }
            let waiting = ["/a", "/a", "/\u{E9}", "/e\u{301}"].map { looks.findings(at: $0, clock: ManualClock(), look: look) }
            await waitFor { paths.withLock(\.count) == 3 }
            XCTAssertEqual(paths.withLock { $0.filter { $0 == "/a" } }.count, 1)
            disk.signal()
            disk.signal()
            disk.signal()
            for findings in waiting {
                var all: [HookFolderFinding?] = []
                for await finding in findings {
                    all.append(finding)
                }
                XCTAssertEqual(all, [.notWritable], "the second one gets the answer too")
            }
            // Afterwards the disk is asked anew.
            disk.signal()
            for await _ in looks.findings(at: "/a", clock: ManualClock(), look: look) {}
            XCTAssertEqual(paths.withLock(\.count), 4)
        }

        /// Both at once: whichever comes first, the answer of the disk is the last
        /// word, or the form would say for good that it does not answer.
        func testTheAnswerOfTheDiskIsTheLastWord() async {
            for _ in 0 ..< 3000 {
                let (looks, clock, disk) = (HookFolderLooks(), ManualClock(), DispatchSemaphore(value: 0))
                let findings = looks.findings(at: "/a", clock: clock) { _ in disk.wait(); return .missing }
                let limit = Task.detached { await clock.advance(by: .seconds(3)) }
                Task.detached { disk.signal() }
                var last: HookFolderFinding?
                for await finding in findings {
                    last = finding
                }
                XCTAssertEqual(last, .missing)
                limit.cancel()
            }
        }

        /// The form says so after three seconds, and still takes an answer.
        func testADiskThatDoesNotAnswerIsSaidSo() async {
            let (clock, disk) = (ManualClock(), DispatchSemaphore(value: 0))
            var findings = HookFolderLooks().findings(at: "/a", clock: clock) { _ in disk.wait(); return .missing }.makeAsyncIterator()
            await clock.advance(by: .seconds(3))
            let first = await findings.next()
            XCTAssertEqual(first, .doesNotAnswer)
            disk.signal()
            let second = await findings.next()
            XCTAssertEqual(second, .missing)
            let end = await findings.next()
            if case .some = end { XCTFail("nothing comes after the answer") }
        }
    }
#endif
