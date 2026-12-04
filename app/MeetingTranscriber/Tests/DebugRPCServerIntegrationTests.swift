// swiftlint:disable file_length
@testable import Core

#if !APPSTORE
    @testable import Automation
    @testable import MeetingTranscriber
    import Network
    @testable import Pipeline
    @testable import SpeechProcessing
    import XCTest

    /// Real socket roundtrips: build a server, hit it via URLSession on the
    /// OS-assigned port, assert the response. Catches what the unit tests
    /// can't — actual NWListener wiring, header bytes on the wire, the
    /// receive() loop's framing logic.
    @MainActor
    // swiftlint:disable:next attributes type_body_length
    final class DebugRPCServerIntegrationTests: XCTestCase {
        private static let testToken = "integration-token-deadbeef"
        private var server: DebugRPCServer?

        override func setUp() async throws {
            try await super.setUp()
            server = nil
        }

        override func tearDown() async throws {
            // Listener cancellation is fire-and-forget, but no wait is needed
            // for it: every server here binds port 0 and gets a fresh port from
            // the OS, and the tests that rebind a specific port take it from a
            // port-0 server of their own and poll until the rebind serves. A
            // listener still winding down from the previous test holds only its
            // own port, which no later test asks for.
            server = nil
            try await super.tearDown()
        }

        // MARK: - Setup

        private func startServer(
            snapshot: RPCStateSnapshot = .empty,
            // NB: keep after `enqueueFile` — Swift's forward-scan binds an
            // unlabeled trailing closure to the FIRST function-type param, and
            // the enqueueFile tests rely on that being enqueueFile.
            enqueueFile: @escaping (URL) -> Bool = { _ in false },
            confirmBrowserConsent: @escaping (Bool) -> Bool = { _ in false },
            enqueueFiles: @escaping ([URL]) -> Int = { _ in 0 },
            enqueueReturningIDs: @escaping ([URL]) -> [UUID] = { _ in [] },
            jobStatus: @escaping (UUID) -> JobStatusDTO? = { _ in nil },
            namingStatus: @escaping (UUID) -> NamingStatusDTO? = { _ in nil },
            confirmNaming: @escaping (UUID, [String: String]) -> Bool = { _, _ in false },
            skipJobNaming: @escaping (UUID) -> Bool = { _ in false },
            transcribe: @escaping BlockingTranscribe = { _, _, _ in .noFile },
            watchStatus: @escaping () -> WatchStatusDTO = { .notWatching },
            watchControl: @escaping (WatchAction) async -> WatchControlOutcome = { _ in .failed },
            recordStatus: @escaping () -> RecordStatusDTO = { .notRecording },
            recordControl: @escaping (RecordAction) async -> RecordControlOutcome = { _ in .failed },
        ) async throws -> URL {
            let server = DebugRPCServer(
                port: 0,
                token: Self.testToken,
                snapshot: { try snapshot.jsonData() },
                confirmBrowserConsent: confirmBrowserConsent,
                enqueueFile: enqueueFile,
                enqueueFiles: enqueueFiles,
                enqueueReturningIDs: enqueueReturningIDs,
                jobStatus: jobStatus,
                namingStatus: namingStatus,
                confirmNaming: confirmNaming,
                skipJobNaming: skipJobNaming,
                transcribe: transcribe,
                watchStatus: watchStatus,
                watchControl: watchControl,
                recordStatus: recordStatus,
                recordControl: recordControl,
            )
            self.server = server
            server.start()
            // Wait for the listener's stateUpdateHandler to populate boundPort.
            for _ in 0 ..< 50 {
                if let port = server.boundPort,
                   let url = URL(string: "http://127.0.0.1:\(port)") {
                    return url
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw XCTestError(.timeoutWhileWaiting)
        }

        private func request(_ method: String, _ url: URL, headers: [String: String] = [:]) -> URLRequest {
            var req = URLRequest(url: url)
            req.httpMethod = method
            for (k, v) in headers {
                req.setValue(v, forHTTPHeaderField: k)
            }
            return req
        }

        private var authHeader: [String: String] {
            ["Authorization": "Bearer \(Self.testToken)"]
        }

        // MARK: - Tests

        func testFinishedJobsUsesTheAppQueueAndTerminalStore() async throws {
            let app = try makeIsolatedAppState()
            let store = app.pipeline.terminalJobStore
            let queue = app.pipeline.queue
            var held = PipelineJob(meetingTitle: "Held", appName: "Recorder", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0)
            held.state = .done
            held.notesFailure = .claudeSignedOut
            held.transcriptPath = URL(fileURLWithPath: "/out/held.txt")
            held.finishedAt = "2026-11-28T00:00:00.000Z"
            queue.insertJobForTesting(held)

            var failed = PipelineJob(meetingTitle: "Failed", appName: "Recorder", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0)
            failed.state = .error
            failed.error = "Failed"
            failed.finishedAt = "2026-11-28T12:00:00.000Z"
            queue.insertJobForTesting(failed)

            var legacyQueued = PipelineJob(
                meetingTitle: "Legacy Queued", appName: "Recorder", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0,
            )
            legacyQueued.state = .error
            queue.insertJobForTesting(legacyQueued)

            store.record(JobStatusDTO(
                jobID: UUID().uuidString, state: .done, meetingTitle: "Newest",
                transcriptPath: nil, protocolPath: nil, error: nil, warnings: [],
                finishedAt: "2026-11-29T00:00:00.000Z",
            ))
            var older = PipelineJob(meetingTitle: "Older", appName: "Recorder", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0)
            older.state = .done
            older.finishedAt = "2026-11-27T00:00:00.000Z"
            store.record(JobStatusDTO(job: older))
            older.warnings = ["Updated in the queue"]
            queue.insertJobForTesting(older)

            var retrying = PipelineJob(meetingTitle: "Retrying", appName: "Recorder", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0)
            retrying.state = .done
            store.record(JobStatusDTO(job: retrying))
            retrying.state = .waiting
            queue.insertJobForTesting(retrying)
            for title in ["Legacy A", "Legacy B"] {
                store.record(JobStatusDTO(
                    jobID: UUID().uuidString, state: .error, meetingTitle: title,
                    transcriptPath: nil, protocolPath: nil, error: "Failed", warnings: [],
                ))
            }

            let server = app.buildDebugRPCServer(token: Self.testToken, tokenFile: nil)
            let response = await server.route(HTTPRequest(
                method: "GET", path: "/v1/jobs", headers: ["authorization": "Bearer \(Self.testToken)"],
            ))

            XCTAssertEqual(response.status, 200)
            let payload = try JSONDecoder().decode([String: [JobStatusDTO]].self, from: response.body)
            let jobs = try XCTUnwrap(payload["jobs"])
            XCTAssertEqual(jobs.map(\.meetingTitle), ["Newest", "Failed", "Held", "Older", "Legacy A", "Legacy B", "Legacy Queued"])
            XCTAssertEqual(jobs.first { $0.jobID == older.id.uuidString }?.warnings, ["Updated in the queue"])
        }

        func testHealthzRoundtripWithAuth() async throws {
            let base = try await startServer()
            let (data, response) = try await URLSession.shared.data(
                for: request("GET", base.appendingPathComponent("healthz"), headers: authHeader),
            )
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(String(data: data, encoding: .utf8), "ok\n")
        }

        func testMissingAuthReturns401() async throws {
            let base = try await startServer()
            let (_, response) = try await URLSession.shared.data(
                for: request("GET", base.appendingPathComponent("healthz")),
            )
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 401)
        }

        func testBrowserOriginReturns403() async throws {
            let base = try await startServer()
            var headers = authHeader
            headers["Origin"] = "http://evil.example"
            let (_, response) = try await URLSession.shared.data(
                for: request("GET", base.appendingPathComponent("healthz"), headers: headers),
            )
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 403)
        }

        func testNullOriginReturns403() async throws {
            // file://, data: and sandboxed-iframe pages send `Origin: null`.
            let base = try await startServer()
            var headers = authHeader
            headers["Origin"] = "null"
            let (_, response) = try await URLSession.shared.data(
                for: request("GET", base.appendingPathComponent("healthz"), headers: headers),
            )
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 403)
        }

        func testStateReturnsValidJSON() async throws {
            let snapshot = RPCStateSnapshot(
                pipeline: .init(isProcessing: true, activeJobCount: 2, waitingJobCount: 0, pendingNamingJobCount: 1),
                speakerDB: .init(count: 7, recentNames: ["Alice"], knownSpeakerNames: ["Alice"]),
                pendingNamingJobs: [],
            )
            let base = try await startServer(snapshot: snapshot)
            let (data, response) = try await URLSession.shared.data(
                for: request("GET", base.appendingPathComponent("state"), headers: authHeader),
            )
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let decoded = try JSONDecoder().decode(RPCStateSnapshot.self, from: data)
            XCTAssertEqual(decoded.pipeline.activeJobCount, 2)
            XCTAssertEqual(decoded.speakerDB.count, 7)
        }

        /// End-to-end wire check for the notification ring buffer: post through
        /// the production notifier chokepoint, project it through the REAL
        /// `AppState.rpcStateSnapshot()` (injected notifier, no re-implemented
        /// mapping), and assert the `{title, body, postedAt, posted}` rows
        /// come back over a real socket in chronological order. A fresh
        /// `NotificationManager` (not `.shared`) keeps the buffer isolated.
        func testStateExposesPostedNotifications() async throws {
            let manager = NotificationManager()
            let suite = "DebugRPCServerIntegrationTests-\(getpid())-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(DefaultsSuite.open(suite))
            defer { DefaultsSuite.remove(suite) }
            let state = try AppState(pipelineEnvironment: makeIsolatedPipelineEnvironment(), settings: AppSettings(defaults: defaults), notifier: manager)
            defer { state.liveCaptions.clear() }
            manager.notify(title: "Meeting Detected", body: "Recording: Standup (Teams)")
            manager.notify(title: "Silent Recording", body: "Both channels silent")

            let base = try await startServer(snapshot: state.rpcStateSnapshot())
            let (data, response) = try await URLSession.shared.data(
                for: request("GET", base.appendingPathComponent("state"), headers: authHeader),
            )

            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let decoded = try JSONDecoder().decode(RPCStateSnapshot.self, from: data)
            XCTAssertEqual(decoded.notifications.map(\.title), ["Meeting Detected", "Silent Recording"])
            XCTAssertEqual(decoded.notifications.map(\.body), ["Recording: Standup (Teams)", "Both channels silent"])
            // Test host has no app bundle, so the delivery guard fails: the wire
            // must report the entries as NOT posted.
            XCTAssertEqual(decoded.notifications.map(\.posted), [false, false])
            let first = try XCTUnwrap(decoded.notifications.first)
            XCTAssertNotNil(
                ISO8601DateFormatter().date(from: first.postedAt),
                "postedAt should be ISO-8601, got \(first.postedAt)",
            )
        }

        /// End-to-end wire check for the effective-settings readback: build an
        /// AppState on an isolated settings suite, tweak a few values across
        /// sub-objects, project through the REAL `AppState.rpcStateSnapshot()`,
        /// and assert `GET /state.settings` returns them over a real socket.
        /// This is the surface E2E drivers use to confirm a blind `defaults
        /// write` actually took effect (`defaults read` is unreliable for the
        /// dev bundle's container-plist redirect).
        func testStateExposesEffectiveSettings() async throws {
            let suite = "DebugRPCServerIntegrationTests-\(getpid())-\(UUID().uuidString)"
            let defaults = try XCTUnwrap(DefaultsSuite.open(suite))
            defer { DefaultsSuite.remove(suite) }
            let settings = AppSettings(defaults: defaults)
            settings.recordOnly = true
            settings.transcriptionEngine = .parakeet
            settings.speakerRange = SpeakerCountRange(min: 4, max: 9)
            settings.diarizerMode = .sortformer
            // Deliberately NOT liveTranscriptionEnabled: with it on,
            // AppState.init's prewarm builds the real live-transcription
            // controller and kicks off actual CoreML/VAD model loads (network
            // download on a cold CI runner) in an unawaited background Task.
            settings.vadEnabled = true
            let state = try AppState(pipelineEnvironment: makeIsolatedPipelineEnvironment(), settings: settings)
            defer { state.liveCaptions.clear() }

            let base = try await startServer(snapshot: state.rpcStateSnapshot())
            let (data, response) = try await URLSession.shared.data(
                for: request("GET", base.appendingPathComponent("state"), headers: authHeader),
            )

            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let decoded = try JSONDecoder().decode(RPCStateSnapshot.self, from: data)
            XCTAssertTrue(decoded.settings.recording.recordOnly)
            XCTAssertTrue(decoded.settings.diarization.vadEnabled)
            XCTAssertEqual(decoded.settings.transcription.engine, "parakeet")
            XCTAssertEqual(decoded.settings.diarization.minSpeakers, 4)
            XCTAssertEqual(decoded.settings.diarization.maxSpeakers, 9)
            XCTAssertEqual(decoded.settings.diarization.mode, "sortformer")
        }

        func testMetricsReturnsLiveResourceSnapshot() async throws {
            let base = try await startServer()
            let (data, response) = try await URLSession.shared.data(
                for: request("GET", base.appendingPathComponent("metrics"), headers: authHeader),
            )
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(
                (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type"),
                "application/json",
            )
            let decoded = try JSONDecoder().decode(RPCResourceMetrics.self, from: data)
            XCTAssertEqual(decoded.pid, getpid())
            XCTAssertGreaterThan(decoded.cpuUserSeconds + decoded.cpuSystemSeconds, 0)
            XCTAssertGreaterThan(decoded.physFootprintBytes, 0)
        }

        func testOpenSettingsReturns200() async throws {
            // The notification fires into a test process with no SwiftUI
            // scenes, so it's a no-op; we only verify the route plumbs through
            // and the response is well-formed.
            let base = try await startServer()
            let (data, response) = try await URLSession.shared.data(
                for: request("POST", base.appendingPathComponent("action/openSettings"), headers: authHeader),
            )
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(String(data: data, encoding: .utf8), "ok\n")
        }

        func testUnknownPathReturns404() async throws {
            let base = try await startServer()
            let (_, response) = try await URLSession.shared.data(
                for: request("GET", base.appendingPathComponent("nope"), headers: authHeader),
            )
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 404)
        }

        func testScreenshotIdleReturns503() async throws {
            // No SwiftUI scene → no window meets minWindowAreaPx → 503.
            let base = try await startServer()
            let (_, response) = try await URLSession.shared.data(
                for: request("GET", base.appendingPathComponent("screenshot"), headers: authHeader),
            )
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 503)
        }

        // MARK: - /action/confirmBrowserConsent (issue #503)

        func testConfirmBrowserConsentUndecodableBodyReturns400() async throws {
            let base = try await startServer()
            var req = request("POST", base.appendingPathComponent("action/confirmBrowserConsent"), headers: authHeader)
            req.httpBody = Data("{}".utf8) // missing "granted"
            let (_, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 400)
        }

        func testConfirmBrowserConsentNoParkedPromptReturnsResolvedFalse() async throws {
            // Closure returns false (nothing parked) → 200 {"resolved":false} so
            // the driver keeps polling until a prompt actually parks.
            let noPrompt: (Bool) -> Bool = { _ in false }
            let base = try await startServer(confirmBrowserConsent: noPrompt)
            var req = request("POST", base.appendingPathComponent("action/confirmBrowserConsent"), headers: authHeader)
            req.httpBody = Data(#"{"granted":true}"#.utf8)
            let (data, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(String(data: data, encoding: .utf8), #"{"resolved":false}"#)
        }

        func testConfirmBrowserConsentResolvesAndForwardsGranted() async throws {
            // Records each granted value the closure sees, as an array so the box
            // holds a non-optional Bool and "not yet called" is just empty.
            actor GrantBox {
                private(set) var grants: [Bool] = []
                func record(_ granted: Bool) {
                    grants.append(granted)
                }
            }
            let box = GrantBox()
            let confirm: (Bool) -> Bool = { granted in
                Task { await box.record(granted) }
                return true
            }
            let base = try await startServer(confirmBrowserConsent: confirm)
            var req = request("POST", base.appendingPathComponent("action/confirmBrowserConsent"), headers: authHeader)
            req.httpBody = Data(#"{"granted":true}"#.utf8)
            let (data, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(String(data: data, encoding: .utf8), #"{"resolved":true}"#)

            var grants: [Bool] = []
            for _ in 0 ..< 20 {
                grants = await box.grants
                if !grants.isEmpty { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(grants, [true], "the posted granted value must reach the closure")
        }

        // MARK: - /action/enqueueFile

        func testEnqueueFileMissingPathReturns400() async throws {
            let base = try await startServer()
            var req = request("POST", base.appendingPathComponent("action/enqueueFile"), headers: authHeader)
            req.httpBody = Data("{}".utf8)
            let (_, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 400)
        }

        func testEnqueueFileNonexistentPathReturns400() async throws {
            // Closure returns false → RPC layer translates to 400.
            let base = try await startServer { _ in false }
            var req = request("POST", base.appendingPathComponent("action/enqueueFile"), headers: authHeader)
            req.httpBody = Data(#"{"path":"/tmp/definitely-does-not-exist-\#(UUID().uuidString).wav"}"#.utf8)
            let (_, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 400)
        }

        func testEnqueueFileValidPathReturns200AndInvokesClosure() async throws {
            // Temp file the closure can `fileExists`-check if it chooses to.
            let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("rpc-enqueue-\(UUID().uuidString).wav")
            FileManager.default.createFile(atPath: tmp.path, contents: Data("RIFF".utf8))
            defer { try? FileManager.default.removeItem(at: tmp) }

            // Use an actor-isolated box so we can observe from the test body
            // without sharing mutable state across the closure boundary.
            actor InvocationBox {
                var receivedPath: String?
                func record(_ p: String) {
                    receivedPath = p
                }
            }
            let box = InvocationBox()
            let base = try await startServer { url in
                Task { await box.record(url.path) }
                return true
            }

            var req = request("POST", base.appendingPathComponent("action/enqueueFile"), headers: authHeader)
            req.httpBody = Data(#"{"path":"\#(tmp.path)"}"#.utf8)
            let (_, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)

            // Closure dispatches into a Task — poll instead of a fixed sleep
            // so a slow lane (sanitizers ~7.5 min) doesn't flake on a tight
            // 50 ms budget. Worst-case wall is still 500 ms.
            var received: String?
            for _ in 0 ..< 20 {
                received = await box.receivedPath
                if received != nil { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(received, tmp.path)
        }

        // MARK: - /action/enqueueFiles (paired import)

        func testEnqueueFilesMissingPathsReturns400() async throws {
            let base = try await startServer()
            var req = request("POST", base.appendingPathComponent("action/enqueueFiles"), headers: authHeader)
            req.httpBody = Data("{}".utf8)
            let (_, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 400)
        }

        func testEnqueueFilesEmptyArrayReturns400() async throws {
            let base = try await startServer()
            var req = request("POST", base.appendingPathComponent("action/enqueueFiles"), headers: authHeader)
            req.httpBody = Data(#"{"paths":[]}"#.utf8)
            let (_, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 400)
        }

        func testEnqueueFilesValidPathsReturns200WithCount() async throws {
            let tmpA = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("rpc-files-a-\(UUID().uuidString).wav")
            let tmpB = URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("rpc-files-b-\(UUID().uuidString).wav")
            FileManager.default.createFile(atPath: tmpA.path, contents: Data("RIFF".utf8))
            FileManager.default.createFile(atPath: tmpB.path, contents: Data("RIFF".utf8))
            defer {
                try? FileManager.default.removeItem(at: tmpA)
                try? FileManager.default.removeItem(at: tmpB)
            }

            actor CountBox {
                var receivedCount: Int = 0
                func record(_ n: Int) {
                    receivedCount = n
                }
            }
            let box = CountBox()
            // Explicit param to disambiguate from `enqueueFile: (URL) -> Bool`
            // (trailing-closure would bind to the wrong overload).
            let multi: ([URL]) -> Int = { urls in
                Task { await box.record(urls.count) }
                return urls.count
            }
            let base = try await startServer(enqueueFiles: multi)

            var req = request("POST", base.appendingPathComponent("action/enqueueFiles"), headers: authHeader)
            req.httpBody = Data(#"{"paths":["\#(tmpA.path)","\#(tmpB.path)"]}"#.utf8)
            let (data, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)

            let body = try XCTUnwrap(String(data: data, encoding: .utf8))
            XCTAssertEqual(body, #"{"enqueued":2}"#)

            var received = 0
            for _ in 0 ..< 20 {
                received = await box.receivedCount
                if received > 0 { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(received, 2)
        }

        // MARK: - Listener lifecycle: don't-break-the-survivor + no leak on drop

        /// Construct + start a server pinned to a specific port and wait until it
        /// reports `boundPort`. Caller owns the returned strong ref (so the leak
        /// test can drop it deliberately). Does NOT store into `self.server`.
        private func startServerPinned(port: UInt16) async throws -> DebugRPCServer {
            let server = DebugRPCServer(port: port, token: Self.testToken) { try RPCStateSnapshot.empty.jsonData() }
            server.start()
            for _ in 0 ..< 50 {
                if server.boundPort != nil { return server }
                try await Task.sleep(for: .milliseconds(20))
            }
            throw XCTestError(.timeoutWhileWaiting)
        }

        private func healthzStatus(port: UInt16) async -> Int? {
            guard let url = URL(string: "http://127.0.0.1:\(port)/healthz") else { return nil }
            var req = URLRequest(url: url)
            req.timeoutInterval = 2
            req.setValue("Bearer \(Self.testToken)", forHTTPHeaderField: "Authorization")
            guard let (_, response) = try? await URLSession.shared.data(for: req) else { return nil }
            return (response as? HTTPURLResponse)?.statusCode
        }

        /// A second server whose bind collides with a live server must NOT damage
        /// the survivor: server A keeps serving after server B's bind fails. Pins
        /// the controller's reference-overwrite hazard at the socket layer — a
        /// doomed instance #2 may never disturb the live instance #1.
        func testCollidingSecondServerDoesNotBreakSurvivor() async throws {
            let serverA = try await startServerPinned(port: 0)
            let portA = try XCTUnwrap(serverA.boundPort)
            let before = await healthzStatus(port: portA)
            XCTAssertEqual(before, 200, "server A should serve before the collision")

            // B pinned to A's port → its bind fails (Address already in use). The
            // failure path must confine itself to B's own listener.
            let serverB = DebugRPCServer(port: portA, token: Self.testToken) { try RPCStateSnapshot.empty.jsonData() }
            serverB.start()

            // Re-assert the survivor invariant repeatedly instead of sleeping a
            // fixed interval (CI-flaky on a loaded runner). B can never reach
            // `.ready` while A holds the port, so `boundPort` stays nil throughout;
            // A must answer 200 on every probe, so a transient mid-failure
            // regression surfaces, not just the end state. ~10 probes (each a real
            // healthz roundtrip + 50 ms step) span well past B's async bind-fail.
            for _ in 0 ..< 10 {
                let aStatus = await healthzStatus(port: portA)
                XCTAssertEqual(aStatus, 200, "server A must keep serving while B's bind fails")
                XCTAssertNil(serverB.boundPort, "B's colliding bind must never reach .ready")
                try await Task.sleep(for: .milliseconds(50))
            }

            serverA.stop()
            serverB.stop()
        }

        /// The wedge: a started server dropped WITHOUT `stop()` (the controller
        /// overwriting `self.server` with a fresh instance dealloc'd #1) must not
        /// leave its listener squatting the port. With the old `listener →
        /// stateUpdateHandler → listener` self-cycle the listener outlived the
        /// dealloc'd server, kept the LISTEN socket, and accepted connections that
        /// `self?` (now nil) never serviced. We assert the inverse: after dropping
        /// the only strong ref, a FRESH server can bind the same port and serve.
        func testDroppingServerWithoutStopReleasesPort() async throws {
            var first: DebugRPCServer? = try await startServerPinned(port: 0)
            let port = try XCTUnwrap(first?.boundPort)
            let firstStatus = await healthzStatus(port: port)
            XCTAssertEqual(firstStatus, 200, "first server should serve")

            // Drop the only strong reference WITHOUT stop() — models the controller
            // overwriting `self.server`. ARC must reclaim the listener (no cycle).
            first = nil

            // Poll the observable end-condition — a FRESH server can bind + serve
            // the same port — instead of a fixed sleep waiting for dealloc+cancel
            // to settle (CI-flaky on a loaded runner). Each attempt waits for the
            // candidate to reach `.ready` (or times out) before retrying; if the
            // old listener leaked and squatted the socket, every attempt fails and
            // the loop exhausts its ~5 s budget. The successful candidate is kept
            // and stopped once; failed candidates are released between attempts.
            var served = false
            for _ in 0 ..< 25 {
                if let candidate = try? await startServerPinned(port: port) {
                    let status = await healthzStatus(port: port)
                    candidate.stop()
                    if status == 200 {
                        served = true
                        break
                    }
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            XCTAssertTrue(
                served,
                "a fresh server must bind + serve the port the dropped one held",
            )
        }

        // MARK: - /v1/jobs

        func testV1JobStatusReturnsJSON() async throws {
            let id = UUID()
            let dto = JobStatusDTO(
                jobID: id.uuidString, state: .done, meetingTitle: "Synced Call",
                transcriptPath: "/out/call.txt", protocolPath: "/out/call.md",
                error: nil, warnings: ["Mic track diarization failed"],
            )
            let lookup: (UUID) -> JobStatusDTO? = { $0 == id ? dto : nil }
            let base = try await startServer(jobStatus: lookup)

            let (data, response) = try await URLSession.shared.data(
                for: request("GET", base.appendingPathComponent("v1/jobs/\(id.uuidString)"), headers: authHeader),
            )
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let decoded = try JSONDecoder().decode(JobStatusDTO.self, from: data)
            XCTAssertEqual(decoded.state, .done)
            XCTAssertEqual(decoded.transcriptPath, "/out/call.txt")
            XCTAssertEqual(decoded.protocolPath, "/out/call.md")
            // Also exercises the full status contract round-trip (error + warnings),
            // which the live job-status response carries.
            XCTAssertNil(decoded.error)
            XCTAssertEqual(decoded.warnings, ["Mic track diarization failed"])
        }

        func testV1JobStatusUnknownIDReturns404() async throws {
            // Default jobStatus closure already returns nil for every ID.
            let base = try await startServer()
            let (_, response) = try await URLSession.shared.data(
                for: request("GET", base.appendingPathComponent("v1/jobs/\(UUID().uuidString)"), headers: authHeader),
            )
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 404)
        }

        func testV1JobStatusIgnoresQueryString() async throws {
            let id = UUID()
            let dto = JobStatusDTO(
                jobID: id.uuidString, state: .done, meetingTitle: "Q",
                transcriptPath: nil, protocolPath: nil, error: nil, warnings: [],
            )
            let lookup: (UUID) -> JobStatusDTO? = { $0 == id ? dto : nil }
            let base = try await startServer(jobStatus: lookup)

            let url = try XCTUnwrap(URL(string: "\(base.absoluteString)/v1/jobs/\(id.uuidString)?wait=1"))
            let (_, response) = try await URLSession.shared.data(for: request("GET", url, headers: authHeader))
            XCTAssertEqual(
                (response as? HTTPURLResponse)?.statusCode, 200,
                "A query string must not turn a valid job ID into a 404",
            )
        }

        func testV1JobStatusMalformedIDReturns404() async throws {
            let base = try await startServer()
            let (_, response) = try await URLSession.shared.data(
                for: request("GET", base.appendingPathComponent("v1/jobs/not-a-uuid"), headers: authHeader),
            )
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 404)
        }

        func testV1EnqueueReturnsJobIDs() async throws {
            struct EnqueueResult: Decodable { let jobIDs: [String] }
            let ids = [UUID(), UUID()]
            let enqueue: ([URL]) -> [UUID] = { _ in ids }
            let base = try await startServer(enqueueReturningIDs: enqueue)

            var req = request("POST", base.appendingPathComponent("v1/jobs"), headers: authHeader)
            req.httpBody = Data(#"{"paths":["/inbox/a.wav","/inbox/b.wav"]}"#.utf8)
            let (data, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))

            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let decoded = try JSONDecoder().decode(EnqueueResult.self, from: data)
            XCTAssertEqual(decoded.jobIDs, ids.map(\.uuidString))
        }

        func testV1EnqueueEmptyPathsReturns400() async throws {
            let base = try await startServer()
            var req = request("POST", base.appendingPathComponent("v1/jobs"), headers: authHeader)
            req.httpBody = Data(#"{"paths":[]}"#.utf8)
            let (_, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 400)
        }

        // MARK: - /v1/jobs/<id>/naming

        func testV1NamingStatusReturnsJSON() async throws {
            let id = UUID()
            let dto = NamingStatusDTO(
                jobID: id.uuidString, meetingTitle: "Q3 Sync",
                speakers: [.init(label: "Speaker 1", suggested: "Speaker A", speakingSeconds: 42)],
                participants: ["Alice"],
            )
            let lookup: (UUID) -> NamingStatusDTO? = { $0 == id ? dto : nil }
            let base = try await startServer(namingStatus: lookup)

            let url = base.appendingPathComponent("v1/jobs/\(id.uuidString)/naming")
            let (data, response) = try await URLSession.shared.data(for: request("GET", url, headers: authHeader))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let decoded = try JSONDecoder().decode(NamingStatusDTO.self, from: data)
            XCTAssertEqual(decoded.jobID, id.uuidString)
            XCTAssertEqual(decoded.meetingTitle, "Q3 Sync")
            XCTAssertEqual(decoded.participants, ["Alice"])
            XCTAssertEqual(decoded.speakers.first?.label, "Speaker 1")
            XCTAssertEqual(decoded.speakers.first?.suggested, "Speaker A")
            XCTAssertEqual(decoded.speakers.first?.speakingSeconds, 42)
        }

        func testV1NamingStatusUnknownReturns404() async throws {
            let base = try await startServer()
            let url = base.appendingPathComponent("v1/jobs/\(UUID().uuidString)/naming")
            let (_, response) = try await URLSession.shared.data(for: request("GET", url, headers: authHeader))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 404)
        }

        func testV1ConfirmNamingForwardsMappingAndReturns200() async throws {
            let id = UUID()
            actor MappingBox {
                private(set) var received: [String: String] = [:]
                func record(_ m: [String: String]) {
                    received = m
                }
            }
            let box = MappingBox()
            let confirm: (UUID, [String: String]) -> Bool = { jobID, m in
                guard jobID == id else { return false }
                Task { await box.record(m) }
                return true
            }
            let base = try await startServer(confirmNaming: confirm)

            var req = request("POST", base.appendingPathComponent("v1/jobs/\(id.uuidString)/naming"), headers: authHeader)
            req.httpBody = Data(#"{"mapping":{"Speaker 1":"Speaker A"}}"#.utf8)
            let (_, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)

            var received: [String: String] = [:]
            for _ in 0 ..< 20 {
                received = await box.received
                if !received.isEmpty { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            XCTAssertEqual(received, ["Speaker 1": "Speaker A"])
        }

        func testV1ConfirmNamingUnknownReturns404() async throws {
            // Default confirmNaming closure returns false for every job → 404.
            let base = try await startServer()
            var req = request("POST", base.appendingPathComponent("v1/jobs/\(UUID().uuidString)/naming"), headers: authHeader)
            req.httpBody = Data(#"{"mapping":{}}"#.utf8)
            let (_, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 404)
        }

        func testV1ConfirmNamingMalformedBodyReturns400() async throws {
            let confirm: (UUID, [String: String]) -> Bool = { _, _ in true }
            let base = try await startServer(confirmNaming: confirm)
            var req = request("POST", base.appendingPathComponent("v1/jobs/\(UUID().uuidString)/naming"), headers: authHeader)
            req.httpBody = Data("{}".utf8) // missing "mapping"
            let (_, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 400)
        }

        func testV1SkipNamingReturns200() async throws {
            let id = UUID()
            let skip: (UUID) -> Bool = { $0 == id }
            let base = try await startServer(skipJobNaming: skip)
            let url = base.appendingPathComponent("v1/jobs/\(id.uuidString)/naming/skip")
            let (_, response) = try await URLSession.shared.data(for: request("POST", url, headers: authHeader))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        }

        func testV1SkipNamingUnknownReturns404() async throws {
            let base = try await startServer()
            let url = base.appendingPathComponent("v1/jobs/\(UUID().uuidString)/naming/skip")
            let (_, response) = try await URLSession.shared.data(for: request("POST", url, headers: authHeader))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 404)
        }

        /// A job that exists but isn't awaiting naming → confirm/skip is a
        /// state conflict (409), distinct from an unknown id (404).
        private func wrongStateStatus(_ id: UUID) -> (UUID) -> JobStatusDTO? {
            { jid in
                jid == id ? JobStatusDTO(
                    jobID: jid.uuidString, state: .transcribing, meetingTitle: "M",
                    transcriptPath: nil, protocolPath: nil, error: nil, warnings: [],
                ) : nil
            }
        }

        func testV1ConfirmNamingWrongStateReturns409() async throws {
            let id = UUID()
            // Default confirmNaming returns false; jobStatus says the job exists.
            let base = try await startServer(jobStatus: wrongStateStatus(id))
            var req = request("POST", base.appendingPathComponent("v1/jobs/\(id.uuidString)/naming"), headers: authHeader)
            req.httpBody = Data(#"{"mapping":{}}"#.utf8)
            let (_, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 409)
        }

        func testV1SkipNamingWrongStateReturns409() async throws {
            let id = UUID()
            let base = try await startServer(jobStatus: wrongStateStatus(id))
            let url = base.appendingPathComponent("v1/jobs/\(id.uuidString)/naming/skip")
            let (_, response) = try await URLSession.shared.data(for: request("POST", url, headers: authHeader))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 409)
        }

        func testV1UnknownSubResourceOrMethodReturns404() async throws {
            let base = try await startServer()
            let id = UUID().uuidString
            // Wrong method on a real sub-resource, and an unknown sub-resource,
            // both fall through routeV1 to 404.
            let getSkip = base.appendingPathComponent("v1/jobs/\(id)/naming/skip") // skip is POST-only
            let (_, r1) = try await URLSession.shared.data(for: request("GET", getSkip, headers: authHeader))
            XCTAssertEqual((r1 as? HTTPURLResponse)?.statusCode, 404)

            let bogus = base.appendingPathComponent("v1/jobs/\(id)/bogus")
            let (_, r2) = try await URLSession.shared.data(for: request("GET", bogus, headers: authHeader))
            XCTAssertEqual((r2 as? HTTPURLResponse)?.statusCode, 404)
        }

        // MARK: - POST /v1/transcribe (blocking)

        func testV1TranscribeCompletedReturns200() async throws {
            let dto = JobStatusDTO(
                jobID: UUID().uuidString, state: .done, meetingTitle: "M",
                transcriptPath: "/out/t.txt", protocolPath: nil, error: nil, warnings: [],
            )
            let transcribe: BlockingTranscribe = { _, _, _ in
                await Task.yield(); return .completed(dto)
            }
            let base = try await startServer(transcribe: transcribe)

            var req = request("POST", base.appendingPathComponent("v1/transcribe"), headers: authHeader)
            req.httpBody = Data(#"{"path":"/inbox/a.wav"}"#.utf8)
            let (data, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let decoded = try JSONDecoder().decode(JobStatusDTO.self, from: data)
            XCTAssertEqual(decoded.state, .done)
            XCTAssertEqual(decoded.transcriptPath, "/out/t.txt")
        }

        func testV1TranscribeTimedOutReturns202() async throws {
            let dto = JobStatusDTO(
                jobID: UUID().uuidString, state: .transcribing, meetingTitle: "M",
                transcriptPath: nil, protocolPath: nil, error: nil, warnings: [],
            )
            let transcribe: BlockingTranscribe = { _, _, _ in
                await Task.yield(); return .timedOut(dto)
            }
            let base = try await startServer(transcribe: transcribe)

            var req = request("POST", base.appendingPathComponent("v1/transcribe"), headers: authHeader)
            req.httpBody = Data(#"{"path":"/inbox/a.wav","maxWaitSeconds":1}"#.utf8)
            let (_, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 202)
        }

        func testV1TranscribeNoFileReturns400() async throws {
            let transcribe: BlockingTranscribe = { _, _, _ in await Task.yield(); return .noFile }
            let base = try await startServer(transcribe: transcribe)

            var req = request("POST", base.appendingPathComponent("v1/transcribe"), headers: authHeader)
            req.httpBody = Data(#"{"path":"/inbox/missing.wav"}"#.utf8)
            let (_, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 400)
        }

        func testV1TranscribeEmptyPathReturns400() async throws {
            let base = try await startServer()
            var req = request("POST", base.appendingPathComponent("v1/transcribe"), headers: authHeader)
            req.httpBody = Data(#"{"path":""}"#.utf8)
            let (_, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 400)
        }

        // MARK: - Idempotency-Key

        private func idempotentHeaders(_ key: String) -> [String: String] {
            authHeader.merging(["Idempotency-Key": key]) { _, new in new }
        }

        func testV1JobsIdempotencyKeyReturnsSameJobsWithoutNewEnqueue() async throws {
            // enqueue yields a fresh id every call → identical responses can only
            // mean the second request was served from the idempotency store.
            let enqueue: ([URL]) -> [UUID] = { _ in [UUID()] }
            let base = try await startServer(enqueueReturningIDs: enqueue)
            let url = base.appendingPathComponent("v1/jobs")
            let body = Data(#"{"paths":["/inbox/a.wav"]}"#.utf8)
            let hdrs = idempotentHeaders("jobs-key-1")

            var req1 = request("POST", url, headers: hdrs); req1.httpBody = body
            let (d1, r1) = try await URLSession.shared.upload(for: req1, from: body)
            var req2 = request("POST", url, headers: hdrs); req2.httpBody = body
            let (d2, r2) = try await URLSession.shared.upload(for: req2, from: body)

            XCTAssertEqual((r1 as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual((r2 as? HTTPURLResponse)?.statusCode, 200)
            struct EnqueueIDs: Decodable { let jobIDs: [String] }
            let ids1 = try JSONDecoder().decode(EnqueueIDs.self, from: d1).jobIDs
            let ids2 = try JSONDecoder().decode(EnqueueIDs.self, from: d2).jobIDs
            XCTAssertFalse(ids1.isEmpty)
            XCTAssertEqual(ids1, ids2, "same Idempotency-Key returns the original jobIDs, no new job")
        }

        func testV1JobsDifferentKeysEnqueueSeparately() async throws {
            let enqueue: ([URL]) -> [UUID] = { _ in [UUID()] }
            let base = try await startServer(enqueueReturningIDs: enqueue)
            let url = base.appendingPathComponent("v1/jobs")
            let body = Data(#"{"paths":["/inbox/a.wav"]}"#.utf8)

            var req1 = request("POST", url, headers: idempotentHeaders("k-a")); req1.httpBody = body
            let (d1, _) = try await URLSession.shared.upload(for: req1, from: body)
            var req2 = request("POST", url, headers: idempotentHeaders("k-b")); req2.httpBody = body
            let (d2, _) = try await URLSession.shared.upload(for: req2, from: body)

            struct EnqueueIDs: Decodable { let jobIDs: [String] }
            let ids1 = try JSONDecoder().decode(EnqueueIDs.self, from: d1).jobIDs
            let ids2 = try JSONDecoder().decode(EnqueueIDs.self, from: d2).jobIDs
            XCTAssertNotEqual(ids1, ids2, "distinct keys create distinct jobs")
        }

        func testV1JobsIdempotencyRemembersEmptyResult() async throws {
            // An enqueue that matched no files stores [] under the key. A retry
            // must return that [] from the store, not treat the empty result as
            // "key unseen" and re-enqueue (the nil-vs-[] distinction the store
            // documents). The enqueue yields [] first and a fresh id after, so a
            // wrongful re-enqueue would surface that id on the retry.
            let sequencer = EnqueueSequencer()
            // Typed local (not a trailing closure) so SwiftFormat can't restyle
            // it into a trailing closure that binds to the wrong parameter.
            let enqueue: ([URL]) -> [UUID] = { _ in sequencer.next() }
            let base = try await startServer(enqueueReturningIDs: enqueue)
            let url = base.appendingPathComponent("v1/jobs")
            let body = Data(#"{"paths":["/inbox/a.wav"]}"#.utf8)
            let hdrs = idempotentHeaders("jobs-empty-key")

            var req1 = request("POST", url, headers: hdrs); req1.httpBody = body
            let (d1, r1) = try await URLSession.shared.upload(for: req1, from: body)
            var req2 = request("POST", url, headers: hdrs); req2.httpBody = body
            let (d2, r2) = try await URLSession.shared.upload(for: req2, from: body)

            XCTAssertEqual((r1 as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual((r2 as? HTTPURLResponse)?.statusCode, 200)
            struct EnqueueIDs: Decodable { let jobIDs: [String] }
            let ids1 = try JSONDecoder().decode(EnqueueIDs.self, from: d1).jobIDs
            let ids2 = try JSONDecoder().decode(EnqueueIDs.self, from: d2).jobIDs
            XCTAssertEqual(ids1, [], "first enqueue matched no files → empty result")
            XCTAssertEqual(ids2, [], "retry with the same key returns the stored empty result, no re-enqueue")
        }

        // MARK: - transcribe wait clamping

        func testV1TranscribeClampsAndDefaultsWait() async throws {
            // The blocking-transcribe wait is min(max(0, requested), 1800) with a
            // 600s default. Record the value the transcribe closure actually
            // receives and assert all three boundary points.
            let recorder = WaitRecorder()
            let dto = JobStatusDTO(
                jobID: UUID().uuidString, state: .done, meetingTitle: "M",
                transcriptPath: "/out/t.txt", protocolPath: nil, error: nil, warnings: [],
            )
            // Bind the closure to a typed local (not a trailing closure) so its
            // two-arg shape can't be mis-inferred against the sibling 2-arg
            // confirmNaming parameter, and SwiftFormat can't restyle it.
            let transcribe: BlockingTranscribe = { _, wait, _ in
                await recorder.record(wait)
                return .completed(dto)
            }
            let base = try await startServer(transcribe: transcribe)
            let url = base.appendingPathComponent("v1/transcribe")

            func postWait(_ jsonBody: String) async throws -> Double? {
                var req = request("POST", url, headers: authHeader)
                let payload = Data(jsonBody.utf8)
                req.httpBody = payload
                _ = try await URLSession.shared.upload(for: req, from: payload)
                return await recorder.last
            }

            let capped = try await postWait(#"{"path":"/inbox/a.wav","maxWaitSeconds":99999}"#)
            XCTAssertEqual(capped, 1800, "a maxWaitSeconds above the cap must clamp to 1800")
            let floored = try await postWait(#"{"path":"/inbox/a.wav","maxWaitSeconds":-5}"#)
            XCTAssertEqual(floored, 0, "a negative maxWaitSeconds must clamp to 0")
            let defaulted = try await postWait(#"{"path":"/inbox/a.wav"}"#)
            XCTAssertEqual(defaulted, 600, "an omitted maxWaitSeconds must use the 600s default")
        }

        // MARK: - V1 test helpers

        /// Sync, thread-safe enqueue stub: first call returns [] (no files
        /// matched), later calls return a fresh id. Lets a test prove the
        /// idempotency store dedups an empty result instead of re-enqueuing.
        private final class EnqueueSequencer: @unchecked Sendable {
            private let lock = NSLock()
            private var calls = 0
            func next() -> [UUID] {
                lock.lock()
                defer { lock.unlock() }
                calls += 1
                return calls == 1 ? [] : [UUID()]
            }
        }

        /// Records the wait the transcribe closure was last invoked with.
        private actor WaitRecorder {
            private(set) var last: Double?
            func record(_ value: Double) {
                last = value
            }
        }

        func testV1TranscribeIdempotencyKeyReturnsExistingJobWithoutReRun() async throws {
            // transcribe yields a fresh job each call; the repeat path instead
            // resolves the stored id via jobStatus (echoed here), so identical
            // jobIDs prove the second request did not re-run transcribe.
            let transcribe: BlockingTranscribe = { _, _, onEnqueued in
                let id = UUID()
                onEnqueued(id)
                await Task.yield()
                return .completed(JobStatusDTO(
                    jobID: id.uuidString, state: .done, meetingTitle: "M",
                    transcriptPath: "/out/t.txt", protocolPath: nil, error: nil, warnings: [],
                ))
            }
            let status: (UUID) -> JobStatusDTO? = { id in
                JobStatusDTO(
                    jobID: id.uuidString, state: .done, meetingTitle: "M",
                    transcriptPath: "/out/t.txt", protocolPath: nil, error: nil, warnings: [],
                )
            }
            let base = try await startServer(jobStatus: status, transcribe: transcribe)
            let url = base.appendingPathComponent("v1/transcribe")
            let body = Data(#"{"path":"/inbox/a.wav"}"#.utf8)
            let hdrs = idempotentHeaders("tx-key-1")

            var req1 = request("POST", url, headers: hdrs); req1.httpBody = body
            let (d1, r1) = try await URLSession.shared.upload(for: req1, from: body)
            var req2 = request("POST", url, headers: hdrs); req2.httpBody = body
            let (d2, r2) = try await URLSession.shared.upload(for: req2, from: body)

            XCTAssertEqual((r1 as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual((r2 as? HTTPURLResponse)?.statusCode, 200)
            let j1 = try JSONDecoder().decode(JobStatusDTO.self, from: d1).jobID
            let j2 = try JSONDecoder().decode(JobStatusDTO.self, from: d2).jobID
            XCTAssertEqual(j1, j2, "repeat returns the same job via the idempotency store, no re-run")
        }

        /// A client whose HTTP timeout is shorter than the wait retries while
        /// the first request is still waiting on its job. The key must already
        /// be recorded then, so the retry gets that job's status (202, still
        /// running) instead of creating a second job for the same file.
        func testV1TranscribeIdempotencyKeyCoversARetryDuringTheWait() async throws {
            let jobID = UUID()
            let gate = MainActorGate()
            var calls = 0
            let transcribe: BlockingTranscribe = { _, _, onEnqueued in
                calls += 1
                // A second run would mean a second job: answer at once rather
                // than park the retry behind the first request's wait.
                guard calls == 1 else { return .noFile }
                onEnqueued(jobID)
                await gate.wait()
                return .completed(Self.jobDTO(jobID, state: .done))
            }
            let status: (UUID) -> JobStatusDTO? = { id in Self.jobDTO(id, state: .transcribing) }
            let base = try await startServer(jobStatus: status, transcribe: transcribe)
            let url = base.appendingPathComponent("v1/transcribe")
            let body = Data(#"{"path":"/inbox/a.wav"}"#.utf8)
            var req = request("POST", url, headers: idempotentHeaders("tx-key-in-flight"))
            req.httpBody = body

            let first = Task { [req] in try await URLSession.shared.upload(for: req, from: body) }
            await waitFor(gate.hasWaiter, timeout: .seconds(5))
            let (d2, r2) = try await URLSession.shared.upload(for: req, from: body)
            XCTAssertEqual(calls, 1, "the retry must not run a second job")
            XCTAssertEqual((r2 as? HTTPURLResponse)?.statusCode, 202)
            XCTAssertEqual(try JSONDecoder().decode(JobStatusDTO.self, from: d2).jobID, jobID.uuidString)

            gate.open()
            let (_, r1) = try await first.value
            XCTAssertEqual((r1 as? HTTPURLResponse)?.statusCode, 200)
        }

        private static func jobDTO(_ id: UUID, state: JobState) -> JobStatusDTO {
            JobStatusDTO(
                jobID: id.uuidString, state: state, meetingTitle: "M",
                transcriptPath: nil, protocolPath: nil, error: nil, warnings: [],
            )
        }

        // MARK: - POST /v1/transcribe?include=transcript (inline text)

        /// Issue #431: a headless remote consumer with no shared filesystem
        /// can't read `transcriptPath`. `?include=transcript` inlines the file's
        /// text into the response body so the agent gets the transcript directly.
        func testV1TranscribeIncludeTranscriptInlinesFileText() async throws {
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent("mt-inline-\(UUID().uuidString).txt")
            let text = "[00:00] S1: Hallo, dies ist ein Test.\n[00:04] S2: Alles klar."
            try Data(text.utf8).write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }

            let dto = JobStatusDTO(
                jobID: UUID().uuidString, state: .done, meetingTitle: "M",
                transcriptPath: file.path, protocolPath: nil, error: nil, warnings: [],
            )
            let transcribe: BlockingTranscribe = { _, _, _ in
                await Task.yield(); return .completed(dto)
            }
            let base = try await startServer(transcribe: transcribe)

            let url = try XCTUnwrap(URL(string: "\(base.absoluteString)/v1/transcribe?include=transcript"))
            var req = request("POST", url, headers: authHeader)
            let body = Data(#"{"path":"/inbox/a.wav"}"#.utf8)
            req.httpBody = body
            let (data, response) = try await URLSession.shared.upload(for: req, from: body)

            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let decoded = try JSONDecoder().decode(JobStatusResponse.self, from: data)
            XCTAssertEqual(decoded.transcript, text)
            XCTAssertEqual(decoded.status.transcriptPath, file.path, "the path stays alongside the inline text")
        }

        /// Without the opt-in, the response is metadata-only — no `transcript`
        /// key at all, so the default wire shape is unchanged.
        func testV1TranscribeWithoutIncludeOmitsTranscript() async throws {
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent("mt-inline-\(UUID().uuidString).txt")
            try Data("[00:00] S1: text".utf8).write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }

            let dto = JobStatusDTO(
                jobID: UUID().uuidString, state: .done, meetingTitle: "M",
                transcriptPath: file.path, protocolPath: nil, error: nil, warnings: [],
            )
            let transcribe: BlockingTranscribe = { _, _, _ in
                await Task.yield(); return .completed(dto)
            }
            let base = try await startServer(transcribe: transcribe)

            var req = request("POST", base.appendingPathComponent("v1/transcribe"), headers: authHeader)
            let body = Data(#"{"path":"/inbox/a.wav"}"#.utf8)
            req.httpBody = body
            let (data, response) = try await URLSession.shared.upload(for: req, from: body)

            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let raw = try XCTUnwrap(String(data: data, encoding: .utf8))
            XCTAssertFalse(raw.contains("\"transcript\""), "no include → no inline transcript key: \(raw)")
        }

        /// The poll-based flow (`GET /v1/jobs/<id>`) supports the same opt-in.
        func testV1JobStatusIncludeTranscriptInlinesFileText() async throws {
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent("mt-inline-\(UUID().uuidString).txt")
            let text = "[00:00] S1: polled transcript"
            try Data(text.utf8).write(to: file)
            defer { try? FileManager.default.removeItem(at: file) }

            let id = UUID()
            let dto = JobStatusDTO(
                jobID: id.uuidString, state: .done, meetingTitle: "M",
                transcriptPath: file.path, protocolPath: nil, error: nil, warnings: [],
            )
            let lookup: (UUID) -> JobStatusDTO? = { $0 == id ? dto : nil }
            let base = try await startServer(jobStatus: lookup)

            let url = try XCTUnwrap(URL(string: "\(base.absoluteString)/v1/jobs/\(id.uuidString)?include=transcript"))
            let (data, response) = try await URLSession.shared.data(for: request("GET", url, headers: authHeader))

            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            XCTAssertEqual(try JSONDecoder().decode(JobStatusResponse.self, from: data).transcript, text)
        }

        // MARK: - M6: Host header allowlist (raw-socket)

        /// `URLRequest.setValue(_:forHTTPHeaderField: "Host")` is silently
        /// ignored by URLSession — Host is reserved. To exercise the
        /// server's Host check we have to write the request bytes ourselves
        /// over a TCP socket.
        ///
        /// This test sends a syntactically valid HTTP/1.1 request with
        /// `Host: evil.example` and a valid bearer; expects a 403 from the
        /// route guard (not a 401 — auth would pass, Host comes first).
        func testRawSocketForeignHostReturns403() async throws {
            let base = try await startServer()
            guard let port = base.port else { XCTFail("no port"); return }

            let raw =
                "GET /healthz HTTP/1.1\r\n" +
                "Host: evil.example\r\n" +
                "Authorization: Bearer \(Self.testToken)\r\n" +
                "\r\n"

            let response = try await sendRawHTTPBounded(toPort: UInt16(port), bytes: Data(raw.utf8), timeout: 5)
            let firstLine = response.split(separator: "\n").first ?? ""
            XCTAssertTrue(
                firstLine.contains("403"),
                "Expected 403 for foreign Host, got: \(firstLine)",
            )
        }

        /// Same shape, but the Host is loopback — must pass the allowlist
        /// and reach 200. Confirms we didn't accidentally close the door
        /// on legitimate clients.
        func testRawSocketLoopbackHostReturns200() async throws {
            let base = try await startServer()
            guard let port = base.port else { XCTFail("no port"); return }

            let raw =
                "GET /healthz HTTP/1.1\r\n" +
                "Host: 127.0.0.1:\(port)\r\n" +
                "Authorization: Bearer \(Self.testToken)\r\n" +
                "\r\n"

            let response = try await sendRawHTTPBounded(toPort: UInt16(port), bytes: Data(raw.utf8), timeout: 5)
            let firstLine = response.split(separator: "\n").first ?? ""
            XCTAssertTrue(
                firstLine.contains("200"),
                "Expected 200 for loopback Host, got: \(firstLine)",
            )
        }

        // MARK: - /v1/watch

        func testV1WatchGETReturnsStatus() async throws {
            let dto = WatchStatusDTO(
                watching: true, state: "recording", badge: "recording",
                manualRecording: false, pendingConsentApp: nil, permissionsHealthy: true,
            )
            // Typed local, not a trailing closure: with only one argument
            // SwiftLint suggests trailing syntax, which would bind to
            // `enqueueFile` (the first function-type parameter) instead.
            let status: () -> WatchStatusDTO = { dto }
            let base = try await startServer(watchStatus: status)

            let (data, response) = try await URLSession.shared.data(
                for: request("GET", base.appendingPathComponent("v1/watch"), headers: authHeader),
            )
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let decoded = try JSONDecoder().decode(WatchStatusDTO.self, from: data)
            XCTAssertTrue(decoded.watching)
            XCTAssertEqual(decoded.state, "recording")
            XCTAssertEqual(decoded.badge, "recording")
            XCTAssertTrue(decoded.permissionsHealthy)
        }

        /// The POST body must carry the state *after* the action, so a controller
        /// can redraw from the response instead of racing a follow-up GET.
        func testV1WatchPOSTStartReturnsResultingState() async throws {
            var isWatching = false
            let base = try await startServer(
                watchStatus: {
                    WatchStatusDTO(
                        watching: isWatching, state: isWatching ? "watching" : nil, badge: "inactive",
                        manualRecording: false, pendingConsentApp: nil, permissionsHealthy: true,
                    )
                },
                watchControl: { action in
                    guard action == .start else { return .unchanged }
                    isWatching = true
                    return .changed
                },
            )

            var req = request("POST", base.appendingPathComponent("v1/watch"), headers: authHeader)
            req.httpBody = Data(#"{"action":"start"}"#.utf8)
            let (data, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))

            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let decoded = try JSONDecoder().decode(WatchStatusDTO.self, from: data)
            XCTAssertTrue(decoded.watching, "the response must reflect the post-action state, not the pre-action one")
        }

        /// `.unchanged` is a success: a key press asks for an outcome, and already
        /// being in that outcome is not an error.
        func testV1WatchPOSTUnchangedReturns200() async throws {
            // Typed local, not a trailing closure — see testV1WatchGETReturnsStatus.
            // Declared sync (it never suspends); Swift coerces it to the async parameter.
            let control: (WatchAction) -> WatchControlOutcome = { _ in .unchanged }
            let base = try await startServer(watchControl: control)
            var req = request("POST", base.appendingPathComponent("v1/watch"), headers: authHeader)
            req.httpBody = Data(#"{"action":"stop"}"#.utf8)
            let (_, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        }

        /// A manual recording owning the loop must surface as 409, not a silent
        /// 200 — `toggleWatching` refuses silently, and that refusal is invisible
        /// to a remote caller unless the status code carries it.
        func testV1WatchPOSTBlockedReturns409() async throws {
            let dto = WatchStatusDTO(
                watching: false, state: "recording", badge: "recording",
                manualRecording: true, pendingConsentApp: nil, permissionsHealthy: true,
            )
            let base = try await startServer(watchStatus: { dto }, watchControl: { _ in .blocked })

            var req = request("POST", base.appendingPathComponent("v1/watch"), headers: authHeader)
            req.httpBody = Data(#"{"action":"toggle"}"#.utf8)
            let (data, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))

            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 409)
            // The body is the same shape on every status, so a client parses once
            // and can show *why* it was refused.
            let decoded = try JSONDecoder().decode(WatchStatusDTO.self, from: data)
            XCTAssertTrue(decoded.manualRecording)
        }

        func testV1WatchPOSTFailedReturns503() async throws {
            // Typed local, not a trailing closure — see testV1WatchGETReturnsStatus.
            let control: (WatchAction) -> WatchControlOutcome = { _ in .failed }
            let base = try await startServer(watchControl: control)
            var req = request("POST", base.appendingPathComponent("v1/watch"), headers: authHeader)
            req.httpBody = Data(#"{"action":"start"}"#.utf8)
            let (_, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 503)
        }

        func testV1WatchPOSTUnknownActionReturns400() async throws {
            // Typed local, not a trailing closure — see testV1WatchGETReturnsStatus.
            let control: (WatchAction) -> WatchControlOutcome = { _ in .changed }
            let base = try await startServer(watchControl: control)
            var req = request("POST", base.appendingPathComponent("v1/watch"), headers: authHeader)
            req.httpBody = Data(#"{"action":"pause"}"#.utf8)
            let (_, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 400)
        }

        // MARK: - /v1/record

        func testV1RecordGETReturnsStatus() async throws {
            let dto = RecordStatusDTO(
                recording: true, startPending: false, state: "recording", badge: "recording",
                otherRecordingActive: false, noMic: false, microphoneHealthy: true,
            )
            // Typed local, not a trailing closure — see testV1WatchGETReturnsStatus.
            let status: () -> RecordStatusDTO = { dto }
            let base = try await startServer(recordStatus: status)

            let (data, response) = try await URLSession.shared.data(
                for: request("GET", base.appendingPathComponent("v1/record"), headers: authHeader),
            )
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let decoded = try JSONDecoder().decode(RecordStatusDTO.self, from: data)
            XCTAssertTrue(decoded.recording)
            XCTAssertEqual(decoded.state, "recording")
            XCTAssertEqual(decoded.badge, "recording")
            XCTAssertTrue(decoded.microphoneHealthy)
        }

        /// Same contract as `/v1/watch`: the body carries the state *after* the
        /// action, so a controller redraws from the response instead of racing a
        /// follow-up GET.
        func testV1RecordPOSTStartReturnsResultingState() async throws {
            var isRecording = false
            let base = try await startServer(
                recordStatus: {
                    RecordStatusDTO(
                        recording: isRecording, startPending: false, state: isRecording ? "recording" : nil,
                        badge: "inactive", otherRecordingActive: false,
                        noMic: false, microphoneHealthy: true,
                    )
                },
                recordControl: { action in
                    guard action == .start else { return .unchanged }
                    isRecording = true
                    return .changed
                },
            )

            var req = request("POST", base.appendingPathComponent("v1/record"), headers: authHeader)
            req.httpBody = Data(#"{"action":"start"}"#.utf8)
            let (data, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))

            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            let decoded = try JSONDecoder().decode(RecordStatusDTO.self, from: data)
            XCTAssertTrue(decoded.recording, "the response must reflect the post-action state, not the pre-action one")
        }

        func testV1RecordPOSTUnchangedReturns200() async throws {
            // Typed local, not a trailing closure — see testV1WatchGETReturnsStatus.
            let control: (RecordAction) -> RecordControlOutcome = { _ in .unchanged }
            let base = try await startServer(recordControl: control)
            var req = request("POST", base.appendingPathComponent("v1/record"), headers: authHeader)
            req.httpBody = Data(#"{"action":"stop"}"#.utf8)
            let (_, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        }

        func testV1RecordPOSTBlockedReturns409() async throws {
            let dto = RecordStatusDTO(
                recording: false, startPending: false, state: "recording", badge: "recording",
                otherRecordingActive: true, noMic: false, microphoneHealthy: true,
            )
            let base = try await startServer(recordStatus: { dto }, recordControl: { _ in .blocked })

            var req = request("POST", base.appendingPathComponent("v1/record"), headers: authHeader)
            req.httpBody = Data(#"{"action":"start"}"#.utf8)
            let (data, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))

            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 409)
            let decoded = try JSONDecoder().decode(RecordStatusDTO.self, from: data)
            XCTAssertTrue(decoded.otherRecordingActive, "the body has to say what is holding the loop")
        }

        /// The code that distinguishes this resource from `/v1/watch`, where the
        /// same machine state answers 200 because app audio still records. Here
        /// nothing would, and no amount of retrying changes that — so it must be
        /// neither a 200 nor a 503, and the body has to say which switch is off.
        func testV1RecordPOSTRefusedReturns412() async throws {
            let dto = RecordStatusDTO(
                recording: false, startPending: false, state: nil, badge: "inactive",
                otherRecordingActive: false, noMic: true, microphoneHealthy: false,
            )
            let base = try await startServer(recordStatus: { dto }, recordControl: { _ in .refused })

            var req = request("POST", base.appendingPathComponent("v1/record"), headers: authHeader)
            req.httpBody = Data(#"{"action":"start"}"#.utf8)
            let (data, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))

            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 412)
            let decoded = try JSONDecoder().decode(RecordStatusDTO.self, from: data)
            XCTAssertTrue(decoded.noMic)
            XCTAssertFalse(decoded.microphoneHealthy)
        }

        func testV1RecordPOSTFailedReturns503() async throws {
            // Typed local, not a trailing closure — see testV1WatchGETReturnsStatus.
            let control: (RecordAction) -> RecordControlOutcome = { _ in .failed }
            let base = try await startServer(recordControl: control)
            var req = request("POST", base.appendingPathComponent("v1/record"), headers: authHeader)
            req.httpBody = Data(#"{"action":"start"}"#.utf8)
            let (_, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 503)
        }

        func testV1RecordPOSTUnknownActionReturns400() async throws {
            // Typed local, not a trailing closure — see testV1WatchGETReturnsStatus.
            let control: (RecordAction) -> RecordControlOutcome = { _ in .changed }
            let base = try await startServer(recordControl: control)
            var req = request("POST", base.appendingPathComponent("v1/record"), headers: authHeader)
            req.httpBody = Data(#"{"action":"pause"}"#.utf8)
            let (_, response) = try await URLSession.shared.upload(for: req, from: XCTUnwrap(req.httpBody))
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 400)
        }

        /// The method arm of the control-resource table. Without it a `DELETE`
        /// could be answered with a 200 status body, i.e. a verb the API never
        /// defined would look implemented.
        func testV1RecordRejectsAnUndefinedMethod() async throws {
            let base = try await startServer()
            var req = request("DELETE", base.appendingPathComponent("v1/record"), headers: authHeader)
            req.httpMethod = "DELETE"
            let (_, response) = try await URLSession.shared.data(for: req)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 404)
        }

        func testV1RecordRequiresAuth() async throws {
            let base = try await startServer()
            let (_, response) = try await URLSession.shared.data(
                for: request("GET", base.appendingPathComponent("v1/record")),
            )
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 401)
        }

        func testV1WatchRequiresAuth() async throws {
            let base = try await startServer()
            let (_, response) = try await URLSession.shared.data(
                for: request("GET", base.appendingPathComponent("v1/watch")),
            )
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 401)
        }

        /// A request streamed past the 64 KiB per-connection cap
        /// (`maxRequestBytes`) without ever forming a parseable request must be
        /// dropped: `receive` accumulates until the cap, then cancels the
        /// connection with no response. This is the server's only DoS guard and is
        /// invisible to the URLSession tests (which deliver whole requests). The
        /// bounded reader turns a mutation that removes the cap (the server would
        /// accumulate forever) into a fast timeout failure rather than a hung test.
        func testRawSocketDropsRequestExceedingSizeCap() async throws {
            let base = try await startServer()
            guard let port = base.port else { XCTFail("no port"); return }

            // 70 KiB with no CRLFCRLF → never parses, so the server accumulates (in
            // 4 KiB reads) until it crosses the 64 KiB cap and closes with no
            // response. Paired with the under-cap test below this brackets the cap
            // in (60, 70] KiB: a cap raised past 70 KiB (guard defeated) times out
            // here, a cap lowered below 60 KiB fails the under-cap test.
            let oversize = Data(repeating: UInt8(ascii: "A"), count: 70 * 1024)
            let result = try await sendRawHTTPBounded(toPort: UInt16(port), bytes: oversize, timeout: 10)

            XCTAssertNotEqual(result, Self.timeoutSentinel, "the 64 KiB cap must close the connection; a timeout means it never fired")
            XCTAssertFalse(result.contains("HTTP/"), "the cap path must close without sending a response, got: \(result.prefix(40))")
        }

        /// A valid request just under the cap (~60 KiB, padded with a long header)
        /// must be accepted, not dropped. The server reads it in ~15 sequential
        /// 4 KiB chunks — each `HTTPRequest.parse` fails until the final chunk
        /// completes the CRLFCRLF — so this exercises the accumulate-and-recurse
        /// loop structurally (no client-side flush timing) and pins that the cap
        /// sits above 60 KiB. A mutation that resets the accumulator per read never
        /// reassembles the request and times out here.
        func testRawSocketAcceptsLargeRequestUnderCap() async throws {
            let base = try await startServer()
            guard let port = base.port else { XCTFail("no port"); return }

            let padding = String(repeating: "x", count: 60 * 1024)
            let raw =
                "GET /healthz HTTP/1.1\r\n" +
                "Host: 127.0.0.1:\(port)\r\n" +
                "Authorization: Bearer \(Self.testToken)\r\n" +
                "X-Padding: \(padding)\r\n" +
                "\r\n"
            let response = try await sendRawHTTPBounded(toPort: UInt16(port), bytes: Data(raw.utf8), timeout: 10)

            XCTAssertNotEqual(response, Self.timeoutSentinel, "a 60 KiB valid request (under the cap) must be answered, not dropped or hung")
            XCTAssertTrue(response.contains("200"), "large-but-under-cap request must reach 200, got: \(response.prefix(40))")
        }

        /// Returned by `sendRawHTTPBounded` when the server neither responds nor
        /// closes within the deadline — distinguishes "the cap / framing worked"
        /// (a fast close or a response) from "the test hung", so a guard-removing
        /// mutation fails fast instead of blocking forever.
        nonisolated private static let timeoutSentinel = "<<TIMEOUT>>"

        /// Open a TCP connection, write `bytes`, and return the server's response
        /// (up to the blank line), the empty string if the server closed without
        /// responding, or `timeoutSentinel` if neither happened within `timeout`.
        ///
        /// Any mid-stream failure (a `.failed` state or a send error, e.g. the
        /// server cancelling the connection the instant the size cap fires, which
        /// can race the client's write) resolves as an empty-string close, not a
        /// thrown error: for the cap test that close IS the pass, and for the
        /// response tests an empty result simply fails their `contains(...)` check.
        /// Used by every raw-socket test (URLSession reserves the `Host` header and
        /// cannot stream an oversize request).
        private func sendRawHTTPBounded(toPort port: UInt16, bytes: Data, timeout: TimeInterval) async throws -> String {
            let connection = NWConnection(
                host: "127.0.0.1",
                port: NWEndpoint.Port(rawValue: port) ?? .any,
                using: .tcp,
            )
            return try await withCheckedThrowingContinuation { continuation in
                let resumer = OneShotResumer(continuation, connection: connection)
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                    resumer.succeed(Self.timeoutSentinel)
                }
                connection.stateUpdateHandler = { state in
                    if case .failed = state { resumer.succeed("") }
                }
                connection.start(queue: .global())
                connection.send(content: bytes, completion: .contentProcessed { error in
                    if error != nil { resumer.succeed(""); return }
                    receiveUntilHeadersComplete(connection: connection, resumer: resumer)
                })
            }
        }
    }

    /// Read repeatedly until the server's status line + headers are in,
    /// then resume with the accumulated bytes as a UTF-8 string. The
    /// debug RPC keeps the connection open after responding, so we use
    /// `\r\n\r\n` as the "headers ended" marker rather than waiting for
    /// `isComplete`. File-scope (non-isolated) so it can be called from
    /// the Network.framework callbacks that run off the main actor.
    private func receiveUntilHeadersComplete(
        connection: NWConnection, resumer: OneShotResumer, accumulated: Data = Data(),
    ) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, isComplete, _ in
            var buffer = accumulated
            if let data { buffer.append(data) }
            let body = String(data: buffer, encoding: .utf8) ?? ""
            if isComplete || body.contains("\r\n\r\n") {
                resumer.succeed(body)
                return
            }
            receiveUntilHeadersComplete(connection: connection, resumer: resumer, accumulated: buffer)
        }
    }

    /// Resumes a `CheckedContinuation` exactly once and cancels the underlying
    /// connection. Multiple callbacks (state-failed, send-error, receive-error
    /// or receive-success) can race; without this the second resume would
    /// trip the runtime check.
    private final class OneShotResumer: @unchecked Sendable {
        private let lock = NSLock()
        private var done = false
        private let continuation: CheckedContinuation<String, any Error>
        private let connection: NWConnection

        init(_ continuation: CheckedContinuation<String, any Error>, connection: NWConnection) {
            self.continuation = continuation
            self.connection = connection
        }

        func succeed(_ body: String) {
            lock.lock(); defer { lock.unlock() }
            guard !done else { return }
            done = true
            continuation.resume(returning: body)
            connection.cancel()
        }
    }
#endif
