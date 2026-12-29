#if !APPSTORE
    import Foundation

    /// What is started for a hook.
    package enum HookProgram: Equatable, Sendable {
        /// One of the user's own, by its path.
        case file(String)
        case builtIn(BuiltInHookProgram)
    }

    /// A ready-made hook with what its script is told. Two are equal when an
    /// event queued for one may be sent by the other: another secret for the
    /// same address makes no difference.
    package struct BuiltInHookProgram: Equatable, Sendable {
        package let settings: BuiltInHookSettings
        package let instance: UUID
        /// Marked as a test where it arrives, tried once and not remembered.
        package let isTest: Bool
        /// Blocks for as long as macOS asks the user about the Keychain.
        private let destination: @Sendable () -> HookDestination?

        /// Reads the destination anew at every start, and waits for a change of it
        /// that is on its way: that may still fail.
        init(_ hook: BuiltInHook, destination entry: StoredAPIKey) {
            settings = hook.settings
            instance = hook.instance
            isTest = false
            destination = { HookDestination(entry: entry.blockingSavedValue) }
        }

        /// A test of settings that need not be saved. Under an instance of its
        /// own, so that it meets nothing a real run remembers.
        package init(testing settings: BuiltInHookSettings, to destination: HookDestination?) {
            self.settings = settings
            instance = UUID()
            isTest = true
            self.destination = { destination }
        }

        /// What the script reads, one setting a line. Nil when it needs an
        /// address and there is none. Blocks, see `destination`.
        package func lines() -> Data? {
            var values = settings.values
            values["instance"] = instance.uuidString
            if isTest { values["test"] = "yes" }
            if settings.kind == .webhook {
                guard let destination = destination() else { return nil }
                values["url"] = destination.url
                // Without one there is no line: the script refuses an empty one.
                values["secret"] = destination.secret
            }
            return Data(values.sorted { $0.key < $1.key }.map { "\($0.key) = \($0.value)\n" }.joined().utf8)
        }

        package static func == (one: Self, other: Self) -> Bool {
            one.settings == other.settings && one.instance == other.instance && one.isTest == other.isTest
        }
    }
#endif
