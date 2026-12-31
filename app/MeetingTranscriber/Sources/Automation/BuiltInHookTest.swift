#if !APPSTORE
    import Core
    import Foundation
    import Pipeline

    /// "Send a Test", or "Write a Test File" for a folder: starts a ready-made hook
    /// once with settings that need not be saved, as a real event would start it,
    /// and says what came of it.
    ///
    /// In no queue of the dispatcher, so it is no failure on the list and posts no
    /// notification; `HookDispatcher.sendTest` only sees to it that a quit ends it. The script marks what it writes or sends as a test, and
    /// remembers nothing.
    package enum BuiltInHookTest {
        package enum Result: Equatable, Sendable {
            /// The script reported success, after so many seconds.
            case worked(seconds: TimeInterval)
            /// In the words of the script, which hold no address and no secret,
            /// or those of the app when the script said nothing.
            case failed(reason: String)
            /// Not tried, since the script would refuse it.
            case invalid(BuiltInHookProblem)
        }

        /// The webhook gives the server 25 seconds, and has to be able to say
        /// that they passed.
        static let timeout: TimeInterval = 30

        static func send(_ settings: BuiltInHookSettings, to destination: HookDestination?, with runner: HookRunner) async -> Result {
            var runner = runner
            runner.timeout = timeout
            if let problem = settings.problem ?? destination?.problem { return .invalid(problem) }
            if settings.kind == .webhook, destination == nil { return .invalid(.address) }
            // Every kind does something for this event. A new job each time, so
            // that no two tests have the same event ID.
            let event = HookPayload(FinishedNotes(
                jobID: UUID(), title: MeetingTitle(text: "Test", origin: .placeholder), capture: nil,
                notesPath: URL(fileURLWithPath: "/test.md"), transcriptPath: nil,
            ))
            guard let input = try? event.line() else { return .failed(reason: HookRun.Outcome.notStarted(nil).summary) }
            let run = await runner.run(.builtIn(BuiltInHookProgram(testing: settings, to: destination)), input: input)
            switch run.outcome {
            case .succeeded:
                return .worked(seconds: run.duration)

            case .timedOut:
                return .failed(reason: "still running after \(BoundedProcess.label(for: runner.timeout)) seconds")

            default:
                return .failed(reason: message(of: run, by: settings.kind) ?? run.outcome.summary)
            }
        }

        /// The last line the script wrote, without its name in front.
        private static func message(of run: HookRun, by kind: BuiltInHookKind) -> String? {
            guard let line = run.errorOutput.split(whereSeparator: \.isNewline).last else { return nil }
            let name = "\(kind.rawValue): "
            return String(line.hasPrefix(name) ? line.dropFirst(name.count) : line)
        }
    }
#endif
