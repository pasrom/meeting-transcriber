import Foundation

/// Test URL-loading shim: take a `URLSession` from `makeSession()` and drive
/// responses via the static handlers. Set the relevant handler before the
/// request and clear all of them in tearDown.
final class MockURLProtocol: URLProtocol {
    // URLSession serialises protocol callbacks per task; the handler is set
    // before the request is started and cleared in tearDown. No real race.
    nonisolated(unsafe) static var handler: ((URLRequest) -> (HTTPURLResponse, Data))?
    // When set, the request fails at the transport layer with this error
    // (mirrors a connection refused / DNS failure / dropped socket). Takes
    // precedence over `handler` so the generator's catch path is exercised; nil
    // for a request passes that one on.
    nonisolated(unsafe) static var errorHandler: ((URLRequest) -> (any Error)?)?
    // When set, delivers a NON-HTTP `URLResponse` (takes precedence over
    // `handler`) so the generator's `response as? HTTPURLResponse` guard fails.
    nonisolated(unsafe) static var rawResponseHandler: ((URLRequest) -> (URLResponse, Data))?
    // When set, delivers the response + data but NEVER finishes loading —
    // simulates a stream that trickles/stalls forever (the struggling-LLM case),
    // so the generator's total-deadline can be exercised.
    nonisolated(unsafe) static var hangHandler: ((URLRequest) -> (HTTPURLResponse, Data))?
    // When set and it returns a status + location for a request, that request
    // is answered with a redirect instead of reaching `handler`. The follow-up
    // request carries every header of the original, as URLSession's HTTP
    // loader replays them, so only the session's redirect delegate can drop one.
    // The real loader drops `Authorization` itself on a redirect, so this hook
    // cannot stand in for the Bearer path.
    nonisolated(unsafe) static var redirectHandler: ((URLRequest) -> (status: Int, location: URL)?)?
    /// Runs between announcing a redirect and delivering the 3xx, so a test can
    /// stand in for the loader thread losing the CPU there.
    nonisolated(unsafe) static var redirectGapHandler: (() -> Void)?

    /// Delegate queue of every session from `makeSession()`, held by
    /// `redirect(to:status:)`.
    private static let delegateQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return queue
    }()

    /// A session whose redirects end as its task delegate decides, or are
    /// followed when the task has no delegate for them. A session built by hand
    /// does not have that guarantee: its delegate queue is not held, so a
    /// followed redirect can still report its own 3xx, and a redirect refused by
    /// a session-level delegate, which a `URLProtocol` cannot see, never gets a
    /// response.
    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        return URLSession(configuration: config, delegate: nil, delegateQueue: delegateQueue)
    }

    override static func canInit(with _: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        if let (status, location) = Self.redirectHandler?(request) {
            redirect(to: location, status: status)
            return
        }
        if let error = Self.errorHandler?(request) {
            client?.urlProtocol(self, didFailWithError: error)
            return
        }
        if let rawResponseHandler = Self.rawResponseHandler {
            let (response, data) = rawResponseHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        if let hangHandler = Self.hangHandler {
            let (response, data) = hangHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            // Intentionally never finish — the stream stalls; only a total
            // deadline (not the idle timeout) can end this.
            return
        }
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (response, data) = handler(request)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private func redirect(to location: URL, status: Int) {
        guard let response = HTTPURLResponse(
            url: request.url ?? location,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": location.absoluteString],
        ) else { return }
        var followUp = request
        followUp.url = location
        // The delegate decides whether the hop is followed, and nothing tells
        // this class the answer. So a task with such a delegate always gets the
        // 3xx: it is the final response of a refused hop, as with the HTTP
        // loader, and URLSession drops it for a followed one, but only if it
        // arrived before the delegate answered. After an accepted hop it would
        // still win over the follow-up load, which waits for this thread.
        // Holding the delegate queue keeps the question unanswered until the 3xx
        // is handed over.
        Self.delegateQueue.isSuspended = true
        defer { Self.delegateQueue.isSuspended = false }
        client?.urlProtocol(self, wasRedirectedTo: followUp, redirectResponse: response)
        Self.redirectGapHandler?()
        // Without one the hop is accepted at once, so the 3xx would be late.
        let decision = #selector((any URLSessionTaskDelegate)
            .urlSession(_:task:willPerformHTTPRedirection:newRequest:completionHandler:))
        guard task?.delegate?.responds(to: decision) == true else { return }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
}
