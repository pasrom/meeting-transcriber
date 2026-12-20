/// The state of the custom WhisperKit model fields, with the line Settings shows
/// under them. Held by `AppSettings.whisperKitCustomModelValidation`, not
/// persisted; computed by `refreshWhisperKitCustomModelValidation()` in
/// `AppSettings+WhisperKitCustomModel.swift`.
package enum WhisperKitCustomModelValidation: Equatable {
    case notConfigured
    case invalidRepository
    case invalidVariant
    case repository(repoID: String, variant: String)
    case folder(WhisperKitModelError)
    case folderReady

    package var message: String {
        switch self {
        case .notConfigured:
            "Enter a Hugging Face repository and variant, or choose a model folder. Until then the stock model is used."

        case .invalidRepository:
            "Repository must look like owner/name. Until then the stock model is used."

        case .invalidVariant:
            "Variant must be the name of one folder in the repository. Until then the stock model is used."

        case let .repository(repoID, variant):
            "Downloads \(variant) from \(repoID) on first use, then loads it offline."

        case let .folder(problem):
            problem.message

        case .folderReady:
            "Model folder contains a complete WhisperKit model."
        }
    }
}
