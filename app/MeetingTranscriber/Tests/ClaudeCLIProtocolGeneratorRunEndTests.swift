#if !APPSTORE
    @testable import Pipeline
    @testable import ProtocolGen
    import XCTest

    /// Exit code 0 does not mean that the notes are complete: the CLI says in its
    /// result how the answer ended.
    final class ClaudeCLIProtocolGeneratorRunEndTests: XCTestCase {
        /// The CLI prints one message per block of the answer.
        func testTheBlocksOfOneAnswerAreJoined() async throws {
            let notes = try await generate(FakeClaudeOutput.lines("# Notes. ", "Second part."))
            XCTAssertEqual(notes, "# Notes. Second part.")
        }

        /// `supersedes` names the messages that a new one replaces, `aborted` marks
        /// one that may end in the middle of a word, and the text of one with
        /// `error` is the CLI's report of a failed request.
        func testTextTheCLIReplacedOrGotPastIsLeftOut() async throws {
            let runs: [(first: String, second: String)] = [
                (#""uuid":"a""#, #""uuid":"b","supersedes":["a"]"#),
                (#""uuid":"a","aborted":true"#, #""uuid":"b""#),
                (#""uuid":"a","error":"max_output_tokens""#, #""uuid":"b""#),
            ]
            for (first, second) in runs {
                let notes = try await generate(FakeClaudeOutput.printing([
                    FakeClaudeOutput.assistant("Half the no", fields: first),
                    FakeClaudeOutput.assistant("The notes", fields: second),
                    FakeClaudeOutput.result(),
                ]))
                XCTAssertEqual(notes, "The notes", first)
            }
        }

        func testAnAnswerThatEndsWithABrokenMessageIsInterrupted() async {
            for field in [#""aborted":true"#, #""error":"server_error""#] {
                let output = FakeClaudeOutput.printing([
                    FakeClaudeOutput.assistant("Half the no", fields: field), FakeClaudeOutput.result(stopReason: "null"),
                ])
                await assertFails(output, as: .truncated, field) { error in
                    if case ProtocolError.generationInterrupted = error { true } else { false }
                }
            }
        }

        /// The field may be null, and a CLI that does not know it leaves it out.
        /// The last line may also come without a line break.
        func testNotesWithoutAReasonToDoubtThemAreSaved() async throws {
            for stopReason in [#""end_turn""#, #""stop_sequence""#, "null", nil] {
                let notes = try await generate(FakeClaudeOutput.lines("Notes", end: FakeClaudeOutput.result(stopReason: stopReason)))
                XCTAssertEqual(notes, "Notes", stopReason ?? "no field")
            }
            let unterminated = FakeClaudeOutput.lines("Notes", end: nil) + "\nprintf '%s' '\(FakeClaudeOutput.result())'"
            let notes = try await generate(unterminated)
            XCTAssertEqual(notes, "Notes")
        }

        func testACutAnswerFailsWithWhatToDoAboutIt() async throws {
            let cut = FakeClaudeOutput.result(stopReason: #""max_tokens""#)
            await assertFails(FakeClaudeOutput.lines("Half the notes", end: cut), as: .claudeAnswerCut, "max_tokens") { error in
                if case ProtocolError.cliAnswerCut = error { true } else { false }
            }
            XCTAssertTrue(try XCTUnwrap(MeetingNotesFailure.claudeAnswerCut.hint).contains("CLAUDE_CODE_MAX_OUTPUT_TOKENS"))
        }

        /// More output tokens would change nothing here: the transcript is too long.
        func testAFullContextWindowFailsAsATranscriptTooLongForTheModel() async throws {
            let full = FakeClaudeOutput.result(stopReason: #""model_context_window_exceeded""#)
            await assertFails(FakeClaudeOutput.lines("Half the notes", end: full), as: .transcriptCut, "window") { error in
                if case ProtocolError.cliContextFull = error { true } else { false }
            }
            let hint = try XCTUnwrap(MeetingNotesFailure.transcriptCut.hint)
            XCTAssertTrue(hint.contains("larger context window"), hint)
            XCTAssertFalse(hint.contains("CLAUDE_CODE_MAX_OUTPUT_TOKENS"), hint)
        }

        /// Trying again as it is would only be refused again.
        func testARefusalFailsAsOneWithWhatToDoAboutIt() async throws {
            let refused = FakeClaudeOutput.result(stopReason: #""refusal""#)
            await assertFails(FakeClaudeOutput.lines("Half the notes", end: refused), as: .refused, "refusal") { error in
                if case ProtocolError.refused = error { true } else { false }
            }
            XCTAssertTrue(MeetingNotesFailure.refused.summary.contains("declined"))
            XCTAssertTrue(try XCTUnwrap(MeetingNotesFailure.refused.hint).contains("another model"))
        }

        func testARunWithoutAResultIsInterrupted() async {
            await assertFails(FakeClaudeOutput.lines("Half the notes", end: nil), as: .truncated, "no result") { error in
                if case ProtocolError.generationInterrupted = error { true } else { false }
            }
        }

        func testAnErrorInTheResultFailsTheRunWhateverTheExitCode() async {
            let end = FakeClaudeOutput.result(isError: true, text: "Not logged in. Please run /login")
            await assertFails(FakeClaudeOutput.lines("Not logged in", end: end), as: .claudeSignedOut, "is_error") { error in
                if case ProtocolError.cliFailed(0, "Not logged in. Please run /login") = error { true } else { false }
            }
        }

        // MARK: - Helpers

        private func assertFails(
            _ output: String, as failure: MeetingNotesFailure, _ label: String, line: UInt = #line, matches: (any Error) -> Bool,
        ) async {
            do {
                let notes = try await generate(output)
                XCTFail("\(label): saved \(notes)", line: line)
            } catch {
                XCTAssertTrue(matches(error), "\(label): \(error)", line: line)
                XCTAssertEqual(MeetingNotesFailure(error), failure, label, line: line)
            }
        }

        /// A run of a CLI that prints `output` and exits with 0.
        private func generate(_ output: String) async throws -> String {
            let script = try makeExecutableScript(in: makeTempDirectory(prefix: "fake-claude"), name: "claude", body: """
            cat > /dev/null
            \(output)
            """)
            return try await ClaudeCLIProtocolGenerator(claudeBin: script, language: "German", clock: ManualClock())
                .generate(transcript: "Speaker 1: hello", title: "Sync", diarized: false)
        }
    }
#endif
