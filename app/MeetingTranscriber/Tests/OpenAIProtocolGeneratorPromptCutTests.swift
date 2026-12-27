@testable import Core
@testable import MeetingTranscriber
import os
@testable import Pipeline
@testable import ProtocolGen
import XCTest

/// A server that cuts the prompt to fit its context window answers as if nothing
/// had happened; only its token count tells.
final class OpenAIProtocolGeneratorPromptCutTests: XCTestCase {
    private typealias Shape = OpenAIProtocolGenerator.RequestShape

    /// 5 tokens per line at the very least.
    private static let longTranscript = Array(repeating: "Speaker A: about the budget", count: 1000).joined(separator: "\n")

    override func setUp() {
        super.setUp()
        MockURLProtocol.handler = nil
    }

    override func tearDown() {
        MockURLProtocol.handler = nil
        super.tearDown()
    }

    // MARK: - Reading the count

    /// The chunk that carries the count has no choices and follows the one with
    /// the finish reason.
    func testParseSSELineReadsTheCountOfAChunkWithoutChoices() {
        let line = #"data: {"choices":[],"usage":{"prompt_tokens":2050,"completion_tokens":63,"total_tokens":2113}}"#
        XCTAssertEqual(OpenAIProtocolGenerator.parseSSELine(line)?.promptTokens, 2050)
    }

