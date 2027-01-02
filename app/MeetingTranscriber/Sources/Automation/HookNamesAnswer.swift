#if !APPSTORE
    import Foundation

    /// What a hook answers to `HookNamesQuestion`, read by rules that hold for any
    /// program: what comes out is shown on a button and, after a click, written
    /// into the transcript.
    enum HookNamesAnswer {
        /// The answer as a whole is of no use. Nothing of it is in the reason.
        struct Problem: Error, Equatable {
            let reason: String

            static let notReadable = Self(reason: "it is not the JSON object the documentation describes")
            static let otherQuestion = Self(reason: "its event_id is not the one of the question")
            static let otherVersion = Self(reason: "it is for another version of the hook API")
        }

        private struct Answer: Decodable {
            struct Name: Decodable {
                let label: String
                let name: String
            }

            let version: String
            let eventID: String
            let names: [Name]
            let participants: [String]

            private enum CodingKeys: String, CodingKey {
                case version = "hook_api_version"
                case eventID = "event_id"
                case names
                case participants
            }

            /// A list may be missing. One that is null or something else is not it.
            init(from decoder: any Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                version = try values.decode(String.self, forKey: .version)
                eventID = try values.decode(String.self, forKey: .eventID)
                names = values.contains(.names) ? try values.decode([Name].self, forKey: .names) : []
                participants = values.contains(.participants) ? try values.decode([String].self, forKey: .participants) : []
            }
        }

        struct Suggested: Equatable {
            /// By label.
            var names: [String: String] = [:]
            /// Who was there, when the program cannot say who spoke.
            var participants: [String] = []
        }

        /// How many of `participants` count: each is a button, at every voice.
        private static let maxParticipants = 100

        /// What the program suggests. Nothing, or only white space, is an answer too: the
        /// program knows nobody. A name that breaks a rule costs only itself, a
        /// malformed entry the whole answer, since the program is then broken.
        static func suggested(in output: Data, to question: HookNamesQuestion) throws(Problem) -> Suggested {
            guard let text = String(data: output, encoding: .utf8) else { throw .notReadable }
            guard !text.allSatisfy(\.isWhitespace) else { return Suggested() }
            guard let answer = try? JSONDecoder().decode(Answer.self, from: output) else { throw .notReadable }
            guard answer.eventID == question.eventID else { throw .otherQuestion }
            guard let series = series(answer.version), series == self.series(HookPayload.apiVersion) else { throw .otherVersion }
            let labels = Set(question.speakers.labels)
            let names: [String: String] = Dictionary(grouping: answer.names, by: \.label).compactMapValues { entries in
                // Two names for one voice: nobody knows which one is meant.
                guard entries.count == 1, let entry = entries.first, labels.contains(entry.label) else { return nil }
                return usable(entry.name, labels: labels)
            }
            var seen: Set<String> = []
            let participants = answer.participants.compactMap { usable($0, labels: labels) }.filter { seen.insert($0.lowercased()).inserted }
            return Suggested(names: names, participants: Array(participants.prefix(maxParticipants)))
        }

        /// The first two numbers of a version, which an addition does not change. Nil
        /// when it is not three numbers.
        private static func series(_ version: String) -> Substring? {
            version.wholeMatch(of: /([0-9]+\.[0-9]+)\.[0-9]+/)?.output.1
        }

        private static func usable(_ text: String, labels: Set<String>) -> String? {
            let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return isUsable(name, labels: labels) ? name : nil
        }

        /// A name becomes the start of a transcript line, "[00:10] Alex: text", in a
        /// file that is read line by line and given to a language model. So nothing
        /// that ends the name or the line, looks like a mark of the app's own, or
        /// cannot be seen.
        private static func isUsable(_ name: String, labels: Set<String>) -> Bool {
            guard name.count <= 100, name.utf8.count <= 400, !labels.contains(name),
                  name.contains(where: { $0.isLetter || $0.isNumber }) else { return false }
            return name.unicodeScalars.allSatisfy { scalar in
                switch scalar {
                // The joiners of emoji and of scripts that need them.
                case " ", "\u{200C}", "\u{200D}": return true

                case ":", "<", ">", "[", "]", "`": return false

                default: break
                }
                return switch scalar.properties.generalCategory {
                case .control, .format, .privateUse, .unassigned, .surrogate,
                     .lineSeparator, .paragraphSeparator, .spaceSeparator: false

                default: true
                }
            }
        }
    }
#endif
