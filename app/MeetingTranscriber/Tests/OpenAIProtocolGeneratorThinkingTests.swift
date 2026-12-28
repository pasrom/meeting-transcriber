@testable import ProtocolGen
import XCTest

/// A local reasoning model may write its thinking into the answer, in front of
/// the notes.
final class OpenAIProtocolGeneratorThinkingTests: XCTestCase {
    override func setUp() {
        super.setUp()
        MockURLProtocol.handler = nil
    }

    override func tearDown() {
        MockURLProtocol.handler = nil
        super.tearDown()
    }

    func testThinkingInFrontOfTheNotesIsRemoved() async throws {
        let notes = try await generate(["\n<thi", "nk>\nThe user wants", " notes.\n</think>", "\n\n# Notes\n\nDone."])
        XCTAssertEqual(notes, "# Notes\n\nDone.")
        let several = try await generate(["<think>\n\n</think>\n\n<think>More.</think>", "# Notes"])
        XCTAssertEqual(several, "# Notes")
    }

    /// The tag may be what the meeting was about.
    func testTheSameTagsFurtherDownStay() async throws {
        let text = "# Notes\n\nThe prompt uses <think>steps</think>, and </think> closes it."
        let plain = try await generate([text])
        XCTAssertEqual(plain, text)
        let afterThinking = try await generate(["<think>a</think>" + text])
        XCTAssertEqual(afterThinking, text)
    }

    /// The notes may follow without the closing tag, so nothing is thrown away.
    func testThinkingWithoutAnEndIsKept() async throws {
        let text = "<think>\nThe user wants notes.\n\n# Notes"
        let notes = try await generate([text])
        XCTAssertEqual(notes, text)
    }

    func testThinkingAloneIsNoNotes() async {
        do {
            let notes = try await generate(["<think>Nothing to say.</think>\n"])
            XCTFail("saved \(notes)")
        } catch {
            guard case ProtocolError.emptyProtocol = error else {
                XCTFail("expected emptyProtocol, got \(error)")
                return
            }
        }
    }

    /// The model's answer in `pieces`, ended with "stop".
    private func generate(_ pieces: [String]) async throws -> String {
        let chunks = try pieces.map { piece in
            let chunk = ["choices": [["delta": ["content": piece]]]]
            return try "data: " + XCTUnwrap(String(bytes: JSONSerialization.data(withJSONObject: chunk), encoding: .utf8))
        }
        let answer = (chunks + [#"data: {"choices":[{"delta":{},"finish_reason":"stop"}]}"#, "data: [DONE]", ""])
            .joined(separator: "\n\n")
        MockURLProtocol.handler = { request in
            // swiftlint:disable:next force_unwrapping
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data(answer.utf8))
        }
        return try await OpenAIProtocolGenerator(
            endpoint: XCTUnwrap(URL(string: "http://test.local/v1")), model: "m", language: "German",
            session: MockURLProtocol.makeSession(),
        ).generate(transcript: "x", title: nil, diarized: false)
    }
}
