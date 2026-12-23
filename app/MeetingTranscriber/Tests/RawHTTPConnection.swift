#if !APPSTORE
    import Foundation
    import Network

    /// A raw TCP client for tests that need bytes URLSession would not send: a
    /// chosen `Host` header, a body written in pieces, a request left half
    /// sent, a connection that never reads. Every wait has a deadline and
    /// reports running into it, so a server that hangs fails a test instead of
    /// blocking it.
    final class RawHTTPConnection: Sendable {
        enum HeadResult: Equatable {
            /// The status line and headers, up to the blank line.
            case head(String)
            /// The server closed (or reset) the connection before a full head.
            case closed
            case timedOut

            var statusLine: String? {
                guard case let .head(text) = self else { return nil }
                return text.components(separatedBy: "\r\n").first
            }
        }

        private let connection: NWConnection
        private let queue = DispatchQueue(label: "test.raw-http-connection")

        /// Asks for any free source port. Left to itself, `NWConnection` can pick
        /// one that cannot work: if `port` was the client port of an earlier
        /// connection, it takes that connection's server port, and while the pair
        /// is held in TIME_WAIT the connect fails with "Address already in use".
        /// `restart()` and a new `NWConnection` then fail the same way for about
        /// 30 s (measured on macOS 27.3).
        init(port: UInt16) {
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: 0)
            connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port) ?? .any, using: parameters)
        }

        /// The source port; nil before the connection is established.
        var localPort: UInt16? {
            guard case let .hostPort(_, port)? = connection.currentPath?.localEndpoint else { return nil }
            return port.rawValue
        }

        deinit {
            connection.cancel()
        }

        /// Connect; true once the TCP connection is established.
        ///
        /// `.waiting` counts as a failure: the attempt was turned down, and
        /// without a change of the network path there is no other one, so
        /// waiting on would only report a client that never connected as a
        /// server that never answered.
        func open(timeout: TimeInterval = 5) async -> Bool {
            await Self.firstOf(timeout: timeout, timeoutValue: false) { [connection, queue] resume in
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready: resume(true)
                    case .waiting, .failed, .cancelled: resume(false)
                    default: break
                    }
                }
                connection.start(queue: queue)
            }
        }

        /// Write `data`; true when the stack accepted all of it.
        func send(_ data: Data, timeout: TimeInterval = 10) async -> Bool {
            await Self.firstOf(timeout: timeout, timeoutValue: false) { [connection] resume in
                connection.send(content: data, completion: .contentProcessed { resume($0 == nil) })
            }
        }

        /// Write `count` filler bytes in pieces, each after the previous one
        /// was accepted, optionally pausing between them. Returns how many bytes
        /// were accepted before the first failed write; stops when the task
        /// running it is cancelled.
        func sendFiller(_ count: Int, piece: Int = 64 * 1024, pause: Duration? = nil) async -> Int {
            var accepted = 0
            while accepted < count, !Task.isCancelled {
                let size = min(piece, count - accepted)
                guard await send(Data(repeating: UInt8(ascii: "B"), count: size)) else { break }
                accepted += size
                if let pause { try? await Task.sleep(for: pause) }
            }
            return accepted
        }

        /// Read until the response head is in, the server closes, or the
        /// deadline passes.
        func readHead(timeout: TimeInterval = 5) async -> HeadResult {
            await Self.firstOf(timeout: timeout, timeoutValue: .timedOut) { [self] resume in
                receiveHead(accumulated: Data(), resume: resume)
            }
        }

        /// Read until the server ends the connection. Returns the bytes read,
        /// or nil when the connection was still open at the deadline.
        func readToEnd(timeout: TimeInterval = 5) async -> Int? {
            await Self.firstOf(timeout: timeout, timeoutValue: nil) { [self] resume in
                receiveToEnd(count: 0, resume: resume)
            }
        }

        /// Read until the server ends the connection and return every byte of
        /// the response, head and body, or nil when it was still open at the
        /// deadline. The server closes after each response.
        func readResponse(timeout: TimeInterval = 5) async -> Data? {
            await Self.firstOf(timeout: timeout, timeoutValue: nil) { [self] resume in
                receiveAll(accumulated: Data(), resume: resume)
            }
        }

        func close() {
            connection.cancel()
        }

        private func receiveAll(accumulated: Data, resume: @escaping @Sendable (Data?) -> Void) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [self] data, _, isComplete, error in
                var buffer = accumulated
                if let data { buffer.append(data) }
                if isComplete || error != nil {
                    resume(buffer)
                } else {
                    receiveAll(accumulated: buffer, resume: resume)
                }
            }
        }

        private func receiveHead(accumulated: Data, resume: @escaping @Sendable (HeadResult) -> Void) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [self] data, _, isComplete, error in
                var buffer = accumulated
                if let data { buffer.append(data) }
                if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                    resume(.head(String(bytes: buffer.prefix(upTo: end.lowerBound), encoding: .utf8) ?? ""))
                } else if isComplete || error != nil {
                    resume(.closed)
                } else {
                    receiveHead(accumulated: buffer, resume: resume)
                }
            }
        }

        private func receiveToEnd(count: Int, resume: @escaping @Sendable (Int?) -> Void) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [self] data, _, isComplete, error in
                let total = count + (data?.count ?? 0)
                if isComplete || error != nil {
                    resume(total)
                } else {
                    receiveToEnd(count: total, resume: resume)
                }
            }
        }

        /// Run `body`, resuming with the first value it reports or with
        /// `timeoutValue` after `timeout`, whichever comes first.
        private static func firstOf<T: Sendable>(
            timeout: TimeInterval, timeoutValue: T, _ body: (@escaping @Sendable (T) -> Void) -> Void,
        ) async -> T {
            await withCheckedContinuation { continuation in
                let once = OnceResumer(continuation)
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { once.resume(timeoutValue) }
                body { once.resume($0) }
            }
        }
    }

    /// Resumes a continuation once; later calls are ignored.
    private final class OnceResumer<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T, Never>?

        init(_ continuation: CheckedContinuation<T, Never>) {
            self.continuation = continuation
        }

        func resume(_ value: T) {
            lock.lock()
            let pending = continuation
            continuation = nil
            lock.unlock()
            pending?.resume(returning: value)
        }
    }
#endif
