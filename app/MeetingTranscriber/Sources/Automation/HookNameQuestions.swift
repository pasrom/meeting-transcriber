#if !APPSTORE
    import Core
    import Foundation
    import Observation
    import os.log
    import Pipeline

    private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "Hooks")

    /// Asks the one hook that may suggest speaker names, and hands over what it
    /// answers.
    ///
    /// Beside `HookDispatcher`, not in it: an event waits behind the others of its
    /// hook, is kept when it failed and can be sent again, and its program outlives
    /// the app. None of that fits a question somebody may be looking at a window
    /// for, which holds what was said. So questions have no queue per hook, and are
    /// stopped as soon as nobody needs the answer: with the consent, with the wait
    /// for names, and with the app.
    @MainActor
    @Observable
    package final class HookNameQuestions {
        package typealias Run = @Sendable (_ path: String, _ input: Data) async -> HookRun

        /// Programs at once, over all recordings.
        nonisolated static let limit = 2

        /// The last question that failed. What the program wrote can quote the
        /// recording, so it is in memory only.
        package struct Failure: Equatable {
            package let endedAt: Date
            package let run: HookRun
        }

        private struct Question {
            let id = UUID()
            let hook: HookConfiguration
            let revision: UUID
        }

        /// By job, those whose answer still counts.
        private var asked: [UUID: Question] = [:]
        /// By question, also those that were told to stop and have not ended yet.
        private var programs: [UUID: Task<Void, Never>] = [:]
        /// The newest last, which is the next: somebody is rather at that window.
        private var waiting: [UUID] = []
        private var failures: [HookConfiguration.ID: Failure] = [:]
        /// For a quit, so never taken back.
        private var asksNobody = false

        @ObservationIgnored private let hooks: () -> [HookConfiguration]
        @ObservationIgnored private let speakers: (UUID) -> SpeakersToName?
        @ObservationIgnored private let suggest: (SpeakerNameSuggestions?, UUID) -> Void
        @ObservationIgnored private let run: Run

        /// - Parameter hooks: the user's own programs as they are now. Not every
        ///   hook: a ready-made one is never asked, and here it cannot be.
        /// - Parameter speakers: what can be said about the voices of a job, nil once
        ///   it does not wait for names.
        /// - Parameter suggest: where an answer goes, for a job; nil takes back what
        ///   was said before.
        package init(
            hooks: @escaping () -> [HookConfiguration], speakers: @escaping (UUID) -> SpeakersToName?,
            suggest: @escaping (SpeakerNameSuggestions?, UUID) -> Void, run: @escaping Run = HookNameQuestions.runProgram,
        ) {
            self.hooks = hooks
            self.speakers = speakers
            self.suggest = suggest
            self.run = run
        }

        /// The production way to ask a hook.
        package nonisolated static let runProgram: Run = { await HookRunner().ask($0, input: $1) }

        // MARK: - Asking

        /// Asks about a job, in place of an earlier question about it. Nothing
        /// happens when no hook may suggest names.
        package func ask(_ job: UUID) {
            stop(job)
            guard !asksNobody, hooks().suggestingNames != nil else { return }
            waiting.append(job)
            startNext()
        }

        /// Nobody waits for the names of this job any more.
        package func stop(_ job: UUID) {
            waiting.removeAll { $0 == job }
            withdraw(job)
        }

        /// To be called after every change of the hook list. Stops what was asked of
        /// another hook than the one that would be asked now. What it had suggested
        /// before stays.
        package func hooksChanged() {
            let current = hooks()
            let chosen = current.suggestingNames
            for (job, question) in asked where chosen?.id != question.hook.id || chosen?.path != question.hook.path {
                withdraw(job)
                suggest(nil, job)
            }
            if chosen == nil { waiting = [] }
            failures = failures.filter { id, _ in current.contains { $0.id == id && $0.suggestsNames } }
        }

        /// First the answer stops counting, then the program is stopped: one that
        /// ends by itself in between has nothing to say any more.
        private func withdraw(_ job: UUID) {
            guard let question = asked.removeValue(forKey: job) else { return }
            programs[question.id]?.cancel()
        }

        private func startNext() {
            while programs.count < Self.limit, let job = waiting.popLast() {
                // Both as they are now: it may have waited a minute.
                guard !asksNobody, let hook = hooks().suggestingNames else {
                    waiting = []
                    return
                }
                guard let speakers = speakers(job) else {
                    logger.info("[\(job.short, privacy: .public)] hook_names_not_asked reason=nothing_to_go_by")
                    continue
                }
                start(Question(hook: hook, revision: speakers.revision), about: speakers)
            }
        }

        private func start(_ question: Question, about speakers: SpeakersToName) {
            let job = speakers.jobID
            asked[job] = question
            suggest(.init(source: question.hook.name, revision: question.revision, state: .asking), job)
            programs[question.id] = Task { [run] in
                let result = await Self.answer(question.hook.path, to: speakers, run)
                ended(question, about: job, with: result)
            }
        }

        /// Off the main actor: a long meeting is most of a megabyte.
        nonisolated private static func answer(
            _ path: String, to speakers: SpeakersToName, _ run: Run,
        ) async -> (run: HookRun, suggested: HookNamesAnswer.Suggested) {
            let question = HookNamesQuestion(speakers)
            guard let input = try? question.line() else { return (HookRun(outcome: .notStarted(nil)), .init()) }
            let result = await run(path, input)
            guard result.outcome == .succeeded else { return (result, .init()) }
            do {
                return try (result, HookNamesAnswer.suggested(in: result.output, to: question))
            } catch {
                return (HookRun(outcome: .unusableAnswer(error.reason), duration: result.duration, errorOutput: result.errorOutput), .init())
            }
        }

        private func ended(_ question: Question, about job: UUID, with result: (run: HookRun, suggested: HookNamesAnswer.Suggested)) {
            programs[question.id] = nil
            defer { startNext() }
            logger.info(
                "[\(job.short, privacy: .public)] hook_names_ended hook=\(question.hook.id, privacy: .public) result=\(result.run.outcome.summary, privacy: .public) names=\(result.suggested.names.count, privacy: .public) people=\(result.suggested.participants.count, privacy: .public) seconds=\(result.run.duration, format: .fixed(precision: 1), privacy: .public)",
            )
            guard asked[job]?.id == question.id else { return }
            asked[job] = nil
            let succeeded = result.run.outcome == .succeeded
            // A later success takes none away: the window of another recording can
            // still send the user to it.
            if !succeeded { failures[question.hook.id] = Failure(endedAt: Date(), run: result.run) }
            let suggested = result.suggested
            suggest(.init(
                source: question.hook.name, revision: question.revision,
                state: succeeded ? .names(suggested.names, participants: suggested.participants) : .failed,
            ), job)
        }

        // MARK: - The end of the app

        /// Whether a program is being asked, which a quit has to stop: nobody would
        /// hold it to its limit afterwards.
        package var isAsking: Bool {
            !programs.isEmpty
        }

        /// For a quit: nothing is asked from here on, and the programs are told to
        /// stop.
        package func stopForQuit() {
            asksNobody = true
            waiting = []
            asked = [:]
            programs.values.forEach { $0.cancel() }
        }

        /// Returns once they have ended. One that ignores the request is killed a
        /// second later, by this process. The caller sets the limit.
        package func waitForEnd() async {
            while let program = programs.values.first {
                await program.value
            }
        }

        // MARK: - Status

        package func lastFailure(of hook: HookConfiguration.ID) -> Failure? {
            failures[hook]
        }

        package func clearFailure(of hook: HookConfiguration.ID) {
            failures[hook] = nil
        }
    }

    private extension UUID {
        /// As the pipeline's log lines name a job.
        var short: String {
            uuidString.prefix(8).lowercased()
        }
    }
#endif
