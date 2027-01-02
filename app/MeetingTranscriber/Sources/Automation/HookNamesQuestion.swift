#if !APPSTORE
    import Core
    import Foundation
    import Pipeline
    import SpeechProcessing

    /// `names.requested`: the one thing a hook is asked, and not only told.
    ///
    /// The same contract as `HookPayload`, with the same version and the same rules,
    /// but not one of its events. It holds what was said, goes to one hook that has
    /// a consent of its own for it, and is never sent again.
    struct HookNamesQuestion: Encodable {
        static let event = "names.requested"

        /// New for every question. The answer repeats it.
        let eventID: String
        let occurredAt: Date
        let speakers: SpeakersToName

        init(_ speakers: SpeakersToName, eventID: String = UUID().uuidString, occurredAt: Date = Date()) {
            self.eventID = eventID
            self.occurredAt = occurredAt
            self.speakers = speakers
        }

        func line() throws -> Data {
            try HookFormat.line(self)
        }

        private enum Key: String, CodingKey {
            case naming
        }

        private enum NamingKey: String, CodingKey {
            case appName = "app_name"
            case speakers
            case segments
        }

        func encode(to encoder: any Encoder) throws {
            try HookHead(
                event: Self.event, eventID: eventID, occurredAt: occurredAt, jobID: speakers.jobID.uuidString,
                title: HookFormat.title(speakers.title), capture: speakers.capture,
            ).encode(to: encoder)
            func times(_ start: TimeInterval, _ end: TimeInterval) -> HookTimes {
                HookTimes(speakers.start.addingTimeInterval(start), speakers.start.addingTimeInterval(end))
            }
            let turns = Dictionary(grouping: speakers.turns.sorted { $0.start < $1.start }, by: \.speaker)
            var root = encoder.container(keyedBy: Key.self)
            var naming = root.nestedContainer(keyedBy: NamingKey.self, forKey: .naming)
            try naming.encode(speakers.appName, forKey: .appName)
            try naming.encode(speakers.labels.map { label in
                Speaker(label: label, turns: (turns[label] ?? []).map { times($0.start, $0.end) })
            }, forKey: .speakers)
            try naming.encode(speakers.segments?.spokenLines.map { line in
                Segment(label: line.voice, times: times(line.start, line.end), isTimeEstimated: line.timesEstimated, text: line.text)
            }, forKey: .segments)
        }

        private struct Speaker: Encodable {
            let label: String
            let turns: [HookTimes]

            private enum CodingKeys: String, CodingKey {
                case label
                case track
                case turns
            }

            func encode(to encoder: any Encoder) throws {
                let track = SpeakerKey(encoded: label).track
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(label, forKey: .label)
                // The app cannot tell for a recording of one track.
                try container.encode(track == .single ? nil : track.rawValue, forKey: .track)
                try container.encode(turns, forKey: .turns)
            }
        }

        private struct Segment: Encodable {
            let label: String?
            let times: HookTimes
            let isTimeEstimated: Bool
            let text: String

            private enum CodingKeys: String, CodingKey {
                case label
                case isTimeEstimated = "time_estimated"
                case text
            }

            func encode(to encoder: any Encoder) throws {
                try times.encode(to: encoder)
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(label, forKey: .label)
                try container.encode(isTimeEstimated, forKey: .isTimeEstimated)
                try container.encode(text, forKey: .text)
            }
        }
    }
#endif
