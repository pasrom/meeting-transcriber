#if !APPSTORE
    import Core
    import Foundation
    import Pipeline

    /// The JSON object a hook reads from its standard input.
    ///
    /// A public contract with a version of its own (`apiVersion`, SemVer): a
    /// field, once shipped, is not renamed, removed or given another meaning.
    /// Every field is always there; one without a value is `null`, never left
    /// out. The files under `docs/hooks/` show one payload per case, and the
    /// tests compare what is sent with them.
    ///
    /// It names files, and copies of them (`copies`), and never quotes them: no
    /// transcript or notes text, no participants, no account names, no keys, no warnings. A title and a path
    /// can still name a person, so neither belongs in a log.
    package struct HookPayload: Encodable, Equatable, Sendable {
        static let apiVersion = "0.1.2"

        package enum Event: String, CaseIterable, Sendable {
            case recordingFinished = "recording.finished"
            case transcriptFinished = "transcript.finished"
            case notesFinished = "notes.finished"
        }

        /// A file, and the copy of it the hook finds in its working folder.
        struct File: Encodable, Equatable {
            let path: String?
            let copy: HookFileCopy?

            init(path: String?, copy: HookFileCopy?) {
                self.path = path
                self.copy = copy
            }

            /// The path of the copy is relative and without the name of the
            /// original, so the payload keeps its bytes whichever folder a run
            /// gets. No `source`, no copy.
            init(_ url: URL?, from source: URL?, as name: String, label: String, mayBeCloned: Bool = false) {
                path = url?.absoluteURL.path
                guard let url, let source else {
                    copy = nil
                    return
                }
                let ending = url.pathExtension.isEmpty ? "" : ".\(url.pathExtension)"
                copy = HookFileCopy(path: "input/\(name)\(ending)", source: source, label: label, mayBeCloned: mayBeCloned)
            }

            private enum CodingKeys: String, CodingKey {
                case path
                case inputPath = "input_path"
            }

            func encode(to encoder: any Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(path, forKey: .path)
                try container.encode(copy?.path, forKey: .inputPath)
            }
        }

        struct RecordingFiles: Encodable, Equatable {
            let mix: File
            let app: File
            let mic: File
            let sidecar: File
        }

        /// What the event is about: the fields only it has.
        enum Content: Equatable {
            case recording(appName: String, mode: String, files: RecordingFiles?)
            case transcript(File)
            case notes(File, transcript: File)
        }

        package var event: Event {
            switch content {
            case .recording: .recordingFinished
            case .transcript: .transcriptFinished
            case .notes: .notesFinished
            }
        }

        /// One production of one result. It stays the same when the event is
        /// sent again, also after a crash undid the end of the job, so a
        /// consumer can skip what it has seen; another result of the same job
        /// needs another one. Opaque to the consumer.
        package let eventID: String
        /// When the app produced the event.
        package let occurredAt: Date
        /// The job, spelled as `/v1` and `/state` spell it. Optional because
        /// the contract has events without a job.
        let jobID: String?
        /// The meeting's own title without a Teams account, else nil: a title
        /// the app made up ("Teams Call", a file name) names no meeting. The
        /// cut is best effort: an account in a form it does not know stays.
        let title: String?
        let capture: CaptureWindow?
        let content: Content

        /// `canCopy` says whether a copy can be made when the hook starts. It
        /// looks at the files, which can be on a slow volume.
        package init(
            _ recording: FinishedRecording, occurredAt: Date = Date(),
            canCopy: (HookFileCopy) -> Bool = { $0.isPossible(in: FileManager.default.temporaryDirectory) },
        ) {
            // Of its own, since the event is never produced twice.
            eventID = UUID().uuidString
            self.occurredAt = occurredAt
            title = HookFormat.title(recording.title)
            capture = recording.capture
            switch recording.outcome {
            case let .queued(job):
                jobID = job.uuidString
                // The job is about to move them: a path that is gone when the
                // hook looks is worse than none.
                content = .recording(appName: recording.appName, mode: "processed", files: nil)

            case let .recordOnly(output):
                jobID = nil
                func file(_ url: URL?, _ name: String, _ label: String) -> File {
                    // This run of the app wrote them, into a folder it had
                    // resolved. Not resolved here: that would follow a link that
                    // has taken a file's place.
                    let file = File(url, from: url, as: name, label: label, mayBeCloned: true)
                    return file.copy.map(canCopy) == true ? file : File(path: file.path, copy: nil)
                }
                content = .recording(appName: recording.appName, mode: "record_only", files: RecordingFiles(
                    mix: file(output.mix, "mix", "recording"), app: file(output.app, "app", "track of the app"),
                    mic: file(output.mic, "mic", "track of the microphone"),
                    sidecar: file(output.sidecar, "sidecar", "JSON file of the recording"),
                ))
            }
        }

        package init(_ transcript: FinishedTranscript, occurredAt: Date = Date()) {
            let job = transcript.jobID.uuidString
            // As for notes: a job settles its transcript once.
            eventID = "\(job):\(Event.transcriptFinished.rawValue)"
            self.occurredAt = occurredAt
            jobID = job
            title = HookFormat.title(transcript.title)
            capture = transcript.capture
            content = .transcript(File(
                path: transcript.path?.absoluteURL.path,
                copy: transcript.text.map { HookFileCopy(path: "input/transcript.txt", text: $0, label: "transcript") },
            ))
        }

        package init(_ notes: FinishedNotes, occurredAt: Date = Date()) {
            let job = notes.jobID.uuidString
            // From the job alone, which is what makes it survive a crash
            // without being stored. A job saves its notes once; a future second
            // result needs a counter here.
            eventID = "\(job):\(Event.notesFinished.rawValue)"
            self.occurredAt = occurredAt
            jobID = job
            title = HookFormat.title(notes.title)
            capture = notes.capture
            content = .notes(
                File(notes.notesPath, from: notes.notesSource, as: "notes", label: "notes file"),
                transcript: File(notes.transcriptPath, from: notes.transcriptSource, as: "transcript", label: "transcript"),
            )
        }

        /// What has to lie in the hook's working folder, under the paths the
        /// payload gives.
        package var copies: [HookFileCopy] {
            let files = switch content {
            case let .recording(_, _, files): files.map { [$0.mix, $0.app, $0.mic, $0.sidecar] } ?? []
            case let .transcript(transcript): [transcript]
            case let .notes(notes, transcript): [notes, transcript]
            }
            return files.compactMap(\.copy)
        }

        package func line() throws -> Data {
            try HookFormat.line(self)
        }

        private enum Key: String, CodingKey {
            case recording
            case notes
            case transcript
        }

        private enum RecordingKey: String, CodingKey {
            case appName = "app_name"
            case mode
            case files
        }

        /// By hand because the synthesized version leaves out what is nil.
        package func encode(to encoder: any Encoder) throws {
            try HookHead(
                event: event.rawValue, eventID: eventID, occurredAt: occurredAt, jobID: jobID, title: title, capture: capture,
            ).encode(to: encoder)
            var root = encoder.container(keyedBy: Key.self)
            switch content {
            case let .recording(appName, mode, files):
                var recording = root.nestedContainer(keyedBy: RecordingKey.self, forKey: .recording)
                try recording.encode(appName, forKey: .appName)
                try recording.encode(mode, forKey: .mode)
                try recording.encode(files, forKey: .files)

            case let .transcript(transcript):
                try root.encode(transcript, forKey: .transcript)

            case let .notes(notes, transcript):
                try root.encode(notes, forKey: .notes)
                try root.encode(transcript, forKey: .transcript)
            }
        }
    }
#endif
