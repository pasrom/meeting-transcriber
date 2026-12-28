#if !APPSTORE

    import Foundation

    /// Putting the notes together from the messages a run prints.
    extension ClaudeCLIProtocolGenerator {
        /// One `assistant` line. The CLI prints one per block of the answer.
        struct AssistantMessage: Equatable {
            var uuid: String?
            /// Empty for a message without text that replaces others.
            var text: String
            /// The earlier messages this one replaces.
            var supersedes: [String] = []
            /// The message was aborted, so that it may end in the middle of a
            /// word, or is the CLI's report of a failed request.
            var isBroken = false
        }

        /// The text of the messages that stand. An answer comes in several, and a
        /// reply that was cut at a limit can go on in the next, so they are
        /// joined, except for those the CLI replaced and broken ones it got past.
        struct Answer: Equatable {
            let text: String
            /// Nothing whole came after a broken message, so the text is no answer.
            let endsBroken: Bool

            init(_ messages: [AssistantMessage]) {
                let replaced = Set(messages.flatMap(\.supersedes))
                let standing = messages.filter { message in
                    !message.text.isEmpty && !(message.uuid.map(replaced.contains) ?? false)
                }
                endsBroken = standing.last?.isBroken ?? false
                text = standing.filter { !$0.isBroken }.map(\.text).joined()
            }
        }

        /// Parse a single stream-json line; nil unless it is an `assistant` line
        /// with text, or one that replaces others.
        static func parseStreamJSONLine(_ line: String) -> AssistantMessage? {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  obj["type"] as? String == "assistant" else {
                return nil
            }
            // One block per message, whole: text in pieces comes only with
            // `--include-partial-messages`, as a `stream_event`.
            let content = (obj["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
            let text = content.lazy.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.first
            let supersedes = obj["supersedes"] as? [String] ?? []
            guard text != nil || !supersedes.isEmpty else { return nil }
            return AssistantMessage(
                uuid: obj["uuid"] as? String, text: text ?? "", supersedes: supersedes,
                isBroken: obj["aborted"] as? Bool == true || obj["error"] is String,
            )
        }
    }

#endif
