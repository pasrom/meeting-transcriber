import Core
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "OpenAIProtocolGenerator")

/// What only Ollama can be asked: how large the context window is that it loaded
/// the model with. With it, two losses show that `PromptTokenFloor` cannot see.
///
/// A prompt just over the window is cut to half of it, which in a language whose
/// words take many tokens still looks like a plausible count. And a prompt that
/// fits, but leaves too little room for the notes, is counted in full and loses
/// its older half while the notes are written, again with `finish_reason` "stop".
extension OpenAIProtocolGenerator {
    func refuseIfOllamaDroppedPart(of answer: Answer) async throws {
        guard answer.isOllama, let read = answer.promptTokens, let window = try await ollamaContextWindow(),
              Self.ollamaDroppedPart(read: read, written: answer.completionTokens ?? 0, window: window)
        else { return }
        logger.error(
            "openai_prompt_cut prompt_tokens=\(read, privacy: .public) window=\(window, privacy: .public) model=\(model, privacy: .public)",
        )
        throw ProtocolError.promptCut(read)
    }

    /// Ollama never shifts a context that is not full, so more tokens than the
    /// window holds mean that it did. A prompt it cuts itself is left with the
    /// first 4 tokens, 5 for a model whose prompts start with a marker, and the
    /// last half of the rest: a count no other prompt has, but for two lengths in
    /// the whole window.
    static func ollamaDroppedPart(read: Int, written: Int, window: Int) -> Bool {
        read + written > window || [4, 5].contains { read == window - (window - $0) / 2 }
    }

    /// Nil when the server does not say, and then the answer is judged as any
    /// other server's.
    private func ollamaContextWindow() async throws -> Int? {
        let base = Self.apiBaseURL(from: endpoint)
        guard base.lastPathComponent == "v1" else { return nil }
        var request = URLRequest(url: base.deletingLastPathComponent().appendingPathComponent("api/ps"))
        request.timeoutInterval = 10
        let redirectGuard = try Self.setAPIKeyHeader(
            apiKey, placement: apiKeyPlacement, headerName: apiKeyHeaderName, on: &request,
        )
        guard let (data, _) = try? await session.data(for: request, delegate: redirectGuard),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let loaded = object["models"] as? [[String: Any]]
        else { return nil }
        // A model asked for without a tag is listed as ":latest".
        return loaded.first { ($0["name"] as? String).map([model, "\(model):latest"].contains) == true }?["context_length"] as? Int
    }
}
