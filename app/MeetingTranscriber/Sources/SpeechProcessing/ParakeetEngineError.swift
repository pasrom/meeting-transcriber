import Core
import Foundation

package enum ParakeetEngineError: LocalizedError {
    /// `reason` is the engine's `loadFailureReason`, path-free.
    case modelNotLoaded(reason: String?)

    package var errorDescription: String? {
        switch self {
        case let .modelNotLoaded(reason): "Parakeet model not loaded" + (reason.map { ": \($0)" } ?? "")
        }
    }
}

extension ParakeetEngineError: LogSafeError {
    package var safeLogText: String {
        switch self {
        case .modelNotLoaded: "Parakeet model not loaded"
        }
    }
}
