#if !APPSTORE
    import Foundation

    /// How one start of a hook ended.
    package struct HookRun: Equatable, Sendable {
        package enum Outcome: Equatable, Sendable {
            case succeeded
            case exited(Int32)
            case signalled(Int32)
            /// It is gone, and the system did not say how it ended.
            case endUnknown
            /// Stopped because it was still running at the limit.
            case timedOut
            /// The same for a program that was asked something, whose limit is shorter.
            case answerTimedOut
            /// Asked something, it wrote more than `HookRunner.maxAnswerBytes`.
            case tooMuchOutput
            /// It ended well, and the app cannot use what it answered. Why, in the
            /// app's words: nothing of the answer is in it.
            case unusableAnswer(String)
            case refused(HookFileProblem)
            /// Not started, because a file it is told about could not be copied:
            /// `HookFileCopy.label`.
            case notCopied(String)
            /// Not started, because copying those files took longer than the
            /// limit, as from a volume that stopped answering.
            case copyingTimedOut
            /// Not started, because the Keychain did not give the address of a
            /// webhook.
            case noAddress
            /// Not started, because the user did not answer the Keychain's
            /// question before the limit.
            case keychainTimedOut
            /// The system did not start it. The error number, when there was one.
            case notStarted(Int32?)
            /// Not started, because macOS did not let the app keep its own
            /// permissions from it.
            case notSeparated
            /// Stopped because the user took the hook away while it ran.
            case stopped
        }

        package let outcome: Outcome
        /// In seconds, time asleep not counted.
        package let duration: TimeInterval
        /// About the last `HookRunner.errorTailBytes` of what it wrote to standard
        /// error. The output of somebody else's program, which can quote the
        /// notes: to show to the user, never to log.
        package let errorOutput: String
        /// What it wrote to standard output, when it was asked something and ended
        /// well. Else empty: for events that output is thrown away.
        package let output: Data

        package init(outcome: Outcome, duration: TimeInterval = 0, errorOutput: String = "", output: Data = Data()) {
            self.outcome = outcome
            self.duration = duration
            self.errorOutput = errorOutput
            self.output = output
        }
    }

    package extension HookRun.Outcome {
        /// For the user and for the log, so without a path or a name. ENOEXEC
        /// is what a script without its first line gives.
        var summary: String {
            switch self {
            case .succeeded: "succeeded"
            case let .exited(code): "exit code \(code)"
            case let .signalled(signal): "ended by signal \(signal)"
            case .endUnknown: "ended, but macOS did not say how"
            case .timedOut: "still running after \(Int(HookRunner.defaultTimeout / 60)) minutes"
            case .answerTimedOut: "no answer after \(Int(HookRunner.defaultAnswerTimeout)) seconds"
            case .tooMuchOutput: "more than \(HookRunner.maxAnswerBytes / 1024) KB on standard output"
            case let .unusableAnswer(reason): "its answer cannot be used: \(reason)"
            case let .refused(problem): "not started: \(problem.summary)"
            case let .notCopied(file): "not started: the \(file) could not be copied"
            case .copyingTimedOut: "not started: its files could not be copied within \(Int(HookRunner.defaultTimeout / 60)) minutes"
            case .noAddress: "not started: the Keychain did not give the address"
            case .keychainTimedOut: "not started: the Keychain did not give the address within \(Int(HookRunner.defaultTimeout / 60)) minutes"
            case .notStarted(ENOEXEC): "not started: a script needs a first line such as #!/bin/sh"
            case let .notStarted(code?): "not started: \(String(cString: strerror(code)))"
            case .notStarted(nil): "not started"
            case .notSeparated: "not started: this macOS does not let the app keep its own permissions from a hook"
            case .stopped: "stopped"
            }
        }
    }
#endif
