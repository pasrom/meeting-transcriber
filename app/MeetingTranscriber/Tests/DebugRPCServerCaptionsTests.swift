#if !APPSTORE
    @testable import Automation
    @testable import MeetingTranscriber
    @testable import Pipeline
    import XCTest

    /// `/v1/captions` over a real socket: the status code each outcome maps to,
    /// and a body that is the status after the action.
    @MainActor
    final class DebugRPCServerCaptionsTests: XCTestCase {
        private static let token = "captions-token"
        private var server: DebugRPCServer?

        override func setUp() async throws {
            try await super.setUp()
            server = nil
        }

        override func tearDown() async throws {
            server?.stop()
            server = nil
            try await super.tearDown()
        }

        private func startServer(_ captions: CaptionsRPCActions) async throws -> URL {
            let server = DebugRPCServer(port: 0, token: Self.token, snapshot: { try RPCStateSnapshot.empty.jsonData() }, captions: captions)
            self.server = server
            server.start()
            for _ in 0 ..< 50 {
                if let port = server.boundPort, let url = URL(string: "http://127.0.0.1:\(port)/v1/captions") {
                    return url
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw XCTestError(.timeoutWhileWaiting)
        }

        private func post(_ body: String, to url: URL) async throws -> (CaptionsStatusDTO?, Int?) {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("Bearer \(Self.token)", forHTTPHeaderField: "Authorization")
            let (data, response) = try await URLSession.shared.upload(for: request, from: Data(body.utf8))
            return (try? JSONDecoder().decode(CaptionsStatusDTO.self, from: data), (response as? HTTPURLResponse)?.statusCode)
        }

        func testGetReturnsTheStatus() async throws {
            let on = CaptionsStatusDTO(
                on: true, capturing: true, waitingForRecording: false, paused: false, source: "com.example.player", includeMic: false,
                failure: nil, silenceHint: nil,
            )
            let url = try await startServer(CaptionsRPCActions { on })
            var request = URLRequest(url: url)
            request.setValue("Bearer \(Self.token)", forHTTPHeaderField: "Authorization")

            let (data, response) = try await URLSession.shared.data(for: request)

            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(try JSONDecoder().decode(CaptionsStatusDTO.self, from: data), on)
        }

        func testPostAnswersWithTheStateAfterTheAction() async throws {
            var on = false
            let url = try await startServer(CaptionsRPCActions(
                status: {
                    CaptionsStatusDTO(
                        on: on, capturing: on, waitingForRecording: false, paused: false, source: nil, includeMic: false,
                        failure: nil, silenceHint: nil,
                    )
                },
                control: { _ in
                    on = true
                    return .changed
                },
            ))

            let (status, code) = try await post(#"{"action":"start"}"#, to: url)

            XCTAssertEqual(code, 200)
            XCTAssertEqual(status?.on, true)
        }

        func testOutcomesMapToStatusCodes() async throws {
            for (outcome, expected) in [
                (CaptionsControlOutcome.unchanged, 200), (.refused, 412), (.failed, 503), (.superseded, 409),
            ] {
                // Typed local: a trailing closure would bind to `status`.
                let control: (CaptionsAction) -> CaptionsControlOutcome = { _ in outcome }
                let url = try await startServer(CaptionsRPCActions(control: control))
                let (_, code) = try await post(#"{"action":"toggle"}"#, to: url)
                XCTAssertEqual(code, expected, "\(outcome)")
                server?.stop()
            }
        }

        func testAnUnknownActionIsABadRequest() async throws {
            let url = try await startServer(CaptionsRPCActions())
            let (_, code) = try await post(#"{"action":"pause"}"#, to: url)
            XCTAssertEqual(code, 400)
        }
    }
#endif
