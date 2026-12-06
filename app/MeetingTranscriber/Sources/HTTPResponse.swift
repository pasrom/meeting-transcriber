#if !APPSTORE
    import Foundation

    /// Minimal HTTP/1.1 response serialization for `DebugRPCServer`.
    /// Line-cap split out of DebugRPCServer.swift — pure value type.
    struct HTTPResponse: Equatable {
        let status: Int
        let reason: String
        let body: Data
        let contentType: String

        static func ok(body: Data, contentType: String) -> Self {
            Self(status: 200, reason: "OK", body: body, contentType: contentType)
        }

        /// 200 with the plain-text `ok\n` body used by fire-and-forget actions.
        static func ok() -> Self {
            ok(body: Data("ok\n".utf8), contentType: "text/plain")
        }

        static func notFound() -> Self {
            Self(status: 404, reason: "Not Found", body: Data(), contentType: "text/plain")
        }

        static func unauthorized() -> Self {
            Self(status: 401, reason: "Unauthorized", body: Data(), contentType: "text/plain")
        }

        static func forbidden() -> Self {
            Self(status: 403, reason: "Forbidden", body: Data(), contentType: "text/plain")
        }

        static func badRequest() -> Self {
            Self(status: 400, reason: "Bad Request", body: Data(), contentType: "text/plain")
        }

        /// 409: the job exists but isn't in a state that accepts this action
        /// (e.g. confirm/skip naming on a job not awaiting naming). Distinct
        /// from 404 (unknown job id).
        static func conflict() -> Self {
            Self(status: 409, reason: "Conflict", body: Data(), contentType: "text/plain")
        }

        /// 503: the endpoint is valid but the resource it needs isn't available
        /// right now (e.g. no qualifying window to screenshot or introspect).
        static func serviceUnavailable(_ message: String) -> Self {
            Self(status: 503, reason: "Service Unavailable", body: Data(message.utf8), contentType: "text/plain")
        }

        /// 411: the request announced a chunked body (`Transfer-Encoding`), which
        /// the server does not decode; it needs a `Content-Length`.
        static func lengthRequired() -> Self {
            Self(status: 411, reason: "Length Required", body: Data(), contentType: "text/plain")
        }

        /// 413: the declared request is larger than the server reads.
        static func payloadTooLarge() -> Self {
            Self(status: 413, reason: "Payload Too Large", body: Data(), contentType: "text/plain")
        }

        /// 415: an upload whose file type the import panel does not accept.
        static func unsupportedMediaType() -> Self {
            Self(status: 415, reason: "Unsupported Media Type", body: Data(), contentType: "text/plain")
        }

        /// 429: the request is refused for now and may be sent again later
        /// (one log read at a time, two uploads at a time, a full uploads
        /// folder).
        static func tooManyRequests() -> Self {
            Self(status: 429, reason: "Too Many Requests", body: Data(), contentType: "text/plain")
        }

        /// 507: not enough free space on the volume to store the upload.
        static func insufficientStorage() -> Self {
            Self(status: 507, reason: "Insufficient Storage", body: Data(), contentType: "text/plain")
        }

        /// 500: a server-side fault the request couldn't have prevented (e.g. a
        /// response failed to encode). Distinct from 400, which blames the caller.
        static func internalServerError() -> Self {
            Self(status: 500, reason: "Internal Server Error", body: Data(), contentType: "text/plain")
        }

        func serialize() -> Data {
            var response = "HTTP/1.1 \(status) \(reason)\r\n"
            response += "Content-Type: \(contentType)\r\n"
            response += "Content-Length: \(body.count)\r\n"
            response += "Connection: close\r\n"
            response += "\r\n"
            var out = Data(response.utf8)
            out.append(body)
            return out
        }
    }
#endif
