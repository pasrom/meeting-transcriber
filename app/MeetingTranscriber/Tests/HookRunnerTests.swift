#if !APPSTORE
    @testable import Automation
    import os
    import XCTest

    /// Real programs, started the way a hook is. Those that have to be
    /// stopped, or to outlive something, are `HeldFake`s.
    final class HookRunnerTests: XCTestCase {
        // swiftlint:disable:next implicitly_unwrapped_optional
        private var dir: URL!

        override func setUpWithError() throws {
            try super.setUpWithError()
            dir = try makeTempDirectory(prefix: "hook_runner")
            try FileManager.default.createDirectory(at: temporaryFolder, withIntermediateDirectories: true)
        }

        override func tearDownWithError() throws {
            if let dir { try? FileManager.default.removeItem(at: dir) }
            try super.tearDownWithError()
        }

        private var temporaryFolder: URL {
            dir.appendingPathComponent("tmp", isDirectory: true)
        }

        /// The program ends by itself, so the limit is one it never meets.
        private func run(_ body: String, input: Data = Data("{}\n".utf8)) async throws -> HookRun {
            let hook = try makeExecutableScript(in: dir, name: "hook", body: body)
            return await HookRunner(timeout: HeldFake.noLimit, temporaryFolder: temporaryFolder).run(hook, input: input)
        }

        private func makeFile(_ name: String, _ content: Data = Data()) throws -> URL {
            try content.write(to: output(name))
            return output(name)
        }

        private func output(_ name: String) -> URL {
            dir.appendingPathComponent(name)
        }

        // MARK: - Input

        func testTheInputArrivesByteForByteAndEnds() async throws {
            let input = Data((0 ..< 300_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })

            let result = try await run("cat > '\(output("copy").path)'", input: input)

            XCTAssertEqual(result.outcome, .succeeded)
            XCTAssertEqual(try Data(contentsOf: output("copy")), input)
        }

        /// More than a pipe holds, to a program that does not read it, or
        /// closes it at once.
        func testAProgramThatIgnoresItsInputBlocksNothing() async throws {
            let input = Data(count: 1_000_000)
            for body in ["exit 0", "exec <&-; exit 0", "head -c 1 > /dev/null"] {
                let result = try await run(body, input: input)
                XCTAssertEqual(result.outcome, .succeeded, body)
            }
        }

        func testTheProgramCannotWriteToItsInput() async throws {
            let result = try await run("(echo changed >&0) 2>/dev/null && exit 1; exit 0")
            XCTAssertEqual(result.outcome, .succeeded)
        }

        // MARK: - Result

        func testTheExitCodeAndTheSignalAreReported() async throws {
            let failed = try await run("echo 'no such server' >&2; exit 3")
            XCTAssertEqual(failed.outcome, .exited(3))
            XCTAssertEqual(failed.errorOutput, "no such server\n")

            let killed = try await run("kill -USR1 $$; sleep 5")
            XCTAssertEqual(killed.outcome, .signalled(SIGUSR1))
        }

        /// A script without a first line: the system refuses it, and no shell
        /// steps in for it.
        func testAScriptWithoutAShebangIsNotStarted() async throws {
            let hook = output("plain")
            try "touch '\(output("ran").path)'\n".write(to: hook, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)

            let result = await HookRunner(temporaryFolder: temporaryFolder).run(hook.path, input: Data())

            XCTAssertEqual(result.outcome, .notStarted(ENOEXEC))
            XCTAssertTrue(result.outcome.summary.contains("#!/bin/sh"), result.outcome.summary)
            XCTAssertFalse(FileManager.default.fileExists(atPath: output("ran").path))
        }

        func testAFileThatFailsTheCheckIsNotStarted() async throws {
            let hook = try makeExecutableScript(in: dir, name: "hook", body: "touch '\(output("ran").path)'")
            try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: hook)

            let result = await HookRunner(temporaryFolder: temporaryFolder).run(hook, input: Data())

            XCTAssertEqual(result.outcome, .refused(.writableByOthers))
            XCTAssertFalse(FileManager.default.fileExists(atPath: output("ran").path))
        }

        func testAMissingTemporaryFolderIsAResultAndNoCrash() async throws {
            let hook = try makeExecutableScript(in: dir, name: "hook", body: "exit 0")
            let result = await HookRunner(temporaryFolder: output("nowhere")).run(hook, input: Data())
            guard case .notStarted = result.outcome else {
                XCTFail("\(result.outcome)")
                return
            }
        }

        // MARK: - Standard error

        func testOnlyTheEndOfAHugeErrorOutputIsKept() async throws {
            let result = try await run("/usr/bin/perl -e 'print STDERR \"x\" x 5_000_000, \"the end\"'; exit 1")

            XCTAssertEqual(result.outcome, .exited(1))
            XCTAssertEqual(result.errorOutput.utf8.count, HookRunner.errorTailBytes)
            XCTAssertTrue(result.errorOutput.hasSuffix("xxthe end"))
        }

        /// The program looks at its own standard error: emptied while it
        /// runs, it gets a place back, and the program is left alone.
        func testAnErrorOutputWithoutEndDoesNotFillTheDisk() async throws {
            let result = try await run("""
            exec /usr/bin/perl -e '
              syswrite(STDERR, "x" x 4_000_000);
              for (1 .. 200) {
                if (-s STDERR < 4_000_000) { syswrite(STDERR, "still here"); exit 0; }
                select(undef, undef, undef, 0.1);
              }
              exit 1;
            '
            """)

            XCTAssertEqual(result.outcome, .succeeded, "nobody emptied it")
            XCTAssertTrue(result.errorOutput.hasSuffix("xxstill here"), String(result.errorOutput.suffix(40)))
        }

        func testAnErrorOutputCutInsideACharacterIsStillText() async throws {
            let result = try await run("/usr/bin/perl -e 'print STDERR \"\\xc3\\xa4\" x 5000, \".\"'; exit 1")
            XCTAssertEqual(result.errorOutput.first, "\u{E4}")
            XCTAssertFalse(result.errorOutput.contains("\u{FFFD}"))
        }

        // MARK: - What it runs in

        /// Nothing of the app's own environment gets through, which this
        /// process has plenty of.
        func testTheEnvironmentIsAFixedList() async throws {
            setenv("HOOK_TEST_SECRET", "s3cret", 1)
            defer { unsetenv("HOOK_TEST_SECRET") }
            _ = try await run("/usr/bin/env > '\(output("env").path)'")

            let lines = try String(contentsOf: output("env"), encoding: .utf8).split(separator: "\n")
            let names = Set(lines.compactMap { $0.split(separator: "=").first.map(String.init) })
            // The last three are the shell's own.
            XCTAssertEqual(names, ["HOME", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG", "PATH", "PWD", "SHLVL", "_"])
            XCTAssertTrue(lines.contains("PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"))
            XCTAssertTrue(lines.contains("HOME=\(NSHomeDirectory())"))
        }

        func testItGetsNoArgumentsAndNoOpenFileOfTheApp() async throws {
            let secret = output("secret")
            try Data("s3cret".utf8).write(to: secret)
            let descriptor = open(secret.path, O_RDONLY)
            defer { close(descriptor) }
            XCTAssertGreaterThan(descriptor, 2)

            let result = try await run("""
            [ $# -eq 0 ] || exit 1
            (cat <&\(descriptor)) 2>/dev/null && exit 2
            exit 0
            """)
            XCTAssertEqual(result.outcome, .succeeded)
        }

        func testItWorksInAnEmptyPrivateFolderThatIsRemoved() async throws {
            let result = try await run("""
            pwd -P > '\(output("folder").path)'
            [ -z "$(ls -A)" ] || exit 1
            [ "$(stat -f %Lp .)" = 700 ] || exit 2
            mkdir sub && touch sub/file
            """)

            XCTAssertEqual(result.outcome, .succeeded)
            let folder = try XCTUnwrap(readFirstLine(of: output("folder")))
            XCTAssertEqual(
                URL(fileURLWithPath: folder).deletingLastPathComponent().lastPathComponent, temporaryFolder.lastPathComponent,
            )
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temporaryFolder.path), [])
        }

        /// By name in the folder it starts in, to read and for the user only,
        /// and gone with the folder.
        func testAScriptReadsTheCopiesInItsFolder() async throws {
            let source = output("20260115_sync.md")
            try Data("# Notes \u{E4}\n".utf8).write(to: source)
            let hook = try makeExecutableScript(in: dir, name: "hook", body: """
            [ "$(stat -f %Lp . input input/notes.md | tr '\\n' ' ')" = "700 700 400 " ] || exit 2
            (echo changed >> input/notes.md) 2>/dev/null && exit 3
            cat input/notes.md > '\(output("read").path)'
            """)

            let result = await HookRunner(temporaryFolder: temporaryFolder)
                .run(hook, input: Data(), copies: [HookFileCopy(path: "input/notes.md", source: source.withoutLinks, label: "notes file")])

            XCTAssertEqual(result.outcome, .succeeded)
            XCTAssertEqual(try String(contentsOf: output("read"), encoding: .utf8), "# Notes \u{E4}\n")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temporaryFolder.path), [])
        }

        /// A file that is gone, that is no file, that is too large, or that
        /// somebody replaced by a link to another one, or its folder. The hook could not do its work, so it does not
        /// start, and nothing of the others stays behind.
        func testWithoutACopyOfEveryFileTheHookIsNotStarted() async throws {
            let source = output("source")
            try Data("text".utf8).write(to: source)
            try FileManager.default.createSymbolicLink(at: output("link"), withDestinationURL: source)
            XCTAssertEqual(mkfifo(output("pipe").path, 0o600), 0)
            let hook = try makeExecutableScript(in: dir, name: "hook", body: "touch '\(output("ran").path)'")
            try FileManager.default.createDirectory(at: output("folder"), withIntermediateDirectories: false)
            try Data("text".utf8).write(to: output("folder/file"))
            try FileManager.default.createSymbolicLink(at: output("folder-link"), withDestinationURL: output("folder"))
            let large = try FileHandle(forWritingTo: makeFile("large"))
            try large.truncate(atOffset: UInt64(HookWorkspace.maxCopyBytes) + 1)
            let folder = dir.withoutLinks
            let kept = HookFileCopy(path: "input/notes.md", source: source.withoutLinks, label: "notes file")
            for name in ["nowhere", "tmp", "link", "pipe", "folder-link/file", "large"] {
                let bad = folder.appendingPathComponent(name)
                let result = await HookRunner(temporaryFolder: temporaryFolder)
                    .run(hook, input: Data(), copies: [kept, HookFileCopy(path: "input/transcript.txt", source: bad, label: "transcript")])

                XCTAssertEqual(result.outcome, .notCopied("transcript"), name)
                XCTAssertEqual(result.outcome.summary, "not started: the transcript could not be copied")
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temporaryFolder.path), [])
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: output("ran").path))

            let result = await HookRunner(temporaryFolder: temporaryFolder).run(hook, input: Data(), copies: [kept])
            XCTAssertEqual(result.outcome, .succeeded, "test premise: it runs otherwise")
        }

        func testAFileOfTheLargestSizeIsCopied() async throws {
            let source = try makeFile("large")
            try FileHandle(forWritingTo: source).truncate(atOffset: UInt64(HookWorkspace.maxCopyBytes))
            let hook = try makeExecutableScript(in: dir, name: "hook", body: "stat -f %z input/notes.md >&2; exit 1")

            let result = await HookRunner(temporaryFolder: temporaryFolder)
                .run(hook, input: Data(), copies: [HookFileCopy(path: "input/notes.md", source: source.withoutLinks, label: "notes file")])

            XCTAssertEqual(result.errorOutput, "\(HookWorkspace.maxCopyBytes)\n")
        }

        /// Past that size a recording is cloned, also a locked one, and the copy
        /// goes with the folder.
        func testALargeRecordingIsCloned() async throws {
            let source = try makeFile("large", Data("RIFF".utf8)).withoutLinks
            try FileHandle(forWritingTo: source).truncate(atOffset: UInt64(HookWorkspace.maxCopyBytes) + 1)
            XCTAssertEqual(chflags(source.path, UInt32(UF_IMMUTABLE)), 0)
            defer { chflags(source.path, 0) }
            let hook = try makeExecutableScript(in: dir, name: "hook", body: "stat -f '%z %Lp %f' input/mix.wav >&2; head -c 4 input/mix.wav >&2; exit 1")
            let copy = HookFileCopy(path: "input/mix.wav", source: source, label: "recording", mayBeCloned: true)
            XCTAssertTrue(copy.isPossible(in: temporaryFolder))

            let result = await HookRunner(temporaryFolder: temporaryFolder).run(hook, input: Data(), copies: [copy])

            XCTAssertEqual(result.errorOutput, "\(HookWorkspace.maxCopyBytes + 1) 400 0\nRIFF")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temporaryFolder.path), [])
        }

        /// Its file in the staging folder can be a second name of it.
        func testARecordingWithASecondNameIsCopied() async throws {
            let source = try makeFile("mix", Data("RIFF".utf8)).withoutLinks
            try FileManager.default.linkItem(at: source, to: dir.appendingPathComponent("staging"))
            let hook = try makeExecutableScript(in: dir, name: "hook", body: "cat input/mix.wav >&2; exit 1")
            let copy = HookFileCopy(path: "input/mix.wav", source: source, label: "recording", mayBeCloned: true)

            let result = await HookRunner(temporaryFolder: temporaryFolder).run(hook, input: Data(), copies: [copy])

            XCTAssertEqual(result.errorOutput, "RIFF")
        }

        /// What the payload promises is what the start does.
        func testACopyThatCannotBeMadeIsKnownBefore() throws {
            let large = try makeFile("large").withoutLinks
            try FileHandle(forWritingTo: large).truncate(atOffset: UInt64(HookWorkspace.maxCopyBytes) + 1)
            func isPossible(_ source: URL, cloned: Bool = true, in parent: URL? = nil) -> Bool {
                HookFileCopy(path: "input/a", source: source, label: "a", mayBeCloned: cloned).isPossible(in: parent ?? temporaryFolder)
            }

            XCTAssertTrue(isPossible(large))
            XCTAssertFalse(isPossible(large, cloned: false))
            // Another volume that can clone, there on every Mac.
            let preboot = URL(fileURLWithPath: "/System/Volumes/Preboot")
            let values = try preboot.resourceValues(forKeys: [.volumeSupportsFileCloningKey])
            XCTAssertTrue(try XCTUnwrap(values.volumeSupportsFileCloning), "test premise")
            XCTAssertFalse(isPossible(large, in: preboot))
            // One that cannot clone.
            XCTAssertFalse(isPossible(large, in: URL(fileURLWithPath: "/dev")))
            XCTAssertTrue(try isPossible(makeFile("small"), in: URL(fileURLWithPath: "/dev")))
            XCTAssertFalse(isPossible(output("gone")))
            XCTAssertFalse(isPossible(temporaryFolder))
        }

        /// A stop while the files are copied is a stop, and not a copy that
        /// failed: the user withdrew the hook.
        func testAStopWhileCopyingStartsNothing() async throws {
            let source = try makeFile("source", Data("text".utf8)).withoutLinks
            let hook = try makeExecutableScript(in: dir, name: "hook", body: "touch '\(output("ran").path)'")
            let runner = HookRunner(temporaryFolder: temporaryFolder)
            let copies = [
                HookFileCopy(path: "input/notes.md", source: source, label: "notes file"),
                // Not reached: this one would fail.
                HookFileCopy(path: "input/transcript.txt", source: output("gone"), label: "transcript"),
            ]
            let run = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return await runner.run(hook, input: Data(), copies: copies)
            }

            let result = await run.value

            XCTAssertEqual(result.outcome, .stopped)
            XCTAssertFalse(FileManager.default.fileExists(atPath: output("ran").path))
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: temporaryFolder.path), [])
        }

        /// The dispatcher starts a run from the main actor. `add` asserts that
        /// it does not copy there.
        @MainActor
        func testARunFromTheMainActorCopiesElsewhere() async throws {
            let source = try makeFile("source", Data("text".utf8)).withoutLinks
            let hook = try makeExecutableScript(in: dir, name: "hook", body: "exit 0")

            let result = await HookRunner(temporaryFolder: temporaryFolder)
                .run(hook, input: Data(), copies: [HookFileCopy(path: "input/notes.md", source: source, label: "notes file")])

            XCTAssertEqual(result.outcome, .succeeded)
        }

        /// The copies take time, in which the file can change.
        func testTheFileIsCheckedAgainRightBeforeTheStart() async throws {
            let hook = try makeExecutableScript(in: dir, name: "hook", body: "touch '\(output("ran").path)'")
            let checks = OSAllocatedUnfairLock(initialState: 0)
            let runner = HookRunner(temporaryFolder: temporaryFolder) { _ in
                checks.withLock { $0 += 1; return $0 == 1 ? nil : .writableByOthers }
            }

            let result = await runner.run(hook, input: Data())

            XCTAssertEqual(result.outcome, .refused(.writableByOthers))
            XCTAssertFalse(FileManager.default.fileExists(atPath: output("ran").path))
        }

        /// Nothing is copied for a program that will not run.
        func testAProgramThatMayNotRunGetsNoCopies() async {
            let result = await HookRunner(temporaryFolder: temporaryFolder).run(
                output("nowhere").path, input: Data(), copies: [HookFileCopy(path: "input/notes.md", source: output("gone"), label: "notes file")],
            )
            XCTAssertEqual(result.outcome, .refused(.missing))
        }

        // MARK: - What a run left behind

        private func makeFolder(_ name: String, changed: Date = Date()) throws -> URL {
            let folder = temporaryFolder.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try FileManager.default.setAttributes([.modificationDate: changed], ofItemAtPath: folder.path)
            return folder
        }

        private func names() throws -> [String] {
            try FileManager.default.contentsOfDirectory(atPath: temporaryFolder.path).sorted()
        }

        /// The app that started it may be gone: the folder is the program's as
        /// long as that runs, and nobody's from then on.
        func testAFolderIsRemovedOnceItsProgramHasEnded() async throws {
            let held = try makeHeldFake(in: dir, name: "held")
            let folder = try makeFolder("meeting-transcriber-hook-1")
            let program = Process()
            program.executableURL = URL(fileURLWithPath: held.path)
            try program.run()
            try await waitForStart(of: held)
            try XCTUnwrap(HookFolderOwner(pid: program.processIdentifier)).write(on: folder)

            HookWorkspace.removeAbandoned(in: temporaryFolder)
            XCTAssertEqual(try names(), ["meeting-transcriber-hook-1"], "removed under a running program")

            program.terminate()
            program.waitUntilExit()
            HookWorkspace.removeAbandoned(in: temporaryFolder)
            XCTAssertEqual(try names(), [])
        }

        /// The folder of a real run is marked with the hook, not with the app.
        func testTheFolderOfARunBelongsToTheHook() async throws {
            let held = try makeHeldFake(in: dir, name: "held")
            let runner = HookRunner(timeout: HeldFake.noLimit, temporaryFolder: temporaryFolder)
            let run = Task { await runner.run(held.path, input: Data()) }
            defer { run.cancel() }
            try await waitForStart(of: held)

            let name = try XCTUnwrap(names().first)
            let owner = HookFolderOwner(of: temporaryFolder.appendingPathComponent(name))
            XCTAssertEqual(owner?.pid, readPID(held.pidFile))
            XCTAssertEqual(owner?.isRunning, true)

            run.cancel()
            _ = await run.value
            XCTAssertEqual(owner?.isRunning, false)
        }

        /// Copies an earlier run of the app left do not wait for its launch.
        func testARunRemovesAbandonedFolders() async throws {
            _ = try makeFolder("meeting-transcriber-hook-old", changed: Date(timeIntervalSinceNow: -2 * 3600))
            _ = try await run("exit 0")
            XCTAssertEqual(try names(), [])
        }

        /// Until there is a program, so that another copy of the app leaves it
        /// alone while large files are copied into it.
        func testANewFolderBelongsToTheApp() throws {
            let workspace = try HookWorkspace(in: temporaryFolder, input: Data())
            defer { workspace.remove() }

            XCTAssertEqual(HookFolderOwner(of: workspace.folder), HookFolderOwner(pid: getpid()))
        }

        /// A process ID that came again is another process. A folder without a
        /// mark is one that is just being made, unless it is old. What is not a
        /// hook's stays.
        func testOnlyAbandonedFoldersOfHooksAreRemoved() throws {
            let old = Date(timeIntervalSinceNow: -2 * 3600)
            let again = try makeFolder("meeting-transcriber-hook-again")
            let mark = "\(getpid()) 1.0"
            XCTAssertEqual(setxattr(again.path, "com.meetingtranscriber.hook-owner", mark, mark.utf8.count, 0, 0), 0)
            XCTAssertEqual(HookFolderOwner(of: again)?.pid, getpid(), "test premise: the mark is read")
            try XCTUnwrap(HookFolderOwner(pid: getpid())).write(on: makeFolder("meeting-transcriber-hook-filling", changed: old))
            _ = try makeFolder("meeting-transcriber-hook-new")
            _ = try makeFolder("meeting-transcriber-hook-old", changed: old)
            _ = try makeFolder("somebody-else", changed: old)

            HookWorkspace.removeAbandoned(in: temporaryFolder)

            XCTAssertEqual(try names(), ["meeting-transcriber-hook-filling", "meeting-transcriber-hook-new", "somebody-else"])
        }

        // MARK: - Limits

        func testTheLimitIsTenMinutes() {
            XCTAssertEqual(HookRunner().timeout, 600)
        }

        /// At the limit the program goes, and with it what it started in its
        /// own process group.
        func testAtTheLimitTheProgramAndItsChildrenAreStopped() async throws {
            let held = try makeHeldFake(in: dir, name: "child")
            let hook = try makeExecutableScript(in: dir, name: "hook", body: """
            # Reaps the child before it goes, for the check that it is gone.
            trap 'wait; exit 0' TERM
            echo working >&2
            \(held.inBackground)
            wait
            """)
            let folder = temporaryFolder

            let result = try await passLimit(of: held, "the child was not stopped") { clock, timeout in
                await HookRunner(timeout: timeout, temporaryFolder: folder, clock: clock).run(hook, input: Data())
            }.get()

            XCTAssertEqual(result.outcome, .timedOut)
            XCTAssertTrue(result.errorOutput.hasPrefix("working\n"), result.errorOutput)
        }

        /// A child the program leaves behind is its own business: the run
        /// ends with the program although the child holds its standard error.
        func testAChildThatOutlivesTheProgramIsLeftAlone() async throws {
            let held = try makeHeldFake(in: dir, name: "child")
            let result = try await run("echo started >&2\n\(held.inBackground)")

            XCTAssertEqual(result.outcome, .succeeded)
            XCTAssertEqual(result.errorOutput, "started\n")
            held.assertNotRunOut("the run waited for the child")
            XCTAssertEqual(try kill(XCTUnwrap(readPID(held.pidFile)), 0), 0, "the child was stopped")
        }

        func testCancellingStopsTheProgram() async throws {
            let held = try makeHeldFake(in: dir, name: "held")
            let hook = try makeExecutableScript(in: dir, name: "hook", body: "exec '\(held.path)'")
            let folder = temporaryFolder
            let run = Task { await HookRunner(timeout: HeldFake.noLimit, temporaryFolder: folder).run(hook, input: Data()) }
            try await waitForStart(of: held)
            let start = Date()

            run.cancel()
            let result = await run.value

            XCTAssertEqual(result.outcome, .stopped)
            held.assertStopped(since: start, "the program was not stopped")
        }
    }
#endif
