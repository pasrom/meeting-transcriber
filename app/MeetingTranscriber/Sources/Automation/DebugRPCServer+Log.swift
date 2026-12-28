import Core

#if !APPSTORE
    import Foundation

    /// One line of the app's own log as `GET /log` returns it.
    package struct RPCLogEntry: Encodable, Sendable {
        let date: Date
        /// `debug`, `info`, `notice`, `warning`, `error`, `fault` or
        /// `undefined`. Debug lines stay in the in-process buffer for this
        /// route and are not written to the daily file.
        let level: String
        let subsystem: String
        let category: String
        let message: String
    }

    /// The body of `GET /log`: the entries, oldest first, and whether older
    /// ones in the requested window are missing. `truncated` is set when
    /// `limit` cut them, or when `DiagnosticLogStore` has dropped a line
    /// whose date is not before `since`.
    struct RPCLogResponse: Encodable {
        let entries: [RPCLogEntry]
        let truncated: Bool
    }

    /// The query parameters of `GET /log`.
    ///
    /// `since` is a number of seconds back from the moment the request is
    /// served, not a date: a driver script then needs no clock format and no
    /// agreement on time zones with the app, and the app's own clock decides
    /// the cutoff. `limit` is how many entries, at most, the response carries;
    /// the newest are kept.
    struct RPCLogQuery: Equatable {
        static let defaultSinceSeconds: TimeInterval = 300
        static let defaultLimit = 500
        /// Also bounds what a read holds in memory: the collector holds fewer
        /// than `2 * limit` entries while the reader walks the store.
        static let maxLimit = 5000

        let sinceSeconds: TimeInterval
        let limit: Int

        /// nil when a parameter is present and malformed: `since` must be a
        /// finite number of seconds, zero or more, and `limit` a whole number,
        /// one or more. A `limit` above `maxLimit` is lowered to it. A parameter
        /// with no value counts as absent, unknown ones are ignored, and for a
        /// repeated one the first value counts.
        static func parse(target: String) -> Self? {
            var since = defaultSinceSeconds
            if let raw = HTTPRequest.queryValues(target: target, key: "since").first {
                guard let value = Double(raw), value.isFinite, value >= 0 else { return nil }
                since = value
            }
            var limit = defaultLimit
            if let raw = HTTPRequest.queryValues(target: target, key: "limit").first {
                guard let value = Int(raw), value >= 1 else { return nil }
                limit = min(value, maxLimit)
            }
            return Self(sinceSeconds: since, limit: limit)
        }
    }

    /// Collects what `GET /log` returns from the entries a reader hands it:
    /// the app's own subsystems only, from `since` on, and of those the
    /// newest `limit`, oldest first. Filtering before keeping is what stops a
    /// foreign or older entry from using up `limit`. Holds fewer than
    /// `2 * limit` entries at any time, however many it is handed: once it
    /// reaches that it drops the older half in one go, one copy per `limit`
    /// entries rather than per entry.
    struct RPCLogCollector {
        let since: Date
        let limit: Int
        private var held: [RPCLogEntry] = []
        private var accepted = 0

        mutating func add(_ entry: RPCLogEntry) {
            guard entry.date >= since, Self.isAppLogSubsystem(entry.subsystem) else { return }
            accepted += 1
            held.append(entry)
            if held.count >= 2 * limit { held.removeFirst(held.count - limit) }
            // The memory bound the type promises, checked where tests can trip
            // it without `held` being visible outside the type.
            assert(held.count < 2 * limit, "the collector outgrew its bound")
        }

        var response: RPCLogResponse {
            RPCLogResponse(entries: Array(held.suffix(limit)), truncated: accepted > limit)
        }

        /// True when the store dropped a line whose date is still inside the
        /// requested window: `since` is not after that newest dropped date.
        static func windowMissesDroppedLines(since: Date, newestDropped: Date?) -> Bool {
            guard let newestDropped else { return false }
            return since <= newestDropped
        }

        /// `com.meetingtranscriber` and its children (`.audiotap`), not a
        /// lookalike such as `com.meetingtranscriberx`.
        static func isAppLogSubsystem(_ subsystem: String) -> Bool {
            subsystem == AppPaths.logSubsystem || subsystem.hasPrefix(AppPaths.logSubsystem + ".")
        }
    }

    extension DebugRPCServer {
        /// Hands `visit` the entries from `since` on, oldest first, one at a
        /// time, so the caller decides what to keep. Returns the newest date
        /// of a line the store has dropped, or nil when none was dropped.
        /// The production reader is `diagnosticLogReader`; tests inject their
        /// own.
        package typealias LogReader = @Sendable (_ since: Date, _ visit: (RPCLogEntry) -> Void) throws -> Date?

        /// `GET /log` handler. Debug only and deliberately not under `/v1`:
        /// log lines can carry meeting titles and participant names, so they
        /// get no stability contract that would invite outside clients.
        ///
        /// The store is read, filtered and encoded on a detached task, never
        /// on the main actor that serves the route: a snapshot of a long-running
        /// process can hold thousands of lines, and up to `maxLimit` entries
        /// are encoded. One read at a time: a client that times out does not
        /// cancel its walk, so a polling driver would otherwise stack walks
        /// inside the app it is measuring. There is no timeout: a snapshot
        /// that never returned would keep this server answering 429 until the
        /// API is turned off and on again, which builds a new server; the hung
        /// walk stays parked on its thread, and a new server can start another
        /// one. Accepted for a debug route, since no hang has been seen. 400 on
        /// a malformed query and 429 while another read runs (the store is
        /// not read for either), 503 when the store cannot be read.
        func logResponse(target: String) async -> HTTPResponse {
            guard let query = RPCLogQuery.parse(target: target) else { return HTTPResponse.badRequest() }
            guard !logReadInFlight else {
                return HTTPResponse(
                    status: 429, reason: "Too Many Requests",
                    body: Data("another log read is still running\n".utf8), contentType: "text/plain",
                )
            }
            logReadInFlight = true
            defer { logReadInFlight = false }
            let since = Date().addingTimeInterval(-query.sinceSeconds)
            let reader = logReader
            let outcome = await Task.detached(priority: .utility) { () -> Result<Data, any Error> in
                Result {
                    var collector = RPCLogCollector(since: since, limit: query.limit)
                    let newestDropped = try reader(since) { collector.add($0) }
                    let collected = collector.response
                    let droppedInWindow = RPCLogCollector.windowMissesDroppedLines(
                        since: since, newestDropped: newestDropped,
                    )
                    let response = RPCLogResponse(
                        entries: collected.entries,
                        truncated: collected.truncated || droppedInWindow,
                    )
                    return try Self.logEncoder.encode(response)
                }
            }.value
            switch outcome {
            case let .success(json):
                return HTTPResponse.ok(body: json, contentType: "application/json")

            case .failure(is EncodingError):
                return HTTPResponse.internalServerError()

            case let .failure(error):
                return HTTPResponse.serviceUnavailable(
                    "log store unavailable (\(DiagnosticExporter.errorCode(error)))\n",
                )
            }
        }

        /// This process's entries from the in-process diagnostic store.
        /// Standard users cannot open `OSLogStore`, so `GET /log` reads the
        /// lines `Logger` recorded. The diagnostics export reads the same
        /// lines from the persistent file (`DiagnosticExporter`).
        nonisolated static let diagnosticLogReader: LogReader = { since, visit in
            readDiagnosticLog(store: .shared, since: since, visit: visit)
        }

        /// Reads `store` for `GET /log`. Tests pass a store of their own so
        /// eviction in this process cannot change another test's `truncated`.
        nonisolated static func readDiagnosticLog(
            store: DiagnosticLogStore,
            since: Date,
            visit: (RPCLogEntry) -> Void,
        ) -> Date? {
            let read = store.read(since: since)
            for entry in read.entries {
                visit(RPCLogEntry(
                    date: entry.date, level: entry.level,
                    subsystem: entry.subsystem, category: entry.category, message: entry.message,
                ))
            }
            return read.newestDroppedDate
        }

        nonisolated private static let logDateStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

        /// ISO 8601 with fractional seconds: entries a few milliseconds apart
        /// stay distinguishable.
        nonisolated private static var logEncoder: JSONEncoder {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .custom { date, encoder in
                var container = encoder.singleValueContainer()
                try container.encode(date.formatted(logDateStyle))
            }
            return encoder
        }
    }
#endif
