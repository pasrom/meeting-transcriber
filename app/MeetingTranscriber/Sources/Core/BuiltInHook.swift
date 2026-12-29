#if !APPSTORE
    import Foundation

    /// A ready-made hook as the user set it up. It names no script: which one
    /// runs is decided at every start, from the app as it is then.
    package struct BuiltInHook: Equatable, Identifiable, Sendable {
        package let id: UUID
        /// Under this the script remembers which events it is done with, and the
        /// Keychain has the address. Both belong to one destination, so another
        /// folder or address gets another one.
        package internal(set) var instance = UUID()
        package internal(set) var isEnabled = true
        package internal(set) var events: Set<String>
        package internal(set) var settings: BuiltInHookSettings
        /// The `BuiltInHookKind.consent` the user agreed to.
        package internal(set) var consent: Int

        init(_ settings: BuiltInHookSettings, events: Set<String>, id: UUID = UUID()) {
            self.id = id
            self.events = events
            self.settings = settings
            consent = settings.kind.consent
        }

        /// False when the user agreed to another text than the one of this
        /// version. Not "to an older one": after a downgrade, a consent to more
        /// is none to what this version does.
        package var hasConsent: Bool {
            consent == settings.kind.consent
        }

        package func accepts(_ event: String) -> Bool {
            isEnabled && hasConsent && events.contains(event)
        }
    }

    /// The stored form.
    extension BuiltInHook: Codable {
        private enum Key: String, CodingKey, CaseIterable {
            case id
            case builtin
            case instance
            case isEnabled = "enabled"
            case events
            case settings
            case consent
        }

        /// Nothing is guessed: with a field missing, or a value this version
        /// would not have written, it throws.
        package init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Key.self)
            let events = try values.decode(Set<String>.self, forKey: .events)
            guard let kind = try BuiltInHookKind(rawValue: values.decode(String.self, forKey: .builtin)),
                  let settings = try BuiltInHookSettings(kind, values.decode([String: String].self, forKey: .settings)),
                  events.isSubset(of: kind.events)
            else { throw CocoaError(.coderReadCorrupt) }
            try self.init(settings, events: events, id: values.decode(UUID.self, forKey: .id))
            instance = try values.decode(UUID.self, forKey: .instance)
            isEnabled = try values.decode(Bool.self, forKey: .isEnabled)
            consent = try values.decode(Int.self, forKey: .consent)
        }

        package func encode(to encoder: any Encoder) throws {
            var values = encoder.container(keyedBy: Key.self)
            try values.encode(id, forKey: .id)
            try values.encode(settings.kind.rawValue, forKey: .builtin)
            try values.encode(instance, forKey: .instance)
            try values.encode(isEnabled, forKey: .isEnabled)
            try values.encode(events.sorted(), forKey: .events)
            try values.encode(settings.values, forKey: .settings)
            try values.encode(consent, forKey: .consent)
        }

        fileprivate static let storedNames = Set(Key.allCases.map(\.rawValue))
    }

    /// The ready-made hooks, and the entries another version of the app wrote
    /// and this one cannot read. Those are kept as they are and never run.
    package struct BuiltInHookList: Equatable, Sendable {
        package struct Unreadable: Equatable, Sendable {
            let json: Data

            /// The name of the hook, if it says one.
            package var name: String? {
                field("builtin")
            }

            var instance: UUID? {
                field("instance").flatMap(UUID.init(uuidString:))
            }

            private func field(_ name: String) -> String? {
                (try? JSONSerialization.jsonObject(with: json, options: .fragmentsAllowed) as? [String: Any])?[name] as? String
            }
        }

        package internal(set) var hooks: [BuiltInHook] = []
        package internal(set) var unreadable: [Unreadable] = []

        private static let key = "builtInHooks"

        init(from defaults: UserDefaults) {
            guard let data = defaults.data(forKey: Self.key) else { return }
            guard let entries = try? JSONSerialization.jsonObject(with: data) as? [Any] else {
                // No list at all, which the next change would write over.
                defaults.set(data, forKey: "\(Self.key)BeforeRepair")
                return
            }
            for entry in entries {
                guard let json = Self.json(entry) else { continue }
                guard var fields = entry as? [String: Any], Set(fields.keys) == BuiltInHook.storedNames,
                      let hook = try? JSONDecoder().decode(BuiltInHook.self, from: json)
                else {
                    unreadable.append(Unreadable(json: json))
                    continue
                }
                if hooks.contains(where: { $0.id == hook.id || $0.instance == hook.instance }) {
                    // Marked, so that it is not read as a hook, and run, once the
                    // one it repeats has been removed.
                    fields["duplicate"] = true
                    unreadable.append(Unreadable(json: Self.json(fields) ?? json))
                } else {
                    hooks.append(hook)
                }
            }
        }

        private static func json(_ entry: Any) -> Data? {
            try? JSONSerialization.data(withJSONObject: entry, options: [.fragmentsAllowed, .sortedKeys])
        }

        /// Whether any entry has this instance, one that is not run included.
        func uses(_ instance: UUID) -> Bool {
            hooks.contains { $0.instance == instance } || unreadable.contains { $0.instance == instance }
        }

        func store(in defaults: UserDefaults) {
            let encoder = JSONEncoder()
            encoder.outputFormatting = .sortedKeys
            let entries = hooks.compactMap { try? encoder.encode($0) } + unreadable.map(\.json)
            defaults.set(Data("[".utf8) + entries.joined(separator: Data(",".utf8)) + Data("]".utf8), forKey: Self.key)
        }
    }
#endif
