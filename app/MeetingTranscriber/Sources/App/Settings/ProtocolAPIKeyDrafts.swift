import AppKit
import Core
import Foundation

/// The meeting-notes API key fields' drafts, and when an edit in them is handed
/// over besides by the field itself (see `DraftTextField`).
///
/// `ObservableObject` only so `@StateObject` keeps one instance across view
/// re-creation: the parent re-creates the view on every settings change, and
/// new drafts would forget what is being typed and ask for the keys again.
@MainActor
final class ProtocolAPIKeyDrafts: ObservableObject {
    let openAI: APIKeyDraft
    #if !APPSTORE
        let claude: APIKeyDraft
    #endif

    init(settings: AppSettings) {
        openAI = APIKeyDraft(settings.storedOpenAIKey)
        #if !APPSTORE
            claude = APIKeyDraft(settings.storedClaudeKey)
        #endif
    }

    /// Hand over every edit a field has not committed yet. A draft whose field
    /// is not shown is unchanged and writes nothing.
    func commitPending() {
        openAI.commit()
        #if !APPSTORE
            claude.commit()
        #endif
    }

    /// Closing the Settings window only hides it, so neither a focus change nor
    /// `onDisappear` reaches the fields.
    func settingsWindowWillClose(_ notification: Notification) {
        guard notification.isFromSettingsWindow else { return }
        commitPending()
    }
}
