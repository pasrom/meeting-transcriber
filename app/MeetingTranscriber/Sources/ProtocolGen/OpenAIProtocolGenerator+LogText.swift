import Foundation

/// What the public log may say about a request: where it went and what kind of refusal came back.
extension OpenAIProtocolGenerator {
    /// The `type` and `code` a refusal names, for the public log line: the server's
    /// message can quote the request, transcript included. Only short identifiers count,
    /// so prose put into those fields stays out too.
    static func errorKind(in lines: [String]) -> String {
        var json = try? JSONSerialization.jsonObject(with: Data(lines.joined(separator: "\n").utf8))
        if let array = json as? [Any] { json = array.first }
        let object = json as? [String: Any]
        let error = object?["error"] as? [String: Any] ?? object
        let parts = ["type", "code"].compactMap { key -> String? in
            guard let value = (error?[key] as? String) ?? (error?[key] as? Int).map(String.init),
                  value.wholeMatch(of: /[A-Za-z0-9_.-]{1,64}/) != nil else { return nil }
            return "\(key):\(value)"
        }
        return parts.isEmpty ? "unnamed" : parts.joined(separator: ",")
    }

    /// An endpoint for the public log: no user, password or query, any of which can hold a key.
    static func endpointLogText(_ url: URL) -> String {
        var parts = URLComponents()
        parts.scheme = url.scheme
        parts.host = url.host
        parts.port = url.port
        parts.path = url.path
        return parts.string ?? "unreadable"
    }
}
