import Foundation

/// Reading the server-sent events of a streamed answer.
extension OpenAIProtocolGenerator {
    /// One parsed SSE chunk: the content delta (if any) and the finish reason,
    /// which is set only on the terminating chunk ("stop" = clean completion,
    /// "length" = truncated at the output/context limit). The token count of the
    /// prompt comes in a chunk of its own after that one, without choices.
    struct SSEChunk: Equatable {
        let content: String?
        let finishReason: String?
        let promptTokens: Int?
    }

    /// What the chunks of a stream add up to. The last value of a field counts:
    /// some servers send the token count along in every chunk.
    struct Answer: Equatable {
        private(set) var text = ""
        private(set) var finishReason: String?
        private(set) var promptTokens: Int?

        mutating func add(_ chunk: SSEChunk) {
            text += chunk.content ?? ""
            finishReason = chunk.finishReason ?? finishReason
            promptTokens = chunk.promptTokens ?? promptTokens
        }
    }

    /// Parse a single SSE line into its content delta, finish reason and token
    /// count. Returns `nil` for non-data lines (`data: [DONE]`, comments, empty,
    /// unparseable) and for chunks carrying none of the three.
    static func parseSSELine(_ line: String) -> SSEChunk? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)

        guard trimmed.hasPrefix("data: ") else { return nil }
        let payload = String(trimmed.dropFirst(6))

        if payload == "[DONE]" { return nil }

        guard let data = payload.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }

        let first = (obj["choices"] as? [[String: Any]])?.first
        let content = (first?["delta"] as? [String: Any])?["content"] as? String
        let finishReason = first?["finish_reason"] as? String
        let promptTokens = (obj["usage"] as? [String: Any]).flatMap(promptTokens(in:))
        if content == nil, finishReason == nil, promptTokens == nil { return nil }
        return SSEChunk(content: content, finishReason: finishReason, promptTokens: promptTokens)
    }

    /// The tokens of the whole prompt, or nil when `usage` does not tell.
    ///
    /// `cached_tokens` is a part of `prompt_tokens` by OpenAI's definition, and
    /// Ollama and llama.cpp count that way. Adding it there would hide a cut from
    /// the second try on, when the cut prompt is in the cache. Only a count
    /// smaller than its own cached part shows that the server leaves that out.
    ///
    /// Below 256 a count says nothing about a cut: some servers send zero until
    /// they know the real one, one that leaves out its cache without saying so
    /// has next to nothing left on a retry, and the smallest cut would mean a
    /// window of about 512 tokens, which hardly holds the instructions.
    private static func promptTokens(in usage: [String: Any]) -> Int? {
        guard let reported = usage["prompt_tokens"] as? Int else { return nil }
        let cached = (usage["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int ?? 0
        let total = cached > reported ? reported + cached : reported
        return total < 256 ? nil : total
    }
}
