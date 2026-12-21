import Core
import Foundation

/// The WhisperKit model the settings ask for: a variant and where it comes from.
package struct WhisperKitModelSelection: Equatable {
    package let variant: String
    package let origin: WhisperKitModelOrigin
}

/// Custom WhisperKit model: a variant from another Hugging Face repository, or a
/// model folder on disk, used in place of the stock variants (for example a
/// fine-tune for a dialect). The folder is handled like the custom vocabulary file:
/// the plain path is kept for display, reads go through the security-scoped
/// bookmark so the sandboxed build keeps access after a relaunch.
package extension AppSettings {
    /// The model the WhisperKit engine should load.
    ///
    /// A folder wins over a repository, since picking one is the more deliberate
    /// act. A custom model that is not filled in yet resolves to the stock variant
    /// in `whisperKitModel`, so an empty or malformed entry loads nothing new; one
    /// that is filled in is used as entered, even when the folder turns out to be
    /// incomplete, so the load fails with the reason instead of quietly running
    /// another model. What counts as "entered" is decided in Settings: each field
    /// hands its value over on Return or when it is left (`DraftTextField`), no
    /// longer on every keystroke, because the engine observer acts on every write
    /// here. Each field commits on its own, so changing the repository and then the
    /// variant is two commits, and in between the new repository is paired with
    /// the old variant.
    var whisperKitModelSelection: WhisperKitModelSelection {
        let stock = WhisperKitModelSelection(variant: whisperKitModel, origin: .stock)
        guard whisperKitCustomModelEnabled else { return stock }
        if !whisperKitCustomModelFolderPath.isEmpty {
            return WhisperKitModelSelection(
                variant: URL(fileURLWithPath: whisperKitCustomModelFolderPath).lastPathComponent,
                origin: .localFolder(path: whisperKitCustomModelFolderPath, bookmark: whisperKitCustomModelFolderBookmark),
            )
        }
        let repoID = whisperKitCustomRepo.trimmingCharacters(in: .whitespaces)
        let variant = whisperKitCustomVariant.trimmingCharacters(in: .whitespaces)
        guard Self.isValidRepoID(repoID), Self.isValidVariant(variant) else { return stock }
        return WhisperKitModelSelection(variant: variant, origin: .hub(repoID: repoID))
    }
}
