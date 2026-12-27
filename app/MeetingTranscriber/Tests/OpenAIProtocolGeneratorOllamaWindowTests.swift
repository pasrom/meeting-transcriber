import os
@testable import ProtocolGen
import XCTest

/// Ollama says how large the window is, so what it dropped shows even where the
/// count alone looks plausible.
final class OpenAIProtocolGeneratorOllamaWindowTests: XCTestCase {
    override func setUp() {
        super.setUp()
        MockURLProtocol.handler = nil
        MockURLProtocol.errorHandler = nil
    }

    override func tearDown() {
        MockURLProtocol.handler = nil
        MockURLProtocol.errorHandler = nil
        super.tearDown()
    }

    /// Counts measured with Ollama 0.40.25 and a window of 4096.
    func testOllamaDroppedPart() {
        // Cut prompts: Qwen 2.5 and Llama 3.2, then Gemma 3, whose prompts start with a marker.
        XCTAssertTrue(OpenAIProtocolGenerator.ollamaDroppedPart(read: 2050, written: 20, window: 4096))
        XCTAssertTrue(OpenAIProtocolGenerator.ollamaDroppedPart(read: 2051, written: 20, window: 4096))
        // Read whole, then shifted while writing.
        XCTAssertTrue(OpenAIProtocolGenerator.ollamaDroppedPart(read: 3926, written: 900, window: 4096))
        // Read whole, and the answer fitted too.
        XCTAssertFalse(OpenAIProtocolGenerator.ollamaDroppedPart(read: 4044, written: 14, window: 4096))
        XCTAssertFalse(OpenAIProtocolGenerator.ollamaDroppedPart(read: 3196, written: 900, window: 4096))
    }

    func testNotesThatOutgrewTheWindowAreAFailure() async {
        for model in ["qwen2.5:1.5b", "qwen2.5"] {
            let listed = model == "qwen2.5" ? "qwen2.5:latest" : model
            answer(read: 3926, written: 900, loaded: #"{"models":[{"name":"other","context_length":32768},{"name":"\#(listed)","context_length":4096}]}"#)
            do {
                let notes = try await generate(model: model)
                XCTFail("saved \(notes)")
            } catch {
                guard case ProtocolError.promptCut(3926) = error else {
                    XCTFail("expected promptCut, got \(error)")
                    return
                }
            }
        }
    }

    func testWhatOllamaDoesNotSayFailsNothing() async throws {
        let answers = [
            #"{"models":[{"name":"m","context_length":8192}]}"#,
            #"{"models":[{"name":"m"}]}"#,
            #"{"models":[]}"#,
            "404 page not found",
        ]
        for loaded in answers {
            answer(read: 3926, written: 900, loaded: loaded)
            let notes = try await generate(model: "m")
            XCTAssertEqual(notes, "Notes", loaded)
        }
    }

    func testNotesAreSavedWhenTheQuestionGetsNoAnswer() async throws {
        answer(read: 3926, written: 900, loaded: "{}")
        let failed = OSAllocatedUnfairLock(initialState: [String]())
        MockURLProtocol.errorHandler = { request in
            guard let path = request.url?.path, path == "/api/ps" else { return nil }
            failed.withLock { $0.append(path) }
            return URLError(.timedOut)
        }
        let notes = try await generate(model: "m")
        XCTAssertEqual(notes, "Notes")
        XCTAssertEqual(failed.withLock(\.self), ["/api/ps"])
    }

    /// Without `/v1` in the address nothing says where Ollama's own API is.
    func testAnEndpointWithoutV1IsNotAsked() async throws {
        let asked = answer(read: 3926, written: 900, loaded: #"{"models":[{"name":"m","context_length":4096}]}"#)
        let notes = try await generate(model: "m", endpoint: "http://test.local/chat/completions")
        XCTAssertEqual(notes, "Notes")
        XCTAssertEqual(asked.withLock(\.self), [])
    }

    /// The question goes to the API beside `/v1` with the same key, and only to
    /// a server that signs as Ollama.
    func testOnlyOllamaIsAsked() async throws {
        let asked = answer(read: 900, written: 5, loaded: "{}")
        _ = try await generate(model: "m")
        XCTAssertEqual(asked.withLock(\.self), ["http://test.local/api/ps Bearer key"])

        let askedOther = answer(read: 900, written: 5, loaded: "{}", fingerprint: "fp_other")
        _ = try await generate(model: "m")
        XCTAssertEqual(askedOther.withLock(\.self), [])
    }

    // MARK: - Fixture

    /// Returns what was asked besides the notes: each URL with its key.
    @discardableResult
    private func answer(
        read: Int, written: Int, loaded: String, fingerprint: String = "fp_ollama",
    ) -> OSAllocatedUnfairLock<[String]> {
        let asked = OSAllocatedUnfairLock(initialState: [String]())
        let stream = """
        data: {"system_fingerprint":"\(fingerprint)","choices":[{"delta":{"content":"Notes"},"finish_reason":"stop"}]}

        data: {"system_fingerprint":"\(fingerprint)","choices":[],"usage":{"prompt_tokens":\(read),"completion_tokens":\(written)}}

        data: [DONE]
        """
        MockURLProtocol.handler = { request in
            let url = request.url?.absoluteString ?? ""
            let isChat = url.hasSuffix("/chat/completions")
            let key = request.value(forHTTPHeaderField: "Authorization") ?? "no key"
            if !isChat { asked.withLock { $0.append("\(url) \(key)") } }
            // swiftlint:disable:next force_unwrapping
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (response, Data((isChat ? stream : loaded).utf8))
        }
        return asked
    }

    private func generate(
        model: String, endpoint: String = "http://test.local/v1/chat/completions",
    ) async throws -> String {
        try await OpenAIProtocolGenerator(
            endpoint: XCTUnwrap(URL(string: endpoint)), model: model, language: "German",
            apiKey: "key", session: MockURLProtocol.makeSession(),
        ).generate(transcript: "x", title: nil, diarized: false)
    }
}
