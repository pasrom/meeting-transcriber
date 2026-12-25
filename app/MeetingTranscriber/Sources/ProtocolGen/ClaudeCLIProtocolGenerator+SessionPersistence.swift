import Core

#if !APPSTORE

    import Foundation
    import os

    private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "ClaudeCLIProtocolGenerator")

    /// Keeping the meeting out of the Claude CLI's own session store.
    ///
    /// Left to itself the CLI saves every run as a session under
    /// `~/.claude/projects/<working directory>/`, and a session holds the
    /// whole prompt, which here is the meeting transcript. That is a second,
    /// unplanned copy of a confidential document in another program's folder,
    /// one per protocol since every run has a working directory of its own.
    /// `--no-session-persistence` stops it. What the flag still leaves behind,
    /// measured with CLI 2.1.289, is the project folder itself with an empty
    /// `memory` folder in it. `disableAutoMemoryVariable` keeps the CLI from
    /// creating that folder at all; `removeIfOnlyEmptyFolders` takes it away
    /// where a CLI creates it anyway.
    extension ClaudeCLIProtocolGenerator {
        static let noSessionPersistenceFlag = "--no-session-persistence"

        /// Turns the CLI's auto memory off for the run. Measured with CLI
        /// 2.1.312: with it set, neither the project folder nor its `memory`
        /// folder appears. Unlike the cleanup it also covers a `claude-*`
        /// wrapper that sets its own `CLAUDE_CONFIG_DIR`, as long as the
        /// wrapper passes its environment on. A CLI that does not know the
        /// variable ignores it.
        static let disableAutoMemoryVariable = "CLAUDE_CODE_DISABLE_AUTO_MEMORY"

        /// How long `--help` may take before the CLI is treated as one
        /// without the flag.
        static let helpProbeTimeoutSeconds: TimeInterval = 10

        /// Binaries seen to accept the flag, keyed by resolved path and name.
        /// A yes is remembered so that a later `--help` that times out cannot
        /// start a meeting without the flag; a no is asked again on the next
        /// run. A run refused the flag drops the yes.
        private static let binariesAcceptingNoSessionPersistence = OSAllocatedUnfairLock<Set<String>>(initialState: [])

        /// Last `--help` answer about `--safe-mode`, keyed the same way.
        /// Once a probe has been read, a later timeout or unreadable help
        /// keeps that cached answer, including the `--safe-mode` path a
        /// managed Mac needs. An unread probe before anything is cached
        /// counts as not listed, so the run uses the legacy
        /// `--strict-mcp-config` flags.
        private static let binariesSafeModeHelp = OSAllocatedUnfairLock<[String: Bool]>(initialState: [:])

        typealias LaunchConfiguration = (resolvedBin: String, arguments: [String], environment: [String: String])

        /// Executable, arguments and environment for one run. The session
        /// flag goes in only when `--help` lists it, since a CLI older than
        /// the flag rejects it; a help text that cannot be read counts as
        /// no, which keeps the behaviour from before the flag existed.
        /// `--safe-mode` is chosen from the same `--help` text.
        func launchConfiguration() async -> LaunchConfiguration {
            let resolvedBin = Self.resolveClaudePath(claudeBin)
            let environment = Self.buildEnvironment(
                baseEnvironment: ProcessInfo.processInfo.environment,
                searchPaths: Self.searchPaths,
                anthropicAPIKey: anthropicAPIKey,
            )
            let answers = await askHelpFlags(resolvedBin: resolvedBin, environment: environment)
            if answers.session != .listed, !Task.isCancelled {
                logger.warning(
                    "claude_cli_session_persistence_on helpRead=\(answers.session != .unread, privacy: .public) — the CLI keeps this run's session, transcript included",
                )
            }
            let arguments = Self.buildSubprocessArgs(
                claudeBin: claudeBin, resolvedBin: resolvedBin, noSessionPersistence: answers.session == .listed,
                safeMode: answers.safeMode == .listed,
            )
            return (resolvedBin, arguments, environment)
        }

        /// The launch for one more run after `failed` was refused the flag,
        /// or nil for none. Drops the remembered yes and asks `--help` again:
        /// only a help text that was read and does not list the flag earns a
        /// run without it, with the same executable and environment. The
        /// tool restriction follows the `--safe-mode` answer from that same
        /// help text.
        func launchWithoutRejectedFlag(after failed: LaunchConfiguration) async -> LaunchConfiguration? {
            let key = Self.cacheKey(resolvedBin: failed.resolvedBin, claudeBin: claudeBin)
            _ = Self.binariesAcceptingNoSessionPersistence.withLock { $0.remove(key) }
            _ = Self.binariesSafeModeHelp.withLock { $0.removeValue(forKey: key) }
            let answers = await askHelpFlags(resolvedBin: failed.resolvedBin, environment: failed.environment)
            logger.warning(
                "claude_cli_rejected_no_session_persistence help=\(String(describing: answers.session), privacy: .public) retry=\(answers.session == .notListed, privacy: .public)",
            )
            guard answers.session == .notListed else { return nil }
            let arguments = Self.buildSubprocessArgs(
                claudeBin: claudeBin, resolvedBin: failed.resolvedBin, noSessionPersistence: false,
                safeMode: answers.safeMode == .listed,
            )
            return (failed.resolvedBin, arguments, failed.environment)
        }

        private static func cacheKey(resolvedBin: String, claudeBin: String) -> String {
            "\(resolvedBin)\u{0}\(claudeBin)"
        }

        /// Test seam for the help-cache case a live CLI cannot reach on its
        /// own: a remembered yes for `--no-session-persistence`, and no
        /// `--safe-mode` answer yet.
        package static func cacheSessionYesWithoutSafeModeHelpForTests(claudeBin: String) {
            let key = cacheKey(resolvedBin: resolveClaudePath(claudeBin), claudeBin: claudeBin)
            _ = binariesAcceptingNoSessionPersistence.withLock { keys in
                keys.insert(key)
            }
            _ = binariesSafeModeHelp.withLock { answers in
                answers.removeValue(forKey: key)
            }
        }

        /// What `--help` says about the flag.
        enum HelpAnswer {
            case listed
            case notListed
            /// The help could not be read, so it says nothing either way.
            case unread
        }

        /// What the CLI's `--help` says about the session flag and
        /// `--safe-mode`, or a remembered yes. One probe answers both. The
        /// probe is bounded like a run: `helpProbeTimeout` on the
        /// generator's clock, then its termination grace.
        private func askHelpFlags(resolvedBin: String, environment: [String: String]) async -> (
            session: HelpAnswer, safeMode: HelpAnswer,
        ) {
            let key = Self.cacheKey(resolvedBin: resolvedBin, claudeBin: claudeBin)
            let sessionCached = Self.binariesAcceptingNoSessionPersistence.withLock { $0.contains(key) }
            let safeModeCached = Self.binariesSafeModeHelp.withLock { $0[key] }
            if sessionCached, let safeModeCached {
                return (.listed, safeModeCached ? .listed : .notListed)
            }
            let help = await readHelp(resolvedBin: resolvedBin, environment: environment)
            // A probe ended by a cancelled job says nothing about the CLI;
            // the job ends right after.
            guard let help, !Task.isCancelled else {
                return (
                    sessionCached ? .listed : .unread,
                    safeModeCached.map { $0 ? .listed : .notListed } ?? .unread,
                )
            }
            let session: HelpAnswer = Self.helpListsNoSessionPersistence(help) ? .listed : .notListed
            let safeModeListed = Self.helpListsSafeMode(help)
            if session == .listed {
                _ = Self.binariesAcceptingNoSessionPersistence.withLock { $0.insert(key) }
            }
            Self.binariesSafeModeHelp.withLock { $0[key] = safeModeListed }
            return (sessionCached ? .listed : session, safeModeListed ? .listed : .notListed)
        }

        /// A failed run whose CLI refused the flag. `error` is what the run
        /// reports when there is no second run.
        struct NoSessionPersistenceRejected: Error {
            let error: ProtocolError
        }

        /// Whether a run given the flag was refused it.
        static func rejectedNoSessionPersistence(stderr: String, message: String, arguments: [String]) -> Bool {
            rejectedOption(noSessionPersistenceFlag, stderr: stderr, message: message, arguments: arguments)
        }

        /// Whether a run given `option` was refused it: a line of its stderr
        /// or reported message names the option together with unknown-option
        /// wording, ignoring case. Both are read because the message prefers
        /// a result event's reason over stderr.
        static func rejectedOption(_ option: String, stderr: String, message: String, arguments: [String]) -> Bool {
            guard arguments.contains(option) else { return false }
            let option = option.lowercased()
            let wordings = ["unknown option", "unrecognized option", "unrecognised option", "invalid option"]
            return [stderr, message].contains { text in
                text.split(whereSeparator: \.isNewline).contains { line in
                    let line = line.lowercased()
                    return line.contains(option) && wordings.contains { line.contains($0) }
                }
            }
        }

        /// Removes the run's working directory, and the CLI's project folder
        /// for it while that holds nothing but empty folders.
        static func removeRunFolders(workingDirectory: URL, projectFolder: URL?) {
            try? FileManager.default.removeItem(at: workingDirectory)
            if let projectFolder { removeIfOnlyEmptyFolders(projectFolder) }
        }

        static func helpListsNoSessionPersistence(_ help: String) -> Bool {
            help.contains(noSessionPersistenceFlag)
        }

        /// The CLI's `--help` output, or nil when it could not be started or
        /// did not exit within `helpProbeTimeout`. Runs in a working directory of its
        /// own, like a real run, so the probe neither inherits the app's
        /// directory nor touches the one the real run is about to get.
        ///
        /// Output goes to a file in that directory rather than a pipe, so a
        /// child of the CLI holding its output open cannot hold up the
        /// protocol. A probe still running at `helpProbeTimeout` on `clock` is
        /// stopped (SIGTERM, then SIGKILL after `terminationGrace`) and its
        /// exit awaited before the directory is removed, so the probe takes
        /// at most that limit plus the grace. Cancellation stops it the same
        /// way.
        func readHelp(resolvedBin: String, environment: [String: String]) async -> String? {
            guard let directory = try? Self.makeWorkingDirectory() else { return nil }
            defer { try? FileManager.default.removeItem(at: directory) }
            let outputFile = directory.appendingPathComponent("help.txt")
            guard FileManager.default.createFile(atPath: outputFile.path, contents: nil),
                  let output = try? FileHandle(forWritingTo: outputFile) else { return nil }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: resolvedBin)
            process.arguments = (resolvedBin == "/usr/bin/env" ? [claudeBin] : []) + ["--help"]
            process.environment = environment
            process.currentDirectoryURL = directory
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice

            let outcome = try? await BoundedProcess(process, terminationGrace: terminationGrace, clock: clock)
                .run(timeout: helpProbeTimeout)
            try? output.close()
            guard case .exited = outcome, let data = try? Data(contentsOf: outputFile) else { return nil }
            return String(bytes: data, encoding: .utf8)
        }

        /// The folder the CLI keeps for a run started in `workingDirectory`:
        /// `<config dir>/projects/<name>`, where the config dir is
        /// `CLAUDE_CONFIG_DIR` or `.claude` in the child's `HOME` (the app's
        /// home directory when the environment sets none), and the name is the directory's
        /// physical path with every character other than an ASCII letter or
        /// digit replaced by `-`. Nil when the path cannot be resolved.
        static func cliProjectFolder(workingDirectory: URL, environment: [String: String]) -> URL? {
            guard let resolved = realpath(workingDirectory.path, nil) else { return nil }
            defer { free(resolved) }
            let home = environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
            let configDirectory = environment["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0) }
                ?? URL(fileURLWithPath: home).appendingPathComponent(".claude")
            return configDirectory
                .appendingPathComponent("projects", isDirectory: true)
                .appendingPathComponent(projectFolderName(forPath: String(cString: resolved)), isDirectory: true)
        }

        static func projectFolderName(forPath path: String) -> String {
            String(String.UnicodeScalarView(path.unicodeScalars.map { scalar in
                scalar.isASCII && CharacterSet.alphanumerics.contains(scalar) ? scalar : "-"
            }))
        }

        /// Removes `folder` only while everything in it is an empty folder.
        /// A file anywhere below it, a session from a CLI without the flag
        /// for instance, keeps the whole folder: the CLI wrote it, and
        /// deleting it is not this app's call.
        ///
        /// The folders go one by one, deepest first, with `rmdir`, which
        /// refuses a folder that is not empty. A file the CLI writes after
        /// the check, while a timed-out run is still shutting down for
        /// instance, therefore keeps its folders instead of going with them.
        static func removeIfOnlyEmptyFolders(_ folder: URL) {
            let own = try? folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard own?.isDirectory == true, own?.isSymbolicLink != true else { return }
            guard let enumerator = FileManager.default.enumerator(
                at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            ) else { return }
            var folders: [URL] = []
            for case let item as URL in enumerator {
                let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard values?.isDirectory == true, values?.isSymbolicLink != true else { return }
                folders.append(item)
            }
            // The enumerator lists a folder before its contents.
            for item in folders.reversed() {
                _ = rmdir(item.path)
            }
            if rmdir(folder.path) != 0 {
                let code = errno
                logger.warning("claude_cli_project_folder_kept errno=\(code, privacy: .public)")
            }
        }
    }

#endif
