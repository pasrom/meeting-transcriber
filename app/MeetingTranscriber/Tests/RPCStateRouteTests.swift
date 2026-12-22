@testable import Core

#if !APPSTORE
    @testable import Automation
    @testable import MeetingTranscriber
    import XCTest

    /// `GET /state` hands on the bytes the app encodes; the server knows nothing
    /// of their shape.
    @MainActor
    final class RPCStateRouteTests: XCTestCase {
        private let request = HTTPRequest(method: "GET", path: "/state", headers: ["authorization": "Bearer t"], body: Data())

        func testTheAppsServerAnswersWithTheAppsSnapshot() async throws {
            let suite = "RPCStateRouteTests-\(getpid())-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(DefaultsSuite.open(suite))
            defer { DefaultsSuite.remove(suite) }
            let state = try AppState(pipelineEnvironment: makeIsolatedPipelineEnvironment(), settings: AppSettings(defaults: defaults))
            let response = await state.buildDebugRPCServer(token: "t", tokenFile: nil).route(request)

            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(response.contentType, "application/json")
            XCTAssertEqual(response.body, try state.rpcStateSnapshot().jsonData())
        }

        func testASnapshotThatCannotBeEncodedIsAnEmptyBody() async {
            let server = DebugRPCServer(port: 0, token: "t") { throw CocoaError(.coderInvalidValue) }
            let response = await server.route(request)

            XCTAssertEqual(response.status, 200)
            XCTAssertTrue(response.body.isEmpty)
        }
    }
#endif
