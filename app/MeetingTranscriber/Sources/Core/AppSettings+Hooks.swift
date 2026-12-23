#if !APPSTORE
    import Foundation

    /// Changing the list of hooks. Called by Settings only: neither `/v1` nor a
    /// debug route may add a program or give it an event.
    package extension AppSettings {
        /// Whether this path is on the list already. The path as picked: a link
        /// and the file it leads to count as two, since one program can stand
        /// behind several names and act on the one it was started by.
        func hasHook(at path: String) -> Bool {
            hooks.contains { $0.path == path }
        }

        /// Adds a program, switched on but without any event: each one is a
        /// choice of its own. False when the path is there already, which would
        /// run it twice.
        @discardableResult
        func addHook(at path: String) -> Bool {
            guard !hasHook(at: path) else { return false }
            hooks.append(HookConfiguration(path: path, isEnabled: true, events: []))
            return true
        }

        func removeHook(_ id: HookConfiguration.ID) {
            hooks.removeAll { $0.id == id }
        }

        func setHook(_ id: HookConfiguration.ID, enabled: Bool) {
            changeHook(id) { $0.isEnabled = enabled }
        }

        func setHook(_ id: HookConfiguration.ID, gets event: String, _ wanted: Bool) {
            changeHook(id) { hook in
                if wanted { hook.events.insert(event) } else { hook.events.remove(event) }
            }
        }

        private func changeHook(_ id: HookConfiguration.ID, _ change: (inout HookConfiguration) -> Void) {
            guard let index = hooks.firstIndex(where: { $0.id == id }) else { return }
            change(&hooks[index])
        }
    }
#endif
