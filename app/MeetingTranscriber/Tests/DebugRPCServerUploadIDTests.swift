#if !APPSTORE
    @testable import Automation
    @testable import MeetingTranscriber
    @testable import Pipeline
    import XCTest

    /// `uploadID` in `POST /v1/transcribe` and `uploadIDs` in `POST /v1/jobs`,
    /// through `route()` with stubbed enqueue and wait: the exactly-one rule,
    /// 400 and 404, and that an upload becomes a job once.
    @MainActor
    // swiftlint:disable:next attributes balanced_xctest_lifecycle
    final class DebugRPCServerUploadIDTests: XCTestCase {
        private static let token = "upload-id-token"
        // swiftlint:disable:next implicitly_unwrapped_optional
        private var dir: URL!
        /// Every enqueue the server asked for: file, title, autoSkipNaming.
        private var enqueued: [(file: URL, title: String, autoSkipNaming: Bool)] = []
        /// Jobs the stubbed status lookup knows, by ID.
        private var jobs: [UUID: PipelineJob] = [:]
        private var enqueueFails = false

        override func setUp() async throws {
            try await super.setUp()
            dir = try makeTempDirectory(prefix: "upload_id").appendingPathComponent("uploads", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            enqueued = []
            jobs = [:]
            enqueueFails = false
        }

        /// Without `wait`, the wait ends at once with the job still running.
        private func makeServer(wait: ((UUID, Double) async -> BlockingTranscribeResult)? = nil) -> DebugRPCServer {
            var actions = UploadActions(store: UploadStore(directory: dir))
            actions.enqueue = { [weak self] upload, autoSkipNaming in
                guard let self, !enqueueFails else { return nil }
                enqueued.append((upload.url, upload.title, autoSkipNaming))
                let job = PipelineJob(
                    meetingTitle: upload.title, appName: "File", mixPath: upload.url, appPath: nil, micPath: nil, micDelay: 0,
                    uploadID: upload.id,
                )
                jobs[job.id] = job
                return job.id
            }
            actions.wait = wait ?? { [weak self] id, _ in .timedOut(self?.jobs[id].map(JobStatusDTO.init(job:))) }
            let jobStatus: (UUID) -> JobStatusDTO? = { [weak self] id in self?.jobs[id].map(JobStatusDTO.init(job:)) }
            return DebugRPCServer(port: 0, token: Self.token, snapshot: { try RPCStateSnapshot.empty.jsonData() }, jobStatus: jobStatus, uploads: actions)
        }

        /// A stored, unused upload in `server`'s store; returns its ID.
        private func upload(_ server: DebugRPCServer, title: String = "Standup") throws -> String {
            let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            let file = dir.appendingPathComponent("\(id).wav")
            try Data("RIFF".utf8).write(to: file)
            let store = try XCTUnwrap(server.uploadStore)
            return try XCTUnwrap(store.register(file, title: title))
        }

        private func post(
            _ server: DebugRPCServer, _ path: String, _ json: String, headers: [String: String] = [:],
        ) async -> HTTPResponse {
            await server.route(HTTPRequest(
                method: "POST", path: path,
                headers: headers.merging(["authorization": "Bearer \(Self.token)"]) { $1 },
                body: Data(json.utf8),
            ))
        }

        private func jobIDs(_ response: HTTPResponse) throws -> [UUID] {
            struct Body: Decodable { let jobIDs: [UUID] }
            return try JSONDecoder().decode(Body.self, from: response.body).jobIDs
        }

        // MARK: - Paths into the uploads folder

        /// The uploads folder belongs to the upload route: a path import of
        /// the folder, of anything in it, or of a stored upload is refused with
        /// 400 on every route that takes a path, the debug `/action` imports
        /// included, before anything is enqueued. A job on such a path would
        /// share the file with an unused upload the store may drop. A path
        /// elsewhere still goes through.
        func testAPathIntoTheUploadsFolderIsRefused() async throws {
            var importedPaths: [URL] = []
            var transcribedPaths: [URL] = []
            var debugImports: [URL] = []
            let server = DebugRPCServer(
                port: 0, token: Self.token, snapshot: { try RPCStateSnapshot.empty.jsonData() },
                enqueueFile: { url in
                    debugImports.append(url)
                    return true
                },
                enqueueFiles: { urls in
                    debugImports += urls
                    return urls.count
                },
                enqueueReturningIDs: { urls in
                    importedPaths += urls
                    return urls.map { _ in UUID() }
                },
                transcribe: { url, _, _ in
                    transcribedPaths.append(url)
                    return .noFile
                },
                uploads: UploadActions(store: UploadStore(directory: dir)),
            )
            let id = try upload(server)
            for path in [dir.path + "/.", dir.path + "/sub/..", dir.path + "/sub", dir.path, dir.path + "/\(id).wav"] {
                let quoted = try XCTUnwrap(String(bytes: JSONEncoder().encode(path), encoding: .utf8))
                let jobs = await post(server, "/v1/jobs", #"{"paths":[\#(quoted)]}"#)
                let transcribe = await post(server, "/v1/transcribe", #"{"path":\#(quoted)}"#)
                let one = await post(server, "/action/enqueueFile", #"{"path":\#(quoted)}"#)
                let many = await post(server, "/action/enqueueFiles", #"{"paths":[\#(quoted)]}"#)
                XCTAssertEqual(jobs.status, 400, "/v1/jobs took \(path)")
                XCTAssertEqual(transcribe.status, 400, "/v1/transcribe took \(path)")
                XCTAssertEqual(one.status, 400, "/action/enqueueFile took \(path)")
                XCTAssertEqual(many.status, 400, "/action/enqueueFiles took \(path)")
            }
            XCTAssertTrue(debugImports.isEmpty, "a debug import enqueued a path into the uploads folder")
            XCTAssertTrue(importedPaths.isEmpty, "a path into the uploads folder was enqueued")
            XCTAssertTrue(transcribedPaths.isEmpty, "a path into the uploads folder was transcribed")

            let elsewhere = await post(server, "/v1/jobs", #"{"paths":["/tmp/elsewhere.wav"]}"#)
            XCTAssertEqual(elsewhere.status, 200)
            XCTAssertEqual(importedPaths.map(\.path), ["/tmp/elsewhere.wav"])
        }

        // MARK: - Exactly one form

        func testExactlyOneOfPathAndUploadID() async throws {
            let server = makeServer()
            let id = try upload(server)
            for json in ["{}", #"{"path":"/tmp/a.wav","uploadID":"\#(id)"}"#] {
                let response = await post(server, "/v1/transcribe", json)
                XCTAssertEqual(response.status, 400, json)
            }
            for json in ["{}", #"{"paths":["/tmp/a.wav"],"uploadIDs":["\#(id)"]}"#, #"{"uploadIDs":[]}"#] {
                let response = await post(server, "/v1/jobs", json)
                XCTAssertEqual(response.status, 400, json)
            }
            XCTAssertTrue(enqueued.isEmpty)
        }

        func testAMalformedIDIsABadRequest() async {
            let server = makeServer()
            let transcribe = await post(server, "/v1/transcribe", #"{"uploadID":"../../x"}"#)
            XCTAssertEqual(transcribe.status, 400)
            let jobs = await post(server, "/v1/jobs", #"{"uploadIDs":["ABC"]}"#)
            XCTAssertEqual(jobs.status, 400)
        }

        /// Well-formed but unknown: 404, and nothing is enqueued, also when it
        /// stands beside a valid one, which stays unused.
        func testAnUnknownIDIs404AndNothingIsEnqueued() async throws {
            let server = makeServer()
            let valid = try upload(server)
            let unknown = String(repeating: "e", count: 32)

            let transcribe = await post(server, "/v1/transcribe", #"{"uploadID":"\#(unknown)"}"#)
            let batch = await post(server, "/v1/jobs", #"{"uploadIDs":["\#(valid)","\#(unknown)"]}"#)

            XCTAssertEqual(transcribe.status, 404)
            XCTAssertEqual(batch.status, 404)
            XCTAssertTrue(enqueued.isEmpty, "enqueued part of a batch with an unknown ID")
            XCTAssertEqual(server.uploadStore?.resolve(valid), server.uploadStore?.unused.first.map { .unused($0) })
        }

        // MARK: - One job per upload

        /// The job carries the upload's file and original title; `/v1/jobs`
        /// leaves naming interactive, like a path import.
        func testAnUploadBecomesAJobWithItsTitle() async throws {
            let server = makeServer()
            let id = try upload(server, title: "Weekly Sync")

            let response = await post(server, "/v1/jobs", #"{"uploadIDs":["\#(id)"]}"#)

            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(try jobIDs(response).count, 1)
            XCTAssertEqual(enqueued.map(\.title), ["Weekly Sync"])
            XCTAssertEqual(enqueued.map(\.file.lastPathComponent), ["\(id).wav"])
            XCTAssertEqual(enqueued.map(\.autoSkipNaming), [false])
            XCTAssertEqual(server.uploadStore?.unused, [], "a used upload stayed unused")
        }

        func testAnIDGivenTwiceInABatchCountsOnce() async throws {
            let server = makeServer()
            let id = try upload(server)

            let response = await post(server, "/v1/jobs", #"{"uploadIDs":["\#(id)","\#(id)"]}"#)

            XCTAssertEqual(try jobIDs(response).count, 1)
            XCTAssertEqual(enqueued.count, 1)
        }

        /// A used ID returns its existing job beside a new one, in the order
        /// given, and starts nothing for itself.
        func testABatchMixingAUsedAndAFreshIDReturnsBothInOrder() async throws {
            let server = makeServer()
            let used = try upload(server)
            let fresh = try upload(server)
            let first = try await jobIDs(post(server, "/v1/jobs", #"{"uploadIDs":["\#(used)"]}"#))

            let response = await post(server, "/v1/jobs", #"{"uploadIDs":["\#(fresh)","\#(used)"]}"#)

            let ids = try jobIDs(response)
            XCTAssertEqual(ids.count, 2)
            XCTAssertEqual(ids.last, first.first, "the used ID did not return its existing job")
            XCTAssertNotEqual(ids.first, first.first)
            XCTAssertEqual(enqueued.count, 2, "a used ID started a second run")
        }

        /// The job made from an ID can no longer be read (cancelled, or aged
        /// out of the terminal store): 404, and never a second run.
        func testAUsedIDWhoseJobIsGoneIs404() async throws {
            let server = makeServer()
            let id = try upload(server)
            let first = try await jobIDs(post(server, "/v1/jobs", #"{"uploadIDs":["\#(id)"]}"#))
            jobs.removeAll()

            let batch = await post(server, "/v1/jobs", #"{"uploadIDs":["\#(id)"]}"#)
            let transcribe = await post(server, "/v1/transcribe", #"{"uploadID":"\#(id)"}"#)

            XCTAssertEqual(first.count, 1)
            XCTAssertEqual(batch.status, 404)
            XCTAssertEqual(transcribe.status, 404)
            XCTAssertEqual(enqueued.count, 1)
        }

        /// `/v1/transcribe` enqueues headless (auto-skip naming), and a repeat
        /// gets the first job's current status instead of a second job.
        func testATranscribeRepeatReturnsTheFirstJob() async throws {
            let server = makeServer()
            let id = try upload(server)

            let first = await post(server, "/v1/transcribe", #"{"uploadID":"\#(id)","maxWaitSeconds":0}"#)
            let again = await post(server, "/v1/transcribe", #"{"uploadID":"\#(id)","maxWaitSeconds":0}"#)

            XCTAssertEqual(first.status, 202)
            XCTAssertEqual(again.status, 202, "a repeat must answer the running job")
            let dto = try JSONDecoder().decode(JobStatusDTO.self, from: again.body)
            XCTAssertEqual(dto.jobID, jobs.keys.first?.uuidString)
            XCTAssertEqual(enqueued.map(\.autoSkipNaming), [true])
        }

        /// The pipeline cannot take the job: 503, and the ID stays unused for
        /// a later request.
        func testATranscribeWhoseEnqueueFailsLeavesTheUploadUnused() async throws {
            let server = makeServer()
            let id = try upload(server)
            enqueueFails = true

            let response = await post(server, "/v1/transcribe", #"{"uploadID":"\#(id)"}"#)

            XCTAssertEqual(response.status, 503)
            XCTAssertEqual(server.uploadStore?.unused.map(\.id), [id])
        }

        /// Two requests with one ID, the second arriving while the first is
        /// still waiting: one job. The claim and the enqueue happen before the
        /// first request's await.
        func testASecondTranscribeWhileTheFirstWaitsGetsTheSameJob() async throws {
            let gate = WaitGate()
            // Only the first wait is held, so a broken claim shows up as a second
            // job rather than as a request that never returns.
            var waits = 0
            let server = makeServer { _, _ in
                waits += 1
                if waits == 1 { await gate.wait() }
                return .timedOut(nil)
            }
            let id = try upload(server)
            let body = #"{"uploadID":"\#(id)"}"#

            let first = Task { await self.post(server, "/v1/transcribe", body) }
            await waitFor(!self.enqueued.isEmpty, timeout: .seconds(2))
            let second = await post(server, "/v1/transcribe", body)
            await gate.open()
            _ = await first.value

            XCTAssertEqual(second.status, 202)
            XCTAssertEqual(enqueued.count, 1, "two requests with one ID made two jobs")
        }

        /// An explicit `Idempotency-Key` is still honoured first.
        func testAnIdempotencyKeyStillWins() async throws {
            let server = makeServer()
            let id = try upload(server)
            let earlier = PipelineJob(meetingTitle: "Earlier", appName: "File", mixPath: nil, appPath: nil, micPath: nil, micDelay: 0)
            jobs[earlier.id] = earlier
            server.idempotency.remember("key-1", [earlier.id])

            let response = await post(server, "/v1/transcribe", #"{"uploadID":"\#(id)"}"#, headers: ["idempotency-key": "key-1"])

            XCTAssertEqual(try JSONDecoder().decode(JobStatusDTO.self, from: response.body).jobID, earlier.id.uuidString)
            XCTAssertTrue(enqueued.isEmpty)
            XCTAssertEqual(server.uploadStore?.unused.map(\.id), [id])
        }
    }

    /// Holds waiters until opened.
    private actor WaitGate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func open() {
            isOpen = true
            waiters.forEach { $0.resume() }
            waiters = []
        }
    }
#endif
