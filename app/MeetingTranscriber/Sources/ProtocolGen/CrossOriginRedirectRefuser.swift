import Core
import Foundation
import os.log

private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "OpenAIProtocolGenerator")

/// Refuses a redirect that leaves the origin while a custom API key header is
/// in use. URLSession drops `Authorization` when it follows a redirect but
/// replays every other header, so a custom header would follow the hop to
/// another host, port or scheme. Stripping it and following anyway would still
/// send the request body there, because a 307 or 308 replays the POST and with
/// it the transcript, in every mode. Such a hop is therefore not followed at
/// all: URLSession then returns the 3xx response itself and nothing is sent
/// there. Hops within the origin are followed unchanged. A request without a
/// custom header keeps URLSession's default redirect handling.
final class CrossOriginRedirectRefuser: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        // The protocol requirement declares the handler escaping; without the
        // attribute this method would no longer satisfy it and never be called.
        // swiftlint:disable:next unneeded_escaping
        completionHandler: @escaping @Sendable (URLRequest?) -> Void,
    ) {
        // An unknown source or target cannot be shown to be the same origin.
        guard let from = response.url, let to = request.url, Self.origin(from) == Self.origin(to) else {
            logger.error(
                "openai_redirect_refused status=\(response.statusCode) from=\(response.url?.host ?? "?", privacy: .public) to=\(request.url?.host ?? "?", privacy: .public)",
            )
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    /// Scheme and host compare case-insensitively and an omitted port is the
    /// scheme's default, so `https://h` and `https://H:443` are one origin.
    private static func origin(_ url: URL) -> String {
        let scheme = url.scheme?.lowercased() ?? ""
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(url.host?.lowercased() ?? ""):\(port)"
    }
}
