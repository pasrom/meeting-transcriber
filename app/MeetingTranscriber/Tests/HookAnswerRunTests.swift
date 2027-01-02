#if !APPSTORE
    @testable import Automation
    import XCTest

    /// Real programs that are asked something: their standard output is kept,
    /// within limits.
    final class HookAnswerRunTests: XCTestCase {
        // swiftlint:disable:next implicitly_unwrapped_optional
        private var dir: URL!

        override func setUpWithError() throws {
            try super.setUpWithError()
            dir = try makeTempDirectory(prefix: "hook_answer")
        }

        override func tearDownWithError() throws {
            if let dir { try? FileManager.default.removeItem(at: dir) }
            try super.tearDownWithError()
        }

        /// The limit for events is the one it must not go by.
        private func ask(_ body: String, input: Data = Data("{}\n".utf8)) async throws -> HookRun {
            let hook = try makeExecutableScript(in: dir, name: "hook", body: body)
            var runner = HookRunner(timeout: 0, temporaryFolder: dir)
            runner.answerTimeout = HeldFake.noLimit
            return await runner.ask(hook, input: input)
        }

        func testTheAnswerIsWhatItWroteToStandardOutput() async throws {
            let run = try await ask("cat; echo ' and more'; echo careful >&2", input: Data("question".utf8))

            XCTAssertEqual(run.outcome, .succeeded)
            XCTAssertEqual(String(bytes: run.output, encoding: .utf8), "question and more\n")
            XCTAssertEqual(run.errorOutput, "careful\n")
        }

        func testAFailedRunHasNoAnswer() async throws {
            let run = try await ask("echo Alex; exit 3")
            XCTAssertEqual(run.outcome, .exited(3))
            XCTAssertEqual(run.output, Data())
        }

        func testAnEventKeepsNoOutput() async throws {
            let hook = try makeExecutableScript(in: dir, name: "hook", body: "echo Alex")
            let run = await HookRunner(temporaryFolder: dir).run(hook, input: Data())
            XCTAssertEqual(run, HookRun(outcome: .succeeded, duration: run.duration))
        }

        func testAnAnswerCanHave64KBAndNotAByteMore() async throws {
            let most = try await ask("head -c 65536 /dev/zero")
            XCTAssertEqual(most.outcome, .succeeded)
            XCTAssertEqual(most.output.count, 65536)

            let more = try await ask("head -c 65537 /dev/zero")
            XCTAssertEqual(more.outcome, .tooMuchOutput)
            XCTAssertEqual(more.output, Data())
            XCTAssertEqual(more.outcome.summary, "more than 64 KB on standard output")
        }

        /// It would run on for good: what ends it is the look at its output.
        func testAProgramThatWritesTooMuchIsStoppedWithItsChildren() async throws {
            let held = try makeHeldFake(in: dir, name: "child")
            let run = try await ask("""
            \(held.inBackground)
            head -c 70000 /dev/zero
            wait
            """)

            XCTAssertEqual(run.outcome, .tooMuchOutput)
            held.assertNotRunOut("nobody stopped it")
            // The system needs a moment for one whose parent has ended.
            let child = try XCTUnwrap(readPID(held.pidFile))
            let deadline = ContinuousClock.now + .seconds(HeldFake.stopBound)
            while kill(child, 0) == 0, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(kill(child, 0), -1, "the child runs on")
        }

        /// What it makes of the file once it is told to stop does not count.
        func testAProgramThatWroteTooMuchCannotTakeItBack() async throws {
            let held = try makeHeldFake(in: dir, name: "child")
            let run = try await ask("""
            trap 'perl -e "truncate(STDOUT, 0)"; echo short; exit 0' TERM
            \(held.inBackground)
            head -c 70000 /dev/zero
            wait
            """)

            XCTAssertEqual(run.outcome, .tooMuchOutput)
            XCTAssertEqual(run.output, Data())
            held.assertNotRunOut("nobody stopped it")
        }

        func testTheLimitIsAMinuteAndTheTextSaysSo() async throws {
            XCTAssertEqual(HookRunner().answerTimeout, 60)
            let held = try makeHeldFake(in: dir, name: "held")
            let hook = try makeExecutableScript(in: dir, name: "hook", body: "exec '\(held.path)'")
            let folder = try XCTUnwrap(dir)

            let run = try await passLimit(of: held, "the program was not stopped") { clock, timeout in
                var runner = HookRunner(timeout: HeldFake.noLimit, temporaryFolder: folder, clock: clock)
                runner.answerTimeout = timeout
                return await runner.ask(hook, input: Data())
            }.get()

            XCTAssertEqual(run.outcome, .answerTimedOut)
            XCTAssertEqual(run.outcome.summary, "no answer after 60 seconds")
        }
    }
#endif
