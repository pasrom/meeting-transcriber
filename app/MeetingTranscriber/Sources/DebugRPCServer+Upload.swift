#if !APPSTORE
    import Foundation
    import os.log

    private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "DebugRPCServer")

    /// What `POST /v1/upload` needs from the app, wired in
    /// `AppState.buildDebugRPCServer`. Without a `store`, the default, the
    /// route answers 404, so a server built without it has no uploads.
    struct UploadActions {
        /// The uploads of this server, in its uploads folder
        /// (`QueueEnvironment.uploadsDir`). One per server, so an upload ID
        /// is unknown after a restart, like the token.
        var store: UploadStore?
        /// The audio files of jobs that may still read them, live and in the
        /// newest snapshot: the start sweep keeps those. Throws when the
        /// snapshot cannot be read, and the sweep then deletes nothing.
        var filesInUse: () throws -> [URL] = { [] }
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
