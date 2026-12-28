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
        let completionTokens: Int?
        /// Ollama signs every chunk with this fingerprint.
        let isOllama: Bool
        /// Set for an `error` event, which a server sends when it fails after the
        /// 200 is out, with choices or without: what the public log may say of it.
        let errorKind: String?
    }

    /// What the chunks of a stream add up to. The last value of a field counts:
    /// some servers send the token count along in every chunk.
    struct Answer: Equatable {
        private(set) var text = ""
        private(set) var finishReason: String?
        private(set) var promptTokens: Int?
        private(set) var completionTokens: Int?
        private(set) var isOllama = false
        private(set) var errorKind: String?
        private(set) var sawEndMarker = false

        /// Why the text is only a part, for the log; nil when it is complete. A
        /// server may leave out the finish reason, but then the marker that ends
        /// every such stream has to be there: with neither, the stream broke off.
        /// A reason unknown here counts as a completion, since servers have words
        /// of their own for that ("eos", "end_turn").
        var interruption: String? {
            if let errorKind { return "error,\(errorKind)" }
            guard let finishReason else { return sawEndMarker || text.isEmpty ? nil : "no_end" }
            return ["error", "content_filter", "insufficient_system_resource"].contains(finishReason) ? finishReason : nil
        }

        mutating func add(line: String) {
            if ssePayload(line) == "[DONE]" { sawEndMarker = true }
            if let chunk = parseSSELine(line) { add(chunk) }
        }

        private mutating func add(_ chunk: SSEChunk) {
            text += chunk.content ?? ""
            finishReason = chunk.finishReason ?? finishReason
            promptTokens = chunk.promptTokens ?? promptTokens
            completionTokens = chunk.completionTokens ?? completionTokens
            isOllama = isOllama || chunk.isOllama
            errorKind = chunk.errorKind ?? errorKind
        }
    }

    /// The trimmed answer without the `<think>` blocks that some reasoning models
    /// write in front of it. Only blocks at the very start, since the same tags
    /// further down may be what the meeting was about. One without an end stays:
    /// the model ended its answer normally, so the notes may be in there.
    static func withoutLeadingThinking(_ text: String) -> String {
        var rest = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while rest.hasPrefix("<think>"), let end = rest.range(of: "</think>") {
            rest = rest[end.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return rest
    }

    /// What follows `data:` in an SSE line, nil for any other line. The space
    /// after the colon is optional in the standard.
    private static func ssePayload(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.hasPrefix("data:") ? trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces) : nil
    }

    /// Parse a single SSE line into its content delta, finish reason and token
    /// count, or its error. Returns `nil` for non-data lines (`data: [DONE]`,
    /// comments, empty, unparseable) and for chunks carrying none of them.
    /// `"error": null` is no error.
    static func parseSSELine(_ line: String) -> SSEChunk? {
        guard let payload = ssePayload(line),
              let obj = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any]
        else { return nil }

        let first = (obj["choices"] as? [[String: Any]])?.first
        let content = (first?["delta"] as? [String: Any])?["content"] as? String
        let finishReason = first?["finish_reason"] as? String
        let usage = obj["usage"] as? [String: Any]
        let promptTokens = usage.flatMap(promptTokens(in:))
        let failed = obj["error"].map { !($0 is NSNull) } ?? false
        if content == nil, finishReason == nil, promptTokens == nil, !failed { return nil }
        return SSEChunk(
            content: content, finishReason: finishReason, promptTokens: promptTokens,
            completionTokens: usage?["completion_tokens"] as? Int,
            isOllama: obj["system_fingerprint"] as? String == "fp_ollama",
            errorKind: failed ? errorKind(in: [payload]) : nil,
        )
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