    func testParseSSELineTakesZeroAndNullForNoCount() {
        for usage in [#"{"prompt_tokens":0}"#, "null", "{}"] {
            XCTAssertNil(OpenAIProtocolGenerator.parseSSELine(#"data: {"choices":[],"usage":\#(usage)}"#), usage)
        }
    }

    /// Ollama 0.40.25 and llama.cpp b13733 name the cached tokens as a part of the
    /// count: a cut prompt sent again is still 2050 tokens, not 4099. More cached
    /// than counted can only mean that the count leaves them out.
    func testCachedTokensAreAddedOnlyWhenTheCountLeavesThemOut() {
        for (reported, cached, expected) in [(2050, 2049, 2050), (2050, 0, 2050), (1, 8999, 9000), (300, 8700, 9000)] {
            let usage = #"{"prompt_tokens":\#(reported),"prompt_tokens_details":{"cached_tokens":\#(cached)}}"#
            let chunk = OpenAIProtocolGenerator.parseSSELine(#"data: {"choices":[],"usage":\#(usage)}"#)
            XCTAssertEqual(chunk?.promptTokens, expected, usage)
        }
    }

    // MARK: - generate()

    /// The answer measured from Ollama 0.40.25 with a 4096 token window.
    func testNotesFromACutPromptAreAFailure() async {
        await assertPromptCut(answer: Self.answer(finish: "stop", usage: #"{"prompt_tokens":2050}"#))
    }

    /// The same cut on a retry, when the server still has the prompt in its cache.
    func testACutPromptReadFromTheCacheIsStillAFailure() async {
        let usage = #"{"prompt_tokens":2050,"prompt_tokens_details":{"cached_tokens":2049}}"#
        await assertPromptCut(answer: Self.answer(finish: "stop", usage: usage))
    }

    /// The cut is the cause and names the remedy, so it wins over what follows from it.
    func testACutPromptIsReportedAheadOfAnEmptyOrUnfinishedAnswer() async {
        await assertPromptCut(answer: Self.answer(finish: "length", usage: #"{"prompt_tokens":2050}"#))
        await assertPromptCut(answer: Self.answer(finish: "stop", usage: #"{"prompt_tokens":2050}"#, content: ""))
    }

    func testAPlausibleCountOrNoneSavesTheNotes() async throws {
        let usages = [
            #"{"prompt_tokens":9000}"#, #"{"prompt_tokens":0}"#, "null",
            // Only what the cache did not hold, with and without saying so.
            #"{"prompt_tokens":1,"prompt_tokens_details":{"cached_tokens":8999}}"#, #"{"prompt_tokens":255}"#,
        ]
        for usage in usages {
            Self.answerEveryRequest(with: Self.answer(finish: "stop", usage: usage))
            let notes = try await makeGenerator().generate(transcript: Self.longTranscript, title: nil, diarized: false)
            XCTAssertEqual(notes, "# Notes", usage)
        }
    }

    /// Some servers count along in every chunk: the last one is the answer's.
    func testTheLastCountIsTheOneThatIsJudged() async throws {
        let early = #"data: {"choices":[{"delta":{"content":""}}],"usage":{"prompt_tokens":1}}"# + "\n"
        Self.answerEveryRequest(with: early + Self.answer(finish: "stop", usage: #"{"prompt_tokens":9000}"#))
        let notes = try await makeGenerator().generate(transcript: Self.longTranscript, title: nil, diarized: false)
        XCTAssertEqual(notes, "# Notes")
    }

    // MARK: - Asking for the count

    func testTheCountIsAskedForUntilAServerRefusesIt() async throws {
        let refusals = [
            (400, #"{"error":{"message":"Unrecognized request argument supplied: stream_options"}}"#),
            (422, #"{"detail":[{"type":"extra_forbidden","loc":["body","stream_options"],"msg":"Extra inputs are not permitted"}]}"#),
        ]
        for (status, refusal) in refusals {
            let asked = OSAllocatedUnfairLock(initialState: [Bool]())
            MockURLProtocol.handler = { request in
                let options = Self.body(of: request)["stream_options"] as? [String: Any]
                let asks = options?["include_usage"] as? Bool == true
                asked.withLock { $0.append(asks) }
                return options == nil
                    ? Self.response(request, body: Self.answer(finish: "stop", usage: "null"))
                    : Self.response(request, body: refusal, status: status)
            }
            let notes = try await makeGenerator().generate(transcript: Self.longTranscript, title: nil, diarized: false)
            XCTAssertEqual(notes, "# Notes")
            XCTAssertEqual(asked.withLock(\.self), [true, false], "\(status)")
        }
    }

    func testTheFallbackIsOneWayAndOnlyForARefusalThatNamesTheKey() {
        let initial = Shape(tokenLimit: .maxTokens, includesSampling: false)
        let without = Shape(tokenLimit: .maxTokens, includesSampling: false, asksForUsage: false)
        XCTAssertEqual(initial.fallback(status: 400, after: "unknown field stream_options"), without)
        XCTAssertNil(without.fallback(status: 400, after: "unknown field stream_options"))
        XCTAssertNil(initial.fallback(status: 500, after: "unknown field stream_options"))
        XCTAssertNil(initial.fallback(status: 400, after: "bad request"))
    }

    // MARK: - What the user sees

    @MainActor
    func testTheNotificationNamesTheRemedyAndARetryMakesTheNotes() async throws {
        let dir = try makeTempDirectory(prefix: "prompt_cut")
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let transcriptPath = dir.appendingPathComponent("review.txt")
        try Self.longTranscript.write(to: transcriptPath, atomically: true, encoding: .utf8)
        let session = MockURLProtocol.makeSession()
        let queue = PipelineQueue(
            engine: MockEngine(), diarizationFactory: { MockDiarization() },
            protocolGeneratorFactory: { Self.makeGenerator(session: session) },
            outputDir: dir, logDir: dir,
        )
        Self.answerEveryRequest(with: Self.answer(finish: "stop", usage: #"{"prompt_tokens":2050}"#))
        _ = queue.enqueueNotes(fromTranscripts: [transcriptPath])
        await queue.awaitProcessing()

        let failed = try XCTUnwrap(queue.jobs.first)
        XCTAssertEqual(failed.notesFailure, .transcriptCut)
        XCTAssertNil(failed.protocolPath)
        XCTAssertTrue(failed.hasRetryableMeetingNotes)
        let note = PipelineQueue.doneNotification(for: failed, announceNotesFailure: true)
        XCTAssertEqual(note.title, "Meeting Notes Failed")
        XCTAssertTrue(note.body.contains("OLLAMA_CONTEXT_LENGTH"), note.body)

        // The window is larger now.
        Self.answerEveryRequest(with: Self.answer(finish: "stop", usage: #"{"prompt_tokens":9000}"#))
        XCTAssertTrue(queue.retryMeetingNotes(id: failed.id))
        await queue.awaitProcessing()

        let retried = try XCTUnwrap(queue.jobs.first)
        XCTAssertNil(retried.notesFailure)
        let saved = try String(contentsOf: XCTUnwrap(retried.protocolPath), encoding: .utf8)
        XCTAssertTrue(saved.contains("# Notes"), saved)
    }

    // MARK: - Fixture

    private func assertPromptCut(answer: String, file: StaticString = #filePath, line: UInt = #line) async {
        Self.answerEveryRequest(with: answer)
        do {
            _ = try await makeGenerator().generate(transcript: Self.longTranscript, title: nil, diarized: false)
            XCTFail("expected the notes to fail", file: file, line: line)
        } catch {
            guard case ProtocolError.promptCut(2050) = error else {
                XCTFail("expected promptCut, got \(error)", file: file, line: line)
                return
            }
        }
    }

    private func makeGenerator() -> OpenAIProtocolGenerator {
        Self.makeGenerator(session: MockURLProtocol.makeSession())
    }

    private static func makeGenerator(session: URLSession) -> OpenAIProtocolGenerator {
        OpenAIProtocolGenerator(
            endpoint: URL(string: "http://test.local/v1")!, model: "test-model", language: "German", session: session,
        )
    }

    private static func answerEveryRequest(with body: String) {
        MockURLProtocol.handler = { request in response(request, body: body) }
    }

    private static func answer(finish: String, usage: String, content: String = "# Notes") -> String {
        """
        data: {"choices":[{"delta":{"content":"\(content)"},"finish_reason":null}]}

        data: {"choices":[{"delta":{},"finish_reason":"\(finish)"}]}

        data: {"choices":[],"usage":\(usage)}

        data: [DONE]

        """
    }

    private static func response(_ request: URLRequest, body: String, status: Int = 200) -> (HTTPURLResponse, Data) {
        // swiftlint:disable:next force_unwrapping
        (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, Data(body.utf8))
    }

    private static func body(of request: URLRequest) -> [String: Any] {
        guard let stream = request.httpBodyStream else { return [:] }
        stream.open()
        defer { stream.close() }
        return (try? JSONSerialization.jsonObject(with: stream) as? [String: Any]) ?? [:]
    }
}
