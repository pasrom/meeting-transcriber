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

        /// Session persistence already cached, `--safe-mode` not yet
        /// answered, and this probe unreadable: keep the session flag and
        /// fall back to the legacy `--strict-mcp-config` restriction.
        func testAnUnreadProbeBeforeSafeModeIsCachedUsesLegacyFlags() async throws {
            let cli = try makeCLI(listsSafeMode: true, helpReadable: false)
            ClaudeCLIProtocolGenerator.cacheSessionYesWithoutSafeModeHelpForTests(claudeBin: cli)

            let result = try await generate(claudeBin: cli)

            XCTAssertTrue(result.contains("[--no-session-persistence]"), "arguments were: \(result)")
            XCTAssertTrue(result.contains("[--tools][][--strict-mcp-config]"), "arguments were: \(result)")
            XCTAssertFalse(result.contains("[--safe-mode]"), "arguments were: \(result)")
            XCTAssertFalse(result.contains("[--disallowedTools]"), "arguments were: \(result)")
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

        private func generate(claudeBin: String) async throws -> String {
            try await ClaudeCLIProtocolGenerator(claudeBin: claudeBin, language: "German", clock: ManualClock())
                .generate(transcript: "Speaker 1: hello", title: "Sync", diarized: false)
        }

        private func environmentValue() throws -> String {
            try String(contentsOfFile: envPath, encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        /// Fake `claude`: `--help` lists the session flag and, when asked,
        /// `--safe-mode`. A run records `CLAUDE_CODE_SAFE_MODE`, refuses
        /// `--strict-mcp-config` with the managed-Mac message when asked,
        /// and otherwise replies with every argument in brackets.
        private func makeCLI(
            listsSafeMode: Bool, refusesStrictMCPConfig: Bool = false, helpReadable: Bool = true,
        ) throws -> String {
            let safeModeHelp = listsSafeMode
                ? "printf '%s\\n' '  --safe-mode  Start in safe mode'"
                : ":"
            let helpBody = helpReadable
                ? """
                printf '%s\\n' '  --no-session-persistence  Disable session persistence'
                \(safeModeHelp)
                """
                : "printf '\\377\\n'"
            let refuse = refusesStrictMCPConfig
                ? """
                for arg in "$@"; do
                    if [ "$arg" = '--strict-mcp-config' ]; then
                        printf '%s\\n' 'You cannot use --strict-mcp-config when an enterprise MCP config is present' >&2
                        exit 1
                    fi
                done
                """
                : ""
            return try makeExecutableScript(in: folder, name: "claude", body: """
            if [ "$1" = "--help" ]; then
                \(helpBody)
                exit 0
            fi
            printf '%s\\n' "$\(ClaudeCLIProtocolGenerator.safeModeVariable)" > '\(envPath)'
            cat > /dev/null
            \(refuse)
            out=''
            for arg in "$@"; do out="$out[$arg]"; done
            printf '{"type":"content_block_delta","delta":{"type":"text_delta","text":"%s"}}\\n' "$out"
            """)
        }
    }
#endif
