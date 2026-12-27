import Foundation

/// Reading the server-sent events of a streamed answer.
extension OpenAIProtocolGenerator {
    /// One parsed SSE chunk: the content delta (if any) and the finish reason,
    /// which is set only on the terminating chunk ("stop" = clean completion,
    /// "length" = truncated at the output/context limit).
    struct SSEChunk: Equatable {
        let content: String?
        let finishReason: String?
    }

    /// Parse a single SSE line into its content delta + finish reason. Returns
    /// `nil` for non-data lines (`data: [DONE]`, comments, empty, unparseable)
    /// and for chunks carrying neither a content delta nor a finish reason.
    static func parseSSELine(_ line: String) -> SSEChunk? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)

        guard trimmed.hasPrefix("data: ") else { return nil }
        let payload = String(trimmed.dropFirst(6))

        if payload == "[DONE]" { return nil }

        guard let data = payload.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let first = choices.first
        else { return nil }

        let content = (first["delta"] as? [String: Any])?["content"] as? String
        let finishReason = first["finish_reason"] as? String
        if content == nil, finishReason == nil { return nil }
        return SSEChunk(content: content, finishReason: finishReason)
    }
}
