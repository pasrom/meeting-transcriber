#if !APPSTORE
    @testable import Automation
    @testable import Core
    @testable import MeetingTranscriber
    @testable import Pipeline
    import XCTest

    /// The queue of each hook, with programs that end when the test says so.
    @MainActor
    final class HookDispatcherTests: XCTestCase {
        private let programs = FakeHookPrograms()
        private let notifier = RecordingNotifier()
        private var hooks: [HookConfiguration] = []

        private func makeDispatcher() -> HookDispatcher {
            HookDispatcher(hooks: { [weak self] in self?.hooks ?? [] }, notifier: notifier, run: programs.run)
        }

        @discardableResult
        private func addHook(_ name: String = "archive", events: Set<String> = ["notes.finished"]) -> HookConfiguration.ID {
            let hook = HookConfiguration(path: "/hooks/\(name)", isEnabled: true, events: events)
            hooks.append(hook)
            return hook.id
        }

        private func payload(_ stem: String = "a", notes: URL? = nil) -> HookPayload {
            HookPayload(FinishedNotes(
                jobID: UUID(), title: MeetingTitle(text: stem, origin: .meeting), capture: nil,
                notesPath: notes ?? URL(fileURLWithPath: "/notes/\(stem).md"), transcriptPath: nil,
                notesSource: notes?.withoutLinks,
            ))
        }

        /// For a real program, which gets a copy of them.
        private func makeNotes(in folder: URL) throws -> URL {
            let notes = folder.appendingPathComponent("a.md")
            try Data("first\n".utf8).write(to: notes)
            return notes
        }

        /// Sends events until the hook holds as many as it can: one running,
        /// the others waiting.
        private func fill(_ dispatcher: HookDispatcher) async {
            for index in 0 ..< HookDispatcher.limit {
                XCTAssertTrue(dispatcher.send(payload("\(index)")))
            }
            await programs.waitForStarts(1)
        }

        // MARK: - Who gets an event

        func testAnEventGoesToTheHooksThatAskedForIt() async throws {
            addHook("wanted")
            addHook("other", events: ["recording.finished"])
            addHook("off")
            hooks[2].isEnabled = false
            let payload = payload()

            XCTAssertTrue(makeDispatcher().send(payload))
            await programs.waitForStarts(1)

            XCTAssertEqual(programs.started.map(\.path), ["/hooks/wanted"])
            XCTAssertEqual(programs.started.map(\.input), try [payload.line()])
        }

        func testAnEventNobodyAskedForIsNotTaken() {
            let dispatcher = makeDispatcher()
            XCTAssertFalse(dispatcher.send(payload()))
            addHook(events: [])
            XCTAssertFalse(dispatcher.send(payload()))
        }

        // MARK: - Order

        func testOneHookRunsOneProgramAtATimeInOrder() async throws {
            let hook = addHook()
            let dispatcher = makeDispatcher()
            let payloads = ["a", "b", "c"].map { payload($0) }
            payloads.forEach { dispatcher.send($0) }

            await programs.waitForStarts(1)
            XCTAssertEqual(dispatcher.status(of: hook).waiting, 2)
            for count in 1 ... 3 {
                await programs.waitForStarts(count)
                XCTAssertEqual(programs.running, 1)
                programs.endNext(.succeeded)
            }

            await waitFor { !dispatcher.status(of: hook).isRunning }
            XCTAssertEqual(programs.started.map(\.input), try payloads.map { try $0.line() })
        }

        func testAHangingHookHoldsUpNoOther() async {
            let hanging = addHook("hanging")
            let quick = addHook("quick")
            let dispatcher = makeDispatcher()
            dispatcher.send(payload("a"))
            dispatcher.send(payload("b"))
            await programs.waitForStarts(2)

            programs.endNext(.succeeded, path: "/hooks/quick")
            await programs.waitForStarts(3)

            XCTAssertEqual(programs.started.last?.path, "/hooks/quick")
            XCTAssertEqual(dispatcher.status(of: hanging).waiting, 1)
            XCTAssertEqual(dispatcher.status(of: quick).waiting, 0)
        }

        // MARK: - Limit

        func testAFullQueueTakesNoMoreAndSaysSo() async {
            let hook = addHook()
            let dispatcher = makeDispatcher()
            await fill(dispatcher)

            XCTAssertFalse(dispatcher.send(payload("late")), "an event nobody took was reported as taken")

            XCTAssertEqual(dispatcher.status(of: hook).waiting, HookDispatcher.limit - 1)
            XCTAssertEqual(dispatcher.status(of: hook).notDelivered, 1)
        }

        /// One full hook does not keep the event from another, whichever is
        /// asked first.
        func testAnEventOneHookCannotTakeStillReachesTheOthers() async {
            addHook("full")
            let dispatcher = makeDispatcher()
            await fill(dispatcher)
            addHook("second")
            addHook("third")

            XCTAssertTrue(dispatcher.send(payload("late")))
            await programs.waitForStarts(3)

            XCTAssertEqual(Set(programs.started.map(\.path)), ["/hooks/full", "/hooks/second", "/hooks/third"])
        }

        func testANewEventPushesOutTheOldestFailure() async {
            let hook = addHook()
            let dispatcher = makeDispatcher()
            await fill(dispatcher)
            for count in 1 ... 2 {
                await programs.waitForStarts(count)
                programs.endNext(.exited(Int32(count)))
            }
            await programs.waitForStarts(3)

            XCTAssertTrue(dispatcher.send(payload("new")))

            XCTAssertEqual(dispatcher.status(of: hook).failures.map(\.run.outcome), [.exited(2)])
            XCTAssertEqual(dispatcher.status(of: hook).notDelivered, 0)
        }

        // MARK: - Failures

        func testEveryBadEndIsKeptWithWhatTheProgramSaid() async {
            let hook = addHook()
            let dispatcher = makeDispatcher()
            let bad: [HookRun.Outcome] = [
                .exited(1),
                .signalled(9),
                .timedOut,
                .refused(.missing),
                .notStarted(nil),
                .notSeparated,
                .endUnknown,
                .notCopied("notes file"),
            ]
            for (index, outcome) in bad.enumerated() {
                dispatcher.send(payload("\(index)"))
                await programs.waitForStarts(index + 1)
                programs.endNext(outcome, errorOutput: "reason \(index)")
            }
            await waitFor { !dispatcher.status(of: hook).isRunning }

            let failures = dispatcher.status(of: hook).failures
            XCTAssertEqual(failures.map(\.run.outcome), bad)
            XCTAssertEqual(failures.last?.run.errorOutput, "reason 7")
            XCTAssertEqual(failures.first?.eventName, "notes.finished")
            XCTAssertEqual(dispatcher.counts, HookDispatcher.Counts(waiting: 0, running: 0, failed: 8))
        }

        /// A series of failures is told once; a success ends the series.
        func testASeriesOfFailuresIsAnnouncedOnce() async {
            let hook = addHook("archive")
            let dispatcher = makeDispatcher()
            var expected: [Int] = []
            for (index, outcome) in [HookRun.Outcome.exited(1), .exited(1), .succeeded, .exited(1)].enumerated() {
                dispatcher.send(payload())
                await programs.waitForStarts(index + 1)
                programs.endNext(outcome)
                await waitFor { !dispatcher.status(of: hook).isRunning }
                expected.append(notifier.calls.count)
            }

            XCTAssertEqual(expected, [1, 1, 1, 2])
            XCTAssertEqual(notifier.calls.first?.title, "A hook failed")
            XCTAssertEqual(notifier.calls.first?.body, "See Settings, Output, Hooks.")
            XCTAssertEqual(notifier.calls.first?.urgency, .standard)
        }

        /// Whoever clears the list, or runs it again, has seen the failure:
        /// the next one is news.
        func testAFailureAfterTheUserActedIsAnnouncedAgain() async {
            let actions: [(String, @MainActor (HookDispatcher, HookConfiguration.ID) -> Void)] = [
                ("cleared", { $0.clearFailures($1) }), ("run again", { $0.runAgain($1) }),
            ]
            for (name, act) in actions {
                let hook = addHook(name)
                let dispatcher = makeDispatcher()
                let (starts, calls) = (programs.started.count, notifier.calls.count)
                dispatcher.send(payload("a"))
                await programs.waitForStarts(starts + 1)
                programs.endNext(.exited(1))
                await waitFor { !dispatcher.status(of: hook).isRunning }
                XCTAssertEqual(notifier.calls.count, calls + 1, name)

                act(dispatcher, hook)
                if name == "cleared" { dispatcher.send(payload("b")) }
                await programs.waitForStarts(starts + 2)
                programs.endNext(.exited(1))
                await waitFor { !dispatcher.status(of: hook).isRunning }

                XCTAssertEqual(notifier.calls.count, calls + 2, name)
                hooks = []
            }
        }

        func testRunAgainSendsTheSameBytesAfterWhatIsWaiting() async throws {
            let hook = addHook()
            let dispatcher = makeDispatcher()
            let payloads = ["a", "b", "c"].map { payload($0) }
            payloads.forEach { dispatcher.send($0) }
            await programs.waitForStarts(1)
            programs.endNext(.exited(1))
            await programs.waitForStarts(2)

            dispatcher.runAgain(hook)
            XCTAssertTrue(dispatcher.status(of: hook).failures.isEmpty)
            for count in 2 ... 4 {
                await programs.waitForStarts(count)
                programs.endNext(.succeeded)
            }

            let lines = try payloads.map { try $0.line() }
            XCTAssertEqual(programs.started.map(\.input), lines + [lines[0]])
        }

        /// Nothing happens by itself: a failed event waits for the user.
        func testAFailureIsNotRepeatedByItself() async {
            let hook = addHook()
            let dispatcher = makeDispatcher()
            dispatcher.send(payload())
            await programs.waitForStarts(1)
            programs.endNext(.exited(1))
            await waitFor { !dispatcher.status(of: hook).isRunning }

            XCTAssertEqual(programs.started.count, 1)
            dispatcher.clearFailures(hook)
            dispatcher.runAgain(hook)
            XCTAssertEqual(dispatcher.counts, HookDispatcher.Counts())
        }

        // MARK: - Consent

        /// Checked at the start and not only when the event came, also when
        /// nobody told the dispatcher about the change.
        func testAnEventWhoseHookWasSwitchedOffMeanwhileIsNotStarted() async {
            let hook = addHook()
            let dispatcher = makeDispatcher()
            dispatcher.send(payload("a"))
            dispatcher.send(payload("b"))
            await programs.waitForStarts(1)

            hooks[0].isEnabled = false
            programs.endNext(.succeeded)
            await waitFor { !dispatcher.status(of: hook).isRunning }

            XCTAssertEqual(programs.started.count, 1)
            XCTAssertEqual(dispatcher.status(of: hook).waiting, 0)
        }

        func testTakingConsentBackStopsTheRunningProgram() async {
            let changes: [(String, (inout [HookConfiguration]) -> Void)] = [
                ("off", { $0[0].isEnabled = false }), ("unsubscribed", { $0[0].events = [] }), ("removed", { $0 = [] }),
            ]
            for (name, change) in changes {
                hooks = []
                let hook = addHook(name)
                let dispatcher = makeDispatcher()
                let before = programs.started.count
                dispatcher.send(payload("a"))
                dispatcher.send(payload("b"))
                await programs.waitForStarts(before + 1)

                change(&hooks)
                dispatcher.hooksChanged()
                await waitFor { !dispatcher.status(of: hook).isRunning }

                XCTAssertEqual(programs.running, 0, name)
                XCTAssertEqual(programs.started.count, before + 1, name)
                XCTAssertEqual(dispatcher.counts, HookDispatcher.Counts(), "\(name): a stopped run is no failure")
                XCTAssertTrue(notifier.calls.isEmpty, name)
            }
        }

        func testAChangeOfAnotherHookStopsNothing() async {
            let hook = addHook("kept")
            addHook("removed")
            let dispatcher = makeDispatcher()
            dispatcher.send(payload())
            await programs.waitForStarts(2)

            hooks.removeLast()
            dispatcher.hooksChanged()
            await waitFor { self.programs.running == 1 }

            XCTAssertTrue(dispatcher.status(of: hook).isRunning)
        }

        func testARemovedHookLeavesNoFailuresBehind() async {
            let hook = addHook()
            let dispatcher = makeDispatcher()
            dispatcher.send(payload())
            await programs.waitForStarts(1)
            programs.endNext(.exited(1))
            await waitFor { dispatcher.counts.failed == 1 }

            hooks = []
            dispatcher.hooksChanged()

            XCTAssertTrue(dispatcher.status(of: hook).failures.isEmpty)
        }

        /// Failures of a hook that is off stay for when it is on again.
        func testRunAgainKeepsWhatAHookThatIsOffMayNotHave() async {
            let hook = addHook()
            let dispatcher = makeDispatcher()
            dispatcher.send(payload())
            await programs.waitForStarts(1)
            programs.endNext(.exited(1))
            await waitFor { dispatcher.counts.failed == 1 }
            hooks[0].isEnabled = false

            dispatcher.runAgain(hook)

            XCTAssertEqual(dispatcher.status(of: hook).failures.count, 1)
        }

        // MARK: - Life

        func testTheProgramOutlivesTheDispatcher() async {
            addHook()
            var dispatcher: HookDispatcher? = makeDispatcher()
            weak let released = dispatcher
            dispatcher?.send(payload())
            await programs.waitForStarts(1)

            dispatcher = nil

            XCTAssertNil(released, "a running program holds the dispatcher")
            XCTAssertEqual(programs.running, 1, "the program was stopped")
            programs.endNext(.succeeded)
        }

        /// With the production runner: what the program reads is the payload.
        func testARealProgramReadsThePayload() async throws {
            let dir = try makeTempDirectory(prefix: "hook_dispatcher")
            let copy = dir.appendingPathComponent("copy")
            let path = try makeExecutableScript(in: dir, name: "hook", body: "cat > '\(copy.path)'")
            hooks = [HookConfiguration(path: path, isEnabled: true, events: ["notes.finished"])]
            let dispatcher = HookDispatcher(hooks: { [weak self] in self?.hooks ?? [] }, notifier: notifier)
            let payload = try payload(notes: makeNotes(in: dir))

            dispatcher.send(payload)
            XCTAssertEqual(dispatcher.counts.running, 1)
            await waitFor { dispatcher.counts.running == 0 }

            XCTAssertEqual(dispatcher.counts.failed, 0)
            XCTAssertEqual(try Data(contentsOf: copy), try payload.line())
        }

        /// The script reads the notes under the path it was told, and not at
        /// their place, which it may not be let into. Run Again sends the same
        /// bytes and copies the notes as they are then. When they are gone it
        /// fails without a start.
        func testARealProgramReadsTheCopyAtEveryStart() async throws {
            let dir = try makeTempDirectory(prefix: "hook_dispatcher")
            let (inputs, read) = (dir.appendingPathComponent("in"), dir.appendingPathComponent("read"))
            let notes = try makeNotes(in: dir)
            let path = try makeExecutableScript(in: dir, name: "hook", body: """
            input=$(cat)
            printf '%s\\n' "$input" >> '\(inputs.path)'
            cat "$(printf %s "$input" | plutil -extract notes.input_path raw -o - -)" >> '\(read.path)'
            exit 1
            """)
            let hook = HookConfiguration(path: path, isEnabled: true, events: ["notes.finished"])
            hooks = [hook]
            let dispatcher = HookDispatcher(hooks: { [weak self] in self?.hooks ?? [] }, notifier: notifier)
            let payload = payload(notes: notes)

            dispatcher.send(payload)
            await waitFor({ dispatcher.counts.failed == 1 }, timeout: .seconds(HeldFake.noLimit))
            try Data("second\n".utf8).write(to: notes)
            dispatcher.runAgain(hook.id)
            await waitFor({ dispatcher.counts.failed == 1 }, timeout: .seconds(HeldFake.noLimit))
            try FileManager.default.removeItem(at: notes)
            dispatcher.runAgain(hook.id)
            await waitFor({ dispatcher.counts.failed == 1 }, timeout: .seconds(HeldFake.noLimit))

            XCTAssertEqual(dispatcher.status(of: hook.id).failures.map(\.run.outcome), [.notCopied("notes file")])
            XCTAssertEqual(try String(contentsOf: read, encoding: .utf8), "first\nsecond\n")
            let line = try payload.line()
            XCTAssertEqual(try Data(contentsOf: inputs), line + line)
        }
    }

    /// Stands in for the runner: notes every start and holds the program until
    /// the test ends it, or the dispatcher stops it.
    @MainActor
    private final class FakeHookPrograms {
        private struct Program {
            let id: UUID
            let path: String
            let end: CheckedContinuation<HookRun, Never>
        }

        private(set) var started: [(path: String, input: Data)] = []
        private var programs: [Program] = []

        var running: Int {
            programs.count
        }

        var run: HookDispatcher.Run {
            { path, input, _ in await self.start(path, input) }
        }

        private func start(_ path: String, _ input: Data) async -> HookRun {
            let id = UUID()
            started.append((path, input))
            return await withTaskCancellationHandler {
                await withCheckedContinuation { programs.append(Program(id: id, path: path, end: $0)) }
            } onCancel: {
                Task { @MainActor in self.end(.stopped) { $0.id == id } }
            }
        }

        func endNext(_ outcome: HookRun.Outcome, errorOutput: String = "", path: String? = nil) {
            end(outcome, errorOutput: errorOutput) { path == nil || $0.path == path }
        }

        private func end(_ outcome: HookRun.Outcome, errorOutput: String = "", where matches: (Program) -> Bool) {
            guard let index = programs.firstIndex(where: matches) else { return }
            programs.remove(at: index).end.resume(returning: HookRun(outcome: outcome, errorOutput: errorOutput))
        }

        /// Until so many have started in all.
        func waitForStarts(_ count: Int, file: StaticString = #filePath, line: UInt = #line) async {
            let deadline = ContinuousClock.now + regressionCeiling
            while started.count < count, ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(2))
            }
            XCTAssertGreaterThanOrEqual(started.count, count, "not started", file: file, line: line)
        }
    }
#endif
