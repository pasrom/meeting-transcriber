import Core
import Foundation

/// What a server's refusal says, as far as `RequestShape.fallback` needs to know.
extension OpenAIProtocolGenerator {
    /// True when a 400 body is the API specifically refusing `max_tokens` and
    /// naming `max_completion_tokens` as the replacement. Both names must appear
    /// so unrelated 400s (bad model, bad key, malformed request) don't retry.
    static func rejectsMaxTokens(_ errorBody: String) -> Bool {
        errorBody.contains(TokenLimitParameter.maxCompletionTokens.rawValue)
            && errorBody.contains(TokenLimitParameter.maxTokens.rawValue)
    }

    /// True when an error body names a sampling parameter as a whole word, in
    /// any case (`top_probs` does not count): reasoning models refuse any non-default
    /// value, others the key itself or both keys together. Both overrides are
    /// dropped either way, so one retry settles all of these. Only the parts
    /// that describe the error are searched (see `errorTexts`), since some
    /// servers echo the request, overrides included, in a validation error.
    static func rejectsSamplingParameter(_ errorBody: String) -> Bool {
        errorNames(anyOf: Set(OpenAISamplingParameter.allCases.map(\.rawValue)), in: errorBody)
    }

    /// True when an error body names the output cap under either name, searched
    /// like the sampling parameters.
    static func rejectsOutputCap(_ errorBody: String) -> Bool {
        errorNames(anyOf: [TokenLimitParameter.maxTokens.rawValue, TokenLimitParameter.maxCompletionTokens.rawValue], in: errorBody)
    }

    /// The tokens a refusal says are left in the context window beside the
    /// prompt, nil when it does not give both numbers. In vLLM's words
    /// "maximum context length is 8192 tokens and your request has 7900 input
    /// tokens", in Anthropic's "exceed context limit: 188240 + 16000 > 200000".
    static func roomForNotes(inRefusal errorBody: String) -> Int? {
        for text in errorTexts(in: errorBody) {
            if let match = text.firstMatch(of: #/maximum context length is (\d+) tokens and your request has (\d+) input tokens/#),
               let window = Int(match.1), let prompt = Int(match.2) {
                return window - prompt
            }
            if let match = text.firstMatch(of: #/exceed context limit: (\d+) \+ \d+ > (\d+)/#),
               let prompt = Int(match.1), let window = Int(match.2) {
                return window - prompt
            }
        }
        return nil
    }

    private static func errorNames(anyOf names: Set<String>, in errorBody: String) -> Bool {
        errorTexts(in: errorBody).contains { text in
            text.split { !($0.isLetter || $0.isNumber || $0 == "_") }
                .contains { names.contains($0.lowercased()) }
        }
    }

    /// The parts of an error body that describe the error. Plain text is
    /// searched as is. JSON is searched by `errorTexts(inJSON:)`, and a body
    /// that starts like JSON but does not parse (cut off at the read cap)
    /// yields nothing, since its raw text may hold an echoed request. A string
    /// inside the JSON goes through these same rules, so an upstream body that
    /// a proxy embeds as a string is searched as JSON, not as raw text.
    private static func errorTexts(in text: String) -> [String] {
        guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) else {
            let first = text.trimmingCharacters(in: .whitespacesAndNewlines).first
            return first == "{" || first == "[" ? [] : [text]
        }
        return errorTexts(inJSON: json)
    }

    /// Every string value inside an OpenAI-style `error` object, nested ones
    /// included (OpenRouter wraps the upstream refusal in `error.metadata.raw`);
    /// in an object without one, its `error`, `param`, `message` and `detail`
    /// strings, and the place and message of each entry of a `detail` list
    /// (FastAPI's 422, whose `input` echoes the request); in an array (Gemini
    /// answers `[{"error": ...}]`), its elements.
    /// Object keys are never searched, so a request echoed as an object does
    /// not match.
    private static func errorTexts(inJSON json: Any) -> [String] {
        switch json {
        case let array as [Any]:
            return array.flatMap(errorTexts(inJSON:))

        case let object as [String: Any]:
            if let error = object["error"] as? [String: Any] {
                return stringValues(in: error).flatMap(errorTexts(in:))
            }
            let details = (object["detail"] as? [[String: Any]] ?? [])
                .flatMap { stringValues(in: [$0["loc"], $0["msg"]].compactMap(\.self)) }
            return (["error", "param", "message", "detail"].compactMap { object[$0] as? String } + details)
                .flatMap(errorTexts(in:))

        default:
            return []
        }
    }

    /// All string values in a decoded JSON value, depth first.
    private static func stringValues(in value: Any) -> [String] {
        switch value {
        case let string as String: [string]
        case let object as [String: Any]: object.values.flatMap(stringValues)
        case let array as [Any]: array.flatMap(stringValues)
        default: []
        }
    }
}
