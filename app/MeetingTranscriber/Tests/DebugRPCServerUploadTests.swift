#if !APPSTORE
    @testable import Automation
    @testable import MeetingTranscriber
    import XCTest

    /// `POST /v1/upload` over real sockets and through `route()`: the body is
    /// streamed to the uploads folder by the connection reader, refusals are
    /// answered, a partial file never stays, and the server sweeps the folder
    /// when it starts. The store's own rules are in `UploadStoreTests`.
    @MainActor
    final class DebugRPCServerUploadTests: XCTestCase {
        private static let token = "upload-token-cafe"
        private var server: DebugRPCServer?
        // swiftlint:disable:next implicitly_unwrapped_optional
        private var uploadsDir: URL!

        override func setUp() async throws {
            try await super.setUp()
            server = nil
            uploadsDir = try makeTempDirectory(prefix: "rpc_upload").appendingPathComponent("uploads", isDirectory: true)
        }

        override func tearDown() async throws {
            server?.stop()
            server = nil
            try await super.tearDown()
        }

        private func actions(
            filesInUse: @escaping () throws -> [URL] = { [] },
            makeSink: @escaping UploadStore.SinkFactory = UploadStore.fileSink,
        ) -> UploadActions {
            UploadActions(
                store: UploadStore(
                    directory: uploadsDir, ffmpegAvailable: { false }, availableCapacity: { _ in nil }, makeSink: makeSink,
                ),
                filesInUse: filesInUse,
            )
        }

        private func makeServer(
            uploads: UploadActions? = nil,
            limits: RPCConnectionLimits = RPCConnectionLimits(),
            snapshot: @escaping () throws -> Data = { try RPCStateSnapshot.empty.jsonData() },
        ) -> DebugRPCServer {
            let server = DebugRPCServer(
                port: 0, token: Self.token, snapshot: snapshot, uploads: uploads ?? actions(), limits: limits,
            )
            self.server = server
            return server
        }

        private func start(_ server: DebugRPCServer) async throws -> UInt16 {
            server.start()
            await waitFor(server.boundPort != nil, timeout: .seconds(2))
            return try XCTUnwrap(server.boundPort, "the listener never came up")
        }

        private func connect(_ port: UInt16) async throws -> RawHTTPConnection {
            let client = RawHTTPConnection(port: port)
            guard await client.open() else { throw XCTestError(.failureWhileWaiting) }
            return client
        }

        private func uploadHead(
            port: UInt16, length: Int?, filename: String = "clip.wav", token: String = token, extra: [String] = [],
        ) -> Data {
            var lines = [
                "POST /v1/upload?filename=\(filename) HTTP/1.1", "Host: 127.0.0.1:\(port)", "Authorization: Bearer \(token)",
            ]
            if let length { lines.append("Content-Length: \(length)") }
            return Data(((lines + extra).joined(separator: "\r\n") + "\r\n\r\n").utf8)
        }

        private func storedNames() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: uploadsDir.path)) ?? []).sorted()
        }

        private struct Answer: Decodable {
            let uploadID: String
            let bytes: Int
        }

        /// Split a whole response into its status line and body.
        private func split(_ response: Data?) throws -> (status: String, body: Data) {
            let bytes = try XCTUnwrap(response, "no response before the deadline")
            let end = try XCTUnwrap(bytes.range(of: Data("\r\n\r\n".utf8)), "no complete head")
            let head = String(bytes: bytes[..<end.lowerBound], encoding: .utf8) ?? ""
            return (head.components(separatedBy: "\r\n").first ?? "", bytes[end.upperBound...])
        }

        // MARK: - Storing

        /// A fixture sent in several writes is stored byte for byte, mode 0600,
        /// and the answer names its ID and size.
        func testAFileSentInSeveralWritesIsStoredByteIdentical() async throws {
            let fixture = try Data(contentsOf: fixtureURL("polish_sample.wav"))
            let port = try await start(makeServer())
            let client = try await connect(port)

            _ = await client.send(uploadHead(port: port, length: fixture.count))
            let third = fixture.count / 3
            for range in [0 ..< third, third ..< 2 * third, 2 * third ..< fixture.count] {
                let sent = await client.send(fixture.subdata(in: range))
                XCTAssertTrue(sent)
            }
            let (status, body) = try await split(client.readResponse())

            XCTAssertEqual(status, "HTTP/1.1 200 OK")
            let answer = try JSONDecoder().decode(Answer.self, from: body)
            XCTAssertEqual(answer.bytes, fixture.count)
            XCTAssertEqual(storedNames(), ["\(answer.uploadID).wav"])
            let stored = uploadsDir.appendingPathComponent("\(answer.uploadID).wav")
            XCTAssertEqual(try Data(contentsOf: stored), fixture)
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: stored.path)[.posixPermissions] as? Int, 0o600)
            XCTAssertEqual(server?.uploadStore?.unused.map(\.id), [answer.uploadID])
        }

        func testAConnectionDroppedMidwayLeavesNoFile() async throws {
            let server = makeServer()
            let port = try await start(server)
            let client = try await connect(port)
            _ = await client.send(uploadHead(port: port, length: 200_000))
            _ = await client.send(Data(repeating: 1, count: 70000))
            await waitFor({ self.storedNames().count == 1 }, timeout: .seconds(3))
            XCTAssertEqual(storedNames().count, 1, "test premise: the upload was admitted")

            client.close()

            await waitFor({ self.storedNames().isEmpty && server.uploadStore?.inFlight.withLock { $0 } == 0 }, timeout: .seconds(3))
            XCTAssertEqual(storedNames(), [], "a dropped upload left its partial file")
            XCTAssertEqual(server.uploadStore?.inFlight.withLock { $0 }, 0, "a dropped upload kept its slot")
        }

        func testAThirdConcurrentUploadIsRefused429() async throws {
            let port = try await start(makeServer())
            var held: [RawHTTPConnection] = []
            for _ in 0 ..< 2 {
                let client = try await connect(port)
                _ = await client.send(uploadHead(port: port, length: 200_000))
                _ = await client.send(Data(repeating: 1, count: 1000))
                held.append(client)
            }
            await waitFor({ self.storedNames().count == 2 }, timeout: .seconds(3))
            XCTAssertEqual(storedNames().count, 2, "test premise: two uploads are being received")

            let third = try await connect(port)
            var request = uploadHead(port: port, length: 4)
            request.append(Data("RIFF".utf8))
            _ = await third.send(request)

            let result = await third.readHead()
            XCTAssertEqual(result.statusLine, "HTTP/1.1 429 Too Many Requests", "got \(result)")
            withExtendedLifetime(held) {}
        }

        /// One upload dropped by the client and one cut by the idle timeout
        /// both give their slot back, so a third is admitted.
        func testAfterTwoAbortedUploadsAThirdIsAdmitted() async throws {
            var limits = RPCConnectionLimits()
            limits.idleTimeout = .seconds(1)
            let server = makeServer(limits: limits)
            let port = try await start(server)
            let dropped = try await connect(port)
            _ = await dropped.send(uploadHead(port: port, length: 100_000))
            _ = await dropped.send(Data(repeating: 1, count: 1000))
            let stalled = try await connect(port)
            _ = await stalled.send(uploadHead(port: port, length: 100_000))
            _ = await stalled.send(Data(repeating: 1, count: 1000))
            await waitFor({ self.storedNames().count == 2 }, timeout: .seconds(3))
            XCTAssertEqual(storedNames().count, 2, "test premise: both uploads were admitted")

            // The client's close frees its slot well before the idle timeout
            // can end the stalled one.
            dropped.close()
            await waitFor({ server.uploadStore?.inFlight.withLock { $0 } == 1 }, timeout: .milliseconds(500))
            XCTAssertEqual(server.uploadStore?.inFlight.withLock { $0 }, 1, "the dropped upload kept its slot")

            await waitFor({ self.storedNames().isEmpty && server.uploadStore?.inFlight.withLock { $0 } == 0 }, timeout: .seconds(5))
            XCTAssertEqual(server.uploadStore?.inFlight.withLock { $0 }, 0, "the upload cut by the idle timeout kept its slot")

            let third = try await connect(port)
            var request = uploadHead(port: port, length: 4)
            request.append(Data("RIFF".utf8))
            _ = await third.send(request)
            let result = await third.readHead()
            XCTAssertEqual(result.statusLine, "HTTP/1.1 200 OK", "got \(result)")
            withExtendedLifetime(stalled) {}
        }

        /// A sink that fails after its first write: the partial file is
        /// discarded, and the client finishes sending its body and reads 500
        /// instead of a reset. The slot is released, so the next upload, on a
        /// sink that works, is stored.
        func testAWriteFailureIsAnswered500AndLeavesNoFile() async throws {
            let failNext = FailNextSink()
            let server = makeServer(uploads: actions(makeSink: failNext.factory))
            let port = try await start(server)
            let client = try await connect(port)
            let size = 512 * 1024

            _ = await client.send(uploadHead(port: port, length: size))
            let accepted = await client.sendFiller(size)
            let result = await client.readHead()

            XCTAssertEqual(accepted, size, "the client could not finish writing its body")
            XCTAssertEqual(result.statusLine, "HTTP/1.1 500 Internal Server Error", "got \(result)")
            await waitFor({ self.storedNames().isEmpty }, timeout: .seconds(3))
            XCTAssertEqual(storedNames(), [], "the failed upload left its partial file")
            XCTAssertEqual(server.uploadStore?.inFlight.withLock { $0 }, 0, "the failed upload kept its slot")

            let next = try await connect(port)
            var request = uploadHead(port: port, length: 4)
            request.append(Data("RIFF".utf8))
            _ = await next.send(request)
            let nextResult = await next.readHead()
            XCTAssertEqual(nextResult.statusLine, "HTTP/1.1 200 OK", "got \(nextResult)")
        }

        // MARK: - Refusals from the head

        func testRefusalsFromTheHead() async throws {
            var limits = RPCConnectionLimits()
            limits.uploadByteLimit = 1000
            let port = try await start(makeServer(limits: limits))
            // Each with the body it declares: a refusal of at most 64 KiB reads
            // it before answering.
            let cases: [(head: Data, body: Int, expected: String)] = [
                (uploadHead(port: port, length: 4, token: "wrong"), 4, "HTTP/1.1 401 Unauthorized"),
                (uploadHead(port: port, length: nil), 0, "HTTP/1.1 411 Length Required"),
                (uploadHead(port: port, length: 1001), 1001, "HTTP/1.1 413 Payload Too Large"),
                (uploadHead(port: port, length: 4, filename: "notes.txt"), 4, "HTTP/1.1 415 Unsupported Media Type"),
                (uploadHead(port: port, length: 0), 0, "HTTP/1.1 400 Bad Request"),
            ]
            for (head, body, expected) in cases {
                let client = try await connect(port)
                var bytes = head
                bytes.append(Data(repeating: 1, count: body))
                _ = await client.send(bytes)
                let result = await client.readHead()
                XCTAssertEqual(result.statusLine, expected, "got \(result)")
            }
            XCTAssertEqual(storedNames(), [], "a refused upload left a file")
        }

        /// An authenticated upload refused at admission drains up to the
        /// upload limit, not the general drain bound, so the client can finish
        /// a body far over that bound and read the status. A drain bound other
        /// than the default, below the body.
        func testARefusedUploadDrainsPastTheGeneralDrainBound() async throws {
            var limits = RPCConnectionLimits()
            limits.drainByteLimit = 1024 * 1024
            let port = try await start(makeServer(limits: limits))
            let client = try await connect(port)
            let size = 4 * 1024 * 1024

            _ = await client.send(uploadHead(port: port, length: size, filename: "notes.txt"))
            let accepted = await client.sendFiller(size)
            let result = await client.readHead()

            XCTAssertEqual(accepted, size, "the refusal stopped draining at the general bound")
            XCTAssertEqual(result.statusLine, "HTTP/1.1 415 Unsupported Media Type", "got \(result)")
        }

        /// The head deadline bounds a head and a refusal of a request without
        /// the token; an upload refused at admission has passed the token
        /// check, so its drain is bounded by the idle timer alone and may take
        /// longer than the deadline. A deadline other than the default, well
        /// below the time the body takes to arrive.
        func testAnUploadRefusedAtAdmissionIsNotCutByTheHeadDeadline() async throws {
            var limits = RPCConnectionLimits()
            limits.headTimeout = .milliseconds(300)
            let port = try await start(makeServer(limits: limits))
            let client = try await connect(port)
            let size = 2 * 1024 * 1024

            _ = await client.send(uploadHead(port: port, length: size, filename: "notes.txt"))
            let accepted = await client.sendFiller(size, pause: .milliseconds(30))
            let result = await client.readHead()

            XCTAssertEqual(accepted, size, "the head deadline cut the refused upload's drain")
            XCTAssertEqual(result.statusLine, "HTTP/1.1 415 Unsupported Media Type", "got \(result)")
        }

        // MARK: - Main thread held

        /// Admission is the upload's only main-actor turn before the body is
        /// complete. With `Expect: 100-continue` the client waits for
        /// `100 Continue`, which proves admission is done; a route on another
        /// connection then holds the main thread, and the body is still
        /// stored in full.
        func testTheBodyIsStoredWhileARouteHoldsTheMainThread() async throws {
            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            let blockingSnapshot: () throws -> Data = {
                entered.signal()
                _ = release.wait(timeout: .now() + 10)
                return try RPCStateSnapshot.empty.jsonData()
            }
            let port = try await start(makeServer(snapshot: blockingSnapshot))
            let uploader = try await connect(port)
            let size = 300 * 1024
            _ = await uploader.send(uploadHead(port: port, length: size, extra: ["Expect: 100-continue"]))
            let interim = await uploader.readHead()
            XCTAssertEqual(interim.statusLine, "HTTP/1.1 100 Continue", "got \(interim)")

            let blocker = try await connect(port)
            let dir = try XCTUnwrap(uploadsDir)
            // Released from here, never from the test body, which cannot resume
            // while the main thread is held.
            let stored = Task.detached { () -> Bool in
                defer { release.signal() }
                let didEnter = await withCheckedContinuation { continuation in
                    DispatchQueue.global().async {
                        continuation.resume(returning: entered.wait(timeout: .now() + 5) == .success)
                    }
                }
                guard didEnter else { return false }
                guard await uploader.sendFiller(size) == size else { return false }
                let deadline = ContinuousClock.now + .seconds(5)
                while ContinuousClock.now < deadline {
                    let names = (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []
                    let sizes = names.compactMap { name in
                        try? FileManager.default.attributesOfItem(atPath: dir.appendingPathComponent(name).path)[.size] as? Int
                    }
                    if sizes.contains(size) { return true }
                    try? await Task.sleep(for: .milliseconds(20))
                }
                return false
            }
            _ = await blocker.send(Data(
                "GET /state HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nAuthorization: Bearer \(Self.token)\r\n\r\n".utf8,
            ))
            let reachedFullSize = await stored.value
            XCTAssertTrue(reachedFullSize, "the body was not written while the main thread was held")
            let result = await uploader.readHead()
            XCTAssertEqual(result.statusLine, "HTTP/1.1 200 OK", "got \(result)")
        }

        // MARK: - Start sweep

        /// Once the port is bound, the folder keeps what an unfinished job
        /// names and loses the rest, partial files included.
        func testTheServerStartSweepsWhatNoJobNames() async throws {
            try FileManager.default.createDirectory(at: uploadsDir, withIntermediateDirectories: true)
            let named = uploadsDir.appendingPathComponent(String(repeating: "a", count: 32) + ".wav")
            let unnamed = uploadsDir.appendingPathComponent(String(repeating: "b", count: 32) + ".wav")
            let partial = uploadsDir.appendingPathComponent(String(repeating: "c", count: 32) + ".wav.part")
            for url in [named, unnamed, partial] {
                try Data().write(to: url)
            }

            let inUse: () -> [URL] = { [named] }
            _ = try await start(makeServer(uploads: actions(filesInUse: inUse)))

            XCTAssertEqual(storedNames(), [named.lastPathComponent])
        }

        /// It cannot tell which files a job still needs when the snapshot is
        /// unreadable, so it deletes nothing then.
        func testTheSweepIsSkippedWhenTheSnapshotCannotBeRead() async throws {
            try FileManager.default.createDirectory(at: uploadsDir, withIntermediateDirectories: true)
            let file = uploadsDir.appendingPathComponent(String(repeating: "b", count: 32) + ".wav")
            try Data().write(to: file)

            let unreadable: () throws -> [URL] = { throw CocoaError(.fileReadCorruptFile) }
            _ = try await start(makeServer(uploads: actions(filesInUse: unreadable)))

            XCTAssertEqual(storedNames(), [file.lastPathComponent])
        }

        // MARK: - Route

        private func routed(_ server: DebugRPCServer, spooled: URL?, method: String = "POST") async -> HTTPResponse {
            await server.route(HTTPRequest(
                method: method, path: "/v1/upload?filename=Team%20Sync.wav",
                headers: ["authorization": "Bearer \(Self.token)"], spooledBody: spooled,
            ))
        }

        /// The stored request reaches the route through the `/v1` gate and is
        /// answered with its ID and size; the title comes from the filename.
        func testTheRouteAnswersTheUploadIDAndSize() async throws {
            let server = makeServer()
            try FileManager.default.createDirectory(at: uploadsDir, withIntermediateDirectories: true)
            let file = uploadsDir.appendingPathComponent(String(repeating: "d", count: 32) + ".wav")
            try Data("RIFF".utf8).write(to: file)

            let response = await routed(server, spooled: file)

            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(response.contentType, "application/json")
            let answer = try JSONDecoder().decode(Answer.self, from: response.body)
            XCTAssertEqual(answer.uploadID, String(repeating: "d", count: 32))
            XCTAssertEqual(answer.bytes, 4)
            XCTAssertEqual(server.uploadStore?.unused.first?.title, "Team Sync")
        }

        func testTheRouteRefusesWhatTheReaderNeverSends() async {
            let server = makeServer()
            let notSpooled = await routed(server, spooled: nil)
            XCTAssertEqual(notSpooled.status, 400)
            let get = await routed(server, spooled: nil, method: "GET")
            XCTAssertEqual(get.status, 404)
        }

        /// A server built without an uploads folder has no upload route.
        func testAServerWithoutUploadsRefusesAdmission() {
            let server = makeServer(uploads: UploadActions())
            let head = HTTPRequest.Head(method: "POST", path: "/v1/upload?filename=a.wav", headers: [:])
            guard case let .refuse(response) = server.admitUpload(head, declaredLength: 4) else {
                XCTFail("admitted without an uploads folder")
                return
            }
            XCTAssertEqual(response.status, 404)
        }
    }

    /// Hands out one sink that fails on its second write, then working ones.
    private final class FailNextSink: @unchecked Sendable {
        private let lock = NSLock()
        private var used = false

        var factory: UploadStore.SinkFactory {
            { [self] url, onEnd in
                guard let real = FileUploadSink(finalURL: url, onEnd: onEnd) else { return nil }
                let fail = lock.withLock { () -> Bool in
                    defer { used = true }
                    return !used
                }
                return fail ? FailingSink(real) : real
            }
        }
    }

    private final class FailingSink: UploadSink, @unchecked Sendable {
        private let real: FileUploadSink
        private let lock = NSLock()
        private var writes = 0

        init(_ real: FileUploadSink) {
            self.real = real
        }

        func write(_ data: Data) throws {
            let count = lock.withLock { () -> Int in
                writes += 1
                return writes
            }
            guard count < 2 else { throw POSIXError(.ENOSPC) }
            try real.write(data)
        }

        func finish() throws -> URL {
            try real.finish()
        }

        func discard() {
            real.discard()
        }
    }
#endif
