import FluidAudio

/// The one sentence a failed Cohere model load or download is reported with:
/// in Settings under the model state, in the error text of the job that
/// needed the model (`CohereEngineError.modelNotLoaded(reason:)`), and in the
/// log as public text.
///
/// What it shares with the other FluidAudio engines, and why the errors' own
/// descriptions are not used, is on `FluidAudioLoadFailureReason`.
enum CohereLoadFailureReason {
    static func describe(_ error: any Error) -> String {
        if let cohere = error as? CohereAsrError {
            if case .modelNotFound = cohere {
                return "The Cohere model files are missing or do not match the selected variant."
            }
            return "Cohere Transcribe could not load the model files."
        }
        return FluidAudioLoadFailureReason.describe(error)
    }
}
