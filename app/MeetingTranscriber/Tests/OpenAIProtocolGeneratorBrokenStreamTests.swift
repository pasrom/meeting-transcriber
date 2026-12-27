@testable import MeetingTranscriber
@testable import Pipeline
@testable import ProtocolGen
import XCTest

/// A stream that ends before the text is complete must not be saved as finished
/// notes, whichever way the server says so, or does not.
final class OpenAIProtocolGeneratorBrokenStreamTests: XCTestCase {
    private static let text = #"data: {"choices":[{"delta":{"content":"Half a protocol"}}]}"#
    private static let done = "data: [DONE]"

    override func setUp() {
        super.setUp()
        MockURLProtocol.handler = nil
    }

    override func tearDown() {
        MockURLProtocol.handler = nil
        super.tearDown()
    }

    func testAnErrorEventFailsTheNotes() async {
        let events = [
            #"data: {"error":{"message":"The model runner has stopped","type":"server_error"}}"#,
            #"data: {"error":"out of memory"}"#,
            #"data: {"error":{"code":502},"choices":[{"delta":{"content":""},"finish_reason":"stop"}]}"#,
        ]
        for event in events {
            await assertInterrupted([Self.text, event, Self.done], event)
        }
    }

    func testAFinishReasonThatMeansGivingUpFailsTheNotes() async {
        for reason in ["error", "content_filter", "insufficient_system_resource"] {
            await assertInterrupted([Self.text, Self.finish(reason), Self.done], reason)
        }
    }

    func testAStreamWithoutAnyEndFailsTheNotes() async {
        await assertInterrupted([Self.text], "neither a finish reason nor the end marker")
    }

    func testEitherEndIsEnough() async throws {
        let endings = [[Self.done], [Self.finish("stop")], [Self.finish("eos"), Self.done], [#"data: {"error":null,"choices":[]}"#, Self.done]]
        for ending in endings {
            let notes = try await generate([Self.text] + ending)
            XCTAssertEqual(notes, "Half a protocol", "\(ending)")
        }
    }

    func testTheUserIsToldThatTheNotesWereCutOff() {
        XCTAssertEqual(MeetingNotesFailure(ProtocolError.generationInterrupted), .truncated)
    }

    // MARK: - Fixture

    private static func finish(_ reason: String) -> String {
        #"data: {"choices":[{"delta":{},"finish_reason":"\#(reason)"}]}"#
    }

    private func assertInterrupted(_ lines: [String], _ message: String, line: UInt = #line) async {
        do {
            let notes = try await generate(lines)
            XCTFail("saved \(notes): \(message)", line: line)
        } catch {
            guard case ProtocolError.generationInterrupted = error else {
                XCTFail("expected generationInterrupted, got \(error): \(message)", line: line)
                return
            }
        }
    }

    private func generate(_ lines: [String]) async throws -> String {
        MockURLProtocol.handler = { request in
            // swiftlint:disable:next force_unwrapping
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(lines.joined(separator: "\n\n").utf8))
        }
        return try await OpenAIProtocolGenerator(
            endpoint: URL(string: "http://test.local/v1")!, model: "test-model", language: "German",
            session: MockURLProtocol.makeSession(),
        ).generate(transcript: "x", title: nil, diarized: false)
    }
}
