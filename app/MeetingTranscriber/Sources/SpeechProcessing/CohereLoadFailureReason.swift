import FluidAudio
import Foundation

/// The one sentence a failed Cohere model load or download is reported with:
/// in Settings under the model state, in the error text of the job that
/// needed the model (`CohereEngineError.modelNotLoaded(reason:)`), and in the
/// log as public text.
///
/// Worded here rather than taken from the error's own description, for the
/// reason `WhisperKitLoadFailureReason` gives: FluidAudio's load errors carry
/// the model folder (`CohereAsrError.modelNotFound("Decoder at <path> ...")`),
/// and so do Core ML and Cocoa file errors. The text reaches notifications and
/// the automation API, where a path would carry the account name. So only text
/// this app owns or knows to be path-free is shown as it is; everything else
/// collapses to a sentence naming the kind of failure.
enum CohereLoadFailureReason {
    static func describe(_ error: any Error) -> String {
        if error is URLError {
            return "The download from Hugging Face failed: \(error.localizedDescription)"
        }
        if let download = error as? DownloadError {
            return describe(download)
        }
        if let cohere = error as? CohereAsrError {
            if case .modelNotFound = cohere {
                return "The Cohere model files are missing or do not match the selected variant."
            }
            return "Cohere Transcribe could not load the model files."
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
