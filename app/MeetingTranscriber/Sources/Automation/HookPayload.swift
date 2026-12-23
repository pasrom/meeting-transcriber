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
        static let apiVersion = "0.1.0"

        package enum Event: String, CaseIterable, Sendable {
            case notesFinished = "notes.finished"
        }

        package let event: Event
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
        let notesPath: String
        let transcriptPath: String?
        /// Where the copies are made from. Not sent; nil when the app makes none.
        private let notesSource: URL?
        private let transcriptSource: URL?

        package init(_ notes: FinishedNotes, occurredAt: Date = Date()) {
            let job = notes.jobID.uuidString
            event = .notesFinished
            // From the job alone, which is what makes it survive a crash
            // without being stored. A job saves its notes once; a future second
            // result needs a counter here.
            eventID = "\(job):\(Event.notesFinished.rawValue)"
            self.occurredAt = occurredAt
            jobID = job
            title = notes.title.origin == .meeting ? ProtocolGenerator.titleWithoutAccount(notes.title.text) : nil
            capture = notes.capture
            notesPath = notes.notesPath.absoluteURL.path
            transcriptPath = notes.transcriptPath?.absoluteURL.path
            notesSource = notes.notesSource
            transcriptSource = notes.transcriptSource
        }

        /// What has to lie in the hook's working folder, under the paths the
        /// payload gives. Relative and without the name of the original, so the
        /// payload keeps its bytes whichever folder a run gets.
        package var copies: [HookFileCopy] {
            [notesCopy, transcriptCopy].compactMap(\.self)
        }

        private var notesCopy: HookFileCopy? {
            Self.copy(of: notesPath, from: notesSource, as: "notes", label: "notes file")
        }

        private var transcriptCopy: HookFileCopy? {
            Self.copy(of: transcriptPath, from: transcriptSource, as: "transcript", label: "transcript")
        }

        private static func copy(of path: String?, from source: URL?, as name: String, label: String) -> HookFileCopy? {
            guard let path, let source else { return nil }
            let ending = URL(fileURLWithPath: path).pathExtension
            return HookFileCopy(path: "input/\(name)" + (ending.isEmpty ? "" : ".\(ending)"), source: source, label: label)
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

        private enum FileKey: String, CodingKey {
            case path
            case inputPath = "input_path"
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
            var notes = root.nestedContainer(keyedBy: FileKey.self, forKey: .notes)
            try notes.encode(notesPath, forKey: .path)
            try notes.encode(notesCopy?.path, forKey: .inputPath)
            var transcript = root.nestedContainer(keyedBy: FileKey.self, forKey: .transcript)
            try transcript.encode(transcriptPath, forKey: .path)
            try transcript.encode(transcriptCopy?.path, forKey: .inputPath)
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
