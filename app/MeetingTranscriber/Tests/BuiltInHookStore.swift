#if !APPSTORE
    @testable import Core
    import XCTest

    /// Settings and a Keychain in memory, with a webhook to put into them.
    @MainActor
    final class BuiltInHookStore {
        let defaults = InMemoryDefaults()
        let keychain = StandInKeychain()
        let address = HookDestination(url: "https://hooks.example.com/T0K3N", secret: "s3cret")
        let both: Set<String> = ["notes.finished", "recording.finished"]

        func reload() -> AppSettings {
            AppSettings(defaults: defaults, keychain: keychain.access)
        }

        func account(_ hook: BuiltInHook) -> String {
            "hook-\(hook.instance.uuidString)"
        }

        @discardableResult
        func addWebhook(_ settings: AppSettings) async throws -> BuiltInHook {
            try await settings.addBuiltInHook(.webhook(notes: false, transcript: false), events: both, to: address)
            return try XCTUnwrap(settings.builtInHooks.hooks.last)
        }

        /// Sends a hook to `destination` in the background, else unchanged. Ends
        /// with what was wrong.
        func startChange(_ settings: AppSettings, _ hook: BuiltInHook, to destination: HookDestination) -> Task<BuiltInHookProblem?, Never> {
            Task {
                await problem {
                    try await settings.changeBuiltInHook(hook.id, to: hook.settings, events: hook.events, destination: destination)
                }
            }
        }

        /// The failure of an attempt that must not work.
        func problem(_ work: () async throws -> Void) async -> BuiltInHookProblem? {
            do {
                try await work()
                return nil
            } catch {
                return error as? BuiltInHookProblem
            }
        }
    }
#endif
