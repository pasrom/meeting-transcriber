#if !APPSTORE
    @testable import Automation
    @testable import MeetingTranscriber
    @testable import Pipeline
    import XCTest

    /// The connection reader over real sockets: how a request that is not
    /// routed is answered, and that a refusal reads the body instead of
    /// resetting the connection. The framing rules themselves are in
    /// `RPCRequestFramingTests`.
    @MainActor
    final class DebugRPCServerConnectionTests: XCTestCase {
        private static let token = "connection-token-cafe"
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

        private func startServer(
            port: UInt16 = 0,
            limits: RPCConnectionLimits = RPCConnectionLimits(),
            enqueueReturningIDs: @escaping ([URL]) -> [UUID] = { _ in [] },
            jobStatus: @escaping (UUID) -> JobStatusDTO? = { _ in nil },
            snapshot: @escaping () throws -> Data = { try RPCStateSnapshot.empty.jsonData() },
        ) async throws -> UInt16 {
            let server = DebugRPCServer(
                port: port,
                token: Self.token,
                snapshot: snapshot,
                enqueueReturningIDs: enqueueReturningIDs,
                jobStatus: jobStatus,
                limits: limits,
            )
            self.server = server
            var refusals: [RPCServerFailure] = []
            server.onEvent = { if case let .failed(failure) = $0 { refusals.append(failure) } }
            // `start()` does nothing while a listener is coming up and tries again
            // once one has failed.
            for _ in 0 ..< 100 where server.boundPort == nil {
                server.start()
                try await Task.sleep(for: .milliseconds(20))
            }
            return try XCTUnwrap(
                server.boundPort,
                "the listener on port \(port) never came up, failed tries: \(refusals.count), last: \(refusals.last.map { "\($0)" } ?? "no answer")",
            )
        }

        private func connect(_ port: UInt16) async throws -> RawHTTPConnection {
            let client = RawHTTPConnection(port: port)
            guard await client.open() else { throw XCTestError(.failureWhileWaiting) }
            return client
        }

        private func head(
            _ method: String = "POST", _ path: String = "/v1/jobs", port: UInt16? = nil,
            token: String = "wrong", extra: [String] = [],
        ) -> Data {
            // Without `port`, the `Host` header names the running server's port.
            let hostPort = port ?? server?.boundPort ?? 0
            let lines = ["\(method) \(path) HTTP/1.1", "Host: 127.0.0.1:\(hostPort)", "Authorization: Bearer \(token)"] + extra
            return Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        }

        // MARK: - Refusals are answered

        /// Head and a 200 KiB body in one write with a wrong token: the reader
        /// refuses at the head with 401 instead of buffering to the old 64 KiB
        /// whole-request cap and closing without a word.
        func testOversizedRequestWithWrongTokenGets401() async throws {
            let port = try await startServer()
            let client = try await connect(port)
            var bytes = head(port: port, extra: ["Content-Length: \(200 * 1024)"])
            bytes.append(Data(repeating: UInt8(ascii: "B"), count: 200 * 1024))
            _ = await client.send(bytes)
            let result = await client.readHead()
            XCTAssertEqual(result.statusLine, "HTTP/1.1 401 Unauthorized", "got \(result)")
        }

        /// A client that writes its whole 8 MiB body before reading must be
        /// able to finish writing and then read the status: the refusal drains
        /// the body instead of closing with unread bytes, which makes the kernel
        /// reset the connection and the client's writes fail (measured on macOS
        /// loopback: a client writing 8 MiB to a server that answers and closes
        /// gets EPIPE after 1 to 2 MiB).
        func testRefusalDrainsAnEightMebibyteBodySoTheClientCanFinishWriting() async throws {
            let port = try await startServer()
            let client = try await connect(port)
            let size = 8 * 1024 * 1024
            let headSent = await client.send(head(port: port, extra: ["Content-Length: \(size)"]))
            XCTAssertTrue(headSent)
            let accepted = await client.sendFiller(size)
            XCTAssertEqual(accepted, size, "every write must be accepted while the server drains")
            let result = await client.readHead()
            XCTAssertEqual(result.statusLine, "HTTP/1.1 401 Unauthorized", "got \(result)")
        }

        /// With a drain bound below the body size the refusal closes once the
        /// bound is reached, so the client's writes fail before the body ends.
        func testRefusalStopsDrainingAtTheByteBound() async throws {
            var limits = RPCConnectionLimits()
            limits.drainByteLimit = 1024 * 1024
            let port = try await startServer(limits: limits)
            let client = try await connect(port)
            let size = 8 * 1024 * 1024
            let headSent = await client.send(head(port: port, extra: ["Content-Length: \(size)"]))
            XCTAssertTrue(headSent)
            let accepted = await client.sendFiller(size)
            XCTAssertLessThan(accepted, size, "the drain bound must close the connection before the body ends")
        }

        /// An authenticated request over the cap is a 413, on a server bound to
        /// port 0. This also pins that the guard compares the `Host` header with
        /// the port the listener is bound to: with the configured port (0) it
        /// would answer 403.
        func testOversizedAuthenticatedRequestGets413OnAnOSAssignedPort() async throws {
            var enqueued = false
            let enqueue: ([URL]) -> [UUID] = { _ in
                enqueued = true
                return []
            }
            let port = try await startServer(enqueueReturningIDs: enqueue)
            let client = try await connect(port)
            var bytes = head(port: port, token: Self.token, extra: ["Content-Length: \(100 * 1024)"])
            bytes.append(Data(repeating: UInt8(ascii: "B"), count: 100 * 1024))
            _ = await client.send(bytes)
            let result = await client.readHead()
            XCTAssertEqual(result.statusLine, "HTTP/1.1 413 Payload Too Large", "got \(result)")
            XCTAssertFalse(enqueued, "a refused request must not reach its route")
        }

        /// A negative `Content-Length` hung the connection until the client
        /// closed; now it is answered 400.
        func testNegativeContentLengthGets400() async throws {
            let port = try await startServer()
            let client = try await connect(port)
            _ = await client.send(head("GET", "/healthz", port: port, token: Self.token, extra: ["Content-Length: -1"]))
            let result = await client.readHead()
            XCTAssertEqual(result.statusLine, "HTTP/1.1 400 Bad Request", "got \(result)")
        }

        /// A chunked request was routed with an empty body; now it is a 411.
        func testChunkedRequestGets411() async throws {
            let port = try await startServer()
            let client = try await connect(port)
            var bytes = head(port: port, token: Self.token, extra: ["Transfer-Encoding: chunked"])
            bytes.append(Data("2\r\n{}\r\n0\r\n\r\n".utf8))
            _ = await client.send(bytes)
            let result = await client.readHead()
            XCTAssertEqual(result.statusLine, "HTTP/1.1 411 Length Required", "got \(result)")
        }

        // MARK: - Idle timeout

        private var shortIdle: RPCConnectionLimits {
            var limits = RPCConnectionLimits()
            limits.idleTimeout = .seconds(1)
            return limits
        }

        func testConnectionThatStopsMidHeadIsClosed() async throws {
            let port = try await startServer(limits: shortIdle)
            let client = try await connect(port)
            let sent = await client.send(Data("GET /healthz HTTP/1.1\r\n".utf8))
            XCTAssertTrue(sent)
            let result = await client.readHead(timeout: 6)
            XCTAssertEqual(result, .closed, "a connection that stops sending must be closed by the idle timeout")
        }

        /// Over a real socket, a client that never reads its response is
        /// closed once the send stalls: `.contentProcessed` stops completing
        /// when the peer's buffers are full, which only a real connection
        /// shows. The timer logic itself is in `RPCConnectionReaderTests`.
        func testClientThatNeverReadsIsClosed() async throws {
            // Larger than the loopback socket buffers, so the send stalls.
            let size = 32 * 1024 * 1024
            let id = UUID()
            let dto = JobStatusDTO(
                jobID: id.uuidString, state: .done, meetingTitle: "M", transcriptPath: nil, protocolPath: nil,
                error: String(repeating: "x", count: size), warnings: [],
            )
            let status: (UUID) -> JobStatusDTO? = { _ in dto }
            let port = try await startServer(limits: shortIdle, jobStatus: status)
            let client = try await connect(port)
            _ = await client.send(head("GET", "/v1/jobs/\(id.uuidString)", port: port, token: Self.token))
            try await Task.sleep(for: .seconds(3))
            let read = await client.readToEnd(timeout: 10)
            let bytes = try XCTUnwrap(read, "the connection must end")
            XCTAssertLessThan(bytes, size, "a stalled send must be cut, not completed once the client reads")
        }

        // MARK: - Off the main thread

        /// A route that holds the main thread does not stop another connection
        /// from being read and refused. Accept runs on the main actor, so the
        /// connection under test is accepted first; the main thread is then
        /// held inside `route` by a blocking `snapshot` on a second connection.
        func testOtherConnectionsAreRefusedWhileARouteHoldsTheMainThread() async throws {
            let entered = DispatchSemaphore(value: 0)
            let release = DispatchSemaphore(value: 0)
            let blockingSnapshot: () throws -> Data = {
                entered.signal()
                _ = release.wait(timeout: .now() + 10)
                return try RPCStateSnapshot.empty.jsonData()
            }
            let port = try await startServer(snapshot: blockingSnapshot)
            let held = try await connect(port)
            let headStarted = await held.send(Data("POST /v1/jobs HTTP/1.1\r\n".utf8))
            XCTAssertTrue(headStarted)
            // Accepts are handled in order, so once a later connection has been
            // answered, `held` has its reader.
            let probe = try await connect(port)
            _ = await probe.send(head("GET", "/healthz", port: port, token: Self.token))
            let probeResult = await probe.readHead()
            XCTAssertEqual(probeResult.statusLine, "HTTP/1.1 200 OK", "got \(probeResult)")

            let blocker = try await connect(port)
            let rest = Data(
                "Host: 127.0.0.1:\(port)\r\nAuthorization: Bearer wrong\r\nContent-Length: \(200 * 1024)\r\n\r\n".utf8,
            )
            // Released from here, never from the test body, which cannot resume
            // while the main thread is held.
            let refusal = Task.detached { () -> RawHTTPConnection.HeadResult in
                defer { release.signal() }
                let didEnter = await withCheckedContinuation { continuation in
                    DispatchQueue.global().async {
                        continuation.resume(returning: entered.wait(timeout: .now() + 5) == .success)
                    }
                }
                guard didEnter else { return .timedOut }
                _ = await held.send(rest)
                return await held.readHead(timeout: 3)
            }
            _ = await blocker.send(head("GET", "/state", port: port, token: Self.token))
            let result = await refusal.value
            XCTAssertEqual(result.statusLine, "HTTP/1.1 401 Unauthorized", "got \(result)")
        }

        // MARK: - Connection cap

        private func capOfTwo(idleTimeout: Duration = .seconds(30)) -> RPCConnectionLimits {
            var limits = RPCConnectionLimits()
            limits.maxConnections = 2
            limits.hardConnectionCeiling = 4
            limits.idleTimeout = idleTimeout
            return limits
        }

        /// Open `count` connections that send nothing. Accepts are handled in
        /// order, so a connection opened after these is counted after them.
        private func openIdle(_ count: Int, port: UInt16) async throws -> [RawHTTPConnection] {
            var clients: [RawHTTPConnection] = []
            for _ in 0 ..< count {
                try await clients.append(connect(port))
            }
            return clients
        }

        private func healthz(_ port: UInt16) async throws -> RawHTTPConnection.HeadResult {
            let client = try await connect(port)
            _ = await client.send(head("GET", "/healthz", port: port, token: Self.token))
            let result = await client.readHead()
            client.close()
            return result
        }

        /// Poll `/healthz` until it answers 200 or the deadline passes.
        private func healthzEventuallyOK(_ port: UInt16, within timeout: Duration = .seconds(6)) async throws -> Bool {
            let deadline = ContinuousClock.now + timeout
            while ContinuousClock.now < deadline {
                if try await healthz(port).statusLine == "HTTP/1.1 200 OK" { return true }
                try await Task.sleep(for: .milliseconds(50))
            }
            return false
        }

        func testConnectionOverTheCapIsAnswered503() async throws {
            let port = try await startServer(limits: capOfTwo())
            let idle = try await openIdle(2, port: port)
            let result = try await healthz(port)
            XCTAssertEqual(result.statusLine, "HTTP/1.1 503 Service Unavailable", "got \(result)")
            _ = idle
        }

        /// Over the cap, a caller without the token still gets 401, not the 503
        /// that would tell it about the limit.
        func testConnectionOverTheCapWithAWrongTokenGets401() async throws {
            let port = try await startServer(limits: capOfTwo())
            let idle = try await openIdle(2, port: port)
            let client = try await connect(port)
            _ = await client.send(head("GET", "/healthz", port: port))
            let result = await client.readHead()
            XCTAssertEqual(result.statusLine, "HTTP/1.1 401 Unauthorized", "got \(result)")
            _ = idle
        }

        /// A client that drips its head a byte at a time keeps the idle timer
        /// happy but is closed once the head deadline passes, so connections
        /// without a token cannot hold the cap's slots for good.
        func testHeadDrippedSlowerThanTheDeadlineIsClosed() async throws {
            var limits = RPCConnectionLimits()
            limits.headTimeout = .milliseconds(500)
            let port = try await startServer(limits: limits)
            let client = try await connect(port)
            let drip = Task {
                for byte in "GET /healthz HTTP/1.1\r\nX-Slow: ".utf8 {
                    guard await client.send(Data([byte])) else { return }
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            let result = await client.readHead(timeout: 3)
            drip.cancel()
            XCTAssertEqual(result, .closed, "a head still arriving after the deadline must be closed")
        }

        private var shortDeadline: RPCConnectionLimits {
            var limits = RPCConnectionLimits()
            limits.headTimeout = .seconds(1)
            return limits
        }

        /// A request without the token is refused from its head, so a body it
        /// drips is a drain, and the deadline closes it like a dripped head.
        func testTokenlessBodyDrippedPastTheDeadlineIsClosed() async throws {
            let port = try await startServer(limits: shortDeadline)
            let client = try await connect(port)
            let headSent = await client.send(head(port: port, extra: ["Content-Length: 1000"]))
            XCTAssertTrue(headSent)
            let drip = Task { await client.sendFiller(1000, piece: 1, pause: .milliseconds(150)) }
            let result = await client.readHead(timeout: 5)
            drip.cancel()
            XCTAssertEqual(result, .closed, "a dripped body without the token must be closed at the deadline")
        }

        /// The drain after a status sent first is bounded by the deadline too,
        /// so a refused client cannot keep the connection by dripping its body.
        func testRefusedDrainDrippedPastTheDeadlineIsClosed() async throws {
            let port = try await startServer(limits: shortDeadline)
            let client = try await connect(port)
            let headSent = await client.send(head(port: port, extra: ["Content-Length: \(8 << 20)"]))
            XCTAssertTrue(headSent)
            let drip = Task { await client.sendFiller(1 << 20, piece: 1, pause: .milliseconds(150)) }
            let read = await client.readToEnd(timeout: 5)
            drip.cancel()
            XCTAssertNotNil(read, "a dripped drain must be closed at the deadline")
        }

        func testConnectionOverTheCeilingIsClosedWithoutAResponse() async throws {
            let port = try await startServer(limits: capOfTwo())
            let idle = try await openIdle(4, port: port)
            let result = try await healthz(port)
            XCTAssertEqual(result, .closed)
            _ = idle
        }

        func testSlotIsReleasedWhenTheClientCloses() async throws {
            let port = try await startServer(limits: capOfTwo())
            let idle = try await openIdle(2, port: port)
            let refused = try await healthz(port)
            XCTAssertEqual(refused.statusLine, "HTTP/1.1 503 Service Unavailable", "the cap must be full, got \(refused)")
            idle[0].close()
            let served = try await healthzEventuallyOK(port)
            XCTAssertTrue(served, "a slot freed by the client's close must serve the next request")
            // One more idle connection fills the cap again exactly: a slot
            // released twice would leave room and serve this request. The
            // probes just closed are released asynchronously; let that settle
            // first, or one still counted would hide a double release.
            try await Task.sleep(for: .milliseconds(500))
            let refill = try await connect(port)
            let refusedAgain = try await healthz(port)
            XCTAssertEqual(refusedAgain.statusLine, "HTTP/1.1 503 Service Unavailable", "got \(refusedAgain)")
            _ = (idle, refill)
        }

        func testSlotIsReleasedWhenTheIdleTimeoutCloses() async throws {
            let port = try await startServer(limits: capOfTwo(idleTimeout: .seconds(1)))
            let idle = try await openIdle(2, port: port)
            let served = try await healthzEventuallyOK(port)
            XCTAssertTrue(served, "slots freed by the idle timeout must serve the next request")
            _ = idle
        }

        // MARK: - Server gone

        /// A request completed after its server was stopped and released is
        /// closed, not left open with nobody to answer it.
        func testRequestCompletedAfterTheServerIsReleasedIsClosed() async throws {
            let port = try await startServer()
            let client = try await connect(port)
            var first = head("POST", "/action/enqueueFile", port: port, token: Self.token, extra: ["Content-Length: 11"])
            first.append(Data("{\"pa".utf8))
            let firstSent = await client.send(first)
            XCTAssertTrue(firstSent)
            // Let the reader take the head before the server goes.
            try await Task.sleep(for: .milliseconds(200))
            weak let released = server
            server?.stop()
            server = nil
            XCTAssertNil(released, "the test must release the last reference to the server")
            let restSent = await client.send(Data("th\":\"\"}".utf8))
            XCTAssertTrue(restSent)
            let result = await client.readHead(timeout: 3)
            XCTAssertEqual(result, .closed)
        }

        // MARK: - The test client

        /// A server that gets the source port of an earlier client must be
        /// reachable. The first server closes first, so its port stays in
        /// TIME_WAIT, and a client that lets the system choose is given exactly
        /// that port again. Across a suite the ports line up by chance; here they
        /// are lined up on purpose.
        func testClientReachesAServerOnAnEarlierClientsPort() async throws {
            let reusedPort = try await portOfAnEarlierClient()
            let secondPort = try await startServer(port: reusedPort)
            XCTAssertEqual(secondPort, reusedPort)
            let second = try await connect(secondPort)
            _ = await second.send(head("GET", "/healthz", port: secondPort, token: Self.token))
            let result = await second.readHead()
            XCTAssertEqual(result.statusLine, "HTTP/1.1 200 OK", "got \(result)")
        }

        /// The port a client of an ended server had. Another process can hold the
        /// same port on another address, for as long as its connection lasts, so
        /// one that is not free within a second is given up for another. Asked with
        /// plain sockets before the server starts, so that whatever else keeps the
        /// server from coming up still fails the test.
        private func portOfAnEarlierClient(attempts: Int = 5) async throws -> UInt16 {
            for _ in 0 ..< attempts {
                let firstPort = try await startServer()
                let first = try await connect(firstPort)
                let port = try XCTUnwrap(first.localPort)
                _ = await first.send(head("GET", "/healthz", port: firstPort, token: Self.token))
                // Read until the server closes, so that it closes first. A reset
                // before the answer fails here, one after it goes unnoticed.
                let response = await first.readResponse()
                let answer = try XCTUnwrap(response, "the first server must close the connection")
                XCTAssertTrue(answer.starts(with: Data("HTTP/1.1 200 OK\r\n".utf8)), "got \(String(bytes: answer, encoding: .utf8) ?? "")")
                first.close()
                server?.stop()

                for _ in 0 ..< 50 {
                    if Self.isFree(port) { return port }
                    try await Task.sleep(for: .milliseconds(20))
                }
            }
            XCTFail("none of \(attempts) ports that a client gave back was free")
            throw XCTestError(.failureWhileWaiting)
        }

        /// `isFree` must refuse what the server is refused, also a port that is
        /// held on one other address only: a client bound to 127.0.0.1 can be
        /// given such a port, and `NWListener` did not get it (measured on macOS
        /// 27.3). `::1` stands for that address, since every Mac has it. The IPv4
        /// case holds all addresses, as no other single one is sure to exist.
        func testAPortTheServerIsRefusedIsNotFree() async throws {
            let holders = [
                ("::1", { Self.bindSocket(family: AF_INET6, address: in6addr_loopback) }),
                ("0.0.0.0", { Self.bindSocket(family: AF_INET) }),
            ]
            for (name, hold) in holders {
                let holder = try XCTUnwrap(hold(), name)
                defer { close(holder.descriptor) }
                XCTAssertFalse(Self.isFree(holder.port), name)

                let server = DebugRPCServer(port: holder.port, token: Self.token) { Data() }
                defer { server.stop() }
                var events: [RPCServerEvent] = []
                server.onEvent = { events.append($0) }
                server.start()
                await waitFor(!events.isEmpty, timeout: regressionCeiling)
                XCTAssertEqual(events, [.failed(.portInUse)], name)
            }
        }

        /// A socket bound to every address of one family, or to one IPv6 address,
        /// and its port; nil when it does not get the port. Port 0 takes a free
        /// one. No `SO_REUSEADDR`: with it, every address is granted although one
        /// of them is held.
        private static func bindSocket(
            family: Int32, address: in6_addr = in6addr_any, port: UInt16 = 0,
        ) -> (descriptor: Int32, port: UInt16)? {
            let descriptor = socket(family, SOCK_STREAM, 0)
            guard descriptor >= 0 else { return nil }
            // An IPv6 socket for IPv6 alone, so that each family answers for itself.
            var only: Int32 = 1
            if family == AF_INET6,
               setsockopt(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, &only, socklen_t(MemoryLayout<Int32>.size)) != 0 {
                close(descriptor)
                return nil
            }
            // The port has the same place in both families' addresses, and all
            // zeros, as it starts out, is every address in both.
            var endpoint = sockaddr_in6()
            var length = socklen_t(family == AF_INET6 ? MemoryLayout<sockaddr_in6>.size : MemoryLayout<sockaddr_in>.size)
            endpoint.sin6_len = UInt8(length)
            endpoint.sin6_family = sa_family_t(family)
            endpoint.sin6_port = port.bigEndian
            if family == AF_INET6 { endpoint.sin6_addr = address }
            let bound = withUnsafeMutablePointer(to: &endpoint) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { generic in
                    Darwin.bind(descriptor, generic, length) == 0 && getsockname(descriptor, generic, &length) == 0
                }
            }
            guard bound else {
                close(descriptor)
                return nil
            }
            return (descriptor, UInt16(bigEndian: endpoint.sin6_port))
        }

        /// Whether no socket holds the port on any address of either family.
        /// Stricter than the server, which can take a port whose connections are
        /// in TIME_WAIT.
        private static func isFree(_ port: UInt16) -> Bool {
            [AF_INET, AF_INET6].allSatisfy { family in
                guard let probe = bindSocket(family: family, port: port) else { return false }
                close(probe.descriptor)
                return true
            }
        }
    }
#endif
