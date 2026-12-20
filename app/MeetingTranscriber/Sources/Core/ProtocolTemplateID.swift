import Foundation

/// Which meeting-notes template a job or the default setting names: the
/// built-in prompt, or a Markdown file in the templates folder, by name.
///
/// Persisted as one string, `""` for the built-in and the name otherwise, in
/// `AppSettings` and in the pipeline snapshot alike. A string rather than the
/// synthesized enum encoding because every string decodes: a value this build
/// does not know becomes a name that falls back to the built-in with a warning,
/// where an unknown enum case would throw and drop the whole restored queue.
package enum ProtocolTemplateID: Hashable, Codable {
    case builtIn
    case file(name: String)

    package init(storedValue: String) {
        self = storedValue.isEmpty ? .builtIn : .file(name: storedValue)
    }

    package var storedValue: String {
        switch self {
        case .builtIn: ""
        case let .file(name): name
        }
    }

    package init(from decoder: any Decoder) throws {
        try self.init(storedValue: decoder.singleValueContainer().decode(String.self))
    }

    package func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(storedValue)
    }
}
