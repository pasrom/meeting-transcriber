import Core
import Observation

/// What is being typed into the endpoint, header name and model fields of the
/// selected connection, kept out of `AppSettings` until the field commits (see
/// `DraftTextField`): the notes step of a job reads them live.
///
/// Only an edit is held. A field that is not shown, or that was never typed
/// into, has none, so committing cannot write an empty or an outdated value.
@Observable
@MainActor
final class OpenAIConnectionDrafts {
    typealias Field = ReferenceWritableKeyPath<AppSettings, String>

    private let settings: AppSettings
    private var edits: [Field: String] = [:]

    init(settings: AppSettings) {
        self.settings = settings
    }

    subscript(field: Field) -> String {
        get { edits[field] ?? settings[keyPath: field] }
        set { edits[field] = newValue == settings[keyPath: field] ? nil : newValue }
    }

    /// Hands every edit over to the settings.
    func commit() {
        for field in Array(edits.keys) {
            commit(field)
        }
    }

    /// Hands over the edit of one field, if it has one.
    func commit(_ field: Field) {
        guard let text = edits.removeValue(forKey: field) else { return }
        settings[keyPath: field] = text
    }
}
