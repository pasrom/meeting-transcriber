#if !APPSTORE
    @testable import Automation
    @testable import Core
    @testable import Pipeline
    import XCTest

    /// Who is asked for speaker names, when, and which answers arrive.
    @MainActor
    final class HookNameQuestionsTests: XCTestCase {
        /// Holds every program until the test ends it. One that is told to stop goes
        /// on until then too, as a stubborn one does for a second.
        @MainActor
        private final class Programs {
            private(set) var started: [(path: String, input: Data)] = []
            private(set) var stopped = 0
            private var ends: [CheckedContinuation<HookRun, Never>] = []

            var run: HookNameQuestions.Run {
                { path, input in await self.start(path, input) }
            }

            private func start(_ path: String, _ input: Data) async -> HookRun {
                started.append((path, input))
                return await withTaskCancellationHandler {
                    await withCheckedContinuation { ends.append($0) }
                } onCancel: {
                    Task { @MainActor in self.stopped += 1 }
                }
            }

            /// The program that was started as this one, counted from 0.
            func end(_ index: Int, _ run: HookRun) {
                ends[index].resume(returning: run)
            }

            func endWell(_ index: Int, name: String) throws {
                let question = try XCTUnwrap(JSONSerialization.jsonObject(with: started[index].input) as? [String: Any])
                let id = try XCTUnwrap(question["event_id"] as? String)
                let answer = #"{"hook_api_version": "\#(HookPayload.apiVersion)", "event_id": "\#(id)", "names": [{"label": "R_S1", "name": "\#(name)"}]}"#
                end(index, HookRun(outcome: .succeeded, output: Data(answer.utf8)))
            }

            func job(_ index: Int) throws -> UUID? {
                let question = try JSONSerialization.jsonObject(with: started[index].input) as? [String: Any]
                return (question?["job_id"] as? String).flatMap(UUID.init)
            }
        }

        private let programs = Programs()
        private var hooks: [HookConfiguration] = []
        /// The jobs that wait for names, with what the app has of them.
        private var jobs: [UUID: SpeakersToName] = [:]
        /// What the window would show.
        private var shown: [UUID: SpeakerNameSuggestions.State] = [:]
        // swiftlint:disable:next implicitly_unwrapped_optional
        private var questions: HookNameQuestions!

        override func setUp() async throws {
            try await super.setUp()
            questions = HookNameQuestions(
                hooks: { [weak self] in self?.hooks ?? [] }, speakers: { [weak self] in self?.jobs[$0] },
                suggest: { [weak self] suggestions, job in self?.shown[job] = suggestions?.state }, run: programs.run,
            )
            hooks = [hook("teams-names")]
        }

        override func tearDown() async throws {
            questions = nil
            try await super.tearDown()
        }

        private func hook(_ name: String, isEnabled: Bool = true, suggestsNames: Bool = true) -> HookConfiguration {
            HookConfiguration(path: "/hooks/\(name)", isEnabled: isEnabled, events: [], suggestsNames: suggestsNames)
        }

        private func makeJob() throws -> UUID {
            let job = UUID()
            jobs[job] = try .sample(jobID: job)
            return job
        }

        private func waitForStarts(_ count: Int) async {
            await waitFor(self.programs.started.count >= count)
            XCTAssertEqual(programs.started.count, count)
        }

        private func waitForEnd() async {
            await waitFor(!self.questions.isAsking)
        }

        // MARK: - Who is asked

        func testTheAnswerIsShownForItsJob() async throws {
            let job = try makeJob()
            questions.ask(job)
            XCTAssertEqual(shown[job], .asking)
            await waitForStarts(1)
            XCTAssertEqual(programs.started.first?.path, "/hooks/teams-names")
            XCTAssertEqual(try programs.job(0), job)

            try programs.endWell(0, name: "Alex")
            await waitForEnd()

            XCTAssertEqual(shown, [job: .names(["R_S1": "Alex"])])
            XCTAssertNil(questions.lastFailure(of: hooks[0].id))
        }

        /// The first that is on and may, and nobody else.
        func testOnlyOneHookIsAsked() async throws {
            hooks = [
                hook("no-consent", suggestsNames: false), hook("off", isEnabled: false), hook("teams-names"), hook("another"),
            ]
            try questions.ask(makeJob())
            await waitForStarts(1)
            XCTAssertEqual(programs.started.map(\.path), ["/hooks/teams-names"])
            programs.end(0, HookRun(outcome: .succeeded))
            await waitForEnd()
        }

        func testWithoutSuchAHookNobodyIsAsked() throws {
            for hooks in [[], [hook("no-consent", suggestsNames: false)], [hook("off", isEnabled: false)]] {
                self.hooks = hooks
                try questions.ask(makeJob())
                XCTAssertFalse(questions.isAsking)
            }
            XCTAssertEqual(shown, [:])
        }

        func testAJobWithNothingToGoByIsNotAskedAbout() {
            questions.ask(UUID())
            XCTAssertFalse(questions.isAsking)
            XCTAssertEqual(shown, [:])
        }

        // MARK: - What goes wrong

        func testAFailureIsShownAndKept() async throws {
            let job = try makeJob()
            let runs = [
                HookRun(outcome: .exited(1), errorOutput: "no captions"), HookRun(outcome: .answerTimedOut),
                HookRun(outcome: .succeeded, errorOutput: "odd", output: Data("Alex".utf8)),
            ]
            let outcomes: [HookRun.Outcome] = [.exited(1), .answerTimedOut, .unusableAnswer(HookNamesAnswer.Problem.notReadable.reason)]
            for (index, run) in runs.enumerated() {
                questions.ask(job)
                await waitForStarts(index + 1)
                programs.end(index, run)
                await waitForEnd()
                XCTAssertEqual(shown[job], .failed)
                XCTAssertEqual(questions.lastFailure(of: hooks[0].id)?.run.outcome, outcomes[index])
                XCTAssertEqual(questions.lastFailure(of: hooks[0].id)?.run.errorOutput, run.errorOutput)
            }

            let other = try makeJob()
            questions.ask(other)
            await waitForStarts(4)
            try programs.endWell(3, name: "Alex")
            await waitForEnd()
            XCTAssertEqual(shown, [job: .failed, other: .names(["R_S1": "Alex"])])
            XCTAssertEqual(
                questions.lastFailure(of: hooks[0].id)?.run.outcome, outcomes.last,
                "the window of the first recording still sends the user to it",
            )
            questions.clearFailure(of: hooks[0].id)
            XCTAssertNil(questions.lastFailure(of: hooks[0].id))
        }

        // MARK: - Answers nobody needs

        func testAnAnswerAfterTheWaitIsDropped() async throws {
            let job = try makeJob()
            questions.ask(job)
            await waitForStarts(1)
            shown = [:]

            questions.stop(job)
            try programs.endWell(0, name: "Alex")
            await waitForEnd()

            XCTAssertEqual(programs.stopped, 1, "the program was not told to stop")
            XCTAssertEqual(shown, [:])
            XCTAssertNil(questions.lastFailure(of: hooks[0].id))
        }

        func testANewQuestionTakesThePlaceOfTheOneBefore() async throws {
            let job = try makeJob()
            questions.ask(job)
            await waitForStarts(1)
            questions.ask(job)
            await waitForStarts(2)

            try programs.endWell(1, name: "Kim")
            await waitFor(self.shown[job] == .names(["R_S1": "Kim"]))
            try programs.endWell(0, name: "Alex")
            await waitForEnd()

            XCTAssertEqual(shown, [job: .names(["R_S1": "Kim"])])
        }

        /// Each way of taking the consent away, also for a job that waits its turn.
        func testAHookThatMayNoLongerAnswerIsStopped() async throws {
            let allowed = hook("teams-names")
            let changes: [[HookConfiguration]] = [
                [], [HookConfiguration(path: allowed.path, isEnabled: false, events: [], suggestsNames: true, id: allowed.id)],
                [HookConfiguration(path: allowed.path, isEnabled: true, events: [], id: allowed.id)],
                [HookConfiguration(path: "/hooks/other", isEnabled: true, events: [], suggestsNames: true, id: allowed.id)],
                [hook("another"), allowed],
                [HookConfiguration(path: allowed.path, isEnabled: true, events: [], suggestsNames: true)],
            ]
            for (index, change) in changes.enumerated() {
                hooks = [allowed]
                let job = try makeJob()
                questions.ask(job)
                await waitForStarts(index + 1)

                hooks = change
                questions.hooksChanged()
                XCTAssertNil(shown[job], "change \(index)")
                try programs.endWell(index, name: "Alex")
                await waitForEnd()

                XCTAssertEqual(programs.stopped, index + 1, "change \(index)")
                XCTAssertNil(shown[job], "change \(index)")
            }
        }

        /// A consent given again is for the recordings from then on.
        func testAJobThatWaitedWhenTheConsentWentIsNotAskedAboutLater() async throws {
            for _ in 0 ..< 3 {
                try questions.ask(makeJob())
            }
            await waitForStarts(2)
            let allowed = hooks
            for change in [[], allowed] {
                hooks = change
                questions.hooksChanged()
            }

            programs.end(0, HookRun(outcome: .stopped))
            programs.end(1, HookRun(outcome: .stopped))
            await waitForEnd()

            XCTAssertEqual(programs.started.count, 2)
        }

        func testAnotherChangeStopsNothingAndNamesShownStay() async throws {
            let job = try makeJob()
            questions.ask(job)
            await waitForStarts(1)
            hooks.append(hook("archive", suggestsNames: false))
            questions.hooksChanged()
            try programs.endWell(0, name: "Alex")
            await waitForEnd()
            XCTAssertEqual(programs.stopped, 0)

            hooks = []
            questions.hooksChanged()
            XCTAssertEqual(shown, [job: .names(["R_S1": "Alex"])])
        }

        // MARK: - How many

        func testTwoAtATimeAndTheNewestFirst() async throws {
            let made = try (0 ..< 4).map { _ in try makeJob() }
            made.forEach(questions.ask)
            await waitForStarts(2)
            XCTAssertEqual(Set(shown.keys), Set(made.prefix(2)), "one that waits shows nothing")

            programs.end(0, HookRun(outcome: .succeeded))
            await waitForStarts(3)
            XCTAssertEqual(try programs.job(2), made[3])

            // The last one is answered by the user before its turn.
            questions.stop(made[2])
            programs.end(1, HookRun(outcome: .succeeded))
            programs.end(2, HookRun(outcome: .succeeded))
            await waitForEnd()
            XCTAssertEqual(programs.started.count, 3)
            XCTAssertNil(shown[made[2]])
        }

        /// One that does not stop at once still is a program that runs.
        func testAProgramThatIsBeingStoppedCounts() async throws {
            let made = try (0 ..< 3).map { _ in try makeJob() }
            made.prefix(2).forEach(questions.ask)
            await waitForStarts(2)
            made.prefix(2).forEach(questions.stop)

            questions.ask(made[2])
            XCTAssertNil(shown[made[2]])
            programs.end(0, HookRun(outcome: .stopped))
            await waitForStarts(3)
            XCTAssertEqual(try programs.job(2), made[2])
            programs.end(1, HookRun(outcome: .stopped))
            programs.end(2, HookRun(outcome: .succeeded))
            await waitForEnd()
        }

        // MARK: - The end of the app

        func testAQuitStopsThemAndAsksNoMore() async throws {
            let made = try (0 ..< 3).map { _ in try makeJob() }
            made.forEach(questions.ask)
            await waitForStarts(2)
            shown = [:]

            questions.stopForQuit()
            XCTAssertTrue(questions.isAsking, "they have not ended yet")
            try programs.endWell(0, name: "Alex")
            try programs.endWell(1, name: "Alex")
            await waitForEnd()
            questions.ask(made[0])

            XCTAssertFalse(questions.isAsking)
            XCTAssertEqual(programs.stopped, 2)
            XCTAssertEqual(programs.started.count, 2)
            XCTAssertEqual(shown, [:])
        }
    }
#endif
