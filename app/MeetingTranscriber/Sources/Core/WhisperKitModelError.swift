import Foundation

/// Why a custom model cannot be loaded, worded for the user. None of the
/// messages carries a path: they are shown in Settings and in a failed job's
/// error text, and a path would carry the account name.
package enum WhisperKitModelError: LogSafeError, Equatable {
    /// The folder is gone, or its sandbox grant no longer resolves.
    case folderUnavailable
    /// A file a load needs is not in the folder. `missing` is relative to it.
    case folderIncomplete(missing: String)
    /// Every file is there and WhisperKit still refused it; its own error is logged.
    case folderNotLoadable
    /// The Hub download matched a folder whose name is not the requested variant.
    /// Reason on `WhisperKitModelSource.downloadExactly`.
    case variantNameMismatch(requested: String, repositoryFolder: String)

    /// Also shown as it is by the Settings validation line.
    package var message: String {
        switch self {
        case .folderUnavailable:
            "Model folder cannot be read."

        case let .folderIncomplete(missing):
            "Model folder is missing \(missing)."

        case .folderNotLoadable:
            "Model folder could not be loaded by WhisperKit."

        case let .variantNameMismatch(requested, repositoryFolder):
            "The repository folder is \(repositoryFolder); the variant must be exactly that name, not \(requested)."
        }
    }

    package var errorDescription: String? {
        message
    }

    /// Without the variant's name, which the user can type.
    package var safeLogText: String {
        if case .variantNameMismatch = self { return "The repository folder is not named like the requested variant." }
        return message
    }
}
