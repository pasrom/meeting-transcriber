#if !APPSTORE
    import Core
    import Foundation
    import os

    private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "Hooks")

    /// Starts a hook and waits for it, within limits. Knows nothing about
    /// events: a program, the bytes for its standard input, the files to put into
    /// its working folder, and how it ended.
    ///
    /// The program is started directly, without a shell and without arguments,
    /// so nothing in the input can become part of a command, and without the
    /// permissions of the app (`DisclaimedProcess`). A run is stopped
    /// at the limit and when the calling task is cancelled. A quit alone stops
    /// none: a program still running then finishes by itself, unless
    /// `HookDispatcher.stopBuiltIns` has cancelled it before.
    package struct HookRunner: Sendable {
        /// For the program, and before it for copying the files. Time asleep
        /// does not count.
        static let defaultTimeout: TimeInterval = 600
        static let errorTailBytes = 4096
        /// How often standard error is looked at, see `HookWorkspace.trimErrorOutput`.
        private static let trimInterval = Duration.seconds(1)

        var timeout: TimeInterval
        private let temporaryFolder: URL
        private let clock: any Clock<Duration>
        private let calls: DisclaimedProcess.Calls
        private let check: @Sendable (String) -> HookFileProblem?
        private let copy: HookCopying.Copy
        private let scripts: URL?
        private let home: String

        init(
            timeout: TimeInterval = defaultTimeout,
            temporaryFolder: URL = FileManager.default.temporaryDirectory,
            clock: any Clock<Duration> = SuspendingClock(),
            calls: DisclaimedProcess.Calls = .system,
            check: @escaping @Sendable (String) -> HookFileProblem? = { HookFileProblem.check($0) },
            copy: @escaping HookCopying.Copy = { try $0.add($1, isAbandoned: $2) },
            scripts: URL? = Self.bundledScripts,
            home: String = NSHomeDirectory(),
        ) {
            self.timeout = timeout
            self.temporaryFolder = temporaryFolder
            self.clock = clock
            self.calls = calls
            self.check = check
            self.copy = copy
            self.scripts = scripts
            self.home = home
        }

        /// The scripts of the ready-made hooks, in the app itself.
        static var bundledScripts: URL? {
            Bundle.main.resourceURL?.appendingPathComponent("hooks", isDirectory: true)
        }

        /// For the launch of the app: see `HookWorkspace.removeAbandoned`.
        @Sendable
        package static func removeAbandonedFolders(in folder: URL) {
            HookWorkspace.removeAbandoned(in: folder)
        }

        /// Never throws: whatever goes wrong is a result to show. `onStart` runs
        /// when the program has been started, and not when it cannot be.
        package func run(
            _ program: HookProgram, input: Data, copies: [HookFileCopy] = [], onStart: @Sendable () -> Void = {},
        ) async -> HookRun {
            switch program {
            case let .file(path):
                return await run(path, input: input, copies: copies, onStart: onStart)

            case let .builtIn(hook):
                let kind = hook.settings.kind.rawValue
                let path = scripts?.appendingPathComponent("\(kind)/\(kind).sh").path ?? ""
                let needed = hook.isTest ? [] : hook.settings.neededCopies
                return await start(
                    path, input: input, copies: copies.filter { needed.contains($0.name) }, settings: hook.lines,
                    check: { HookFileProblem.checkBuiltIn($0) }, onStart: onStart,
                )
            }
        }

        package func run(
            _ path: String, input: Data, copies: [HookFileCopy] = [], onStart: @Sendable () -> Void = {},
        ) async -> HookRun {
            await start(path, input: input, copies: copies, settings: nil, check: check, onStart: onStart)
        }

        /// `settings` is asked as late as possible, and nil for a program of the
        /// user's own: that one gets neither the descriptor nor the variable.
        private func start( // swiftlint:disable:this function_parameter_count
            _ path: String, input: Data, copies: [HookFileCopy], settings: (@Sendable () -> Data?)?,
            check: @Sendable (String) -> HookFileProblem?, onStart: @Sendable () -> Void,
        ) async -> HookRun {
            let start = SuspendingClock.now
            // Also here, so that copies an earlier run of the app left behind do
            // not wait for its next launch.
            HookWorkspace.removeAbandoned(in: temporaryFolder)
            // Before anything is copied for a program that will not run.
            if let problem = check(path) { return HookRun(outcome: .refused(problem)) }
            let workspace: HookWorkspace
            do {
                workspace = try HookWorkspace(in: temporaryFolder, input: input, hasSettings: settings != nil)
            } catch {
                return HookRun(outcome: Self.notStarted(error))
            }
            defer { workspace.remove() }
            let isCopied = OSAllocatedUnfairLock(initialState: false)
            do {
                if let settings {
                    let copying = HookCopying(copies, into: workspace) { [copy] workspace, copies, isAbandoned in
                        try copy(workspace, copies, isAbandoned)
                        isCopied.withLock { $0 = true }
                        guard let lines = settings() else { throw NoAddressError() }
                        try workspace.handOver(lines)
                    }
                    try await copying.run(timeout: timeout, clock: clock)
                } else if !copies.isEmpty {
                    try await HookCopying(copies, into: workspace, copy: copy).run(timeout: timeout, clock: clock)
                }
            } catch let error as HookWorkspace.CopyError {
                return HookRun(outcome: .notCopied(error.label))
            } catch is HookCopying.TimeoutError {
                return HookRun(outcome: isCopied.withLock(\.self) ? .keychainTimedOut : .copyingTimedOut)
            } catch is NoAddressError {
                return HookRun(outcome: .noAddress)
            } catch is CancellationError {
                return HookRun(outcome: .stopped)
            } catch {
                return HookRun(outcome: Self.notStarted(error))
            }
            let outcome = await outcome(of: path, in: workspace, check: check, onStart: onStart)
            let duration = (SuspendingClock.now - start) / .seconds(1)
            return HookRun(outcome: outcome, duration: duration, errorOutput: workspace.errorText)
        }

        private struct NoAddressError: Error {}

        private func outcome(
            of path: String, in workspace: HookWorkspace,
            check: (String) -> HookFileProblem?, onStart: @Sendable () -> Void,
        ) async -> HookRun.Outcome {
            // Its standard output is discarded: reserved for hooks that answer.
            let process = DisclaimedProcess(
                path: path, environment: environment(hasSettings: workspace.settings != nil), folder: workspace.folder,
                input: workspace.input, errorOutput: workspace.errorOutput, settings: workspace.settings?.fileHandleForReading, calls: calls,
                beforeItRuns: workspace.belongs,
            )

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
                guard try await BoundedProcess(process, clock: clock).run(timeout: timeout, onStart: onStart) != .timedOut else {
                    return .timedOut
                }
                return switch process.end {
                case .exited(0): .succeeded
                case let .exited(code): .exited(code)
                case let .signalled(signal): .signalled(signal)
                case .unknown: .endUnknown
                }
            } catch is CancellationError {
                return .stopped
            } catch let error as DisclaimedProcess.DisclaimError {
                logger.error("hook_not_separated error=\(String(describing: error), privacy: .public)")
                return .notSeparated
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
        private func environment(hasSettings: Bool) -> [String: String] {
            var environment = [
                "HOME": home,
                "USER": NSUserName(),
                "LOGNAME": NSUserName(),
                "SHELL": Self.loginShell,
                "TMPDIR": temporaryFolder.path,
                "LANG": "en_US.UTF-8",
                "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
            ]
            // Said and not left to be guessed from an open descriptor.
            if hasSettings { environment["MEETING_TRANSCRIBER_HOOK_SETTINGS_FD"] = "\(DisclaimedProcess.settingsDescriptor)" }
            return environment
        }

        private static let loginShell = getpwuid(getuid()).map { String(cString: $0.pointee.pw_shell) } ?? "/bin/zsh"
    }
#endif
