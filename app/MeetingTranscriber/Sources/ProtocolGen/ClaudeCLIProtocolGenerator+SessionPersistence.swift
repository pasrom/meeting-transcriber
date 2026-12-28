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

        /// How long `--help` may take before the run goes ahead without its
        /// answer.
        static let helpProbeTimeoutSeconds: TimeInterval = 10

        /// Binaries whose `--help` listed the flag, keyed by resolved path and
        /// name. Only a yes is remembered; a no, or no answer, is asked again
        /// on the next run. A run refused the flag drops the yes, and so does
        /// a help text read later that does not list it.
        private static let binariesAcceptingNoSessionPersistence = OSAllocatedUnfairLock<Set<String>>(initialState: [])

        /// Binaries whose `--help` listed `--safe-mode`, keyed the same way.
        /// Only a yes is remembered, so a CLI that did not list the flag is
        /// asked again on the next run: an update while the app is running
        /// is then picked up without a restart. A later timeout or
        /// unreadable help keeps a remembered yes, which is the
        /// `--safe-mode` path a managed Mac needs. An unread probe with no
        /// remembered yes counts as not listed, so the run uses the legacy
        /// `--strict-mcp-config` flags. A run refused `--safe-mode` drops
        /// the yes.
        private static let binariesListingSafeMode = OSAllocatedUnfairLock<Set<String>>(initialState: [])

        /// Executable, arguments, environment, and what `--help` said for
        /// one run.
        struct LaunchConfiguration {
            let resolvedBin: String
            let arguments: [String]
            let environment: [String: String]
            /// True when this launch read `--help`. False on a cache hit of
            /// both remembered yeses, and when the probe could not be read.
            let helpWasRead: Bool
            let safeModeListed: Bool
            /// What `--help` said about the session flag before the run.
            let sessionHelp: HelpAnswer
        }

        /// Whether this launch skipped `--help`, read it, or could not.
        enum HelpProbe: String {
            case cached
            case probed
            case unread
        }

        /// Executable, arguments and environment for one run. The session
        /// flag stays out only when `--help` was read and does not list it,
        /// since a CLI older than the flag rejects it. When the help cannot
        /// be read the flag goes in: without it the transcript could stay in
        /// the CLI's folder, while an old CLI refuses it and gets a second
        /// run (see `launchWithoutRejectedFlag`).
        /// `--safe-mode` is chosen from the same `--help` text. Only a
        /// remembered yes for each flag skips that probe.
        func launchConfiguration() async -> LaunchConfiguration {
            let resolvedBin = Self.resolveClaudePath(claudeBin)
            let environment = Self.buildEnvironment(
                baseEnvironment: ProcessInfo.processInfo.environment,
                searchPaths: Self.searchPaths,
                anthropicAPIKey: anthropicAPIKey,
            )
            let answers = await askHelpFlags(resolvedBin: resolvedBin, environment: environment)
            switch answers.session {
            case .listed: break

            case .notListed:
                logger.warning(
                    "claude_cli_session_persistence_on: the CLI does not list the option and keeps this run's session, transcript included",
                )

            case .unread:
                if !Task.isCancelled { logger.warning("claude_cli_help_unread: running with the option to keep no session") }
            }
            return makeLaunch(
                resolvedBin: resolvedBin, environment: environment, answers: answers,
                noSessionPersistence: answers.session != .notListed, safeMode: answers.safeMode == .listed,
            )
        }

        /// The launch for one more run after `failed` was refused the flag,
        /// or nil for none. Drops the remembered yes and asks `--help` again.
        /// A run without the flag, with the same executable and environment,
        /// follows when the help was read and does not list it, or when it
        /// could be read neither before the run nor now: then the refusal is
        /// all there is to go by, and an old CLI must still write the notes. A
        /// `--safe-mode` already refused for this protocol is not passed
        /// again, even when the new help lists it.
        func launchWithoutRejectedFlag(
            after failed: LaunchConfiguration, safeModeAlreadyRefused: Bool,
        ) async -> LaunchConfiguration? {
            let key = Self.cacheKey(resolvedBin: failed.resolvedBin, claudeBin: claudeBin)
            _ = Self.binariesAcceptingNoSessionPersistence.withLock { $0.remove(key) }
            let answers = await askHelpFlags(resolvedBin: failed.resolvedBin, environment: failed.environment)
            let retry = answers.session == .notListed || (answers.session == .unread && failed.sessionHelp == .unread)
            logger.warning(
                "claude_cli_rejected_no_session_persistence help=\(String(describing: answers.session), privacy: .public) retry=\(retry, privacy: .public)",
            )
            guard retry else { return nil }
            let keepSafeMode = !safeModeAlreadyRefused && answers.safeMode == .listed
            return makeLaunch(
                resolvedBin: failed.resolvedBin, environment: failed.environment, answers: answers,
                noSessionPersistence: false, safeMode: keepSafeMode,
            )
        }

        private static func cacheKey(resolvedBin: String, claudeBin: String) -> String {
            "\(resolvedBin)\u{0}\(claudeBin)"
        }

        /// The launch for one more run after `failed` was refused
        /// `--safe-mode`, or nil for none. Drops the remembered yes and
        /// asks `--help` again: only a help text that was read and does
        /// not list `--safe-mode` earns a run with `noToolsArguments`,
        /// with the same executable and environment. That help text
        /// decides about the session flag too, so a CLI older than both
        /// flags gets neither and needs one more run, not two. A session
        /// flag already refused for this protocol is not passed again. A
        /// help text that still lists `--safe-mode`, or that could not be
        /// read, earns no second run.
        func launchWithoutRejectedSafeMode(
            after failed: LaunchConfiguration, sessionAlreadyRefused: Bool,
        ) async -> LaunchConfiguration? {
            let key = Self.cacheKey(resolvedBin: failed.resolvedBin, claudeBin: claudeBin)
            _ = Self.binariesListingSafeMode.withLock { $0.remove(key) }
            let answers = await askHelpFlags(resolvedBin: failed.resolvedBin, environment: failed.environment)
            logger.warning(
                "claude_cli_safe_mode_retry_decision help=\(String(describing: answers.safeMode), privacy: .public) retry=\(answers.safeMode == .notListed, privacy: .public)",
            )
            guard answers.safeMode == .notListed else { return nil }
            let keepSession = !sessionAlreadyRefused && answers.session != .notListed
            return makeLaunch(
                resolvedBin: failed.resolvedBin, environment: failed.environment, answers: answers,
                noSessionPersistence: keepSession, safeMode: false,
            )
        }

        /// Builds one launch and writes the per-run flag line.
        private func makeLaunch(
            resolvedBin: String, environment: [String: String], answers: HelpFlags,
            noSessionPersistence: Bool, safeMode: Bool,
        ) -> LaunchConfiguration {
            let arguments = Self.buildSubprocessArgs(
                claudeBin: claudeBin, resolvedBin: resolvedBin,
                noSessionPersistence: noSessionPersistence, safeMode: safeMode,
            )
            logger.info(
                "\(Self.launchLogLine(safeMode: safeMode, session: noSessionPersistence, help: answers.probe), privacy: .public)",
            )
            return LaunchConfiguration(
                resolvedBin: resolvedBin, arguments: arguments, environment: environment,
                helpWasRead: answers.probe == .probed, safeModeListed: answers.safeMode == .listed,
                sessionHelp: answers.session,
            )
        }

        /// One line per CLI run: which restriction flags were chosen and
        /// whether `--help` was read.
        static func launchLogLine(safeMode: Bool, session: Bool, help: HelpProbe) -> String {
            "claude_cli_launch safeMode=\(safeMode) session=\(session) help=\(help.rawValue)"
        }

        /// What `--help` says about the flag.
        enum HelpAnswer {
            case listed
            case notListed
            /// The help could not be read, so it says nothing either way.
            case unread
        }

        /// What `--help` said about both flags, and how that answer was got.
        struct HelpFlags {
            let session: HelpAnswer
            let safeMode: HelpAnswer
            let probe: HelpProbe
        }

        /// What the CLI's `--help` says about the session flag and
        /// `--safe-mode`. An answer read now replaces what is remembered,
        /// a no as well as a yes; when `--help` cannot be read, a
        /// remembered yes counts. One probe answers both. The
        /// probe is bounded like a run: `helpProbeTimeout` on the
        /// generator's clock, then its termination grace. Only a yes for
        /// both flags skips the probe.
        private func askHelpFlags(resolvedBin: String, environment: [String: String]) async -> HelpFlags {
            let key = Self.cacheKey(resolvedBin: resolvedBin, claudeBin: claudeBin)
            let sessionCached = Self.binariesAcceptingNoSessionPersistence.withLock { $0.contains(key) }
            let safeModeCached = Self.binariesListingSafeMode.withLock { $0.contains(key) }
            if sessionCached, safeModeCached {
                return HelpFlags(session: .listed, safeMode: .listed, probe: .cached)
            }
            let help = await readHelp(resolvedBin: resolvedBin, environment: environment)
            // A probe ended by a cancelled job says nothing about the CLI;
            // the job ends right after.
            guard let help, !Task.isCancelled else {
                return HelpFlags(
                    session: sessionCached ? .listed : .unread,
                    safeMode: safeModeCached ? .listed : .unread,
                    probe: .unread,
                )
            }
            let sessionListed = Self.helpListsNoSessionPersistence(help)
            let safeModeListed = Self.helpListsSafeMode(help)
            Self.binariesAcceptingNoSessionPersistence.withLock { keys in
                if sessionListed {
                    keys.insert(key)
                } else {
                    keys.remove(key)
                }
            }
            Self.binariesListingSafeMode.withLock { keys in
                if safeModeListed {
                    keys.insert(key)
                } else {
                    keys.remove(key)
                }
            }
            return HelpFlags(
                session: sessionListed ? .listed : .notListed,
                safeMode: safeModeListed ? .listed : .notListed,
                probe: .probed,
            )
        }

        /// A failed run whose CLI refused the flag. `error` is what the run
        /// reports when there is no second run.
        struct NoSessionPersistenceRejected: Error {
            let error: ProtocolError
        }

        /// A failed run whose CLI refused `--safe-mode`. `error` is what
        /// the run reports when there is no second run.
        struct SafeModeRejected: Error {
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

        /// The CLI's `--help` output, or nil when it could not be started,
        /// did not exit within `helpProbeTimeout`, failed or printed nothing:
        /// a help text that is missing an option takes back a remembered yes,
        /// so one that is no help text must not count. Claude Code prints its
        /// help to stdout and exits with 0. Runs in a working directory of its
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
            guard outcome == .exited(0), let data = try? Data(contentsOf: outputFile), !data.isEmpty else { return nil }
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
