#if !APPSTORE
    import Foundation
    import os

    /// A web server on this Mac for one test: answers every request with one
    /// status, and keeps what it got.
    final class WebhookReceiver: Sendable {
        struct Request {
            let path: String
            let headers: [String: String]
            let body: Data

            func json() throws -> [String: Any] {
                try JSONSerialization.jsonObject(with: body) as? [String: Any] ?? [:]
            }
        }

        let port: UInt16
        private let listener: Int32
        private let received = OSAllocatedUnfairLock(initialState: [Request]())

        /// - Parameter status: nil to take the request and never answer.
        init(status: Int? = 200) throws {
            let listener = socket(AF_INET, SOCK_STREAM, 0)
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            let isBound = withUnsafeMutablePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                    bind(listener, address, size) == 0 && listen(listener, 8) == 0 && getsockname(listener, address, &size) == 0
                }
            }
            guard isBound else { throw POSIXError(.EADDRNOTAVAIL) }
            self.listener = listener
            port = UInt16(bigEndian: address.sin_port)
            Thread.detachNewThread { [received] in
                while case let connection = accept(listener, nil, nil), connection >= 0 {
                    guard let request = Self.read(connection) else { continue }
                    received.withLock { $0.append(request) }
                    guard let status else { continue }
                    let answer = Array("HTTP/1.1 \(status) X\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
                    _ = write(connection, answer, answer.count)
                    close(connection)
                }
            }
        }

        var url: String {
            "http://127.0.0.1:\(port)/hook"
        }

        var requests: [Request] {
            received.withLock(\.self)
        }

        func stop() {
            shutdown(listener, SHUT_RDWR)
            close(listener)
        }

        private static func read(_ connection: Int32) -> Request? {
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                if let end = data.range(of: Data("\r\n\r\n".utf8)) {
                    let lines = String(bytes: data[..<end.lowerBound], encoding: .utf8)?.components(separatedBy: "\r\n") ?? []
                    let headers = lines.dropFirst().reduce(into: [String: String]()) { headers, line in
                        let parts = line.split(separator: ":", maxSplits: 1)
                        if parts.count == 2 { headers[parts[0].lowercased()] = parts[1].trimmingCharacters(in: .whitespaces) }
                    }
                    let body = data[end.upperBound...]
                    if body.count >= Int(headers["content-length"] ?? "") ?? 0 { return Request(
                        path: lines[0].split(separator: " ").dropFirst().first.map(String.init) ?? "",
                        headers: headers,
                        body: Data(body),
                    ) }
                }
                let count = Darwin.read(connection, &buffer, buffer.count)
                guard count > 0 else { return nil }
                data.append(contentsOf: buffer.prefix(count))
            }
        }
    }
#endif
