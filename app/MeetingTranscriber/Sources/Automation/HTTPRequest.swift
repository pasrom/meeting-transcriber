#if !APPSTORE
    import Foundation

    /// Minimal HTTP/1.1 request parsing for `DebugRPCServer`.
    /// Line-cap split out of DebugRPCServer.swift — pure value type.
    struct HTTPRequest: Equatable {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
        /// Where the body was written instead of `body`, for a request the
        /// connection reader streamed to a file (`POST /v1/upload`). Nil for
        /// every other request, whose body is in `body`.
        let spooledBody: URL?

        init(
            method: String, path: String, headers: [String: String] = [:], body: Data = Data(), spooledBody: URL? = nil,
        ) {
            self.method = method
            self.path = path
            self.headers = headers
            self.body = body
            self.spooledBody = spooledBody
        }

        /// Request line and headers, without the body. Header names are
        /// lowercased; a repeated header keeps its last value.
        struct Head: Equatable {
            let method: String
            let path: String
            let headers: [String: String]
        }

        /// Parse the bytes before the blank line that ends the head (the
        /// `\r\n\r\n` itself excluded). nil for a head that is not UTF-8 or
        /// whose request line has fewer than two tokens. The connection reader
        /// calls this once, when the blank line has arrived, to decide how to
        /// read the body; `parse` calls it for the whole request.
        static func parseHead(_ headerData: Data) -> Head? {
            guard let headerString = String(data: headerData, encoding: .utf8) else { return nil }
            let lines = headerString.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else { return nil }
            let parts = requestLine.split(separator: " ")
            guard parts.count >= 2 else { return nil }

            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                let pieces = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: true)
                guard pieces.count == 2 else { continue }
                let key = pieces[0].trimmingCharacters(in: .whitespaces).lowercased()
                let value = pieces[1].trimmingCharacters(in: .whitespaces)
                headers[key] = value
            }
            return Head(method: String(parts[0]), path: String(parts[1]), headers: headers)
        }

        static func parse(_ data: Data) -> Self? {
            let separator = Data("\r\n\r\n".utf8)
            guard let separatorRange = data.range(of: separator) else { return nil }
            guard let head = parseHead(data.subdata(in: 0 ..< separatorRange.lowerBound)) else { return nil }

            let contentLength = head.headers["content-length"].flatMap(Int.init) ?? 0
            // Reject a negative Content-Length before it reaches the body range:
            // `bodyStart ..< bodyStart + contentLength` would otherwise trap on
            // `lowerBound > upperBound`, aborting the process pre-auth.
            guard contentLength >= 0 else { return nil }
            let bodyStart = separatorRange.upperBound
            let availableBody = data.count - bodyStart
            guard availableBody >= contentLength else { return nil }
            let body = data.subdata(in: bodyStart ..< bodyStart + contentLength)
            return Self(method: head.method, path: head.path, headers: head.headers, body: body)
        }

        /// All values for a query-parameter key in a raw request target
        /// (`/path?a=1&b=2`), in order — `["1", "2"]` for `?k=1&k=2`, `[]` when
        /// absent. Returning every match (not just the first) preserves the
        /// repeated-key form on the stability-contracted `/v1` surface. Values
        /// are not percent-decoded — the debug API's parameters are simple
        /// tokens. Shared by the `/v1` include-opt-in and the `/ui/tree` window
        /// selector.
        static func queryValues(target: String, key: String) -> [String] {
            guard let query = target.split(separator: "?", maxSplits: 1).dropFirst().first else { return [] }
            return query.split(separator: "&").compactMap { pair in
                let kv = pair.split(separator: "=", maxSplits: 1)
                guard kv.count == 2, kv[0] == key else { return nil }
                return String(kv[1])
            }
        }
    }
#endif
