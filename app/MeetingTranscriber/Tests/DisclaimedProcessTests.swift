#if !APPSTORE
    import AudioTapLib
    @testable import Automation
    @testable import Core
    import os
    import XCTest

    /// Real programs. What a hook may use of the app hangs on the first test:
    /// macOS decides about a permission by the process responsible for the one
    /// that asks.
    final class DisclaimedProcessTests: XCTestCase {
        // swiftlint:disable:next implicitly_unwrapped_optional
        private var dir: URL!

        override func setUpWithError() throws {
            try super.setUpWithError()
            dir = try makeTempDirectory(prefix: "disclaimed_process")
        }

        override func tearDownWithError() throws {
            if let dir { try? FileManager.default.removeItem(at: dir) }
            try super.tearDownWithError()
        }

        // MARK: - Responsibility

        /// Next to a plain start of the same program, which shows that the
        /// query tells the two apart.
        func testAHookIsResponsibleForItselfAndAPlainChildIsNot() async throws {
            let plain = try makeHeldFake(in: dir, name: "plain")
            let process = Process()
            process.executableURL = URL(fileURLWithPath: plain.path)
            try process.run()
            defer { process.terminate() }
            try await waitForStart(of: plain)
            let own = ProcessResponsibility.responsiblePID(of: getpid())
            XCTAssertGreaterThan(own, 0)
            XCTAssertEqual(ProcessResponsibility.responsiblePID(of: process.processIdentifier), own)

            let held = try makeHeldFake(in: dir, name: "held")
            let folder = try XCTUnwrap(dir)
            let run = Task { await HookRunner(timeout: HeldFake.noLimit, temporaryFolder: folder).run(held.path, input: Data()) }
            defer { run.cancel() }
            try await waitForStart(of: held)
            let hook = try XCTUnwrap(readPID(held.pidFile))

            XCTAssertEqual(ProcessResponsibility.responsiblePID(of: hook), hook, "it runs on the app's responsibility")

            run.cancel()
            _ = await run.value
        }

        /// The calls are private, so a later macOS can lack them, refuse them or
        /// let them do nothing. A plain start instead would hand over the app's
        /// permissions unseen.
        func testAHookIsNotStartedWhenItsPermissionsCannotBeSeparated() async throws {
            let ran = dir.appendingPathComponent("ran")
            let hook = try makeExecutableScript(in: dir, name: "hook", body: "touch '\(ran.path)'")
            let system = DisclaimedProcess.Calls.system
            let broken: [(String, DisclaimedProcess.Calls)] = [
                ("no call", .init(disclaim: nil, responsible: system.responsible)),
                ("no query", .init(disclaim: system.disclaim, responsible: nil)),
                ("refused", .init(disclaim: { _ in EINVAL }, responsible: system.responsible)),
                ("no effect", .init(disclaim: { _ in 0 }, responsible: system.responsible)),
            ]
            for (name, calls) in broken {
                let result = await HookRunner(temporaryFolder: dir, calls: calls).run(hook, input: Data())

                XCTAssertEqual(result.outcome, .notSeparated, name)
                XCTAssertTrue(result.outcome.summary.hasPrefix("not started: "), result.outcome.summary)
                XCTAssertTrue(result.outcome.summary.contains("permissions"), result.outcome.summary)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: ran.path))

            let result = await HookRunner(temporaryFolder: dir).run(hook, input: Data())
            XCTAssertEqual(result.outcome, .succeeded, "test premise: the same program runs otherwise")
            XCTAssertTrue(FileManager.default.fileExists(atPath: ran.path))
        }

        /// It does not run even when the question takes long, and it does not
        /// stay behind.
        func testAProgramOnTheAppsResponsibilityIsEndedBeforeItRuns() throws {
            let started = OSAllocatedUnfairLock(initialState: pid_t(0))
            let ran = dir.appendingPathComponent("ran")
            let hook = try makeExecutableScript(in: dir, name: "hook", body: "touch '\(ran.path)'")
            let process = try makeProcess(hook, calls: .init(disclaim: { _ in 0 }, responsible: { pid in
                started.withLock { $0 = pid }
                // Time to run for one that is not suspended.
                _ = XCTWaiter.wait(for: [XCTestExpectation(description: "never")], timeout: 1)
                return getpid()
            }))

            XCTAssertThrowsError(try process.start { XCTFail("reported an end") }) { error in
                guard case DisclaimedProcess.DisclaimError.withoutEffect = error else { return XCTFail("\(error)") }
            }

            let pid = started.withLock(\.self)
            XCTAssertGreaterThan(pid, 0)
            XCTAssertEqual(kill(pid, 0), -1, "not ended and reaped")
            XCTAssertFalse(FileManager.default.fileExists(atPath: ran.path), "it ran before it was checked")
        }

        /// What has to be done before it runs, such as marking its folder, is.
        func testWhatComesBeforeTheProgramRunsIsDoneBeforeIt() async throws {
            let ran = dir.appendingPathComponent("ran")
            let early = OSAllocatedUnfairLock(initialState: [Bool]())
            let hook = try makeExecutableScript(in: dir, name: "hook", body: "touch '\(ran.path)'")
            let process = try makeProcess(hook) { _ in
                // Time to run for one that is not suspended.
                _ = XCTWaiter.wait(for: [XCTestExpectation(description: "never")], timeout: 1)
                early.withLock { $0.append(FileManager.default.fileExists(atPath: ran.path)) }
            }
            let ended = expectation(description: "ended")

            try process.start { ended.fulfill() }
            await fulfillment(of: [ended], timeout: 10)

            XCTAssertEqual(early.withLock(\.self), [false])
            XCTAssertTrue(FileManager.default.fileExists(atPath: ran.path), "test premise: it ran")
        }

        // MARK: - The start and the end

        /// Signals the app ignores or blocks reach the program: one that
        /// inherited a blocked SIGTERM could only be killed.
        func testTheProgramStartsWithNoSignalIgnoredOrBlocked() async throws {
            let hook = try makeExecutableScript(in: dir, name: "hook", body: """
            exec /usr/bin/perl -MPOSIX -e '
              my $blocked = POSIX::SigSet->new;
              sigprocmask(SIG_BLOCK, undef, $blocked);
              exit(1) if $blocked->ismember(SIGTERM);
              exit(2) if ($SIG{WINCH} // "") eq "IGNORE";
              exit(3) if getpgrp() != $$;
              exit(0);
            '
            """)
            let process = try makeProcess(hook)
            let exited = expectation(description: "exited")
            var blocked = sigset_t()
            var before = sigset_t()
            sigemptyset(&blocked)
            sigaddset(&blocked, SIGTERM)
            let handler = signal(SIGWINCH, SIG_IGN)
            pthread_sigmask(SIG_BLOCK, &blocked, &before)
            let start = Result { try process.start { exited.fulfill() } }
            pthread_sigmask(SIG_SETMASK, &before, nil)
            signal(SIGWINCH, handler)
            try start.get()
            await fulfillment(of: [exited], timeout: HeldFake.noLimit)

            XCTAssertEqual(process.end, .exited(0), "1: blocked, 2: ignored, 3: no process group of its own")
        }

        /// No code is taken for the start's own failures.
        func testEveryExitCodeIsTheProgramsOwn() async throws {
            let hook = try makeExecutableScript(in: dir, name: "hook", body: "read code; exit $code")
            for code: Int32 in [1, 64, 70, 71, 72, 126, 127, 128, 255] {
                let result = await HookRunner(temporaryFolder: dir).run(hook, input: Data("\(code)\n".utf8))
                XCTAssertEqual(result.outcome, .exited(code))
            }
        }

        /// When children are reaped by the system, nobody can ask how one ended.
        /// That is neither a success nor a code of the program.
        func testAnEndTheSystemDoesNotExplainIsReportedAsSuch() async throws {
            let hook = try makeExecutableScript(in: dir, name: "hook", body: "exit 0")
            let handler = signal(SIGCHLD, SIG_IGN)
            let result = await HookRunner(temporaryFolder: dir).run(hook, input: Data())
            signal(SIGCHLD, handler)

            XCTAssertEqual(result.outcome, .endUnknown)
        }

        /// Programs that are gone before anybody watches them: an end that is
        /// missed would leave the hook's queue waiting for ever.
        func testTheEndOfAProgramThatExitsAtOnceIsSeen() async throws {
            for _ in 0 ..< 100 {
                let process = try makeProcess("/usr/bin/true")
                let outcome = try await BoundedProcess(process).run(timeout: HeldFake.noLimit)
                XCTAssertEqual(outcome, .exited(0))
                XCTAssertEqual(kill(process.processIdentifier, 0), -1, "not reaped")
            }
        }

        private func makeProcess(
            _ path: String, calls: DisclaimedProcess.Calls = .system, beforeItRuns: @escaping @Sendable (pid_t) -> Void = { _ in },
        ) throws -> DisclaimedProcess {
            let workspace = try HookWorkspace(in: dir, input: Data())
            return DisclaimedProcess(
                path: path, environment: [:], folder: workspace.folder,
                input: workspace.input, errorOutput: workspace.errorOutput, calls: calls, beforeItRuns: beforeItRuns,
            )
        }
    }
#endif
