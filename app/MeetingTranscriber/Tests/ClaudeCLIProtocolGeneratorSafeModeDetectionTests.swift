#if !APPSTORE
    @testable import MeetingTranscriber
    @testable import ProtocolGen
    import XCTest

    /// `--safe-mode` is chosen from the CLI's `--help`, the same way
    /// `--no-session-persistence` is. A CLI that lists it gets the
    /// restriction a managed Mac can run; one that does not keeps the
    /// flags that already work.
    final class ClaudeCLIProtocolGeneratorSafeModeDetectionTests: XCTestCase {
        func testBuildSubprocessArgsUsesSafeModeRestrictionWhenAsked() {
            let args = ClaudeCLIProtocolGenerator.buildSubprocessArgs(
                claudeBin: "claude", resolvedBin: "/opt/homebrew/bin/claude",
                noSessionPersistence: true, safeMode: true,
            )
            XCTAssertEqual(
                args,
                [
                    "-p", "-", "--output-format", "stream-json", "--verbose", "--model", "sonnet",
                    "--tools", "", "--disallowedTools", "mcp__*", "--safe-mode",
                    "--no-session-persistence",
                ],
            )
            XCTAssertFalse(args.contains("--strict-mcp-config"), "arguments were: \(args)")
        }

        func testBuildSubprocessArgsKeepsStrictMCPConfigWithoutSafeMode() {
            let args = ClaudeCLIProtocolGenerator.buildSubprocessArgs(
                claudeBin: "claude", resolvedBin: "/opt/homebrew/bin/claude",
                noSessionPersistence: false, safeMode: false,
            )
            XCTAssertEqual(
                args,
                [
                    "-p", "-", "--output-format", "stream-json", "--verbose", "--model", "sonnet",
                    "--tools", "", "--strict-mcp-config",
                ],
            )
            XCTAssertFalse(args.contains("--safe-mode"), "arguments were: \(args)")
            XCTAssertFalse(args.contains("--disallowedTools"), "arguments were: \(args)")
        }

        func testHelpListsSafeModeReadsTheOptionList() {
            XCTAssertTrue(ClaudeCLIProtocolGenerator.helpListsSafeMode(
                "  --safe-mode                           Start in safe mode",
            ))
            XCTAssertFalse(ClaudeCLIProtocolGenerator.helpListsSafeMode(
                "  --strict-mcp-config                   Only use MCP servers from --mcp-config",
            ))
            XCTAssertFalse(ClaudeCLIProtocolGenerator.helpListsSafeMode(
                "  --safe-mode-foo                       Not the safe-mode flag",
            ))
        }

        /// A CLI that listed only the session flag, then an unreadable
        /// `--help` at the same path: keep the remembered session yes and
        /// fall back to the legacy `--strict-mcp-config` restriction.
        func testAnUnreadProbeAfterASessionYesUsesLegacyFlagsWhenSafeModeWasNotListed() async throws {
            let cli = try makeCLI(listsSafeMode: false)
            _ = try await generate(claudeBin: cli)

            _ = try makeCLI(listsSafeMode: true, helpReadable: false)
            let result = try await generate(claudeBin: cli)

            XCTAssertTrue(result.contains("[--no-session-persistence]"), "arguments were: \(result)")
            XCTAssertTrue(result.contains("[--tools][][--strict-mcp-config]"), "arguments were: \(result)")
            XCTAssertFalse(result.contains("[--safe-mode]"), "arguments were: \(result)")
            XCTAssertFalse(result.contains("[--disallowedTools]"), "arguments were: \(result)")
        }

        /// A managed Mac whose CLI did not list `--safe-mode` fails on
        /// `--strict-mcp-config`. After the CLI at that path is updated to
        /// one that lists the flag, the next run asks `--help` again and
        /// succeeds without restarting the app.
        func testACLIUpdatedAtTheSamePathIsAskedAgainAndUsesSafeMode() async throws {
            let cli = try makeCLI(listsSafeMode: false, refusesStrictMCPConfig: true)
            await assertFailsNeedingACLIUpdate(claudeBin: cli)

            _ = try makeCLI(listsSafeMode: true, refusesStrictMCPConfig: true)
            let result = try await generate(claudeBin: cli)

            XCTAssertTrue(result.contains("[--safe-mode]"), "arguments were: \(result)")
            XCTAssertFalse(result.contains("[--strict-mcp-config]"), "arguments were: \(result)")
        }

        /// A CLI replaced at the same path by one that no longer knows
        /// `--safe-mode` refuses the remembered flag. `--help` is read
        /// again and, because it no longer lists `--safe-mode`, the run
        /// is retried with the legacy restriction.
        func testACLIDowngradedAtTheSamePathIsRetriedWithLegacyFlags() async throws {
            let cli = try makeCLI(listsSafeMode: true)
            _ = try await generate(claudeBin: cli)

            _ = try makeCLI(listsSafeMode: false, rejectsSafeMode: true)
            let result = try await generate(claudeBin: cli)

            XCTAssertTrue(result.contains("[--tools][][--strict-mcp-config]"), "arguments were: \(result)")
            XCTAssertFalse(result.contains("[--safe-mode]"), "arguments were: \(result)")
            XCTAssertFalse(result.contains("[--disallowedTools]"), "arguments were: \(result)")
        }

        /// After a `--safe-mode` downgrade, the retry uses
        /// `--strict-mcp-config`. On a managed Mac that retry is itself
        /// refused: the CLI's error is surfaced and the generator does
        /// not loop.
        func testASafeModeDowngradeRetryRefusedByManagedMCPSurfacesTheErrorAndDoesNotLoop() async throws {
            let cli = try makeCLI(listsSafeMode: true)
            _ = try await generate(claudeBin: cli)

            _ = try makeCLI(listsSafeMode: false, refusesStrictMCPConfig: true, rejectsSafeMode: true)
            await assertFailsNeedingACLIUpdate(claudeBin: cli)
            XCTAssertEqual(try runCount(), 2, "one refused --safe-mode run and one refused retry")
        }

        /// A CLI replaced at the same path by one older than both
        /// `--safe-mode` and `--no-session-persistence` refuses the first.
        /// The help read then lists neither, so one retry without both is
        /// enough.
        func testACLIDowngradedOlderThanBothFlagsIsRetriedOnceWithoutEither() async throws {
            let cli = try makeCLI(listsSafeMode: true)
            _ = try await generate(claudeBin: cli)

            _ = try makeCLI(listsSafeMode: false, listsSession: false, rejectsSafeMode: true, rejectsSession: true)
            let result = try await generate(claudeBin: cli)

            XCTAssertEqual(try runCount(), 2, "the refused run and one retry")
            let runs = try recordedRuns()
            XCTAssertEqual(runs.count, 2, "runs were: \(runs)")
            guard runs.count == 2 else { return }
            XCTAssertTrue(runs[0].contains("--safe-mode"), "first run: \(runs[0])")
            XCTAssertTrue(runs[0].contains("--no-session-persistence"), "first run: \(runs[0])")
            XCTAssertFalse(runs[1].contains("--safe-mode"), "a refused --safe-mode must not be passed again: \(runs[1])")
            XCTAssertFalse(
                runs[1].contains("--no-session-persistence"),
                "the help read after the refusal does not list the session flag: \(runs[1])",
            )
            XCTAssertTrue(result.contains("[--tools][][--strict-mcp-config]"), "arguments were: \(result)")
        }

        /// The retry after a refused `--safe-mode` keeps the session flag
        /// when the help read then lists it, or the transcript would stay
        /// in the CLI's session store. A guard: the retry kept the flag
        /// before it followed that help, too.
        func testTheRetryAfterARefusedSafeModeKeepsAListedSessionFlag() async throws {
            let cli = try makeCLI(listsSafeMode: true)
            _ = try await generate(claudeBin: cli)

            _ = try makeCLI(listsSafeMode: false, rejectsSafeMode: true)
            let result = try await generate(claudeBin: cli)

            XCTAssertTrue(result.contains("[--no-session-persistence]"), "arguments were: \(result)")
        }

        /// A CLI that lists only the session flag is asked on every run, so
        /// a no read now is newer than the remembered yes: the first run
        /// already goes without the flag and nothing is refused. An
        /// unreadable answer after that finds no yes left to go by.
        func testAFreshNoAboutTheSessionFlagReplacesTheRememberedYes() async throws {
            let cli = try makeCLI(listsSafeMode: false)
            _ = try await generate(claudeBin: cli)

            _ = try makeCLI(listsSafeMode: false, listsSession: false, rejectsSession: true)
            let result = try await generate(claudeBin: cli)

            XCTAssertFalse(result.contains("[--no-session-persistence]"), "arguments were: \(result)")
            XCTAssertEqual(try runCount(), 1)

            _ = try makeCLI(listsSafeMode: false, helpReadable: false, rejectsSession: true)
            _ = try await generate(claudeBin: cli)
            XCTAssertEqual(try runCount(), 2, "the refused run and the retry that an unremembered flag gets")
        }

        /// Help output that says nothing about the CLI: nothing at all, or
        /// whatever came before a failure.
        private static let brokenHelps = ["exit 1", ":", "echo 'Usage: claude'; exit 1"]

        /// One failed `--help` must not cost a remembered yes, or the
        /// transcript would stay in the session store of a CLI that knows
        /// the option.
        func testAFailedHelpKeepsTheRememberedSessionFlag() async throws {
            for help in Self.brokenHelps {
                let cli = try makeCLI(listsSafeMode: false)
                _ = try await generate(claudeBin: cli)

                _ = try makeCLI(listsSafeMode: false, brokenHelp: help)
                let result = try await generate(claudeBin: cli)

                XCTAssertTrue(result.contains("[--no-session-persistence]"), "\(help): \(result)")
            }
        }

        /// The CLI lists only `--safe-mode`, so it is asked on every run.
        func testAFailedHelpKeepsTheRememberedSafeMode() async throws {
            for help in Self.brokenHelps {
                let cli = try makeCLI(listsSafeMode: true, listsSession: false)
                _ = try await generate(claudeBin: cli)

                _ = try makeCLI(listsSafeMode: true, listsSession: false, brokenHelp: help)
                let result = try await generate(claudeBin: cli)

                XCTAssertTrue(result.contains("[--safe-mode]"), "\(help): \(result)")
                XCTAssertFalse(result.contains("[--strict-mcp-config]"), "\(help): \(result)")
            }
        }

        /// Without a remembered yes, a failed `--help` is one that could not
        /// be read: the strict restriction, the session flag, and one more
        /// run for an old CLI that refuses the flag.
        func testAFailedHelpWithoutARememberedYesCountsAsUnread() async throws {
            for help in Self.brokenHelps {
                let cli = try makeCLI(listsSafeMode: false, brokenHelp: help)
                let result = try await generate(claudeBin: cli)
                XCTAssertTrue(result.contains("[--tools][][--strict-mcp-config]"), "\(help): \(result)")
                XCTAssertTrue(result.contains("[--no-session-persistence]"), "\(help): \(result)")

                _ = try makeCLI(listsSafeMode: false, rejectsSession: true, brokenHelp: help)
                let old = try await generate(claudeBin: cli)
                XCTAssertFalse(old.contains("[--no-session-persistence]"), "\(help): \(old)")
                XCTAssertEqual(try runCount(), 2, help)
            }
        }

        /// After `--safe-mode` is refused, a later retry of the same
        /// protocol does not pass it again, even if the session flag is
        /// refused next and the help read then lists `--safe-mode`.
        func testARefusedSafeModeFlagIsNeverPassedAgainForTheSameProtocol() async throws {
            let cli = try makeCLI(listsSafeMode: true)
            _ = try await generate(claudeBin: cli)

            _ = try makeCLI(
                listsSafeMode: false, rejectsSafeMode: true, rejectsSession: true,
                helpAfterTwoRuns: "  --safe-mode  Start in safe mode",
            )
            _ = try await generate(claudeBin: cli)

            let later = try recordedRuns().dropFirst()
            XCTAssertEqual(later.count, 2, "one retry for each refused flag: \(later)")
            for run in later {
                XCTAssertFalse(run.contains("--safe-mode"), "refused --safe-mode was passed again: \(run)")
            }
        }

        /// `--help` could not be read, so the CLI may already know
        /// `--safe-mode`. A managed-MCP refusal of `--strict-mcp-config`
        /// then stays a generic CLI failure, without the update case.
        func testAnUnreadHelpProbeDoesNotReportTheCLIAsTooOld() async throws {
            let cli = try makeCLI(listsSafeMode: true, refusesStrictMCPConfig: true, helpReadable: false)
            do {
                let result = try await generate(claudeBin: cli)
                XCTFail("the run should have failed, it returned: \(result)")
            } catch ProtocolError.cliNeedsSafeModeUpdate {
                XCTFail("an unread --help must not be reported as a CLI that needs --safe-mode")
            } catch let ProtocolError.cliFailed(_, message) {
                XCTAssertTrue(message.contains("enterprise MCP config"), message)
            } catch {
                XCTFail("unexpected error \(error)")
            }
        }

        /// A readable `--help` that does not list `--safe-mode`, on a
        /// managed Mac, is the dedicated update error.
        func testAReadableHelpWithoutSafeModeReportsTheCLIAsTooOld() async throws {
            let cli = try makeCLI(listsSafeMode: false, refusesStrictMCPConfig: true)
            await assertFailsNeedingACLIUpdate(claudeBin: cli)
        }

        func testLaunchLogLineNamesTheFlagsAndWhetherHelpWasRead() {
            XCTAssertEqual(
                ClaudeCLIProtocolGenerator.launchLogLine(safeMode: true, session: true, help: .cached),
                "claude_cli_launch safeMode=true session=true help=cached",
            )
            XCTAssertEqual(
                ClaudeCLIProtocolGenerator.launchLogLine(safeMode: false, session: false, help: .probed),
                "claude_cli_launch safeMode=false session=false help=probed",
            )
            XCTAssertEqual(
                ClaudeCLIProtocolGenerator.launchLogLine(safeMode: false, session: true, help: .unread),
                "claude_cli_launch safeMode=false session=true help=unread",
            )
        }

        /// A CLI whose `--help` still lists `--safe-mode` keeps getting
        /// it, even when its run refuses it: there is no retry with the
        /// legacy flags.
        func testACLIThatListsSafeModeIsNeverRetriedWithoutIt() async throws {
            let cli = try makeCLI(listsSafeMode: true, rejectsSafeMode: true)

            await assertFailsAskingForAnUpdate(claudeBin: cli, naming: "--safe-mode")
        }

        /// When asking again gets no readable answer, nothing says the
        /// CLI lacks `--safe-mode`, so there is no retry with the legacy
        /// flags.
        func testASafeModeRetryWhoseHelpCannotBeReadKeepsTheOriginalError() async throws {
            let cli = try makeCLI(listsSafeMode: true)
            _ = try await generate(claudeBin: cli)

            _ = try makeCLI(listsSafeMode: true, helpReadable: false, rejectsSafeMode: true)
            await assertFailsAskingForAnUpdate(claudeBin: cli, naming: "--safe-mode")
        }

        /// A CLI whose `--help` lists `--safe-mode` gets the managed-Mac
        /// restriction, not `--strict-mcp-config`, and still sees
        /// `CLAUDE_CODE_SAFE_MODE=1`.
        func testGenerateUsesSafeModeFlagsWhenHelpListsThem() async throws {
            let cli = try makeCLI(listsSafeMode: true)

            let result = try await generate(claudeBin: cli)

            XCTAssertTrue(
                result.contains("[--tools][][--disallowedTools][mcp__*][--safe-mode]"),
                "arguments were: \(result)",
            )
            XCTAssertFalse(result.contains("[--strict-mcp-config]"), "arguments were: \(result)")
            XCTAssertEqual(try environmentValue(), "1")
        }

        /// A CLI whose `--help` does not list `--safe-mode` keeps the
        /// restriction that already works, including `--strict-mcp-config`.
        func testGenerateKeepsLegacyFlagsWhenHelpOmitsSafeMode() async throws {
            let cli = try makeCLI(listsSafeMode: false)

            let result = try await generate(claudeBin: cli)

            XCTAssertTrue(result.contains("[--tools][][--strict-mcp-config]"), "arguments were: \(result)")
            XCTAssertFalse(result.contains("[--safe-mode]"), "arguments were: \(result)")
            XCTAssertFalse(result.contains("[--disallowedTools]"), "arguments were: \(result)")
            XCTAssertEqual(try environmentValue(), "1")
        }

        /// A managed Mac refuses `--strict-mcp-config` even when the CLI
        /// knows the option. With `--safe-mode` in `--help` the run never
        /// passes that flag, so protocol generation succeeds.
        func testGenerateSucceedsWhenTheCLIRefusesStrictMCPConfigButListsSafeMode() async throws {
            let cli = try makeCLI(listsSafeMode: true, refusesStrictMCPConfig: true)

            let result = try await generate(claudeBin: cli)

            XCTAssertTrue(result.contains("[--safe-mode]"), "arguments were: \(result)")
            XCTAssertFalse(result.contains("[--strict-mcp-config]"), "arguments were: \(result)")
            XCTAssertEqual(try environmentValue(), "1")
        }

        // MARK: - Helpers

        private let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-safe-mode-\(UUID().uuidString)", isDirectory: true)

        override func setUpWithError() throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }

        override func tearDown() {
            try? FileManager.default.removeItem(at: folder)
        }

        private var envPath: String {
            folder.appendingPathComponent("safe-mode.env").path
        }

        private var runCountPath: String {
            folder.appendingPathComponent("run-count").path
        }

        private var runLogPath: String {
            folder.appendingPathComponent("runs.log").path
        }

        private func generate(claudeBin: String) async throws -> String {
            try await ClaudeCLIProtocolGenerator(claudeBin: claudeBin, language: "German", clock: ManualClock())
                .generate(transcript: "Speaker 1: hello", title: "Sync", diarized: false)
        }

        private func assertFailsNeedingACLIUpdate(
            claudeBin: String, file: StaticString = #filePath, line: UInt = #line,
        ) async {
            do {
                let result = try await generate(claudeBin: claudeBin)
                XCTFail("the run should have failed, it returned: \(result)", file: file, line: line)
            } catch ProtocolError.cliNeedsSafeModeUpdate {
                return
            } catch {
                XCTFail("unexpected error \(error)", file: file, line: line)
            }
        }

        private func assertFailsAskingForAnUpdate(
            claudeBin: String, naming option: String, file: StaticString = #filePath, line: UInt = #line,
        ) async {
            do {
                let result = try await generate(claudeBin: claudeBin)
                XCTFail("the run should have failed, it returned: \(result)", file: file, line: line)
            } catch let ProtocolError.cliFailed(code, message) {
                XCTAssertEqual(code, 1, file: file, line: line)
                XCTAssertTrue(message.contains("Update the Claude CLI"), message, file: file, line: line)
                XCTAssertTrue(message.contains("unknown option '\(option)'"), message, file: file, line: line)
            } catch {
                XCTFail("unexpected error \(error)", file: file, line: line)
            }
        }

        private func environmentValue() throws -> String {
            try String(contentsOfFile: envPath, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private func runCount() throws -> Int {
            let text = try String(contentsOfFile: runCountPath, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return try XCTUnwrap(Int(text))
        }

        private func recordedRuns() throws -> [String] {
            try String(contentsOfFile: runLogPath, encoding: .utf8).split(separator: "\n").map(String.init)
        }

        /// Fake `claude`: `--help` lists the session flag and, when asked,
        /// `--safe-mode`. A run records `CLAUDE_CODE_SAFE_MODE`, refuses
        /// `--strict-mcp-config` with the managed-Mac message when asked,
        /// refuses `--safe-mode` as an unknown option when asked, and
        /// otherwise replies with every argument in brackets. Written as a
        /// new file over any earlier one, as an installer replacing a
        /// binary does.
        private func makeCLI(
            listsSafeMode: Bool, listsSession: Bool = true, refusesStrictMCPConfig: Bool = false,
            helpReadable: Bool = true, rejectsSafeMode: Bool = false, rejectsSession: Bool = false,
            helpAfterTwoRuns: String? = nil, brokenHelp: String? = nil,
        ) throws -> String {
            let sessionHelp = listsSession
                ? "printf '%s\\n' '  --no-session-persistence  Disable session persistence'"
                : ":"
            let safeModeHelp = listsSafeMode
                ? "printf '%s\\n' '  --safe-mode  Start in safe mode'"
                : ":"
            let helpBody = helpReadable
                ? """
                \(brokenHelp.map { "\($0); exit 0" } ?? "")
                printf '%s\\n' '  -p, --print  Print response and exit'
                \(sessionHelp)
                \(safeModeHelp)
                """
                : "printf '\\377\\n'"
            let laterHelp = helpAfterTwoRuns.map { line in
                "if [ \"$(cat '\(runCountPath)' 2>/dev/null)\" = 2 ]; then printf '%s\\n' '\(line)'; exit 0; fi"
            } ?? ""
            let refuse = refusesStrictMCPConfig
                ? Self.refuseArgument(
                    "--strict-mcp-config",
                    message: "You cannot use --strict-mcp-config when an enterprise MCP config is present",
                )
                : ""
            let rejectSafeMode = rejectsSafeMode
                ? Self.refuseArgument("--safe-mode", message: "error: unknown option '--safe-mode'")
                : ""
            let rejectSession = rejectsSession
                ? Self.refuseArgument(
                    "--no-session-persistence",
                    message: "error: unknown option '--no-session-persistence'",
                )
                : ""
            try? FileManager.default.removeItem(atPath: runCountPath)
            try? FileManager.default.removeItem(atPath: runLogPath)
            return try makeExecutableScript(in: folder, name: "claude", body: """
            if [ "$1" = "--help" ]; then
                \(laterHelp)
                \(helpBody)
                exit 0
            fi
            printf '%s\\n' "$\(ClaudeCLIProtocolGenerator.safeModeVariable)" > '\(envPath)'
            n=0
            if [ -f '\(runCountPath)' ]; then n=$(cat '\(runCountPath)'); fi
            printf '%s\\n' "$((n + 1))" > '\(runCountPath)'
            printf '%s\\n' "$*" >> '\(runLogPath)'
            cat > /dev/null
            \(refuse)
            \(rejectSafeMode)
            \(rejectSession)
            out=''
            for arg in "$@"; do out="$out[$arg]"; done
            \(FakeClaudeOutput.lines("$out"))
            """)
        }

        private static func refuseArgument(_ option: String, message: String) -> String {
            """
            for arg in "$@"; do
                if [ "$arg" = '\(option)' ]; then
                    printf '%s\\n' "\(message)" >&2
                    exit 1
                fi
            done
            """
        }
    }
#endif
