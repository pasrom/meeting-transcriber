import FluidAudio
import Foundation

/// The part of a failed model load or download that every FluidAudio engine
/// words alike: the network and whatever has no sentence of its own.
///
/// Worded here rather than taken from the error's own description, for the
/// reason `WhisperKitLoadFailureReason` gives: FluidAudio's, Core ML's and
/// Cocoa's errors can carry the model folder, and with it the account name, into
/// a notification or the automation API. So only text known to be path-free is
/// shown as it is.
enum FluidAudioLoadFailureReason {
    static func describe(_ error: any Error) -> String {
        if error is URLError {
            return "The download from Hugging Face failed: \(error.localizedDescription)"
        }
        if let download = error as? DownloadError {
            return describe(download)
        }
        return "The model could not be loaded (\(String(describing: type(of: error))))."
    }

    /// The cases whose description carries at most file names, a status or
    /// the server's message are shown; the rest wrap a path or a file error.
    private static func describe(_ error: DownloadError) -> String {
        switch error {
        case let .modelMissing(_, missing):
            "Model files are missing and downloads are off: \(missing.joined(separator: ", "))."

        case .invalidResponse, .rateLimited, .networkDisabled:
            "The download from Hugging Face failed: \(error.localizedDescription)"

        default:
            "The download from Hugging Face failed."
        }
    }
}

/// The one sentence a failed Parakeet load or download is reported with, in
/// Settings, in the menu and in the error of a job that needed the model.
enum ParakeetLoadFailureReason {
    static func describe(_ error: any Error) -> String {
        error is AsrModelsError
            ? "Parakeet could not load the model files."
            : FluidAudioLoadFailureReason.describe(error)
    }
}
