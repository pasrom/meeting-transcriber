import Core

#if !APPSTORE
    import Foundation
    import os.log
    import Pipeline

    private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "DebugRPCServer")

    /// What `POST /v1/upload` needs from the app, wired in
    /// `AppState.buildDebugRPCServer`. Without a `store`, the default, the
    /// route answers 404, so a server built without it has no uploads.
    package struct UploadActions {
        /// The uploads of this server, in its uploads folder
        /// (`QueueEnvironment.uploadsDir`). One per server, so an upload ID
        /// is unknown after a restart, like the token.
        var store: UploadStore?
        /// The audio files of jobs that may still read them, live and in the
        /// newest snapshot: the start sweep keeps those. Throws when the
        /// snapshot cannot be read, and the sweep then deletes nothing.
        package var filesInUse: () throws -> [URL]
        /// Enqueue an upload as one job that owns its file, with
        /// `autoSkipNaming`. Nil when the pipeline cannot take a job now
        /// (answered 503).
        package var enqueue: (UploadStore.Unused, Bool) -> UUID?
        /// Wait for a job to reach a terminal state, at most the given seconds.
        package var wait: (UUID, Double) async -> BlockingTranscribeResult

        package init(
            store: UploadStore? = nil,
            filesInUse: @escaping () throws -> [URL] = { [] },
            enqueue: @escaping (UploadStore.Unused, Bool) -> UUID? = { _, _ in nil },
            wait: @escaping (UUID, Double) async -> BlockingTranscribeResult = { _, _ in .timedOut(nil) },
        ) {
            self.store = store
            self.filesInUse = filesInUse
            self.enqueue = enqueue
            self.wait = wait
        }
    }

    /// `POST /v1/upload?filename=<name>`: store one audio or video file and
    /// answer an upload ID that a later request turns into a job. The body is
    /// the raw file; the connection reader streams it to the uploads folder
    /// (`RPCConnectionReader`), so it never passes through memory or the main
    /// actor. Admission happens on the main actor from the head alone, before
    /// any body byte is stored.
    extension DebugRPCServer {
        var uploadStore: UploadStore? {
            uploadActions.store
        }

        /// Admit an upload from its head, or refuse it. The statuses: 400 for
        /// no usable `filename` or an empty body, 415 for a type the import
        /// panel does not take, 429 while two uploads are received or when the
        /// folder is full of files jobs still own, 507 when the volume lacks
        /// the space, 500 when the file cannot be created, 404 for a server
        /// built without uploads.
        func admitUpload(_ head: HTTPRequest.Head, declaredLength: Int) -> UploadAdmission {
            guard let uploadStore else { return .refuse(.notFound()) }
            let filename = HTTPRequest.queryValues(target: head.path, key: "filename").first
            switch uploadStore.admit(filename: filename, declaredLength: declaredLength) {
            case let .success(sink): return .accept(sink)
            case let .failure(refusal): return .refuse(Self.response(for: refusal))
            }
        }

        /// The request the reader routes once the body is stored completely:
        /// record the upload and answer `{"uploadID":"<id>","bytes":<n>}`. 429
        /// when the folder is still over its limit and no older unused upload
        /// is left to drop; the new file is gone then.
        func uploadResponse(_ request: HTTPRequest) -> HTTPResponse {
            guard request.method == "POST" else { return .notFound() }
            guard let uploadStore, let file = request.spooledBody else { return .badRequest() }
            let bytes = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            let title = UploadStore.title(fromFilename: HTTPRequest.queryValues(target: request.path, key: "filename").first)
            guard let id = uploadStore.register(file, title: title) else { return .tooManyRequests() }
            // Built by hand, so nothing can fail after the upload is recorded:
            // the ID is hex and `bytes` a number.
            return .ok(body: Data(#"{"uploadID":"\#(id)","bytes":\#(bytes)}"#.utf8), contentType: "application/json")
        }

        /// Delete what an earlier server left in the uploads folder: every
        /// file of the store's pattern no unfinished job names. Run once the
        /// listener is bound, so an instance that cannot bind, because another
        /// one sharing the data folder holds the port, never deletes that
        /// instance's uploads. Skipped when the snapshot cannot be read: then
        /// it is unknown which files a job still needs, and the count at
        /// admission still bounds the folder.
        func sweepUploads() {
            guard let uploadStore else { return }
            let files: [URL]
            do {
                files = try uploadActions.filesInUse()
            } catch {
                logger.error("Uploads not swept: the queue snapshot is unreadable (\(error.localizedDescription, privacy: .public))")
                return
            }
            let names = files
                .filter { $0.deletingLastPathComponent().standardizedFileURL.path == uploadStore.directory.standardizedFileURL.path }
                .map(\.lastPathComponent)
            uploadStore.sweep(keeping: Set(names))
        }

        // MARK: - Upload IDs in /v1/jobs and /v1/transcribe

        /// `POST /v1/jobs` with `uploadIDs`. Every ID is checked before
        /// anything is enqueued: 400 for a malformed one, 404 for an unknown
        /// one or for one whose job can no longer be read. An ID given twice
        /// counts once; an ID that already has a job returns that job and
        /// starts nothing. `jobIDs` lists one job per distinct ID in
        /// first-occurrence order. The enqueue and the record of each ID happen
        /// in this one main-actor turn, with no `await` between them, so two
        /// requests naming the same ID cannot both enqueue it.
        func enqueueUploadsResponse(_ ids: [String], idempotencyKey: String?) -> HTTPResponse {
            guard let uploadStore else { return .notFound() }
            var seen = Set<String>()
            let distinct = ids.filter { seen.insert($0).inserted }
            guard distinct.allSatisfy(UploadStore.isWellFormedID) else { return .badRequest() }
            // Each ID's existing job, or the unused upload still to enqueue.
            var plan: [(id: String, existing: UUID?, upload: UploadStore.Unused?)] = []
            for id in distinct {
                switch uploadStore.resolve(id) {
                case .unknown:
                    return .notFound()

                case let .used(jobID):
                    guard jobStatus(jobID) != nil else { return .notFound() }
                    plan.append((id, jobID, nil))

                case let .unused(upload):
                    plan.append((id, nil, upload))
                }
            }
            var jobIDs: [UUID] = []
            for step in plan {
                if let existing = step.existing {
                    jobIDs.append(existing)
                } else if let upload = step.upload {
                    guard let jobID = claim(upload, in: uploadStore, autoSkipNaming: false) else {
                        return Self.pipelineNotReady
                    }
                    jobIDs.append(jobID)
                }
            }
            if let key = idempotencyKey { idempotency.remember(key, jobIDs) }
            return jobIDsResponse(jobIDs)
        }

        /// `POST /v1/transcribe` with `uploadID`: the same rules for one ID.
        /// The ID is claimed and its job enqueued synchronously; only the wait
        /// for the terminal state is awaited, so a second request with the same
        /// ID, arriving while the first waits, gets the first job's status.
        func transcribeUploadResponse(
            _ id: String, wait: Double, idempotencyKey: String?, includeTranscript: Bool,
        ) async -> HTTPResponse {
            guard let uploadStore else { return .notFound() }
            guard UploadStore.isWellFormedID(id) else { return .badRequest() }
            switch uploadStore.resolve(id) {
            case .unknown:
                return .notFound()

            case let .used(existing):
                guard let dto = jobStatus(existing) else { return .notFound() }
                return statusResponse(for: dto, includeTranscript: includeTranscript)

            case let .unused(upload):
                guard let jobID = claim(upload, in: uploadStore, autoSkipNaming: true) else {
                    return Self.pipelineNotReady
                }
                if let key = idempotencyKey { idempotency.remember(key, [jobID]) }
                switch await uploadActions.wait(jobID, wait) {
                case let .completed(dto), let .timedOut(dto?):
                    return statusResponse(for: dto, includeTranscript: includeTranscript)

                case .timedOut(nil), .noFile:
                    return .notFound()
                }
            }
        }

        /// Enqueue `upload` as one job and record its ID as used, in one step.
        /// Nil, with the upload left unused, when the pipeline cannot take it.
        private func claim(_ upload: UploadStore.Unused, in store: UploadStore, autoSkipNaming: Bool) -> UUID? {
            guard let jobID = uploadActions.enqueue(upload, autoSkipNaming) else { return nil }
            store.markUsed(upload.id, jobID: jobID)
            return jobID
        }

        /// Whether `path` names the uploads folder or anything at any depth in
        /// it, compared lexically. A path import of it is refused (400): the
        /// folder belongs to the upload route. A path job could not delete a
        /// file (only `PipelineJob.uploadID` makes a job own one), but it would
        /// share the file with an unused upload the store may drop as the
        /// oldest unused, and then fail on a missing file.
        func isInUploadsFolder(_ path: String) -> Bool {
            guard let folder = uploadStore?.directory.standardizedFileURL.path else { return false }
            let candidate = URL(fileURLWithPath: path).standardizedFileURL.path
            return candidate == folder || candidate.hasPrefix(folder + "/")
        }

        /// The queue has no engine or output folder yet. Not reachable in the
        /// shipped app once the queue is ensured, so not documented for
        /// clients; the upload stays unused.
        private static let pipelineNotReady = HTTPResponse.serviceUnavailable("the pipeline is not ready\n")

        private static func response(for refusal: UploadStore.Refusal) -> HTTPResponse {
            switch refusal {
            case .badRequest: .badRequest()
            case .unsupportedType: .unsupportedMediaType()
            case .busy, .full: .tooManyRequests()
            case .insufficientStorage: .insufficientStorage()
            case .failed: .internalServerError()
            }
        }
    }
#endif
