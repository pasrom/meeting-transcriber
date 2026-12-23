#if !APPSTORE
    import Foundation
    import os.log

    private let logger = Logger(subsystem: AppPaths.logSubsystem, category: "Hooks")

    /// A hook as the user added it: which program, whether it is on, and which
    /// events it is to get.
    package struct HookConfiguration: Equatable, Identifiable, Sendable {
        package let id: UUID
        /// As the user picked it, a link not resolved, so that a hook a package
        /// manager installed as a link survives an upgrade.
        package let path: String
        package var isEnabled: Bool
        /// By name, so an event only another version of the app knows is kept.
        package var events: Set<String>

        package init(path: String, isEnabled: Bool, events: Set<String>, id: UUID = UUID()) {
            self.id = id
            self.path = path
            self.isEnabled = isEnabled
            self.events = events
        }

        /// What the user sees it called.
        package var name: String {
            URL(fileURLWithPath: path).lastPathComponent
        }

        /// The stored list, read one hook at a time so that one this build
        /// cannot read costs only itself. A second one with an ID or a path
        /// that is already there is left out: nothing in Settings makes one,
        /// and it would run the program twice.
        ///
        /// The next change writes the list without what was left out, so the
        /// list as it was is kept under a key of its own. Nothing reads that
        /// one: an entry must not come back with a consent the user cannot see.
        static func load(from defaults: UserDefaults) -> [Self] {
            guard let data = defaults.data(forKey: "hooks") else { return [] }
            let stored = try? JSONDecoder().decode([Lossy].self, from: data)
            let hooks = (stored ?? []).compactMap(\.hook).reduce(into: [Self]()) { hooks, hook in
                if !hooks.contains(where: { $0.id == hook.id || $0.path == hook.path }) { hooks.append(hook) }
            }
            // A list that cannot be read at all counts as one entry.
            let dropped = (stored?.count ?? 1) - hooks.count
            if dropped > 0 {
                logger.warning("hooks_left_out entries=\(dropped, privacy: .public)")
                defaults.set(data, forKey: "hooksBeforeRepair")
            }
            return hooks
        }

        private struct Lossy: Decodable {
            let hook: HookConfiguration?

            init(from decoder: any Decoder) {
                hook = try? HookConfiguration(from: decoder)
            }
        }

        /// Whether the user agreed to this event going to this hook.
        package func accepts(_ event: String) -> Bool {
            isEnabled && events.contains(event)
        }
    }

    /// The stored form. It carries no version of the contract: a later version
    /// of the app that has to tell them apart reads a hook without one as
    /// added under 0.1.
    extension HookConfiguration: Codable {
        private enum Key: String, CodingKey {
            case id
            case path
            case isEnabled = "enabled"
            case events
        }

        package init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: Key.self)
            // What is missing is not consent.
            try self.init(
                path: values.decode(String.self, forKey: .path),
                isEnabled: values.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false,
                events: values.decodeIfPresent(Set<String>.self, forKey: .events) ?? [],
                id: values.decode(UUID.self, forKey: .id),
            )
        }

        package func encode(to encoder: any Encoder) throws {
            var values = encoder.container(keyedBy: Key.self)
            try values.encode(id, forKey: .id)
            try values.encode(path, forKey: .path)
            try values.encode(isEnabled, forKey: .isEnabled)
            try values.encode(events.sorted(), forKey: .events)
        }
    }
#endif
