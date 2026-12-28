import Core
import Foundation

/// What `AudioMixer` and the readers and writers around it throw.
package enum AudioMixerError: LocalizedError {
    case bufferCreationFailed
    case noFloatData
    case formatCreationFailed
    case noAudioTrack
    case audioExtractionFailed(String)
    /// No decoder could read the file: both native tiers failed and ffmpeg is
    /// not installed or could not be started. Carries the last native tier's
    /// reason.
    case undecodable(String)
    case ffmpegNotAvailable
    case ffmpegFailed(String)
    /// The file holds fewer frames than were written to it.
    case writeCutShort(frames: Int, of: Int)

    /// Appended to `undecodable`: the chain cannot tell a broken file from a
    /// format only ffmpeg reads.
    private static let ffmpegHint = "If the file is intact, its format may need ffmpeg (brew install ffmpeg)."

    /// `reason` trimmed and ended with a period, unless it already ends a
    /// sentence, so the hint after it does not run on or double the stop. The
    /// stock NSError text ends in ".)" ("... (OSStatus error -12848.)").
    private static func sentence(_ reason: String) -> String {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let stops = [".", "!", "?", ".)", "!)", "?)"]
        return stops.contains { trimmed.hasSuffix($0) } ? trimmed : trimmed + "."
    }

    package var errorDescription: String? {
        switch self {
        case .bufferCreationFailed: "Failed to create audio buffer"
        case .noFloatData: "Audio buffer has no float data"
        case .formatCreationFailed: "Failed to create audio format"
        case .noAudioTrack: "File contains no audio track"
        case let .audioExtractionFailed(detail): "Audio extraction failed: \(detail)"
        case let .undecodable(reason): "Could not decode the audio file: \(Self.sentence(reason)) \(Self.ffmpegHint)"
        case .ffmpegNotAvailable: "ffmpeg not found. Install: brew install ffmpeg"
        case let .ffmpegFailed(detail): "ffmpeg failed: \(detail)"
        case let .writeCutShort(frames, expected): "Only \(frames) of \(expected) audio frames could be written. The disk may be full."
        }
    }
}

extension AudioMixerError: LogSafeError {
    /// Without the detail, which quotes a system error or ffmpeg and can name the file.
    package var safeLogText: String {
        switch self {
        case .audioExtractionFailed: "Audio extraction failed"
        case .undecodable: "Could not decode the audio file"
        case .ffmpegFailed: "ffmpeg failed"
        case .bufferCreationFailed, .noFloatData, .formatCreationFailed, .noAudioTrack, .ffmpegNotAvailable: localizedDescription
        case let .writeCutShort(frames, expected): "\(frames) of \(expected) audio frames written"
        }
    }
}
