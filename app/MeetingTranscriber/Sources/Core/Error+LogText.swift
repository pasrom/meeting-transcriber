import Foundation

/// An error that promises its log text names nothing of the user's: no file, folder,
/// title or name. Read every case before adding a conformance, and again when one is added.
package protocol LogSafeError: LocalizedError {
    var safeLogText: String { get }
}

package extension LogSafeError {
    var safeLogText: String {
        localizedDescription
    }
}

package extension Error {
    /// What a log line may say about this error with `privacy: .public`. A system error's
    /// own text names the file, and a file can be named after the meeting, so an error
    /// that made no promise shows its domain and code, for an enum the case without what
    /// it carries, and then the same of the errors underneath.
    var logText: String {
        if let safe = self as? any LogSafeError { return safe.safeLogText }
        let error = self as NSError
        // The audio package's own errors, as in its own `Error.logText`: a call and its status.
        // Not every error under its name: one bridges a system exception, one has no text.
        if error.domain == "audiotap" || self is any LocalizedError && error.domain.hasPrefix("AudioTapLib.") {
            return error.localizedDescription
        }
        var text = "\(error.domain) \(error.code)"
        if let caseName { text += " \(caseName)" }
        if let underlying = error.userInfo[NSUnderlyingErrorKey] as? any Error { text += " <- \(underlying.logText)" }
        return text
    }

    private var caseName: String? {
        let mirror = Mirror(reflecting: self)
        guard mirror.displayStyle == .enum, !(self is any CustomReflectable) else { return nil }
        // A case that carries something is its label; one that does not has nothing to give away.
        return mirror.children.isEmpty ? String(describing: self) : mirror.children.first?.label
    }
}
