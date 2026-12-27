import os
@testable import ProtocolGen
import XCTest

/// A model that writes less than the cap the app asks for refuses the request
/// outright, so the app asks again without a cap.
final class OpenAIProtocolGeneratorOutputCapTests: XCTestCase {
    private typealias Shape = OpenAIProtocolGenerator.RequestShape

    private static let tooLarge = #"{"error":{"message":"max_tokens is too large: 16000. This model supports at most 4096 "#
        + #"completion tokens, whereas you provided 16000.","type":"invalid_request_error","param":"max_tokens"}}"#
    /// vLLM names both parameters, as OpenAI's request to use the new one does.
    private static let tooLargeForVLLM = #"{"error":{"message":"'max_tokens' or 'max_completion_tokens' is too large: 16000. "#
        + #"This model's maximum context length is 8192 tokens and your request has 900 input tokens.","type":"BadRequestError"}}"#

    override func setUp() {
        super.setUp()
        MockURLProtocol.handler = nil
    }

    override func tearDown() {
        MockURLProtocol.handler = nil
        super.tearDown()
    }

    func testARefusedCapIsLeftOutOnTheNextTry() async throws {
        let fastAPI = #"{"detail":[{"type":"less_than_equal","loc":["body","max_tokens"],"msg":"Input should be less than or equal to 8192"}]}"#
        let cases: [(status: Int, refusal: String, sent: [String])] = [
            (400, Self.tooLarge, ["max_tokens", "none"]),
            (400, #"{"error":{"message":"max_tokens: 16000 > 8192, which is the maximum allowed number of output tokens"}}"#, ["max_tokens", "none"]),
            (422, fastAPI, ["max_tokens", "none"]),
            // The rename is only ever answered with a 400.
            (422, Self.tooLargeForVLLM, ["max_tokens", "none"]),
            // Read as the rename first, since that is all the text allows to tell.
            (400, Self.tooLargeForVLLM, ["max_tokens", "max_completion_tokens", "none"]),
        ]
        for (status, refusal, expected) in cases {
            let sent = answerCapped(status: status, refusal: refusal, finish: "stop")
            let notes = try await generate()
            XCTAssertEqual(notes, "Notes", refusal)
            XCTAssertEqual(sent.withLock(\.self), expected, refusal)
        }
    }

    /// Without a cap the server's own limit applies, and an answer it cuts must not pass as complete.
    func testAnAnswerCutAtTheServersOwnLimitIsStillTruncated() async {
        answerCapped(status: 400, refusal: Self.tooLarge, finish: "length")
        do {
            let notes = try await generate()
            XCTFail("saved \(notes)")
        } catch {
            guard case let ProtocolError.protocolTruncated(refusal?) = error else {
                XCTFail("expected protocolTruncated with the refusal, got \(error)")
                return
            }
            XCTAssertEqual(refusal, "HTTP 400: " + Self.tooLarge)
            XCTAssertTrue(error.localizedDescription.contains("supports at most 4096"), error.localizedDescription)
            XCTAssertFalse(error.logText.contains("4096"), "the server's text reached the public log")
        }
    }

    /// The window is full of transcript, so an answer without a cap would be
    /// cut after a few lines: the refusal says why, and no more is asked.
    func testACapRefusedForAFullContextWindowEndsTheRequest() async {
        let refusals = [
            Self.tooLargeForVLLM.replacingOccurrences(of: "900 input", with: "7900 input"),
            #"{"error":{"message":"input length and `max_tokens` exceed context limit: 199500 + 16000 > 200000, decrease either"}}"#,
        ]
        for refusal in refusals {
            let sent = answerCapped(status: 400, refusal: refusal, finish: "length")
            do {
                let notes = try await generate()
                XCTFail("saved \(notes)")
            } catch {
                guard case ProtocolError.httpError(400, refusal) = error else {
                    XCTFail("expected the refusal, got \(error)")
                    return
                }
            }
            XCTAssertEqual(sent.withLock(\.self), ["max_tokens"])
        }
    }

    func testTheCapIsLeftOutOnlyOnceAndOnlyWhenTheErrorNamesIt() {
        let capped = Shape(tokenLimit: .maxTokens, includesSampling: false)
        var uncapped = capped
        uncapped.capsOutput = false
        XCTAssertEqual(capped.fallback(status: 400, after: Self.tooLarge), uncapped)
        XCTAssertNil(uncapped.fallback(status: 400, after: Self.tooLarge))
        XCTAssertNil(capped.fallback(status: 500, after: Self.tooLarge))
        // Without a cap its name no longer matters, so a rename would send the same request again.
        XCTAssertNil(uncapped.fallback(status: 400, after: Self.tooLargeForVLLM))
        var neither = uncapped
        neither.includesSampling = false
        let both = #"{"error":{"message":"max_tokens is not supported, use max_completion_tokens; temperature is not supported"}}"#
        XCTAssertEqual(
            Shape(tokenLimit: .maxTokens, includesSampling: true).fallback(status: 422, after: both),
            neither,
        )
        let unrelated = [
            #"{"error":{"message":"The model does not exist","param":"model"}}"#,
            // The request echoed in the error names the parameter too.
            #"{"error":{"message":"Input validation error","input":{"max_tokens":16000}}}"#,
            #"{"detail":[{"type":"missing","loc":["body","model"],"msg":"Field required","input":{"max_tokens":16000}}]}"#,
        ]
        for body in unrelated {
            XCTAssertNil(capped.fallback(status: 400, after: body), body)
        }
    }

    // MARK: - Fixture

    /// A server that refuses every request with a cap. Returns the cap parameter of each request.
    @discardableResult
    private func answerCapped(status: Int, refusal: String, finish: String) -> OSAllocatedUnfairLock<[String]> {
        let sent = OSAllocatedUnfairLock(initialState: [String]())
        let answer = """
        data: {"choices":[{"delta":{"content":"Notes"},"finish_reason":"\(finish)"}]}

        data: [DONE]
        """
        MockURLProtocol.handler = { request in
            let body = Self.body(of: request)
            let cap = ["max_tokens", "max_completion_tokens"].first { body[$0] != nil }
            sent.withLock { $0.append(cap ?? "none") }
            let response = HTTPURLResponse(
                // swiftlint:disable:next force_unwrapping
                url: request.url!, statusCode: cap == nil ? 200 : status, httpVersion: nil, headerFields: nil,
            )! // swiftlint:disable:this force_unwrapping
            return (response, Data((cap == nil ? answer : refusal).utf8))
        }
        return sent
    }

    private func generate() async throws -> String {
        try await OpenAIProtocolGenerator(
            endpoint: XCTUnwrap(URL(string: "http://test.local/v1")), model: "m", language: "German",
            session: MockURLProtocol.makeSession(),
        ).generate(transcript: "x", title: nil, diarized: false)
    }

    private static func body(of request: URLRequest) -> [String: Any] {
        guard let stream = request.httpBodyStream else { return [:] }
        stream.open()
        defer { stream.close() }
        return (try? JSONSerialization.jsonObject(with: stream) as? [String: Any]) ?? [:]
    }
}
