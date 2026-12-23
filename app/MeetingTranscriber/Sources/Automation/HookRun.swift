#if !APPSTORE
    import Foundation

    /// How one start of a hook ended.
    package struct HookRun: Equatable, Sendable {
        package enum Outcome: Equatable, Sendable {
            case succeeded
            case exited(Int32)
            case signalled(Int32)
            /// Stopped because it was still running at the limit.
            case timedOut
            case refused(HookFileProblem)
            /// Not started, because a file it is told about could not be copied:
            /// `HookFileCopy.label`.
            case notCopied(String)
            /// The system did not start it. The error number, when there was one.
            case notStarted(Int32?)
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

        package init(outcome: Outcome, duration: TimeInterval = 0, errorOutput: String = "") {
            self.outcome = outcome
            self.duration = duration
            self.errorOutput = errorOutput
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
            case .timedOut: "still running after \(Int(HookRunner.defaultTimeout / 60)) minutes"
            case let .refused(problem): "not started: \(problem.summary)"
            case let .notCopied(file): "not started: the \(file) could not be copied"
            case .notStarted(ENOEXEC): "not started: a script needs a first line such as #!/bin/sh"
            case let .notStarted(code?): "not started: \(String(cString: strerror(code)))"
            case .notStarted(nil): "not started"
            case .stopped: "stopped"
            }
        }
    }
#endif
