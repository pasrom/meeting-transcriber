#if !APPSTORE
    @testable import Automation
    @testable import MeetingTranscriber
    import Network
    import XCTest

    /// The reader's invariants for callbacks that arrive in any order, driven
    /// by the test: chunk delivery and send completion through a fake
    /// transport, the idle timer fired by hand on a fake clock. Over real
    /// sockets: `DebugRPCServerConnectionTests`.
    @MainActor
    final class RPCConnectionReaderTests: XCTestCase {
        /// Records every call the reader makes, and lets the test complete the
        /// receives and sends it asked for.
        private final class FakeTransport: RPCConnectionTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var receives: [@Sendable (Data?, Bool, NWError?) -> Void] = []
            private var sends: [(data: Data, completion: @Sendable (NWError?) -> Void)] = []
            private var cancels = 0
            private var onClose: (@Sendable () -> Void)?

            var receiveCount: Int {
                lock.withLock { receives.count }
            }

            var sent: [Data] {
                lock.withLock { sends.map(\.data) }
            }

            var cancelCount: Int {
                lock.withLock { cancels }
            }

            func start(onClose: @escaping @Sendable () -> Void) {
                lock.withLock { self.onClose = onClose }
            }

            /// The peer ends the connection, as the state handler reports it.
            func closeByPeer() {
                let onClose = lock.withLock { self.onClose }
                onClose?()
            }

            func receive(maximumLength _: Int, completion: @escaping @Sendable (Data?, Bool, NWError?) -> Void) {
                lock.withLock { receives.append(completion) }
            }

            func send(_ data: Data, completion: @escaping @Sendable (NWError?) -> Void) {
                lock.withLock { sends.append((data, completion)) }
            }

            func cancel() {
                lock.withLock { cancels += 1 }
            }

            /// Complete receive number `index` with `text`.
            func deliver(_ text: String, toReceive index: Int) {
                let completion = lock.withLock { receives[index] }
                completion(Data(text.utf8), false, nil)
            }

            /// Report send number `index` as taken by the stack.
            func completeSend(_ index: Int) {
                let completion = lock.withLock { sends[index].completion }
                completion(nil)
            }
        }

        /// Keeps every scheduled idle check, with its delay, for the test to run.
        private final class ManualTimer: @unchecked Sendable {
            private let lock = NSLock()
            private var checks: [(delay: Duration, check: @Sendable () async -> Void)] = []

            var count: Int {
                lock.withLock { checks.count }
            }

            var delays: [Duration] {
                lock.withLock { checks.map(\.delay) }
            }

            var scheduler: RPCConnectionReader.TimerScheduler {
                { [self] delay, check in
                    lock.withLock { checks.append((delay, check)) }
                    return Task {}
                }
            }

            func fire(_ index: Int) async {
                let check = lock.withLock { checks[index].check }
                await check()
            }

            func fireLatest() async {
                await fire(count - 1)
            }
        }

        /// A settable `ContinuousClock.Instant` source for the reader's `now`.
        private final class ManualInstant: @unchecked Sendable {
            private let lock = NSLock()
            private var instant = ContinuousClock.now

            var now: @Sendable () -> ContinuousClock.Instant {
                { [self] in lock.withLock { instant } }
            }

            func advance(by duration: Duration) {
                lock.withLock { instant += duration }
            }
        }

        private let transport = FakeTransport()
        private let timer = ManualTimer()
        private let clock = ManualInstant()
        private let routes = ChunkCounter()

        private func makeReader(
            limits: RPCConnectionLimits = RPCConnectionLimits(),
            route: @escaping @MainActor @Sendable () async -> HTTPResponse = { .ok() },
        ) -> RPCConnectionReader {
            let routes = routes
            return RPCConnectionReader(
                transport: transport,
                guardContext: RPCGuardContext(expectedAuth: "Bearer t", port: 1),
                limits: limits,
                scheduleTimer: timer.scheduler,
                now: clock.now,
            ) { _ in
                routes.increment()
                return await route()
            }
        }

        private static let validRequest = "GET /healthz HTTP/1.1\r\nAuthorization: Bearer t\r\n\r\n"

        /// A chunk that reaches the reader before the idle check armed for the
        /// older stamp runs keeps the connection; the check re-arms instead. A
        /// check with no progress since it was armed closes it. A chunk that
        /// arrives after that changes nothing: no route, no send, no further
        /// receive, no second cancel.
        func testIdleCheckComparesTheProgressStampAndNothingRunsAfterTheEnd() async {
            let reader = makeReader()
            await reader.start()
            // Guards instead of plain assertions where the next step indexes
            // into what was recorded, so a broken reader fails the test
            // instead of crashing the test process.
            guard timer.count == 1, transport.receiveCount == 1 else {
                XCTFail("the receive phase must arm the idle timer and ask for bytes")
                return
            }

            transport.deliver("GET /healthz HTTP/1.1\r\n", toReceive: 0)
            await waitFor { self.transport.receiveCount == 2 }
            guard transport.receiveCount == 2 else {
                XCTFail("the reader must ask for the rest of the head")
                return
            }

            await timer.fire(0)
            XCTAssertEqual(transport.cancelCount, 0, "progress since the timer was armed must keep the connection")
            guard timer.count == 2 else {
                XCTFail("the check must re-arm for the new stamp")
                return
            }

            await timer.fire(1)
            XCTAssertEqual(transport.cancelCount, 1, "no progress since the timer was armed must close the connection")

            transport.deliver("Authorization: Bearer t\r\n\r\n", toReceive: 1)
            try? await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(routes.count, 0, "a chunk after the end must not be routed")
            XCTAssertTrue(transport.sent.isEmpty, "a chunk after the end must not be answered")
            XCTAssertEqual(transport.receiveCount, 2, "a chunk after the end must not ask for more")
            XCTAssertEqual(transport.cancelCount, 1, "the end must run once")
        }

        /// The timeout counts from the last progress: a check that finds
        /// progress re-arms for what is left of the period since then, so a
        /// connection idle after its last byte is closed 30 seconds later, not
        /// up to 60.
        func testIdleCheckRearmsForTheRemainderSinceTheLastProgress() async {
            let reader = makeReader()
            await reader.start()
            XCTAssertEqual(timer.delays, [.seconds(30)])

            clock.advance(by: .seconds(10))
            transport.deliver("GET /healthz HTTP/1.1\r\n", toReceive: 0)
            await waitFor { self.transport.receiveCount == 2 }

            clock.advance(by: .seconds(20))
            await timer.fire(0)
            XCTAssertEqual(transport.cancelCount, 0)
            XCTAssertEqual(timer.delays, [.seconds(30), .seconds(10)], "the re-arm must cover only the rest of the period")

            clock.advance(by: .seconds(10))
            await timer.fire(1)
            XCTAssertEqual(transport.cancelCount, 1, "30 seconds after the last byte the connection must be closed")
        }

        /// A check that was already scheduled when routing disarmed the timer
        /// does nothing when it runs during the route: no cancel, no new arm.
        func testStaleIdleCheckDuringARouteDoesNothing() async {
            let gate = MainActorGate()
            let reader = makeReader {
                await gate.wait()
                return .ok()
            }
            await reader.start()
            transport.deliver(Self.validRequest, toReceive: 0)
            await waitFor { self.routes.count == 1 }
            XCTAssertEqual(routes.count, 1, "the request must be routed")

            clock.advance(by: .seconds(31))
            await timer.fire(0)
            XCTAssertEqual(transport.cancelCount, 0, "a stale check must not close a routed request")
            XCTAssertEqual(timer.count, 1, "a stale check must not arm the timer again")

            gate.open()
            await waitFor { !self.transport.sent.isEmpty }
            XCTAssertTrue(transport.sent.first.map { $0.starts(with: Data("HTTP/1.1 200".utf8)) } ?? false)
        }

        /// A drain is progress for the idle timer: it does not cut a refused
        /// client that keeps sending, and cuts it once it stops. Only the idle
        /// timer is exercised here.
        func testDrainIsCutOnlyWhenBytesStopArriving() async {
            let reader = makeReader()
            await reader.start()
            transport.deliver("POST /v1/jobs HTTP/1.1\r\nContent-Length: \(8 << 20)\r\n\r\n", toReceive: 0)
            await waitFor { self.transport.receiveCount == 2 && !self.transport.sent.isEmpty }
            XCTAssertTrue(transport.sent.first.map { $0.starts(with: Data("HTTP/1.1 401".utf8)) } ?? false)
            transport.completeSend(0)

            for piece in 0 ..< 4 {
                clock.advance(by: .seconds(20))
                transport.deliver(String(repeating: "B", count: 4096), toReceive: transport.receiveCount - 1)
                await waitFor { self.transport.receiveCount == piece + 3 }
                await timer.fireLatest()
            }
            XCTAssertEqual(transport.cancelCount, 0, "a drain that still receives bytes must not be cut")

            clock.advance(by: .seconds(30))
            await timer.fireLatest()
            XCTAssertEqual(transport.cancelCount, 1, "a drain whose client stopped sending must be closed")
        }

        /// A request that passed the guards is not cut by the head deadline,
        /// however long its route runs, and its response goes out.
        func testHeadDeadlineSparesAnAdmittedRequest() async {
            var limits = RPCConnectionLimits()
            limits.headTimeout = .milliseconds(50)
            let gate = MainActorGate()
            let reader = makeReader(limits: limits) {
                await gate.wait()
                return .ok()
            }
            await reader.start()
            transport.deliver(Self.validRequest, toReceive: 0)
            await waitFor { self.routes.count == 1 }
            try? await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(transport.cancelCount, 0, "the head deadline must not cut an admitted request")

            gate.open()
            await waitFor { !self.transport.sent.isEmpty }
            XCTAssertTrue(transport.sent.first.map { $0.starts(with: Data("HTTP/1.1 200".utf8)) } ?? false)
        }

        /// The deadline does not cut a status that is still going out: closing
        /// then would reset the connection and the client would lose the status
        /// it is meant to read. It closes the drain once the status is sent.
        func testDeadlineDuringADrainWaitsForTheStatusToGoOut() async {
            var limits = RPCConnectionLimits()
            limits.headTimeout = .milliseconds(50)
            let reader = makeReader(limits: limits)
            await reader.start()
            transport.deliver("POST /v1/jobs HTTP/1.1\r\nContent-Length: \(8 << 20)\r\n\r\n", toReceive: 0)
            await waitFor { !self.transport.sent.isEmpty }
            try? await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(transport.cancelCount, 0, "the deadline must not cut a status still being sent")

            transport.completeSend(0)
            await waitFor { self.transport.cancelCount == 1 }
            XCTAssertEqual(transport.cancelCount, 1, "once the status is out, the passed deadline must close the drain")
        }

        /// A client that does not take its response is closed once a send
        /// makes no progress for the timeout; each piece it does take counts as
        /// progress.
        func testStalledSendIsCut() async {
            let reader = makeReader {
                .ok(body: Data(repeating: UInt8(ascii: "x"), count: 1 << 20), contentType: "text/plain")
            }
            await reader.start()
            transport.deliver(Self.validRequest, toReceive: 0)
            await waitFor { self.transport.sent.count == 1 }
            let armsAtSendStart = timer.count

            clock.advance(by: .seconds(20))
            transport.completeSend(0)
            await waitFor { self.transport.sent.count == 2 }
            clock.advance(by: .seconds(15))
            await timer.fireLatest()
            XCTAssertEqual(transport.cancelCount, 0, "a piece taken by the client is progress")
            XCTAssertGreaterThan(timer.count, armsAtSendStart, "a check that finds progress must re-arm")

            clock.advance(by: .seconds(30))
            await timer.fireLatest()
            XCTAssertEqual(transport.cancelCount, 1, "a send without progress for the timeout must be cut")
        }

        /// The connection ends while the server is still admitting the
        /// upload: the sink it hands back afterwards is discarded at once, so
        /// its slot comes back and no `.part` file stays.
        func testASinkAdmittedAfterTheConnectionEndedIsDiscarded() async throws {
            let dir = try makeTempDirectory(prefix: "reader_upload_late")
            let ends = ChunkCounter()
            let sink = try XCTUnwrap(FileUploadSink(finalURL: dir.appendingPathComponent(String(repeating: "b", count: 32) + ".wav")) {
                ends.increment()
            })
            let gate = MainActorGate()
            let reader = RPCConnectionReader(
                transport: transport,
                guardContext: RPCGuardContext(expectedAuth: "Bearer t", port: 1),
                limits: RPCConnectionLimits(),
                scheduleTimer: timer.scheduler,
                now: clock.now,
                admitUpload: { _, _ in
                    await gate.wait()
                    return .accept(sink)
                },
                router: { _ in .ok() },
            )
            await reader.start()
            transport.deliver("POST /v1/upload?filename=a.wav HTTP/1.1\r\nAuthorization: Bearer t\r\nContent-Length: 4\r\n\r\n", toReceive: 0)
            await waitFor(gate.hasWaiter, timeout: .seconds(2))
            XCTAssertTrue(gate.hasWaiter, "test premise: the server is admitting the upload")

            transport.closeByPeer()
            await waitFor { self.transport.cancelCount == 1 }
            gate.open()
            await waitFor { ends.count == 1 }

            XCTAssertEqual(ends.count, 1, "the sink handed back after the end was not discarded")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [], "a .part file stayed")
        }

        /// The connection ends while the stored upload is being routed and the
        /// route does not register it: the file goes all the same.
        func testAnUnregisteredUploadIsRemovedWhenTheConnectionEndedDuringTheRoute() async throws {
            let dir = try makeTempDirectory(prefix: "reader_upload_route")
            let final = dir.appendingPathComponent(String(repeating: "c", count: 32) + ".wav")
            let sink = try XCTUnwrap(FileUploadSink(finalURL: final) {})
            let gate = MainActorGate()
            let reader = RPCConnectionReader(
                transport: transport,
                guardContext: RPCGuardContext(expectedAuth: "Bearer t", port: 1),
                limits: RPCConnectionLimits(),
                scheduleTimer: timer.scheduler,
                now: clock.now,
                admitUpload: { _, _ in .accept(sink) },
                router: { _ in
                    await gate.wait()
                    return nil
                },
            )
            await reader.start()
            transport.deliver(
                "POST /v1/upload?filename=a.wav HTTP/1.1\r\nAuthorization: Bearer t\r\nContent-Length: 4\r\n\r\nRIFF",
                toReceive: 0,
            )
            await waitFor(gate.hasWaiter, timeout: .seconds(2))
            XCTAssertTrue(gate.hasWaiter, "test premise: the upload is being routed")

            transport.closeByPeer()
            await waitFor { self.transport.cancelCount == 1 }
            gate.open()
            await waitFor { !FileManager.default.fileExists(atPath: final.path) }

            XCTAssertFalse(FileManager.default.fileExists(atPath: final.path), "an unregistered upload stayed after the connection ended")
        }

        /// A stored upload whose route answers anything but 200 was never
        /// registered, so nothing would ever name or delete its file; the
        /// reader removes it. Here the route refuses it (as the server's own
        /// guard does when its bound port is gone).
        func testAStoredUploadThatIsNotRegisteredIsRemoved() async throws {
            let dir = try makeTempDirectory(prefix: "reader_upload")
            let final = dir.appendingPathComponent(String(repeating: "a", count: 32) + ".wav")
            let sink = try XCTUnwrap(FileUploadSink(finalURL: final) {})
            let reader = RPCConnectionReader(
                transport: transport,
                guardContext: RPCGuardContext(expectedAuth: "Bearer t", port: 1),
                limits: RPCConnectionLimits(),
                scheduleTimer: timer.scheduler,
                now: clock.now,
                admitUpload: { _, _ in .accept(sink) },
                router: { _ in .forbidden() },
            )
            await reader.start()

            transport.deliver(
                "POST /v1/upload?filename=a.wav HTTP/1.1\r\nAuthorization: Bearer t\r\nContent-Length: 4\r\n\r\nRIFF",
                toReceive: 0,
            )
            await waitFor { self.transport.sent.count == 1 }

            XCTAssertEqual(transport.sent.first.flatMap { String(data: $0, encoding: .utf8) }?.hasPrefix("HTTP/1.1 403"), true)
            XCTAssertFalse(FileManager.default.fileExists(atPath: final.path), "an unregistered upload stayed on disk")
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
        }
    }
#endif
