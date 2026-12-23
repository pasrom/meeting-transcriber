// swiftlint:disable file_length - at the 600-line cap before `import Core` was added for the
// module cut; splitting the file is a move, which belongs in a change of its own.
import Core

#if !APPSTORE
    import Foundation
    import Network
    import os.log

    private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "RPCConnectionReader")

    /// Connection limits of `DebugRPCServer`. The defaults are the production
    /// values; tests pass smaller ones.
    package struct RPCConnectionLimits {
        /// Bytes a refused request may still push before the connection is
        /// closed with them unread. Draining lets the client finish writing and
        /// read the status; closing earlier with unread bytes makes the kernel
        /// reset the connection, and the client sees a write error instead.
        var drainByteLimit = 64 * 1024 * 1024
        /// Largest body `POST /v1/upload` takes; a larger declared one is
        /// answered 413 from the head. Also the drain bound of an admitted
        /// upload's refusal (admission, write failure), so it can read its
        /// status at any allowed size; every other refusal keeps
        /// `drainByteLimit`.
        var uploadByteLimit = 1 << 30
        /// A connection without progress for this long is closed, while a
        /// request is received or drained and while a response is sent. Not
        /// while a request is routed: `/v1/transcribe` may block for 30 minutes.
        var idleTimeout: Duration = .seconds(30)
        /// From accept, the head must be complete, and a refused request
        /// drained, within this. Without it a client without the token could
        /// keep one connection open for good by sending a byte just inside
        /// every idle period. What it does not bound is in debug-rpc.md.
        var headTimeout: Duration = .seconds(10)
        /// Connections served at once. A blocking `/v1/transcribe` holds its
        /// connection for its whole wait, so this is also how many such calls
        /// can be open together. A connection over it is answered 503.
        var maxConnections = 32
        /// Connections open at once, refused ones included. Above it a new
        /// connection is closed at once without a response, so the 503 path
        /// itself stays bounded.
        var hardConnectionCeiling = 64
    }

    /// Guard inputs captured when a connection is accepted, so refusing a
    /// request needs no turn on the main actor.
    struct RPCGuardContext {
        let expectedAuth: String
        /// The port the listener is bound to, which the `Host` header must
        /// name; never the configured port, which is 0 when the OS chooses.
        let port: UInt16
    }

    /// The part of `NWConnection` the reader uses, so a test can drive it with
    /// a fake.
    protocol RPCConnectionTransport: Sendable {
        /// Start the connection. `onClose` runs once, on the transport's queue,
        /// when the connection has ended, however it ended.
        func start(onClose: @escaping @Sendable () -> Void)
        func receive(maximumLength: Int, completion: @escaping @Sendable (Data?, Bool, NWError?) -> Void)
        func send(_ data: Data, completion: @escaping @Sendable (NWError?) -> Void)
        func cancel()
    }

    /// `NWConnection` with the serial queue its callbacks run on.
    struct NWConnectionTransport: RPCConnectionTransport {
        let connection: NWConnection
        let queue: DispatchQueue

        func start(onClose: @escaping @Sendable () -> Void) {
            connection.stateUpdateHandler = { [connection] state in
                switch state {
                case .failed:
                    // Cancelled so it ends in `.cancelled`, the one state that
                    // reports the end, whether it failed or was closed.
                    connection.cancel()

                case .cancelled:
                    onClose()
                    // The handler holds the reader; drop it once nothing more
                    // can happen on this connection.
                    connection.stateUpdateHandler = nil

                default:
                    break
                }
            }
            connection.start(queue: queue)
        }

        func receive(maximumLength: Int, completion: @escaping @Sendable (Data?, Bool, NWError?) -> Void) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: maximumLength) { data, _, isComplete, error in
                completion(data, isComplete, error)
            }
        }

        func send(_ data: Data, completion: @escaping @Sendable (NWError?) -> Void) {
            connection.send(content: data, completion: .contentProcessed { completion($0) })
        }

        func cancel() {
            connection.cancel()
        }
    }

    /// Reads one request from one connection and answers it. Owns the
    /// connection from accept to close, every cleanup included, and does not
    /// need the server to stay alive: a request completed after its server was
    /// released is closed without a response.
    ///
    /// A plain actor on the default executor, entered from each transport
    /// callback with `Task { await ... }`. Order is kept because at most one
    /// receive is outstanding and the next is asked for only from inside the
    /// actor. Rejected alternatives: entering a queue-backed actor with
    /// `assumeIsolated` needs the isolation check of the macOS 15 runtime and
    /// traps on macOS 14, which the app supports; a class confined to a queue
    /// leaves the confinement to convention.
    ///
    /// The hops from the receive callback, the send completion, the idle timer
    /// and the state handler are not ordered against each other, which the
    /// compiler does not check. Two invariants cover it: the idle timer does not
    /// cancel on arrival, it compares the progress stamp (bumped by every
    /// received chunk and every completed send) with the one it was armed with
    /// and cancels only when they are equal; and `finished`, set by the first of
    /// completion, refusal sent, timeout or connection failure, is checked on
    /// every entry, so nothing runs for a connection after its end.
    ///
    /// Reading rules (`RPCRequestFraming`): the head is collected up to
    /// 64 KiB, and a head that does not end there closes the connection
    /// without a response. A request within 64 KiB that passes the guards is
    /// read whole, parsed once and routed on the main actor. Anything else,
    /// a request without the token included, is refused without routing,
    /// and a refusal never closes with unread bytes it could still read: up to
    /// 64 KiB of declared body are read before the status is sent; beyond
    /// that the status is sent first and the body discarded until its declared
    /// end, the client's close, or `drainByteLimit` (`uploadByteLimit` for an
    /// admitted upload).
    ///
    /// `POST /v1/upload` that passes the guards is admitted by the server on
    /// the main actor (`admitUpload`), which answers a refusal or hands back a
    /// sink. The body is written to the sink in this actor as it arrives,
    /// never held in memory, then the request is routed with `spooledBody`
    /// naming the file. Every way out before that discards the sink, so a
    /// partial file never stays.
    actor RPCConnectionReader {
        typealias Router = @MainActor @Sendable (HTTPRequest) async -> HTTPResponse?
        /// The server's admission of an upload, given its head and declared
        /// length. Nil when the server is gone.
        typealias UploadAdmitter = @MainActor @Sendable (HTTPRequest.Head, Int) async -> UploadAdmission?
        /// Runs the check after the delay unless the returned task is
        /// cancelled. Injected so a test can fire it at a moment it chooses.
        typealias TimerScheduler = @Sendable (Duration, @escaping @Sendable () async -> Void) -> Task<Void, Never>

        static let sleepingTimer: TimerScheduler = { delay, check in
            Task {
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled else { return }
                await check()
            }
        }

        private static let readSize = 64 * 1024
        private static let sendChunkSize = 64 * 1024

        private enum Phase {
            case head
            /// Reading a small request until the accumulated bytes reach
            /// `total`.
            case body(total: Int)
            /// Discarding the body of a refused request. `remaining` is nil
            /// when its length is unknown; `thenSend` is the response still to
            /// send once the body is read, nil when it was sent first.
            case draining(remaining: Int?, discarded: Int, thenSend: HTTPResponse?)
            /// Writing an admitted upload's body to `sink`; `remaining` bytes
            /// are still to come, and `head` is what it is routed with.
            case spooling(remaining: Int, head: HTTPRequest.Head)
            /// Nothing more is read: the request is being routed, or the
            /// response is all that is left.
            case notReading
        }

        private let transport: any RPCConnectionTransport
        private let guardContext: RPCGuardContext
        private let limits: RPCConnectionLimits
        private let router: Router
        private let admitUpload: UploadAdmitter?
        private let scheduleTimer: TimerScheduler
        private let now: @Sendable () -> ContinuousClock.Instant
        /// Set when the connection is over the server's cap: every request on
        /// it is refused with this, after the guards.
        private let overCapacity: HTTPResponse?
        /// Runs from the transport's state handler when the connection ends,
        /// whichever path ended it.
        private let onClose: @Sendable () -> Void

        private var phase = Phase.head
        /// Every byte of a small request, head and body. Outside `phase` so an
        /// append grows it in place: held in the enum, each append would copy
        /// the whole buffer, and a client sending a byte at a time would cost a
        /// full copy per byte.
        private var accumulator = RPCRequestFraming.HeadAccumulator()
        private var finished = false
        /// The sink of an admitted upload until it is finished or discarded.
        private var sink: (any UploadSink)?
        /// The drain bound of the refusal in progress (`refuse`).
        private var drainLimit = 0
        private var outbound = Data()
        private var outboundOffset = 0
        private var sendFinished = false
        /// Bumped by every received chunk and every completed send.
        private var progress = 0
        /// When `progress` last moved, so a re-armed check covers only what is
        /// left of the period since then.
        private var lastProgress: ContinuousClock.Instant
        /// Bumped by every arm and disarm, so a check of an older timer that
        /// was already running when it was replaced does nothing.
        private var timerGeneration = 0
        private var timerTask: Task<Void, Never>?
        private var headDeadline: Task<Void, Never>?
        /// The deadline passed while the status of a refusal was still being
        /// sent; the connection closes as soon as it is out.
        private var deadlinePassed = false

        init(
            transport: any RPCConnectionTransport,
            guardContext: RPCGuardContext,
            limits: RPCConnectionLimits,
            scheduleTimer: @escaping TimerScheduler = RPCConnectionReader.sleepingTimer,
            now: @escaping @Sendable () -> ContinuousClock.Instant = { .now },
            overCapacity: HTTPResponse? = nil,
            onClose: @escaping @Sendable () -> Void = {},
            admitUpload: UploadAdmitter? = nil,
            router: @escaping Router,
        ) {
            self.transport = transport
            self.guardContext = guardContext
            self.limits = limits
            self.scheduleTimer = scheduleTimer
            self.now = now
            lastProgress = now()
            self.overCapacity = overCapacity
            self.onClose = onClose
            self.admitUpload = admitUpload
            self.router = router
        }

        func start() {
            let onClose = onClose
            transport.start { [self] in
                onClose()
                Task { await self.finish() }
            }
            armIdleTimer()
            // A fixed deadline, not the injected scheduler: nothing re-arms it.
            headDeadline = Self.sleepingTimer(limits.headTimeout) { [weak self] in await self?.headDeadlinePassed() }
            requestReceive()
        }

        /// A request that passes the guards cancels the deadline; only a head
        /// still arriving or a refusal still draining is closed. A status that
        /// is still going out is let finish first: cancelling with it unsent
        /// would reset the connection and lose the status. When the body was to
        /// be read before the status (a refusal of a request of 64 KiB or
        /// less), the status has not been sent yet, so the cut loses it and the
        /// client sees a bare close.
        private func headDeadlinePassed() {
            guard !finished else { return }
            switch phase {
            case .head:
                logger.info("RPC connection closed: no complete head after \(self.limits.headTimeout, privacy: .public)")
                finish()

            case let .draining(_, _, thenSend):
                logger.info("RPC connection closed: refused body still arriving after \(self.limits.headTimeout, privacy: .public)")
                if thenSend == nil, !sendFinished {
                    deadlinePassed = true // closed by `closeIfDone` once the status is out
                } else {
                    finish()
                }

            case .body, .spooling, .notReading:
                break
            }
        }

        // MARK: - Receiving

        private func requestReceive() {
            transport.receive(maximumLength: Self.readSize) { [self] data, isComplete, error in
                Task { await self.received(data, isComplete: isComplete, error: error) }
            }
        }

        private func received(_ data: Data?, isComplete: Bool, error: NWError?) async {
            guard !finished else { return }
            if let error {
                logger.warning("RPC connection error: \(error.localizedDescription, privacy: .public)")
                finish()
                return
            }
            let chunk = data ?? Data()
            if !chunk.isEmpty { noteProgress() }
            switch phase {
            case .head:
                let outcome = accumulator.append(chunk)
                await headProgressed(outcome, peerClosed: isComplete)

            case .body:
                accumulator.appendBody(chunk)
                await bodyProgressed(peerClosed: isComplete)

            case let .draining(remaining, discarded, thenSend):
                drained(chunk.count, remaining: remaining, discarded: discarded, thenSend: thenSend, peerClosed: isComplete)

            case let .spooling(remaining, head):
                await spooled(chunk, remaining: remaining, head: head, peerClosed: isComplete)

            case .notReading:
                break
            }
        }

        private func headProgressed(
            _ outcome: RPCRequestFraming.HeadAccumulator.Outcome, peerClosed: Bool,
        ) async {
            switch outcome {
            case .needMore:
                if peerClosed { finish() } else { requestReceive() }

            case .overflow, .malformed:
                finish()

            case let .complete(head, headLength):
                let rejection = DebugRPCServer.guardRejection(
                    headers: head.headers, expectedAuth: guardContext.expectedAuth, port: guardContext.port,
                )
                let decision = RPCRequestFraming.decide(
                    head: head, headLength: headLength, guardRejection: rejection, overCapacity: overCapacity,
                    uploadLimit: limits.uploadByteLimit,
                )
                switch decision {
                case let .small(bodyLength):
                    headDeadline?.cancel() // admitted: the deadline no longer applies
                    phase = .body(total: headLength + bodyLength)
                    await bodyProgressed(peerClosed: peerClosed)

                case let .reject(response, declaredBodyLength):
                    let bodyRead = accumulator.buffer.count - headLength
                    refuse(response, outstanding: declaredBodyLength.map { max(0, $0 - bodyRead) }, peerClosed: peerClosed)

                case let .spool(bodyLength):
                    await admit(head, headLength: headLength, bodyLength: bodyLength, peerClosed: peerClosed)
                }
            }
        }

        private func bodyProgressed(peerClosed: Bool) async {
            guard case let .body(total) = phase else { return }
            guard accumulator.buffer.count >= total else {
                if peerClosed { finish() } else { requestReceive() }
                return
            }
            phase = .notReading
            guard let request = HTTPRequest.parse(accumulator.buffer) else {
                finish()
                return
            }
            // A route may legitimately take long (`/v1/transcribe` blocks up to
            // 30 minutes), so the connection is not idle while it runs.
            disarmIdleTimer()
            let response = await router(request)
            guard !finished else { return }
            guard let response else {
                // The server is gone: nobody is left to answer for it.
                finish()
                return
            }
            armIdleTimer()
            send(response)
        }

        // MARK: - Uploads

        /// One main-actor turn decides: a refusal goes through `refuse` like
        /// any other, an accepted upload has its body written to the sink. The
        /// head deadline stops applying once admitted; the idle timer stays
        /// armed until the last byte.
        private func admit(_ head: HTTPRequest.Head, headLength: Int, bodyLength: Int, peerClosed: Bool) async {
            phase = .notReading // nothing is read while the server decides
            let admission = await admitUpload?(head, bodyLength)
            guard !finished else {
                if case let .accept(sink) = admission { sink.discard() }
                return
            }
            let earlyCount = accumulator.buffer.count - headLength
            switch admission {
            case nil:
                finish()

            case let .refuse(response):
                headDeadline?.cancel() // past the token check: the idle timer bounds the drain, like a write failure's
                refuse(response, outstanding: max(0, bodyLength - earlyCount), peerClosed: peerClosed, drainLimit: limits.uploadByteLimit)

            case let .accept(sink):
                headDeadline?.cancel()
                self.sink = sink
                let early = accumulator.buffer.suffix(earlyCount) // a slice shares the storage
                accumulator = RPCRequestFraming.HeadAccumulator() // the body never accumulates
                if earlyCount < bodyLength, !peerClosed, RPCRequestFraming.expectsContinue(head) {
                    sendInterim(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
                }
                phase = .spooling(remaining: bodyLength, head: head)
                await spooled(early, remaining: bodyLength, head: head, peerClosed: peerClosed)
            }
        }

        /// Write the part of `chunk` that belongs to the body. A write that
        /// fails discards the file and answers 500 through the refusal path,
        /// so the client can finish sending and read it.
        private func spooled(_ chunk: Data, remaining: Int, head: HTTPRequest.Head, peerClosed: Bool) async {
            guard let sink else { return }
            let piece = chunk.prefix(remaining)
            do {
                if !piece.isEmpty { try sink.write(piece) }
            } catch {
                logger.error("RPC upload write failed: \(error.localizedDescription, privacy: .public)")
                discardUpload()
                refuse(.internalServerError(), outstanding: remaining - piece.count, peerClosed: peerClosed, drainLimit: limits.uploadByteLimit)
                return
            }
            let left = remaining - piece.count
            if left == 0 {
                phase = .notReading
                await completeUpload(sink, head: head)
            } else if peerClosed {
                finish() // cut short: the partial file goes with the connection
            } else {
                phase = .spooling(remaining: left, head: head)
                requestReceive()
            }
        }

        private func completeUpload(_ sink: any UploadSink, head: HTTPRequest.Head) async {
            self.sink = nil
            let file: URL
            do {
                file = try sink.finish()
            } catch {
                logger.error("RPC upload not stored: \(error.localizedDescription, privacy: .public)")
                send(.internalServerError())
                return
            }
            disarmIdleTimer()
            let request = HTTPRequest(method: head.method, path: head.path, headers: head.headers, spooledBody: file)
            let response = await router(request)
            // Only a 200 registered the file; with any other answer, or with the
            // server gone, nobody would ever name it, so it goes now, even when
            // the connection ended meanwhile.
            if response?.status != 200 { try? FileManager.default.removeItem(at: file) }
            guard !finished else { return }
            guard let response else { finish(); return }
            armIdleTimer()
            send(response)
        }

        private func discardUpload() {
            sink?.discard()
            sink = nil
        }

        /// An interim response (`100 Continue`): counts as progress and ends
        /// nothing, unlike `send`.
        private func sendInterim(_ data: Data) {
            transport.send(data) { [self] error in
                Task { await self.interimSent(error: error) }
            }
        }

        private func interimSent(error: NWError?) {
            guard !finished else { return }
            if error != nil { finish() } else { noteProgress() }
        }

        // MARK: - Refusing

        /// The one way a request is refused. `outstanding` is the declared body
        /// not read yet, nil when unknown; `drainLimit` defaults to
        /// `limits.drainByteLimit`.
        private func refuse(_ response: HTTPResponse, outstanding: Int?, peerClosed: Bool, drainLimit: Int? = nil) {
            self.drainLimit = drainLimit ?? limits.drainByteLimit
            if peerClosed || outstanding == 0 {
                phase = .notReading
                send(response)
                return
            }
            let readFirst = outstanding.map { $0 <= RPCRequestFraming.maxRequestBytes } ?? false
            phase = .draining(remaining: outstanding, discarded: 0, thenSend: readFirst ? response : nil)
            if !readFirst { send(response) }
            requestReceive()
        }

        private func drained(_ count: Int, remaining: Int?, discarded: Int, thenSend: HTTPResponse?, peerClosed: Bool) {
            let left = remaining.map { $0 - count }
            let total = discarded + count
            if peerClosed || (left ?? 1) <= 0 {
                phase = .notReading
                if let thenSend { send(thenSend) } else { closeIfDone() }
            } else if total >= drainLimit {
                finish()
            } else {
                phase = .draining(remaining: left, discarded: total, thenSend: thenSend)
                requestReceive()
            }
        }

        // MARK: - Sending

        /// Sent in 64 KiB pieces, so each completed piece counts as progress.
        private func send(_ response: HTTPResponse) {
            outbound = response.serialize()
            outboundOffset = 0
            sendNextChunk()
        }

        private func sendNextChunk() {
            let end = min(outboundOffset + Self.sendChunkSize, outbound.count)
            let chunk = outbound[outboundOffset ..< end] // a slice shares the storage, no copy
            outboundOffset = end
            transport.send(chunk) { [self] error in
                Task { await self.chunkSent(error: error) }
            }
        }

        private func chunkSent(error: NWError?) {
            guard !finished else { return }
            if error != nil {
                finish()
                return
            }
            noteProgress()
            if outboundOffset < outbound.count {
                sendNextChunk()
            } else {
                sendFinished = true
                closeIfDone()
            }
        }

        // MARK: - Idle timer

        private func noteProgress() {
            progress += 1
            lastProgress = now()
        }

        private func armIdleTimer(after delay: Duration? = nil) {
            timerTask?.cancel()
            timerGeneration += 1
            let generation = timerGeneration
            let stamp = progress
            timerTask = scheduleTimer(delay ?? limits.idleTimeout) { [weak self] in
                await self?.idleTimerFired(generation: generation, stamp: stamp)
            }
        }

        private func disarmIdleTimer() {
            timerTask?.cancel()
            timerTask = nil
            timerGeneration += 1
        }

        private func idleTimerFired(generation: Int, stamp: Int) {
            guard !finished, generation == timerGeneration else { return }
            if progress == stamp {
                logger.info("RPC connection closed after \(self.limits.idleTimeout, privacy: .public) without progress")
                finish()
            } else {
                // Only the rest of the period since the last progress, so the
                // timeout is the documented one and not up to twice that.
                armIdleTimer(after: max(.zero, limits.idleTimeout - (now() - lastProgress)))
            }
        }

        // MARK: - End

        private func closeIfDone() {
            guard sendFinished else { return }
            if deadlinePassed {
                finish()
            } else if case .notReading = phase {
                finish()
            }
        }

        private func finish() {
            guard !finished else { return }
            finished = true
            discardUpload()
            disarmIdleTimer()
            headDeadline?.cancel()
            transport.cancel()
        }
    }
#endif
