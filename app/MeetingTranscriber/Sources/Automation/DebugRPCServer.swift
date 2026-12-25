import Core

#if !APPSTORE
    import Foundation
    import Network
    import os.log
    import Pipeline

    private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "DebugRPCServer")

    /// Local-only HTTP server that exposes app state for shell-driven inspection.
    /// Off by default: started by the Local Automation API toggle in Settings or
    /// by `MEETINGTRANSCRIBER_DEBUG_RPC=1`. Not in the App Store build (`#if !APPSTORE`).
    ///
    /// Bind: `127.0.0.1:9876`. Two layers of defense:
    /// - Origin-header reject blocks browser CSRF / DNS-rebinding (`fetch()` from a
    ///   page on the user's machine sends Origin; curl and native CLIs don't).
    /// - Bearer-token auth, the token written to
    ///   `~/Library/Application Support/MeetingTranscriber/.rpc-token` (chmod 0600)
    ///   and replaced at every server start, keeps other local users on a shared Mac out and adds
    ///   defense-in-depth against compromised processes that lack read access
    ///   to the user's data dir.
    @MainActor
    package final class DebugRPCServer {
        nonisolated static let envVar = "MEETINGTRANSCRIBER_DEBUG_RPC"
        nonisolated package static let defaultPort: UInt16 = 9876
        nonisolated package static let tokenFileURL = AppPaths.dataDir.appendingPathComponent(".rpc-token")
        /// Target of every connection's serial callback queue: concurrent, so
        /// one connection never waits for another, and not the main queue, so a
        /// route that holds the main thread does not stop accepted connections
        /// from being read and refused.
        nonisolated private static let connectionQueue = DispatchQueue(
            label: "com.meetingtranscriber.rpc-connections", attributes: .concurrent,
        )

        /// Constant-time byte-wise equality. Used to compare incoming bearer
        /// tokens against the expected value so an attacker on a shared Mac
        /// can't infer a token by measuring early-mismatch latency. Iterates
        /// the longer of the two strings unconditionally; length differences
        /// still return false but only after walking both fully.
        nonisolated static func constantTimeEquals(_ provided: String, _ expected: String) -> Bool {
            let a = Array(provided.utf8)
            let b = Array(expected.utf8)
            let len = max(a.count, b.count)
            var diff: UInt8 = a.count == b.count ? 0 : 1
            for i in 0 ..< len {
                let av: UInt8 = i < a.count ? a[i] : 0
                let bv: UInt8 = i < b.count ? b[i] : 0
                diff |= (av ^ bv)
            }
            return diff == 0
        }

        /// Validate the request's `Host` header against `127.0.0.1` /
        /// `localhost` (with or without our bound port). Empty Host is
        /// accepted because old HTTP/1.0 clients and our own loopback
        /// probes don't always set one; the bind + bearer check still
        /// gates them. Defense-in-depth against DNS-rebinding payloads
        /// where an attacker's site resolves a hostname to 127.0.0.1
        /// and the browser dutifully sends `Host: evil.example`.
        nonisolated static func isHostAllowed(_ host: String, port: UInt16) -> Bool {
            if host.isEmpty { return true }
            let allowedNoPort: Set = ["127.0.0.1", "localhost"]
            if allowedNoPort.contains(host) { return true }
            let allowedWithPort: Set = ["127.0.0.1:\(port)", "localhost:\(port)"]
            return allowedWithPort.contains(host)
        }

        private let port: NWEndpoint.Port
        /// The JSON body of `GET /state`, encoded by the app, which owns the
        /// snapshot's shape. A throw answers with an empty body.
        private let snapshot: () throws -> Data
        private let speakerActions: SpeakerDBActions
        private let skipNaming: () -> Void
        /// Resolves a parked browser-meeting consent prompt (issue #503) with the
        /// posted `granted` value; returns whether a prompt was actually waiting.
        /// Lets the e2e driver answer the ask-before-recording prompt without a
        /// clickable macOS notification.
        private let confirmBrowserConsent: (Bool) -> Bool
        /// Enqueues a previously-recorded file into the pipeline — same path
        /// `processAudioFiles` (NSOpenPanel) takes. Returns `false` if the
        /// caller's path is missing or doesn't exist on disk; the RPC layer
        /// translates that to 400.
        private let enqueueFile: (URL) -> Bool
        /// Multi-file counterpart for paired-import testing. Returns the number
        /// of URLs that existed on disk and were forwarded to `enqueueFiles`.
        private let enqueueFiles: ([URL]) -> Int
        // `/v1` automation closures — internal (not private) so the
        // `DebugRPCServer+V1` routing extension can reach them. nil/false → 404.
        let enqueueReturningIDs: ([URL]) -> [UUID] // POST /v1/jobs → job IDs
        let finishedJobs: () -> [JobStatusDTO] // GET /v1/jobs
        let jobStatus: (UUID) -> JobStatusDTO? // GET /v1/jobs/<id>
        let namingStatus: (UUID) -> NamingStatusDTO? // GET /v1/jobs/<id>/naming
        let confirmNaming: (UUID, [String: String]) -> Bool // POST .../naming
        let skipJobNaming: (UUID) -> Bool // POST .../naming/skip
        let transcribe: BlockingTranscribe // POST /v1/transcribe
        let watchStatus: () -> WatchStatusDTO // GET /v1/watch
        let watchControl: (WatchAction) async -> WatchControlOutcome // POST /v1/watch
        let recordStatus: () -> RecordStatusDTO // GET /v1/record
        let recordControl: (RecordAction) async -> RecordControlOutcome // POST /v1/record
        let micMute: (MicMuteAction) -> MicMuteStatusDTO // GET/POST /v1/mic-mute
        let captions: CaptionsRPCActions // GET/POST /v1/captions
        let meetingNotes: MeetingNotesActions // POST /v1/jobs/<id>/notes/retry, /v1/jobs/notes/retry
        var idempotency = IdempotencyStore() // Idempotency-Key -> job IDs; internal for the +V1 extension
        let uploadActions: UploadActions // POST /v1/upload; internal for the +Upload extension
        let logReader: LogReader // GET /log; internal for the +Log extension
        var logReadInFlight = false // GET /log serves one read at a time; internal for the +Log extension
        private let token: String
        private let expectedAuth: String
        /// Where to publish `token` once the listener is ready; nil publishes
        /// nothing (tests). Written only after the bind succeeded: a server that
        /// cannot bind, because another instance sharing the data folder holds
        /// the port, must not replace the token that instance is serving.
        private let tokenFile: URL?
        private let limits: RPCConnectionLimits
        /// Connections from accept until their state handler reports the end.
        private var openConnectionCount = 0
        private var listener: NWListener?
        /// OS-assigned port once the listener is `.ready`. Useful for tests
        /// that bind to port 0 and need to know where to connect back.
        private(set) var boundPort: UInt16?

        nonisolated package static var enabled: Bool {
            ProcessInfo.processInfo.environment[envVar] == "1"
        }

        package init(
            port: UInt16,
            token: String,
            tokenFile: URL? = nil,
            snapshot: @escaping () throws -> Data,
            speakerActions: SpeakerDBActions = .noop,
            skipNaming: @escaping () -> Void = {},
            confirmBrowserConsent: @escaping (Bool) -> Bool = { _ in false },
            enqueueFile: @escaping (URL) -> Bool = { _ in false },
            enqueueFiles: @escaping ([URL]) -> Int = { _ in 0 },
            enqueueReturningIDs: @escaping ([URL]) -> [UUID] = { _ in [] },
            finishedJobs: @escaping () -> [JobStatusDTO] = { [] },
            jobStatus: @escaping (UUID) -> JobStatusDTO? = { _ in nil },
            namingStatus: @escaping (UUID) -> NamingStatusDTO? = { _ in nil },
            confirmNaming: @escaping (UUID, [String: String]) -> Bool = { _, _ in false },
            skipJobNaming: @escaping (UUID) -> Bool = { _ in false },
            transcribe: @escaping BlockingTranscribe = { _, _, _ in .noFile },
            watchStatus: @escaping () -> WatchStatusDTO = { .notWatching },
            watchControl: @escaping (WatchAction) async -> WatchControlOutcome = { _ in .failed },
            recordStatus: @escaping () -> RecordStatusDTO = { .notRecording },
            recordControl: @escaping (RecordAction) async -> RecordControlOutcome = { _ in .failed },
            micMute: @escaping (MicMuteAction) -> MicMuteStatusDTO = { _ in .unavailable },
            captions: CaptionsRPCActions = CaptionsRPCActions(),
            meetingNotes: MeetingNotesActions = MeetingNotesActions(),
            uploads: UploadActions = UploadActions(),
            logReader: @escaping LogReader = DebugRPCServer.diagnosticLogReader,
            limits: RPCConnectionLimits = RPCConnectionLimits(),
        ) {
            self.port = NWEndpoint.Port(rawValue: port) ?? NWEndpoint.Port.any
            self.token = token
            self.expectedAuth = "Bearer \(token)"
            self.tokenFile = tokenFile
            self.snapshot = snapshot
            self.speakerActions = speakerActions
            self.skipNaming = skipNaming
            self.confirmBrowserConsent = confirmBrowserConsent
            self.enqueueFile = enqueueFile
            self.enqueueFiles = enqueueFiles
            self.enqueueReturningIDs = enqueueReturningIDs
            self.finishedJobs = finishedJobs
            self.jobStatus = jobStatus
            self.namingStatus = namingStatus
            self.confirmNaming = confirmNaming
            self.skipJobNaming = skipJobNaming
            self.transcribe = transcribe
            self.watchStatus = watchStatus
            self.watchControl = watchControl
            self.recordStatus = recordStatus
            self.recordControl = recordControl
            self.micMute = micMute
            self.captions = captions
            self.meetingNotes = meetingNotes
            uploadActions = uploads
            self.logReader = logReader
            self.limits = limits
        }

        /// A fresh 32-byte hex token. `RPCServerController` makes one for every
        /// server start, so a token never outlives the server it was made for.
        nonisolated package static func makeToken() -> String {
            var bytes = [UInt8](repeating: 0, count: 32)
            // SecRandomCopyBytes returning non-zero means the buffer is
            // unmodified (all zeros), so it must not become the token.
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
                logger.error("DebugRPCServer: SecRandomCopyBytes failed; using UUID fallback")
                return UUID().uuidString
            }
            return bytes.map { String(format: "%02x", $0) }.joined()
        }

        /// Replace the token file at `url` with `token`, mode 0600. Written to a
        /// temporary file and renamed over the old one, so a client reading at
        /// that moment sees the old token or the new one, never a missing or
        /// half-written file. The temporary file gets mode 0600 in the `open`
        /// call itself, before any byte is written; `FileManager.createFile
        /// (attributes:)` documents no such order (not measured either way).
        /// Returns whether the file now holds `token`.
        nonisolated static func writeToken(_ token: String, to url: URL) -> Bool {
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let temp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
            let data = Array(token.utf8)
            let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(FileManager.ownerOnlyPermissions))
            let written = fd >= 0 && write(fd, data, data.count) == data.count
            var failure = errno // before close() can overwrite it
            if fd >= 0 { close(fd) }
            let renamed = written && rename(temp.path, url.path) == 0
            if written, !renamed { failure = errno }
            guard renamed else {
                try? FileManager.default.removeItem(at: temp)
                logger.error("DebugRPCServer: could not write the token file (errno \(failure, privacy: .public))")
                return false
            }
            return true
        }

        /// Start listening. Failures (port in use, etc.) are logged and the
        /// server stays down — the app still functions normally.
        package func start() {
            guard listener == nil else { return }
            do {
                let params = NWParameters.tcp
                params.acceptLocalOnly = true
                // SO_REUSEADDR equivalent: lets a fresh launch re-bind the
                // port before the kernel's TIME_WAIT on the previous owner
                // has expired. Important for back-to-back e2e cycles where
                // the dev app is killed and restarted within seconds.
                params.allowLocalEndpointReuse = true
                // Pin to IPv4 loopback. `acceptLocalOnly` alone leaves
                // NWListener free to bind both `127.0.0.1` and `[::1]`
                // (dual-stack `tcp46`). An orphan IPv6 listener from a
                // crashed predecessor then breaks the next dual-stack
                // bind with "Address already in use" even when IPv4 is
                // free. `requiredLocalEndpoint` matches the documented
                // contract and sidesteps the IPv6 orphan failure mode.
                // `on:` is omitted because the port is already in the
                // endpoint and NWListener traps if both are specified.
                params.requiredLocalEndpoint = NWEndpoint.hostPort(
                    host: "127.0.0.1",
                    port: port,
                )
                let listener = try NWListener(using: params)
                // Assign BEFORE wiring the handlers + starting so the handlers can
                // reach the listener through `self.listener` instead of capturing
                // the local `listener` strongly. Capturing it strongly would form a
                // `listener → stateUpdateHandler → listener` self-cycle: a
                // `DebugRPCServer` dropped without `stop()` (e.g. the controller
                // overwriting `self.server` with a fresh instance) would then leave
                // a handler-less listener squatting the LISTEN socket — connections
                // get accepted but `self?` is nil, so they are never serviced. That
                // is exactly the observed CLOSE_WAIT wedge. With only `[weak self]`
                // captured, dropping the server releases its strong ref to the
                // listener and ARC reclaims it.
                self.listener = listener
                listener.newConnectionHandler = { [weak self] connection in
                    Task { @MainActor in self?.handle(connection) }
                }
                listener.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready:
                        Task { @MainActor in self?.listenerBecameReady() }

                    case let .failed(error):
                        // Without this, a post-start bind failure (e.g. the
                        // port held by a half-dead previous instance — observed
                        // in the field as a SIGKILL-immune process squatting
                        // 9876 for days) is COMPLETELY silent: `start()` only
                        // catches the constructor throw, and SO_REUSEPORT can
                        // even let a doomed listener log nothing while the
                        // kernel routes connections to the dead twin.
                        logger.error("DebugRPCServer listener failed: \(error.localizedDescription, privacy: .public)")
                        // Tear THIS instance's listener down so a doomed bind never
                        // lingers holding the socket. Scoped to `self?.stop()` — it
                        // can never touch another server's listener.
                        Task { @MainActor in self?.stop() }

                    default:
                        break
                    }
                }
                listener.start(queue: .main)
                logger.info("DebugRPCServer listening on 127.0.0.1:\(self.port.rawValue, privacy: .public)")
            } catch {
                logger.error("DebugRPCServer failed to start: \(error.localizedDescription, privacy: .public)")
            }
        }

        /// The bind succeeded: publish the token, then record the port. Only now
        /// does the file stop describing whichever server held the port before.
        /// A server whose token cannot be written stops: no client could reach
        /// it, and a running server would claim otherwise.
        private func listenerBecameReady() {
            guard let listener else { return }
            if let tokenFile, !Self.writeToken(token, to: tokenFile) {
                logger.error("DebugRPCServer: stopping, clients could not authenticate without the token file")
                stop()
                return
            }
            boundPort = listener.port?.rawValue
            sweepUploads()
        }

        /// Cancel the listener and free the port. Idempotent.
        package func stop() {
            // Sever the handlers before dropping the reference. The handlers only
            // capture `[weak self]` (no self-cycle — see `start()`), but a callback
            // can still be in flight on `.main` after `cancel()`; clearing them
            // first guarantees a stopped instance does nothing further.
            listener?.stateUpdateHandler = nil
            listener?.newConnectionHandler = nil
            listener?.cancel()
            listener = nil
            boundPort = nil
        }

        /// Releasing the last strong reference to an NWListener does NOT close its
        /// socket — only `cancel()` does. The field hit exactly this: the launch
        /// double-start path overwrites the controller's `self.server`, dropping a
        /// started instance without `stop()`. Without an explicit cancel the kernel
        /// keeps the LISTEN socket on the port, blocking the survivor from re-binding
        /// and accumulating unserviced connections. Cancelling here guarantees the
        /// socket is reclaimed however the instance is torn down. `NWListener.cancel()`
        /// is thread-safe, so calling it from `deinit` (nonisolated) is sound.
        deinit {
            listener?.cancel()
        }

        // MARK: - Connection handling

        /// Hand the connection to its own reader (`RPCConnectionReader`), with
        /// the guard inputs captured now so a refusal needs no main-actor turn.
        /// Only a complete request comes back here, through `route`.
        private func handle(_ connection: NWConnection) {
            // Over the ceiling a connection is dropped, so the 503 path stays
            // bounded; below it, one over the cap is answered 503, not reset.
            guard openConnectionCount < limits.hardConnectionCeiling else {
                connection.cancel()
                return
            }
            let overCapacity = openConnectionCount >= limits.maxConnections
                ? HTTPResponse.serviceUnavailable("too many connections\n") : nil
            openConnectionCount += 1
            let guardContext = RPCGuardContext(expectedAuth: expectedAuth, port: listener?.port?.rawValue ?? port.rawValue)
            let queue = DispatchQueue(label: "com.meetingtranscriber.rpc-connection", target: Self.connectionQueue)
            let reader = RPCConnectionReader(
                transport: NWConnectionTransport(connection: connection, queue: queue),
                guardContext: guardContext,
                limits: limits,
                overCapacity: overCapacity,
                // Released from the state handler, so no way out can leak a slot.
                onClose: { [weak self] in Task { @MainActor in self?.openConnectionCount -= 1 } },
                admitUpload: { [weak self] head, length in self?.admitUpload(head, declaredLength: length) },
                router: { [weak self] request in await self?.route(request) },
            )
            Task { await reader.start() }
        }

        // MARK: - Routing

        /// Origin / Host / bearer-token pre-checks shared by every route and by
        /// the connection reader's refusals. Returns a rejection response
        /// (403/401) when a check fails, or nil when the request may proceed.
        nonisolated static func guardRejection(headers: [String: String], expectedAuth: String, port: UInt16) -> HTTPResponse? {
            // Any non-empty Origin is a browser, including the literal "null" that
            // file://, data: and sandboxed-iframe pages send.
            if let origin = headers["origin"], !origin.isEmpty {
                return HTTPResponse.forbidden()
            }
            guard isHostAllowed(headers["host"] ?? "", port: port) else {
                return HTTPResponse.forbidden()
            }
            let provided = headers["authorization"] ?? ""
            guard constantTimeEquals(provided, expectedAuth) else {
                return HTTPResponse.unauthorized()
            }
            return nil
        }

        // swiftlint:disable:next cyclomatic_complexity
        func route(_ request: HTTPRequest) async -> HTTPResponse {
            let hostPort = boundPort ?? port.rawValue
            if let rejection = Self.guardRejection(headers: request.headers, expectedAuth: expectedAuth, port: hostPort) {
                return rejection
            }

            // Versioned automation API — kept off the debug `/action/*` surface
            // so it can carry a stability contract independent of the debug
            // endpoints. Routed before the legacy switch. Strip any query string
            // so `/v1/jobs/<id>?x=1` still resolves the id rather than 404ing.
            // Endpoints that carry a query string must be matched before the
            // switch below, which compares against the raw `request.path`.
            let pathWithoutQuery = String(request.path.prefix { $0 != "?" })
            if pathWithoutQuery == "/v1/jobs" || pathWithoutQuery.hasPrefix("/v1/jobs/")
                || pathWithoutQuery == "/v1/transcribe" || pathWithoutQuery == RPCRequestFraming.uploadPath
                || Self.controlResourcePaths.contains(pathWithoutQuery) {
                return await routeV1(request, path: pathWithoutQuery)
            }

            // Debug log readback, off `/v1` on purpose (see `logResponse`). The
            // raw target carries `?since=&limit=`.
            if request.method == "GET", pathWithoutQuery == "/log" { return await logResponse(target: request.path) }

            // Debug `/ui/*` surface (tree, press, type) — no stability contract.
            if let uiResponse = routeUI(request, path: pathWithoutQuery) { return uiResponse }

            switch (request.method, request.path) {
            case ("GET", "/state"):
                let json = try? snapshot()
                return HTTPResponse.ok(body: json ?? Data(), contentType: "application/json")

            case ("GET", "/healthz"):
                return HTTPResponse.ok()

            case ("GET", "/metrics"):
                return Self.metricsResponse()

            case ("POST", "/action/openSettings"):
                Self.openSettings()
                return HTTPResponse.ok()

            case ("POST", "/action/closeSettings"):
                Self.closeSettings()
                return HTTPResponse.ok()

            case ("POST", "/action/skipNaming"):
                // Skips ALL pending speaker-naming jobs in one shot — driver
                // scripts (e2e-app.sh) just want to drain the queue without
                // blocking on a UI dialog. Fire-and-forget; returns 200 even
                // if there's nothing pending.
                skipNaming()
                return HTTPResponse.ok()

            case ("POST", "/action/confirmBrowserConsent"):
                return routeConfirmBrowserConsent(body: request.body)

            case ("POST", "/action/enqueueFile"):
                // Enqueues a previously-recorded audio file into the pipeline
                // — the same code path NSOpenPanel hits via "Open from
                // Recording". Used by `scripts/e2e-app.sh` to chain a
                // record-only run with a re-import + transcript assertion.
                // 400 on missing/empty path or undecodable JSON.
                guard let p = try? JSONDecoder().decode(EnqueueFilePayload.self, from: request.body),
                      !p.path.isEmpty, !isInUploadsFolder(p.path)
                else { return HTTPResponse.badRequest() }
                let url = URL(fileURLWithPath: p.path)
                guard enqueueFile(url) else { return HTTPResponse.badRequest() }
                return HTTPResponse.ok()

            case ("POST", "/action/enqueueFiles"):
                // Multi-file variant — drives the same paired-pairing resolver
                // the file picker uses. Lets driver scripts exercise the
                // paired-import path (`_app + _mic + _mix` selection) without
                // touching NSOpenPanel. Returns `{"enqueued": N}` for the
                // count of URLs that existed on disk.
                guard let p = try? JSONDecoder().decode(EnqueueFilesPayload.self, from: request.body),
                      !p.paths.isEmpty, !p.paths.contains(where: isInUploadsFolder)
                else { return HTTPResponse.badRequest() }
                let urls = p.paths.map { URL(fileURLWithPath: $0) }
                let count = enqueueFiles(urls)
                let body = Data(#"{"enqueued":\#(count)}"#.utf8)
                return HTTPResponse.ok(body: body, contentType: "application/json")

            case ("POST", "/action/renameSpeaker"),
                 ("POST", "/action/deleteSpeaker"),
                 ("POST", "/action/mergeSpeakers"),
                 ("POST", "/action/seedSpeaker"):
                return routeSpeakerAction(path: request.path, body: request.body)

            case ("GET", "/screenshot"):
                if let png = await Self.captureFrontmostWindowPNG() {
                    return HTTPResponse.ok(body: png, contentType: "image/png")
                }
                return HTTPResponse.serviceUnavailable("no window\n")

            default:
                return HTTPResponse.notFound()
            }
        }

        /// Resolve a parked browser-meeting consent prompt (issue #503) without a
        /// clickable macOS notification — the e2e driver posts `{"granted":bool}`.
        /// Threading: unlike the scene actions (openSettings etc.) which hop to
        /// the main actor via `Notification.Name`, this only touches the
        /// lock-guarded `ConsentPromptCoordinator`, so it resolves inline — don't
        /// "unify" it onto the main-actor path. 400 on undecodable body;
        /// `{"resolved":true}` if a prompt was waiting, `{"resolved":false}`
        /// (no-op) if none was, so the driver can poll until true.
        private func routeConfirmBrowserConsent(body: Data) -> HTTPResponse {
            guard let p = try? JSONDecoder().decode(ConsentPayload.self, from: body)
            else { return HTTPResponse.badRequest() }
            let resolved = confirmBrowserConsent(p.granted)
            return HTTPResponse.ok(
                body: Data(#"{"resolved":\#(resolved)}"#.utf8), contentType: "application/json",
            )
        }

        // MARK: - Speaker DB action helpers

        /// Decode the request body for one of the four speaker-DB action paths,
        /// run the matching closure on `speakerActions`, and return the mapped
        /// HTTP response. 400 on missing/empty fields or undecodable JSON.
        private func routeSpeakerAction(path: String, body: Data) -> HTTPResponse {
            switch path {
            case "/action/renameSpeaker":
                guard let p = try? JSONDecoder().decode(RenamePayload.self, from: body),
                      !p.from.isEmpty, !p.to.isEmpty
                else { return HTTPResponse.badRequest() }
                return Self.respond(to: speakerActions.rename(p.from, p.to))

            case "/action/deleteSpeaker":
                guard let p = try? JSONDecoder().decode(DeletePayload.self, from: body),
                      !p.name.isEmpty
                else { return HTTPResponse.badRequest() }
                return Self.respond(to: speakerActions.delete(p.name))

            case "/action/mergeSpeakers":
                guard let p = try? JSONDecoder().decode(MergePayload.self, from: body),
                      !p.from.isEmpty, !p.into.isEmpty
                else { return HTTPResponse.badRequest() }
                return Self.respond(to: speakerActions.merge(p.from, p.into))

            case "/action/seedSpeaker":
                guard let p = try? JSONDecoder().decode(SeedPayload.self, from: body),
                      !p.name.isEmpty
                else { return HTTPResponse.badRequest() }
                return Self.respond(to: speakerActions.seed(p.name))

            default:
                return HTTPResponse.notFound()
            }
        }

        private struct RenamePayload: Decodable {
            let from: String
            let to: String
        }

        private struct DeletePayload: Decodable {
            let name: String
        }

        private struct MergePayload: Decodable {
            let from: String
            let into: String
        }

        private struct SeedPayload: Decodable {
            let name: String
        }

        private struct EnqueueFilePayload: Decodable {
            let path: String
        }

        private struct ConsentPayload: Decodable {
            let granted: Bool
        }

        /// Map the action outcome to an HTTP response. `notFound` → 404,
        /// `invalid` → 400, `notSaved` → 503, `dbReset` → 409, everything else → 200 with the
        /// outcome string in the body.
        private static func respond(to outcome: SpeakerActionOutcome) -> HTTPResponse {
            switch outcome {
            case .notFound:
                return HTTPResponse.notFound()

            case .invalid:
                return HTTPResponse.badRequest()

            case .notSaved:
                return HTTPResponse.serviceUnavailable(
                    "speaker database could not be read or written; nothing was changed\n",
                )

            case .dbReset:
                return HTTPResponse(
                    status: 409, reason: "Conflict",
                    body: Data(
                        ("speaker database was damaged and set aside; only the profiles that could "
                            + "still be read were kept, and the action found nothing to act on among them\n").utf8,
                    ),
                    contentType: "text/plain",
                )

            case .ok, .noop, .merged:
                let body = Data(#"{"outcome":"\#(outcome.rawValue)"}"#.utf8)
                return HTTPResponse.ok(body: body, contentType: "application/json")
            }
        }
    }

#endif
