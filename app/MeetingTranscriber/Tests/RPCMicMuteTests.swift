#if !APPSTORE
    @testable import Automation
    @testable import MeetingTranscriber
    @testable import Pipeline
    import XCTest

    /// Exercise the production router and AppState wiring without binding a port.
    @MainActor
    final class RPCMicMuteTests: XCTestCase {
        private func request(_ method: String, body: String = "") -> HTTPRequest {
            HTTPRequest(
                method: method, path: "/v1/mic-mute",
                headers: ["authorization": "Bearer test-token"], body: Data(body.utf8),
            )
        }

        private func assertState(
            _ response: HTTPResponse, muted: Bool, status: Int = 200, canMute: Bool = true,
            file: StaticString = #filePath, line: UInt = #line,
        ) throws {
            XCTAssertEqual(response.status, status, file: file, line: line)
            let fields = try JSONDecoder().decode([String: Bool].self, from: response.body)
            XCTAssertEqual(fields, ["canMute": canMute, "muted": muted], file: file, line: line)
        }

        func testSettingMuteTwiceKeepsTheRecordingMuted() async throws {
            let state = try makeRPCTestState()
            let server = state.buildDebugRPCServer(token: "test-token", tokenFile: nil)
            let (loop, recorder) = makeTestWatchLoop()
            recorder.canMuteMic = true
            state.watching.watchLoop = loop
            try await loop.startManualRecording(pid: getpid(), appName: "Example", title: "Test")
            defer { loop.stop() }

            try await assertState(server.route(request("GET")), muted: false)
            for _ in 0 ..< 2 {
                let response = await server.route(request("POST", body: #"{"muted":true}"#))
                try assertState(response, muted: true)
                XCTAssertTrue(recorder.isMicMuted)
                XCTAssertTrue(state.isMicMuted)
            }
            XCTAssertEqual(recorder.setMicMutedCallCount, 1)
            try await assertState(server.route(request("GET")), muted: true)
            let unmuted = await server.route(request("POST", body: #"{"muted":false}"#))
            try assertState(unmuted, muted: false)
            XCTAssertFalse(recorder.isMicMuted)

            state.micMuteToggle?()
            try await assertState(server.route(request("GET")), muted: true)
        }

        /// A duration cap stops the recorder while the call continues. An
        /// unmute during the gap must be retried on the next recording.
        func testMuteCarriesAcrossTheDurationCapUntilTheClientRetries() async throws {
            let state = try makeRPCTestState()
            let server = state.buildDebugRPCServer(token: "test-token", tokenFile: nil)
            let meeting = makeTestMeeting(pid: getpid())
            let clock = TestClock()
            let first = makeMockRecorder()
            let second = makeMockRecorder()
            first.canMuteMic = true
            second.canMuteMic = true
            let read = request("GET")
            let mute = request("POST", body: #"{"muted":true}"#)
            let unmute = request("POST", body: #"{"muted":false}"#)
            let loop = WatchLoop(
                detector: FixedMeetingDetector(meeting),
                recorderFactory: { first.stopCalled ? second : first },
                pollInterval: 2, maxDuration: 1,
                nowProvider: { clock.now },
                sleepProvider: { interval in
                    // One poll per recording. Advance past the cap only after
                    // the client has seen the active recorder.
                    if first.stopCalled {
                        try await self.assertState(server.route(read), muted: true)
                        try await self.assertState(server.route(unmute), muted: false)
                    } else {
                        try await self.assertState(server.route(mute), muted: true)
                    }
                    await clock.sleep(for: interval)
                },
            )
            state.watching.watchLoop = loop
            defer { loop.stop() }

            let end = try await loop.handleMeeting(meeting)
            XCTAssertEqual(end, .maxDurationReached)
            try await assertState(server.route(read), muted: false, canMute: false)
            try await assertState(server.route(unmute), muted: false, status: 409, canMute: false)

            _ = try await loop.handleMeeting(meeting)
            XCTAssertTrue(second.startedMicMuted)
            XCTAssertEqual(second.setMicMutedCallCount, 1)
        }

        func testIdleRequestDoesNotMuteTheNextRecording() async throws {
            let state = try makeRPCTestState()
            let server = state.buildDebugRPCServer(token: "test-token", tokenFile: nil)
            try await assertState(server.route(request("GET")), muted: false, canMute: false)
            let response = await server.route(request("POST", body: #"{"muted":true}"#))
            try assertState(response, muted: false, status: 409, canMute: false)

            let (loop, recorder) = makeTestWatchLoop()
            recorder.canMuteMic = true
            state.watching.watchLoop = loop
            try await loop.startMicrophoneRecording()
            defer { loop.stop() }

            try await assertState(server.route(request("GET")), muted: false)
        }

        func testRecordingWithoutAMicrophoneRefusesMute() async throws {
            let state = try makeRPCTestState()
            let server = state.buildDebugRPCServer(token: "test-token", tokenFile: nil)
            let (loop, recorder) = makeTestWatchLoop(noMic: true)
            state.watching.watchLoop = loop
            try await loop.startManualRecording(pid: getpid(), appName: "Example", title: "Test")
            defer { loop.stop() }

            let response = await server.route(request("POST", body: #"{"muted":true}"#))
            try assertState(response, muted: false, status: 409, canMute: false)
            XCTAssertFalse(recorder.isMicMuted)
        }

        func testRejectsInvalidWritesBeforeTheyReachTheRecorder() async {
            let reject: (MicMuteAction) -> MicMuteStatusDTO = { _ in
                XCTFail("Invalid request reached the recorder")
                return .unavailable
            }
            let server = DebugRPCServer(
                port: 0, token: "test-token", snapshot: { try RPCStateSnapshot.empty.jsonData() }, micMute: reject,
            )
            for body in ["", "{}", #"{"muted":"false"}"#, #"{"muted":1}"#, #"{"muted":null}"#] {
                let response = await server.route(request("POST", body: body))
                XCTAssertEqual(response.status, 400)
            }
            let unauthenticated = HTTPRequest(method: "POST", path: "/v1/mic-mute", body: Data(#"{"muted":true}"#.utf8))
            let response = await server.route(unauthenticated)
            XCTAssertEqual(response.status, 401)
        }

        func testUnappliedWriteReturnsTheActualState() async throws {
            let unchanged: (MicMuteAction) -> MicMuteStatusDTO = { _ in MicMuteStatusDTO(canMute: true, muted: false) }
            let server = DebugRPCServer(
                port: 0, token: "test-token", snapshot: { try RPCStateSnapshot.empty.jsonData() }, micMute: unchanged,
            )
            let response = await server.route(request("POST", body: #"{"muted":true}"#))
            try assertState(response, muted: false, status: 503)
        }
    }
#endif
