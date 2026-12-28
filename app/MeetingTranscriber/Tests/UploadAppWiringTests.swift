@testable import Core

#if !APPSTORE
    @testable import Automation
    @testable import MeetingTranscriber
    @testable import Pipeline
    import XCTest

    /// `AppState.buildDebugRPCServer` hands the server the pipeline
    /// environment's uploads folder and the files its jobs still read. The
    /// route tests build bare servers, and `DebugRPCServer.init` defaults to
    /// no uploads, so dropping the argument at the `AppState` call site still
    /// compiles and leaves them green; this drives the real wiring.
    @MainActor
    final class UploadAppWiringTests: XCTestCase {
        private static let token = "upload-wiring-token"

        private func start(_ server: DebugRPCServer) async throws -> UInt16 {
            server.start()
            addTeardownBlock { server.stop() }
            await waitFor(server.boundPort != nil, timeout: .seconds(2))
            return try XCTUnwrap(server.boundPort, "the listener never came up")
        }

        private func names(in dir: URL) -> Set<String> {
            Set((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
        }

        /// After a relaunch the server can start before any queue holds the
        /// interrupted run's jobs; only the saved snapshot names their files
        /// then, and the start sweep must keep those.
        func testAFileOnlyTheSavedSnapshotNamesSurvivesTheStart() async throws {
            let environment = try makeIsolatedPipelineEnvironment()
            let dir = environment.uploadsDir
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent(String(repeating: "a", count: 32) + ".wav")
            try Data("RIFF".utf8).write(to: file)
            var interrupted = PipelineJob(
                meetingTitle: "Interrupted", appName: "File", mixPath: file, appPath: nil, micPath: nil, micDelay: 0,
            )
            interrupted.state = .transcribing
            try FileManager.default.createDirectory(at: environment.logDir, withIntermediateDirectories: true)
            try PipelineSnapshot.save([interrupted], to: environment.logDir)
            let state = try AppState(pipelineEnvironment: environment, settings: makeIsolatedSettings(), notifier: SilentNotifier())
            XCTAssertFalse(
                state.pipeline.queue.jobs.contains { $0.id == interrupted.id },
                "test premise: no queue holds the job yet, only the snapshot",
            )

            _ = try await start(state.buildDebugRPCServer(token: Self.token, tokenFile: nil, port: 0))

            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "the start sweep deleted a file the snapshot names")
        }

        /// Whatever state a saved job this version cannot read is in.
        func testAFileOfAnUnreadableSavedJobSurvivesTheStart() async throws {
            let environment = try makeIsolatedPipelineEnvironment()
            let file = environment.uploadsDir.appendingPathComponent(String(repeating: "f", count: 32) + ".wav")
            for dir in [environment.uploadsDir, environment.logDir] {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            try Data("RIFF".utf8).write(to: file)
            let json = #"[{"state":"summarizing","mixPath":"\#(file.absoluteString)"}]"#
            try Data(json.utf8).write(to: environment.logDir.appendingPathComponent(PipelineSnapshot.snapshotFilename))
            let state = try AppState(pipelineEnvironment: environment, settings: makeIsolatedSettings(), notifier: SilentNotifier())

            _ = try await start(state.buildDebugRPCServer(token: Self.token, tokenFile: nil, port: 0))

            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        }

        /// The saved list was damaged, and is replaced by the first save.
        func testNoFileIsSweptInASessionThatCouldNotReadTheSavedJobs() async throws {
            let state = try makeIsolatedAppState()
            let dir = state.pipeline.queueEnvironment.uploadsDir
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent(String(repeating: "f", count: 32) + ".wav")
            try Data("RIFF".utf8).write(to: file)
            state.pipeline.queue.savedJobsAreUnknown = true

            _ = try await start(state.buildDebugRPCServer(token: Self.token, tokenFile: nil, port: 0))

            XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
        }

        /// A job that no longer reads its file (finished, failed, parked for
        /// names) does not keep it: such a file is swept like an unnamed one.
        func testAFileNamedOnlyByJobsThatNoLongerReadItIsSwept() async throws {
            let state = try makeIsolatedAppState()
            let dir = state.pipeline.queueEnvironment.uploadsDir
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            var files: [URL] = []
            for (letter, jobState) in [("c", JobState.done), ("d", .error), ("e", .speakerNamingPending)] {
                let file = dir.appendingPathComponent(String(repeating: letter, count: 32) + ".wav")
                try Data().write(to: file)
                state.pipeline.queue.insertJobForTesting(mixPath: file, state: jobState)
                files.append(file)
            }

            _ = try await start(state.buildDebugRPCServer(token: Self.token, tokenFile: nil, port: 0))

            XCTAssertEqual(names(in: dir), [], "a job that no longer reads its file kept it from the sweep")
        }

        /// A file a waiting job names survives the server start, an unnamed one
        /// does not, and an upload lands in the same folder the queue deletes
        /// from.
        func testTheBuiltServerUsesThePipelinesUploadsFolder() async throws {
            let state = try makeIsolatedAppState()
            let dir = state.pipeline.queueEnvironment.uploadsDir
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let named = dir.appendingPathComponent(String(repeating: "a", count: 32) + ".wav")
            let unnamed = dir.appendingPathComponent(String(repeating: "b", count: 32) + ".wav")
            try Data().write(to: named)
            try Data().write(to: unnamed)
            state.pipeline.queue.insertJobForTesting(mixPath: named, state: .waiting)

            let port = try await start(state.buildDebugRPCServer(token: Self.token, tokenFile: nil, port: 0))

            XCTAssertEqual(names(in: dir), [named.lastPathComponent], "the start sweep did not run on the pipeline's folder")

            let client = RawHTTPConnection(port: port)
            let opened = await client.open()
            XCTAssertTrue(opened)
            let request = "POST /v1/upload?filename=clip.wav HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n"
                + "Authorization: Bearer \(Self.token)\r\nContent-Length: 4\r\n\r\nRIFF"
            _ = await client.send(Data(request.utf8))
            let result = await client.readHead()

            XCTAssertEqual(result.statusLine, "HTTP/1.1 200 OK", "got \(result)")
            XCTAssertEqual(names(in: dir).count, 2, "the upload was not stored in the pipeline's uploads folder")
        }

        /// An upload's ID turned into a job through the built server lands in
        /// the app's queue, on the stored file.
        func testAnUploadIDBecomesAJobInTheAppsQueue() async throws {
            let settings = try makeIsolatedSettings()
            settings.protocolProvider = .none
            let state = try AppState(
                pipelineEnvironment: makeIsolatedPipelineEnvironment(), settings: settings, notifier: SilentNotifier(),
            )
            let server = state.buildDebugRPCServer(token: Self.token, tokenFile: nil, port: 0)
            let port = try await start(server)
            let client = RawHTTPConnection(port: port)
            let opened = await client.open()
            XCTAssertTrue(opened)
            let request = "POST /v1/upload?filename=standup.wav HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\n"
                + "Authorization: Bearer \(Self.token)\r\nContent-Length: 4\r\n\r\nRIFF"
            _ = await client.send(Data(request.utf8))
            _ = await client.readHead()
            let upload = try XCTUnwrap(server.uploadStore?.unused.first, "test premise: the upload was stored")

            let response = await server.route(HTTPRequest(
                method: "POST", path: "/v1/jobs", headers: ["authorization": "Bearer \(Self.token)"],
                body: Data(#"{"uploadIDs":["\#(upload.id)"]}"#.utf8),
            ))

            XCTAssertEqual(response.status, 200)
            let jobs = state.pipeline.queue.jobs
            XCTAssertEqual(jobs.count, 1)
            XCTAssertEqual(jobs.first?.mixPath?.lastPathComponent, upload.url.lastPathComponent)
            XCTAssertEqual(jobs.first?.meetingTitle, "standup")
        }
    }
#endif
