import Core

#if !APPSTORE

    import Foundation
    import os.log

    private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "ClaudeCLIProtocolGenerator")

    /// Claude CLI implementation that generates protocols via subprocess.
    package struct ClaudeCLIProtocolGenerator: ProtocolGenerating {
        let claudeBin: String
        let language: String

        /// User-supplied key from Settings → Meeting Notes → AI Provider (`AppSettings.claudeAPIKey`),
        /// injected only when the user has explicitly typed one in. Not
        /// auto-discovered: an implicit switch away from the CLI's own OAuth
        /// login would silently move a healthy subscription session onto
        /// metered billing, and a stale/wrong key would silently break a
        /// previously-working install (both measured — see PR #692 review).
        let anthropicAPIKey: String?

        /// How long one run may take before the CLI is stopped and the run
        /// fails with `ProtocolError.timeout`. Production uses
        /// `timeoutSeconds`; tests pass a short one.
        let timeout: TimeInterval

        /// How long a CLI sent SIGTERM, for a run or for its `--help` probe,
        /// may take to exit before it gets SIGKILL.
        let terminationGrace: TimeInterval

        /// How long the CLI's output is still read after it has exited
        /// (`ProcessOutput.defaultDrainGrace` in production).
        let outputDrainGrace: TimeInterval

        /// What `timeout` and `helpProbeTimeout` are measured on; see
        /// `BoundedProcess.init`.
        let clock: any Clock<Duration>

        /// How long the `--help` probe may take, on `clock`
        /// (`helpProbeTimeoutSeconds` in production).
        let helpProbeTimeout: TimeInterval

        package init(
            claudeBin: String,
            language: String,
            anthropicAPIKey: String? = nil,
            timeout: TimeInterval = Self.timeoutSeconds,
            terminationGrace: TimeInterval = BoundedProcess.defaultTerminationGrace,
            outputDrainGrace: TimeInterval = ProcessOutput.defaultDrainGrace,
            clock: any Clock<Duration> = SuspendingClock(),
            helpProbeTimeout: TimeInterval = Self.helpProbeTimeoutSeconds,
        ) {
            self.claudeBin = claudeBin
            self.language = language
            self.anthropicAPIKey = anthropicAPIKey
            self.timeout = timeout
            self.terminationGrace = terminationGrace
            self.outputDrainGrace = outputDrainGrace
            self.clock = clock
            self.helpProbeTimeout = helpProbeTimeout
        }

        static let timeoutSeconds: TimeInterval = 600

        /// Search paths for Claude CLI binaries.
        static let searchPaths = [
            "\(NSHomeDirectory())/.local/bin",
            "/usr/local/bin",
            "\(NSHomeDirectory())/.npm-global/bin",
            "/opt/homebrew/bin",
        ]

        // MARK: - ProtocolGenerating

        package func generate(
            transcript: String,
            title: String?,
            diarized: Bool,
            meetingStartTime: Date?,
            instructions: ProtocolInstructions,
        ) async throws -> String {
            let prompt = ProtocolGenerator.buildSystemPrompt(
                diarized: diarized, language: language, meetingStartTime: meetingStartTime,
                instructions: instructions, title: title,
            ) + transcript
            let launch = await launchConfiguration()
            try Task.checkCancellation()
            return try await runRetryingRejectedFlags(prompt: prompt, launch: launch)
        }

        /// One run, then at most two retries when a remembered flag is
        /// refused. A CLI older than both `--safe-mode` and
        /// `--no-session-persistence` needs one: the `--help` read after the
        /// first refusal decides about both. A second one follows only when
        /// the CLI also refuses a session flag that this help listed and the
        /// next one does not. A flag that was refused is not passed again for
        /// this protocol. Each retry still carries a tool restriction.
        private func runRetryingRejectedFlags(prompt: String, launch: LaunchConfiguration) async throws -> String {
            var launch = launch
            var refusedSafeMode = false
            var refusedSession = false
            while true {
                do {
                    return try await run(prompt: prompt, launch: launch)
                } catch let rejection as SafeModeRejected {
                    guard !refusedSafeMode else { throw rejection.error }
                    refusedSafeMode = true
                    let retry = await launchWithoutRejectedSafeMode(
                        after: launch, sessionAlreadyRefused: refusedSession,
                    )
                    try Task.checkCancellation()
                    guard let retry else { throw rejection.error }
                    launch = retry
                } catch let rejection as NoSessionPersistenceRejected {
                    guard !refusedSession else { throw rejection.error }
                    refusedSession = true
                    let retry = await launchWithoutRejectedFlag(
                        after: launch, safeModeAlreadyRefused: refusedSafeMode,
                    )
                    try Task.checkCancellation()
                    guard let retry else { throw rejection.error }
                    launch = retry
                }
            }
        }

        /// One CLI run with `launch`, up to the validated protocol text.
        private func run(prompt: String, launch: LaunchConfiguration) async throws -> String {
            let process = Process()
            let resolvedBin = launch.resolvedBin
            process.executableURL = URL(fileURLWithPath: resolvedBin)
            process.arguments = launch.arguments
            process.environment = launch.environment
            let workingDirectory = try Self.makeWorkingDirectory()
            let projectFolder = Self.cliProjectFolder(workingDirectory: workingDirectory, environment: launch.environment)
            defer { Self.removeRunFolders(workingDirectory: workingDirectory, projectFolder: projectFolder) }
            process.currentDirectoryURL = workingDirectory

            let output = try await runCLI(process, prompt: prompt)
            // The documentation has a failed run exit with another code than 0; the
            // result is asked as well, so that a failure never passes as notes.
            if output.exitCode != 0 || output.resultEvent?.isError == true {
                throw Self.handleFailure(
                    exitCode: output.exitCode, stderrData: output.stderrData,
                    text: output.answer.text, resultEvent: output.resultEvent, arguments: launch.arguments,
                    helpWasRead: launch.helpWasRead, safeModeListed: launch.safeModeListed,
                )
            }

            try Self.requireFinishedAnswer(output.resultEvent)
            guard !output.answer.endsBroken else {
                logger.error("claude_cli_answer_broken")
                throw ProtocolError.generationInterrupted
            }
            return try Self.validateGeneratedText(output.answer.text)
        }

        /// Pair an already-decoded stderr string with `exitCode` as a
        /// `ProtocolError.cliFailed`.
        static func makeFailureError(exitCode: Int32, stderrText: String) -> ProtocolError {
            .cliFailed(Int(exitCode), stderrText)
        }

        /// Decodes `stderrData`, logs the raw exit/stderr/text, and builds the
        /// error `generate()` throws on a nonzero exit — pulled out of
        /// `generate()` itself to keep that function's body short. A run
        /// with `arguments` that the CLI refused `noSessionPersistenceFlag`
        /// gets its error wrapped as `NoSessionPersistenceRejected`; one
        /// that refused `--safe-mode` is wrapped as `SafeModeRejected`;
        /// any other refused tool restriction gets a message asking for a
        /// newer CLI.
        static func handleFailure( // swiftlint:disable:this function_parameter_count
            exitCode: Int32, stderrData: Data, text: String, resultEvent: ResultEventInfo?, arguments: [String],
            helpWasRead: Bool, safeModeListed: Bool,
        ) -> any Error {
            let stderrText = String(data: stderrData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // The accumulated text is a complete generated protocol on any run
            // that got far enough to produce one (the CLI runs without
            // --include-partial-messages, so only whole assistant messages are
            // ever emitted) — never safe to log at .public. Kept .private,
            // unchanged from the redaction in PR #692's 4th commit.
            logger.error(
                "claude_cli_failed exit=\(exitCode, privacy: .public) stderr=\(AppPaths.abbreviatingHome(in: stderrText), privacy: .public) text=\(text, privacy: .private)",
            )
            // The terminal result event's own error fields are CLI-authored
            // diagnostic metadata, never generated content by construction —
            // restores the .public visibility PR #692 traded away, for
            // cliFailed AND (via PipelineQueue+Stages.swift's shared catch-all
            // log site) for cliNotFound/timeout/emptyProtocol/OpenAI-provider
            // failures too, none of which ever carried content in the first
            // place.
            let publicMessage = publicFailureMessage(resultEvent: resultEvent, stderrText: stderrText)
            logger.error(
                "claude_cli_failed_reason exit=\(exitCode, privacy: .public) reason=\(AppPaths.abbreviatingHome(in: publicMessage), privacy: .public)",
            )
            if refusedStrictMCPConfigForManagedMCP(
                stderr: stderrText, message: publicMessage, arguments: arguments,
            ) {
                // The update hint is for a CLI whose `--help` was read and
                // did not list `--safe-mode`. An unread probe may belong to
                // a CLI that already knows the flag.
                if helpWasRead, !safeModeListed {
                    logger.error(
                        "claude_cli_managed_mcp_config_refused_strict_mcp_config — updating the Claude CLI so --help lists --safe-mode fixes this",
                    )
                    return ProtocolError.cliNeedsSafeModeUpdate
                }
                logger.error(
                    "claude_cli_managed_mcp_config_refused_strict_mcp_config helpRead=\(helpWasRead, privacy: .public)",
                )
            }
            // A refusal of `--safe-mode` is retried only after `--help` is
            // read again and no longer lists the flag. Any other refusal
            // of the tool restriction is not retried: that run would hand
            // the transcript to an unrestricted session.
            if rejectedSafeMode(stderr: stderrText, message: publicMessage, arguments: arguments) {
                logger.error("claude_cli_rejected_safe_mode exit=\(exitCode, privacy: .public)")
                let error = makeFailureError(
                    exitCode: exitCode, stderrText: toolRestrictionRejectedMessage(publicMessage),
                )
                return SafeModeRejected(error: error)
            }
            if rejectedToolRestriction(stderr: stderrText, message: publicMessage, arguments: arguments) {
                logger.error("claude_cli_rejected_tool_restriction exit=\(exitCode, privacy: .public)")
                return makeFailureError(exitCode: exitCode, stderrText: toolRestrictionRejectedMessage(publicMessage))
            }
            let error = makeFailureError(exitCode: exitCode, stderrText: publicMessage)
            let rejected = rejectedNoSessionPersistence(stderr: stderrText, message: publicMessage, arguments: arguments)
            return rejected ? NoSessionPersistenceRejected(error: error) : error
        }

        /// The message surfaced to the user and logged at `.public`. Prefers
        /// the result event's own error text (see `resultEventFailureReason`
        /// — never generated content); then real stderr output (also always
        /// safe — stderr can be empty for a given failure, but never unsafe);
        /// then a fixed placeholder. Deliberately does NOT fall back to the
        /// accumulated `text` — that would reopen the leak PR #692's 4th
        /// commit closed, for the sake of a case not yet observed in
        /// practice (a nonzero exit whose terminal result event carries no
        /// error markers at all).
        static func publicFailureMessage(resultEvent: ResultEventInfo?, stderrText: String) -> String {
            if let reason = resultEventFailureReason(resultEvent) { return reason }
            if !stderrText.isEmpty { return stderrText }
            return "no diagnostic detail available in the CLI's output"
        }

        /// Throws when the CLI's result says that the notes are only a part, which
        /// it reports as a success with exit code 0, or when there is no result:
        /// the session ended before the answer did. No `stop_reason` is no doubt:
        /// it may be null, and a CLI that does not know the field leaves it out.
        private static func requireFinishedAnswer(_ resultEvent: ResultEventInfo?) throws {
            guard let resultEvent else {
                logger.error("claude_cli_no_result")
                throw ProtocolError.generationInterrupted
            }
            switch resultEvent.stopReason {
            case "max_tokens":
                logger.error("claude_cli_truncated")
                throw ProtocolError.cliAnswerCut

            case "model_context_window_exceeded":
                logger.error("claude_cli_context_full")
                throw ProtocolError.cliContextFull

            case "refusal":
                logger.error("claude_cli_refused")
                throw ProtocolError.refused

            default:
                return
            }
        }

        /// Trim whitespace from CLI output. Throws `.emptyProtocol` when
        /// the subprocess exited successfully but produced no usable text.
        static func validateGeneratedText(_ text: String) throws -> String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw ProtocolError.emptyProtocol }
            return trimmed
        }

        // MARK: - Stream JSON

        /// Parse Claude CLI stream-json output, put the answer together, and
        /// capture the terminal `result` event (if any). Reads until `chunks`
        /// ends.
        static func readStreamJSON(
            from chunks: AsyncStream<Data>,
        ) async -> (answer: Answer, resultEvent: ResultEventInfo?) {
            var messages: [AssistantMessage] = []
            var resultEvent: ResultEventInfo?

            // Read line-by-line from stdout
            var buffer = Data()
            for await chunk in chunks {
                buffer.append(chunk)
                messages.append(contentsOf: drainStreamJSONLines(buffer: &buffer, resultEvent: &resultEvent))
            }
            // The last line, the result, may come without its line break.
            buffer.append(0x0A)
            messages.append(contentsOf: drainStreamJSONLines(buffer: &buffer, resultEvent: &resultEvent))

            return (Answer(messages), resultEvent)
        }

        /// Drain every newline-terminated line currently in `buffer`, parsing
        /// each via `parseStreamJSONLine`. Returns the messages
        /// in order. Lines that are empty after trimming, lines
        /// that don't decode as UTF-8, and lines that `parseStreamJSONLine`
        /// rejects are silently skipped. Also captures the last-seen
        /// terminal `result` event (there is only ever one per run) into
        /// `resultEvent` for the caller to read once streaming ends.
        ///
        /// Trailing bytes without a terminating newline stay in `buffer`
        /// for the next call to consume — the caller must keep the buffer
        /// across iterations.
        static func drainStreamJSONLines(buffer: inout Data, resultEvent: inout ResultEventInfo?) -> [AssistantMessage] {
            var messages: [AssistantMessage] = []
            while let newlineIdx = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer[buffer.startIndex ..< newlineIdx]
                buffer.removeSubrange(buffer.startIndex ... newlineIdx)

                guard let line = String(data: lineData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                    !line.isEmpty else { continue }

                if let message = parseStreamJSONLine(line) {
                    messages.append(message)
                }
                if let parsed = parseResultEvent(line) {
                    resultEvent = parsed
                }
            }
            return messages
        }

        /// Content-free diagnostic fields read from a stream-json terminal
        /// `result` event. Unlike the accumulated assistant `text` (a
        /// complete generated protocol on any run that produced one), `errors`
        /// and `terminalReason` are CLI-authored metadata about the run
        /// itself and never carry meeting content, by construction — safe to
        /// log at `.public`.
        ///
        /// `result` is NOT safe on its own: it is a dual-purpose field that
        /// holds the generated protocol on a normal completion and the
        /// error sentence on an in-turn API-error failure (e.g. an expired
        /// OAuth session), and `subtype` reads `"success"` in both cases —
        /// `isError` alone does not prove which one a given event is, only
        /// that the CLI currently behaves this way (undocumented upstream,
        /// github.com/anthropics/claude-code#24612; confirmed against real
        /// runs, both by us and independently by the PR #710 reviewer).
        /// `resultEventFailureReason` additionally requires `terminalReason
        /// == "api_error"` before trusting `result`, so a future CLI version
        /// that ever sets `isError: true` with `result` still holding content
        /// fails closed to the caller's placeholder instead of logging it.
        struct ResultEventInfo: Equatable {
            let isError: Bool
            let errors: [String]
            let result: String?
            let terminalReason: String?
            /// Why the model stopped writing, in the Messages API's words.
            var stopReason: String?
        }

        /// Parse a stream-json terminal `result` line. Returns nil for every
        /// other event type or malformed JSON. `errors` (the structural-
        /// failure shape — error_during_execution, error_max_turns,
        /// error_max_budget_usd, error_max_structured_output_retries) and
        /// `result` (the success shape, which the CLI also uses — with
        /// `is_error: true` — when a run fails immediately with an API
        /// error, e.g. an expired OAuth session or an invalid key on the
        /// first turn) are the two shapes observed in the wild; both are
        /// read defensively since this format is undocumented upstream
        /// (github.com/anthropics/claude-code#24612) and could change.
        /// `terminal_reason` (e.g. `"api_error"`, `"completed"`,
        /// `"max_turns"`) is the CLI's own classification of why the turn
        /// ended — see `ResultEventInfo`'s doc comment for why
        /// `resultEventFailureReason` checks it before trusting `result`.
        static func parseResultEvent(_ line: String) -> ResultEventInfo? {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  obj["type"] as? String == "result" else {
                return nil
            }
            let isError = obj["is_error"] as? Bool ?? false
            let errors = (obj["errors"] as? [Any])?.compactMap { $0 as? String } ?? []
            let result = obj["result"] as? String
            let terminalReason = obj["terminal_reason"] as? String
            return ResultEventInfo(
                isError: isError, errors: errors, result: result, terminalReason: terminalReason,
                stopReason: obj["stop_reason"] as? String,
            )
        }

        /// The CLI's own diagnostic sentence for a failed run, sourced from
        /// the terminal `result` event rather than the accumulated assistant
        /// text. Prefers `errors` (joined — always content-free, see
        /// `ResultEventInfo`). Falls back to `result` only when `isError` is
        /// set AND `terminalReason == "api_error"` — the one CLI-classified
        /// reason observed to put its error sentence in the dual-purpose
        /// `result` field rather than `errors`. Any other or missing
        /// `terminalReason` fails closed to nil rather than risk trusting
        /// `result` while it might hold generated content. Returns nil when
        /// the event is absent or carries nothing usable.
        static func resultEventFailureReason(_ resultEvent: ResultEventInfo?) -> String? {
            guard let resultEvent, resultEvent.isError else { return nil }
            if !resultEvent.errors.isEmpty {
                return resultEvent.errors.joined(separator: "; ")
            }
            guard resultEvent.terminalReason == "api_error" else { return nil }
            if let result = resultEvent.result?.trimmingCharacters(in: .whitespacesAndNewlines), !result.isEmpty {
                return result
            }
            return nil
        }

        // MARK: - CLI Resolution

        /// Scan known install locations for executables starting with "claude".
        /// Always includes "claude" as a fallback even if not found.
        package static func availableClaudeBinaries() -> [String] {
            let fm = FileManager.default
            var names = Set<String>()

            for dir in searchPaths {
                guard let entries = try? fm.contentsOfDirectory(atPath: dir) else { continue }
                for entry in entries where entry.hasPrefix("claude") {
                    let full = "\(dir)/\(entry)"
                    if fm.isExecutableFile(atPath: full) {
                        names.insert(entry)
                    }
                }
            }

            names.insert("claude")
            return names.sorted()
        }

        /// Whether the CLI is where this app looks for it, or at the path given.
        /// A run also tries the `PATH`, which for an app started by macOS holds
        /// the system folders alone.
        package static func isInstalled(_ bin: String) -> Bool {
            let path = resolveClaudePath(bin)
            return path != "/usr/bin/env" && FileManager.default.isExecutableFile(atPath: path)
        }

        /// Resolve the claude CLI binary path.
        /// App bundles have a restricted PATH, so check common install locations.
        static func resolveClaudePath(_ bin: String) -> String {
            // If already an absolute path, use it
            if bin.hasPrefix("/") { return bin }

            for path in searchPaths.map({ "\($0)/\(bin)" })
                where FileManager.default.isExecutableFile(atPath: path) {
                return path
            }
            // Fallback: hope it's in PATH
            return "/usr/bin/env"
        }

        // MARK: - Pure subprocess builders

        /// Build the CLI argument vector. When `resolvedBin` is the
        /// `/usr/bin/env` fallback, prepend `claudeBin` so env can resolve
        /// it from PATH. The tool restriction is always there, after the
        /// prompt marker: `safeModeArguments` when the CLI's `--help` lists
        /// `--safe-mode`, otherwise `noToolsArguments`. `noSessionPersistence`
        /// adds `noSessionPersistenceFlag`; pass what the CLI's `--help`
        /// lists it (see `launchConfiguration`).
        static func buildSubprocessArgs(
            claudeBin: String,
            resolvedBin: String,
            noSessionPersistence: Bool,
            safeMode: Bool = false,
        ) -> [String] {
            var args = ["-p", "-", "--output-format", "stream-json", "--verbose", "--model", "sonnet"]
                + (safeMode ? safeModeArguments : noToolsArguments)
            if noSessionPersistence {
                args.append(noSessionPersistenceFlag)
            }
            if resolvedBin == "/usr/bin/env" {
                args.insert(claudeBin, at: 0)
            }
            return args
        }

        /// Strip `CLAUDECODE` (avoid nested-session detection by the child
        /// CLI), force `disableAutoMemoryVariable` and `safeModeVariable` to
        /// `1` (see there), and prepend `searchPaths` to `PATH` (app bundles
        /// inherit a minimal `PATH`). `anthropicAPIKey`, when non-empty and not
        /// already set in `baseEnvironment`, is injected so the subprocess
        /// can authenticate via API key instead of the CLI's own OAuth
        /// session. The key is never auto-discovered — it only arrives here
        /// when the user has explicitly typed one into Settings → Meeting
        /// Notes (`AppSettings.claudeAPIKey`), so a healthy OAuth
        /// session is never silently switched to metered billing and a bad
        /// key can never silently break a previously-working install.
        static func buildEnvironment(
            baseEnvironment: [String: String],
            searchPaths: [String],
            anthropicAPIKey: String? = nil,
        ) -> [String: String] {
            var env = baseEnvironment
            env.removeValue(forKey: "CLAUDECODE")
            env[disableAutoMemoryVariable] = "1"
            env[safeModeVariable] = "1"
            let extraPaths = searchPaths.joined(separator: ":")
            env["PATH"] = "\(extraPaths):\(env["PATH"] ?? "/usr/bin:/bin")"
            if env["ANTHROPIC_API_KEY"]?.isEmpty ?? true,
               let anthropicAPIKey, !anthropicAPIKey.isEmpty {
                env["ANTHROPIC_API_KEY"] = anthropicAPIKey
            }
            return env
        }

        /// Create a new, empty, owner-only (`0700`) directory under `parent`
        /// for one CLI run, and return it. `generate()` starts the CLI there
        /// and removes the directory again when it returns or throws; a
        /// removal that fails is ignored.
        ///
        /// Without a working directory of its own the child inherits the
        /// app's, which for a launched app is `/`, and Claude Code looks
        /// around its working directory at startup, so macOS asked the user
        /// for Desktop, Documents, Downloads and iCloud Drive on the app's
        /// behalf. The CLI needs no folder at all: the transcript arrives on
        /// stdin. The default parent is the per-user temporary directory,
        /// which is private to the user and has no privacy-protected folder
        /// on its path or beneath it.
        ///
        /// A new directory per run, not one shared folder, so a run never
        /// sees what an earlier or concurrent run left there. The name is
        /// unique and creation fails rather than reuse a directory that
        /// already exists. Throws when the directory cannot be created;
        /// there is deliberately no fallback to the inherited directory.
        static func makeWorkingDirectory(in parent: URL = FileManager.default.temporaryDirectory) throws -> URL {
            let directory = parent.appendingPathComponent(
                "MeetingTranscriber-claude-cli-\(UUID().uuidString)", isDirectory: true,
            )
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700],
            )
            return directory
        }
    }

#endif
