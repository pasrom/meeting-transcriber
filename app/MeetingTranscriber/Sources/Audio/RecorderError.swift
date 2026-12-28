import Core
import Foundation

/// Why a recording could not start or produced nothing to process. Its own
/// file rather than the tail of `DualSourceRecorder.swift`, which is at the
/// line cap; `WatchLoop` and `WatchingController` throw and match it too.
package enum RecorderError: LogSafeError {
    case notRecording
    case noAudioData
    /// Carries the fixed text of a permission check, which is logged.
    case permissionDenied(String)
    /// The same check found no input device, which no permission changes.
    case microphoneMissing(String)

    package var errorDescription: String? {
        switch self {
        case .notRecording: "Not currently recording"
        case .noAudioData: "No audio data recorded"
        case let .permissionDenied(reason): "Permission problem: \(reason)"
        case let .microphoneMissing(reason): reason
        }
    }

    /// Whether the start was refused for something the user has to change first,
    /// so that trying again does not help.
    package var isRefusal: Bool {
        switch self {
        case .permissionDenied, .microphoneMissing: true
        case .notRecording, .noAudioData: false
        }
    }
}
