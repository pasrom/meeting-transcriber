#if !APPSTORE
    import Core
    import Foundation
    import Pipeline
    import ProtocolGen

    /// How everything a hook reads is written.
    enum HookFormat {
        /// The object on one line, a newline at its end, UTF-8. Line breaks
        /// inside a value are escaped, so `read -r` in a shell gets all of it.
        /// JSON lets three of Unicode's line breaks stand as they are, and the
        /// encoder does; a reader that splits there (Python's `splitlines`,
        /// Node's `readline`) would get half an object, so they are escaped too.
        static func line(_ object: some Encodable) throws -> Data {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            var line = ""
            // They can only be inside a string, where an escape means the same.
            // swiftlint:disable:next optional_data_string_conversion
            for scalar in try String(decoding: encoder.encode(object), as: UTF8.self).unicodeScalars { // always UTF-8
                switch scalar {
                case "\u{85}": line += "\\u0085"
                case "\u{2028}": line += "\\u2028"
                case "\u{2029}": line += "\\u2029"
                default: line.unicodeScalars.append(scalar)
                }
            }
            return Data((line + "\n").utf8)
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

        static func title(_ title: MeetingTitle) -> String? {
            title.origin == .meeting ? ProtocolGenerator.titleWithoutAccount(title.text) : nil
        }
    }

    /// From when to when.
    struct HookTimes: Encodable {
        let startedAt: String
        let endedAt: String

        init(_ start: Date, _ end: Date) {
            startedAt = HookFormat.timestamp(start)
            endedAt = HookFormat.timestamp(end)
        }

        private enum CodingKeys: String, CodingKey {
            case startedAt = "started_at"
            case endedAt = "ended_at"
        }
    }

    /// The fields everything a hook reads has.
    struct HookHead: Encodable {
        let event: String
        let eventID: String
        let occurredAt: Date
        let jobID: String?
        let title: String?
        let capture: CaptureWindow?

        private enum Key: String, CodingKey {
            case hookAPIVersion = "hook_api_version"
            case event
            case eventID = "event_id"
            case occurredAt = "occurred_at"
            case jobID = "job_id"
            case meeting
            case capture
        }

        private enum MeetingKey: String, CodingKey {
            case title
        }

        /// By hand because the synthesized version leaves out what is nil.
        func encode(to encoder: any Encoder) throws {
            var root = encoder.container(keyedBy: Key.self)
            try root.encode(HookPayload.apiVersion, forKey: .hookAPIVersion)
            try root.encode(event, forKey: .event)
            try root.encode(eventID, forKey: .eventID)
            try root.encode(HookFormat.timestamp(occurredAt), forKey: .occurredAt)
            try root.encode(jobID, forKey: .jobID)
            var meeting = root.nestedContainer(keyedBy: MeetingKey.self, forKey: .meeting)
            try meeting.encode(title, forKey: .title)
            try root.encode(capture.map { HookTimes($0.startedAt, $0.endedAt) }, forKey: .capture)
        }
    }
#endif
