#if !APPSTORE
    import Foundation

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

        /// Whether the user agreed to this event going to this hook.
        package func accepts(_ event: String) -> Bool {
            isEnabled && events.contains(event)
        }
    }
#endif
