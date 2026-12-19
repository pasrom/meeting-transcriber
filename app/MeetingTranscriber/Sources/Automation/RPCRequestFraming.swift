#if !APPSTORE
    import Foundation

    /// Pure framing decisions for one `DebugRPCServer` connection: where the
    /// request head ends, and what to do with the body once the head is known.
    /// No sockets here; `RPCConnectionReader` feeds it bytes and acts on the
    /// outcome, so every rule is testable without a connection.
    enum RPCRequestFraming {
        /// Cap on the request head, and on head plus body of a request that is
        /// read into memory and routed. A larger declared request is answered
        /// (413) instead; a head that does not end within it closes the
        /// connection without a response.
        static let maxRequestBytes = 64 * 1024

        /// The one route whose body is streamed to a file instead of being
        /// read into memory (`DebugRPCServer+Upload`).
        static let uploadPath = "/v1/upload"

        private static let headTerminator = Data("\r\n\r\n".utf8)

        /// Collects bytes until the blank line that ends the head. Each append
        /// searches only the new bytes plus the three before them, so a request
        /// delivered in many small reads costs no re-scan of what came earlier.
        struct HeadAccumulator {
            enum Outcome: Equatable {
                case needMore
                /// No blank line within `maxRequestBytes`, or a head longer
                /// than that.
                case overflow
                /// A complete head that `HTTPRequest.parseHead` refuses.
                case malformed
                /// `headLength` counts the blank line; `buffer` holds the head
                /// and every body byte received with it.
                case complete(HTTPRequest.Head, headLength: Int)
            }

            /// Every byte appended so far, head and body alike.
            private(set) var buffer = Data()

            /// Append body bytes once the head is complete; no search.
            mutating func appendBody(_ data: Data) {
                buffer.append(data)
            }

            mutating func append(_ data: Data) -> Outcome {
                let searchStart = max(0, buffer.count - (RPCRequestFraming.headTerminator.count - 1))
                buffer.append(data)
                guard let range = buffer.range(of: RPCRequestFraming.headTerminator, in: searchStart ..< buffer.count)
                else {
                    return buffer.count > RPCRequestFraming.maxRequestBytes ? .overflow : .needMore
                }
                guard range.upperBound <= RPCRequestFraming.maxRequestBytes else { return .overflow }
                guard let head = HTTPRequest.parseHead(buffer.subdata(in: 0 ..< range.lowerBound)) else {
                    return .malformed
                }
                return .complete(head, headLength: range.upperBound)
            }
        }

        enum Decision: Equatable {
            /// The request passed the guards: read `bodyLength` body bytes into
            /// memory, then route it.
            case small(bodyLength: Int)
            /// `POST /v1/upload` that passed the guards: ask the server to
            /// admit it, then stream `bodyLength` body bytes to a file.
            case spool(bodyLength: Int)
            /// Answer `response` without routing. `declaredBodyLength` is nil
            /// when the body's length is unknown (chunked or a malformed
            /// `Content-Length`).
            case reject(HTTPResponse, declaredBodyLength: Int?)
        }

        /// Whether the client waits for `100 Continue` before it sends the
        /// body. Sent only for an admitted upload: every other request is
        /// refused or read within 64 KiB, and a refusal answers with the final
        /// status instead.
        static func expectsContinue(_ head: HTTPRequest.Head) -> Bool {
            head.headers["expect"]?.lowercased() == "100-continue"
        }

        /// The body length a head declares: 0 without `Content-Length`, nil when
        /// it cannot be known, because the body is chunked or `Content-Length`
        /// is not a non-negative decimal integer.
        static func declaredBodyLength(_ head: HTTPRequest.Head) -> Int? {
            if head.headers["transfer-encoding"] != nil { return nil }
            guard let raw = head.headers["content-length"] else { return 0 }
            guard !raw.isEmpty, raw.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            return Int(raw)
        }

        /// What to do once the head is complete. Checked in this order, so a
        /// caller without a valid token learns nothing about the limits: the
        /// guards (`guardRejection`, 403 or 401), the connection over the
        /// server's cap (`overCapacity`, 503), `Transfer-Encoding` present
        /// (411), `Content-Length` malformed (400), head plus body over
        /// `maxRequestBytes` (413). Only a request that passes all of them is
        /// `small`: a caller without the token never gets a body read for
        /// routing, which it could otherwise send slowly to hold the connection.
        /// `route` still runs the guards for its own callers.
        ///
        /// `POST /v1/upload` has its own limit, `uploadLimit`, instead of
        /// `maxRequestBytes`, needs a `Content-Length` (411 without one) and is
        /// `spool` once it passes: its body goes to a file, never into memory.
        static func decide(
            head: HTTPRequest.Head, headLength: Int, guardRejection: HTTPResponse?, overCapacity: HTTPResponse? = nil,
            uploadLimit: Int = RPCConnectionLimits().uploadByteLimit,
        ) -> Decision {
            let declared = declaredBodyLength(head)
            if let guardRejection { return .reject(guardRejection, declaredBodyLength: declared) }
            let isUpload = head.method == "POST" && head.path.prefix { $0 != "?" } == uploadPath
            let problem: HTTPResponse? = if let overCapacity {
                overCapacity
            } else if head.headers["transfer-encoding"] != nil || (isUpload && head.headers["content-length"] == nil) {
                .lengthRequired()
            } else if isUpload, let declared {
                declared > uploadLimit ? .payloadTooLarge() : nil
            } else if let declared {
                // Subtracted, not added: a declared length near `Int.max`
                // would overflow the sum and trap.
                declared > maxRequestBytes - headLength ? .payloadTooLarge() : nil
            } else {
                .badRequest()
            }
            guard let problem else { return isUpload ? .spool(bodyLength: declared ?? 0) : .small(bodyLength: declared ?? 0) }
            return .reject(problem, declaredBodyLength: declared)
        }
    }
#endif
