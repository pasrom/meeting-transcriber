#if !APPSTORE
    import Core
    import Foundation
    import Pipeline
    import ProtocolGen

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
        static let apiVersion = "0.1.1"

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
            title = Self.title(recording.title)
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
            title = Self.title(transcript.title)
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
            title = Self.title(notes.title)
            capture = notes.capture
            content = .notes(
                File(notes.notesPath, from: notes.notesSource, as: "notes", label: "notes file"),
                transcript: File(notes.transcriptPath, from: notes.transcriptSource, as: "transcript", label: "transcript"),
            )
        }

        private static func title(_ title: MeetingTitle) -> String? {
            title.origin == .meeting ? ProtocolGenerator.titleWithoutAccount(title.text) : nil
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

        /// The object on one line, a newline at its end, UTF-8. Line breaks
        /// inside a value are escaped, so `read -r` in a shell gets all of it.
        /// JSON lets three of Unicode's line breaks stand as they are, and the
        /// encoder does; a reader that splits there (Python's `splitlines`,
        /// Node's `readline`) would get half an object, so they are escaped too.
        package func line() throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            var line = ""
            // They can only be inside a string, where an escape means the same.
            // swiftlint:disable:next optional_data_string_conversion
            for scalar in try String(decoding: encoder.encode(self), as: UTF8.self).unicodeScalars { // always UTF-8
                switch scalar {
                case "\u{85}": line += "\\u0085"
                case "\u{2028}": line += "\\u2028"
                case "\u{2029}": line += "\\u2029"
                default: line.unicodeScalars.append(scalar)
                }
            }
            return Data((line + "\n").utf8)
        }

        private enum Key: String, CodingKey {
            case hookAPIVersion = "hook_api_version"
            case event
            case eventID = "event_id"
            case occurredAt = "occurred_at"
            case jobID = "job_id"
            case meeting
            case capture
            case recording
            case notes
            case transcript
        }

        private enum MeetingKey: String, CodingKey {
            case title
        }

        private enum CaptureKey: String, CodingKey {
            case startedAt = "started_at"
            case endedAt = "ended_at"
        }

        private enum RecordingKey: String, CodingKey {
            case appName = "app_name"
            case mode
            case files
        }

        /// By hand because the synthesized version leaves out what is nil.
        package func encode(to encoder: any Encoder) throws {
            var root = encoder.container(keyedBy: Key.self)
            try root.encode(Self.apiVersion, forKey: .hookAPIVersion)
            try root.encode(event.rawValue, forKey: .event)
            try root.encode(eventID, forKey: .eventID)
            try root.encode(Self.timestamp(occurredAt), forKey: .occurredAt)
            try root.encode(jobID, forKey: .jobID)
            var meeting = root.nestedContainer(keyedBy: MeetingKey.self, forKey: .meeting)
            try meeting.encode(title, forKey: .title)
            if let capture {
                var window = root.nestedContainer(keyedBy: CaptureKey.self, forKey: .capture)
                try window.encode(Self.timestamp(capture.startedAt), forKey: .startedAt)
                try window.encode(Self.timestamp(capture.endedAt), forKey: .endedAt)
            } else {
                try root.encodeNil(forKey: .capture)
            }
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

        /// RFC 3339 in UTC with milliseconds. Rounded first: the format style
        /// cuts the fraction off, and a `Date` holds .001 as slightly less, so
        /// about every second value would come out one millisecond early
        /// (measured: 496 of 1,000).
        static func timestamp(_ date: Date) -> String {
            let milliseconds = (date.timeIntervalSince1970 * 1000).rounded()
            // A quarter of a millisecond on top keeps the cut on the right side.
            return Date(timeIntervalSince1970: (milliseconds + 0.25) / 1000)
                .ISO8601Format(.init(includingFractionalSeconds: true))
        }
    }
#endif
