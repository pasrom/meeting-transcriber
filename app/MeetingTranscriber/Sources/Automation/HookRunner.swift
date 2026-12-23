#if !APPSTORE
    import Core
    import Foundation
    import os.log

    private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "Hooks")

    /// Starts a hook and waits for it, within limits. Knows nothing about
    /// events: a program, the bytes for its standard input, the files to put into
    /// its working folder, and how it ended.
    ///
    /// The program is started directly, without a shell and without arguments,
    /// so nothing in the input can become part of a command. A run is stopped
    /// at the limit and when the calling task is cancelled, never because the
    /// app quits: a program still running then finishes by itself.
    package struct HookRunner: Sendable {
        /// Time asleep does not count.
        static let defaultTimeout: TimeInterval = 600
        static let errorTailBytes = 4096
        /// How often standard error is looked at, see `HookWorkspace.trimErrorOutput`.
        private static let trimInterval = Duration.seconds(1)

        let timeout: TimeInterval
        private let temporaryFolder: URL
        private let clock: any Clock<Duration>
        private let check: @Sendable (String) -> HookFileProblem?

        package init(
            timeout: TimeInterval = defaultTimeout,
            temporaryFolder: URL = FileManager.default.temporaryDirectory,
            clock: any Clock<Duration> = SuspendingClock(),
            check: @escaping @Sendable (String) -> HookFileProblem? = { HookFileProblem.check($0) },
        ) {
            self.timeout = timeout
            self.temporaryFolder = temporaryFolder
            self.clock = clock
            self.check = check
        }

        /// Never throws: whatever goes wrong is a result to show.
        package func run(_ path: String, input: Data, copies: [HookFileCopy] = []) async -> HookRun {
            HookWorkspace.removeLeftovers(in: temporaryFolder)
            let start = SuspendingClock.now
            // Before anything is copied for a program that will not run.
            if let problem = check(path) { return HookRun(outcome: .refused(problem)) }
            let workspace: HookWorkspace
            do {
                workspace = try HookWorkspace(in: temporaryFolder, input: input)
            } catch {
                return HookRun(outcome: Self.notStarted(error))
            }
            defer { workspace.remove() }
            do {
                try workspace.add(copies)
            } catch let error as HookWorkspace.CopyError {
                return HookRun(outcome: .notCopied(error.label))
            } catch {
                return HookRun(outcome: .stopped)
            }
            let outcome = await outcome(of: path, in: workspace)
            let duration = (SuspendingClock.now - start) / .seconds(1)
            return HookRun(outcome: outcome, duration: duration, errorOutput: workspace.errorText)
        }

        private func outcome(of path: String, in workspace: HookWorkspace) async -> HookRun.Outcome {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.environment = environment
            process.currentDirectoryURL = workspace.folder
            process.standardInput = workspace.input
            // Reserved for hooks that answer.
            process.standardOutput = FileHandle.nullDevice
            process.standardError = workspace.errorOutput

            let trimming = Task.detached {
                while true {
                    try await Task.sleep(for: Self.trimInterval)
                    workspace.trimErrorOutput()
                }
            }
            defer { trimming.cancel() }
            // Again and last, so that as little as possible lies between the look at the
            // file and its start. The system offers no way to start the very
            // file that was looked at.
            if let problem = check(path) { return .refused(problem) }
            do {
                switch try await BoundedProcess(process, clock: clock).run(timeout: timeout) {
                case .timedOut: return .timedOut
                case .exited(0) where process.terminationReason == .exit: return .succeeded
                case let .exited(status): return process.terminationReason == .exit ? .exited(status) : .signalled(status)
                }
            } catch is CancellationError {
                return .stopped
            } catch {
                return Self.notStarted(error)
            }
        }

        /// Private in the log: the system's message names the file.
        private static func notStarted(_ error: any Error) -> HookRun.Outcome {
            logger.warning("hook_not_started error=\(error.localizedDescription, privacy: .private)")
            let error = error as NSError
            return .notStarted(error.domain == NSPOSIXErrorDomain ? Int32(error.code) : nil)
        }

        /// A fixed list, never the app's own environment, which can hold
        /// secrets when it was started from a terminal.
        private var environment: [String: String] {
            [
                "HOME": NSHomeDirectory(),
                "USER": NSUserName(),
                "LOGNAME": NSUserName(),
                "SHELL": Self.loginShell,
                "TMPDIR": temporaryFolder.path,
                "LANG": "en_US.UTF-8",
                "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            ]
        }

        private static let loginShell = getpwuid(getuid()).map { String(cString: $0.pointee.pw_shell) } ?? "/bin/zsh"
    }
#endif
