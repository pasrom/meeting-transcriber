import XCTest

/// Pins that a mocked redirect ends as the task delegate decided, or is followed
/// without one, however the loader thread is scheduled. Without that, a followed
/// redirect sometimes reported its own 3xx and failed tests of correct code on a
/// busy machine.
final class MockURLProtocolTests: XCTestCase {
    override func setUp() {
        super.setUp()
        MockURLProtocol.redirectHandler = { request in
            request.url?.path == "/target" ? nil : (302, Self.target)
        }
        MockURLProtocol.handler = { request in
            // swiftlint:disable:next force_unwrapping
            (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, Data())
        }
        // Long enough for the delegate to answer, if the mock lets it, before
        // the 3xx is delivered.
        MockURLProtocol.redirectGapHandler = { Thread.sleep(forTimeInterval: 0.1) }
    }

    override func tearDown() {
        MockURLProtocol.redirectHandler = nil
        MockURLProtocol.handler = nil
        MockURLProtocol.redirectGapHandler = nil
        super.tearDown()
    }

    func testFollowedRedirectReturnsTheTargetWhenTheLoaderThreadStalls() async throws {
        let response = try await load(delegate: RedirectDecider(follows: true))

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.url, Self.target)
    }

    func testRefusedRedirectReturnsTheRedirectWhenTheLoaderThreadStalls() async throws {
        let response = try await load(delegate: RedirectDecider(follows: false))

        XCTAssertEqual(response.statusCode, 302)
        XCTAssertEqual(response.url, Self.source)
    }

    func testRedirectWithoutADelegateIsFollowedWhenTheLoaderThreadStalls() async throws {
        let response = try await load(delegate: nil)

        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.url, Self.target)
    }

    private static let source = URL(string: "http://test.local/source")!
    private static let target = URL(string: "http://test.local/target")!

    private func load(delegate: RedirectDecider?) async throws -> HTTPURLResponse {
        // A 3xx that is never delivered fails here instead of after a minute.
        let request = URLRequest(url: Self.source, timeoutInterval: 2)
        let (_, response) = try await MockURLProtocol.makeSession().data(for: request, delegate: delegate)
        return try XCTUnwrap(response as? HTTPURLResponse)
    }
}

private final class RedirectDecider: NSObject, URLSessionTaskDelegate, Sendable {
    private let follows: Bool

    init(follows: Bool) {
        self.follows = follows
    }

    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest request: URLRequest,
        // The protocol requirement declares the handler escaping; without the
        // attribute this method would no longer satisfy it and never be called.
        // swiftlint:disable:next unneeded_escaping
        completionHandler: @escaping @Sendable (URLRequest?) -> Void,
    ) {
        completionHandler(follows ? request : nil)
    }
}
