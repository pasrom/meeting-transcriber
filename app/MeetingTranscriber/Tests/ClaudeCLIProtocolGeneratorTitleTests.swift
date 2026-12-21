#if !APPSTORE
    @testable import MeetingTranscriber
    @testable import ProtocolGen
    import XCTest

    /// The meeting title as the Claude CLI receives it: the full `generate()`
    /// path against a fake `claude` that saves the prompt it is piped and
    /// replies with one stream-json line. A file of its own because
    /// `ClaudeCLIProtocolGeneratorTests` is at the line limit.
    final class ClaudeCLIProtocolGeneratorTitleTests: XCTestCase {
        /// Runs `generate` against the fake and returns the prompt it was piped.
        private func promptPiped(title: String?) async throws -> String {
            let dir = try makeTempDirectory(prefix: "fake-claude-title")
            let capture = dir.appendingPathComponent("stdin.txt")
            let script = try makeExecutableScript(in: dir, name: "claude", body: """
            cat > '\(capture.path)'
            printf '%s\\n' '{"type":"content_block_delta","delta":{"type":"text_delta","text":"Protocol body"}}'
            """)

            let generator = ClaudeCLIProtocolGenerator(claudeBin: script, language: "German")
            let result = try await generator.generate(
                transcript: "Speaker 1: hello", title: title, diarized: false,
            )

            XCTAssertEqual(result, "Protocol body", "test premise: the fake answered")
            return try String(contentsOf: capture, encoding: .utf8)
        }

        func testGenerateFeedsTheMeetingTitleToTheCLI() async throws {
            let prompt = try await promptPiped(title: "acme budget review | Acme Corp | user@example.com")

            XCTAssertTrue(prompt.hasPrefix("Meeting metadata:\nTitle: \"acme budget review\"\n"), prompt)
            XCTAssertFalse(prompt.contains("user@example.com"))
            XCTAssertTrue(prompt.hasSuffix("Speaker 1: hello"))
        }

        func testGenerateWithoutATitleSendsNoTitleLine() async throws {
            let prompt = try await promptPiped(title: nil)

            XCTAssertFalse(prompt.contains("Title:"), prompt)
            XCTAssertTrue(prompt.hasSuffix("Speaker 1: hello"))
        }
    }
#endif
