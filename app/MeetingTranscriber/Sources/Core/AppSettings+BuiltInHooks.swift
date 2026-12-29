#if !APPSTORE
    import Foundation

    /// Changing the list of ready-made hooks. For Settings only, as with the
    /// user's own.
    ///
    /// To add or change one is to agree to what it does with these settings, so
    /// the window has to have shown that text before it calls either.
    @MainActor
    package extension AppSettings {
        /// Adds a hook, switched on. A webhook needs a destination, the others
        /// have none. Throws without having changed anything.
        @discardableResult
        func addBuiltInHook(
            _ settings: BuiltInHookSettings, events: Set<String>, to destination: HookDestination? = nil,
        ) async throws(BuiltInHookProblem) -> BuiltInHook.ID {
            try check(settings, events, destination)
            let hook = BuiltInHook(settings, events: events)
            if let destination { try await store(destination, for: hook.instance) }
            builtInHooks.hooks.append(hook)
            return hook.id
        }

        /// Replaces what a hook is set to. The kind stays what it was.
        ///
        /// Another folder or address is another destination: the hook starts
        /// anew there, and what it had for the old one is removed. A change that
        /// is still waiting for the Keychain is finished, or has failed, before
        /// the next one of the same hook begins. That has no limit: macOS may be
        /// asking the user, and this returns, or a later change begins, only once
        /// they have answered, which the window has to show. Switching the hook
        /// off and removing it do not wait.
        func changeBuiltInHook(
            _ id: BuiltInHook.ID, to settings: BuiltInHookSettings, events: Set<String>, destination: HookDestination? = nil,
        ) async throws(BuiltInHookProblem) {
            let earlier = builtInHookChanges[id]
            let change = Task { () -> Result<Void, BuiltInHookProblem> in
                _ = await earlier?.value
                do throws(BuiltInHookProblem) {
                    return try await .success(apply(id, settings, events, destination))
                } catch {
                    return .failure(error)
                }
            }
            builtInHookChanges[id] = change
            let result = await change.value
            if builtInHookChanges[id] == change { builtInHookChanges[id] = nil }
            try result.get()
        }

        private func apply(
            _ id: BuiltInHook.ID, _ settings: BuiltInHookSettings, _ events: Set<String>, _ destination: HookDestination?,
        ) async throws(BuiltInHookProblem) {
            try check(settings, events, destination, besides: id)
            guard let old = builtInHook(id), old.settings.kind == settings.kind else { throw .gone }
            var hook = old
            hook.settings = settings
            hook.events = events
            hook.consent = settings.kind.consent
            if let destination {
                let reading = await storedDestination(old.instance).read()
                // Which says nothing about whether the address is another one.
                guard reading != .failed else { throw .keychain }
                let stored = HookDestination(entry: reading.value)
                // A run that begins before the list is changed below has the old
                // settings and reads what is saved here. So with other settings
                // a new secret goes where only the new ones look.
                if !HookSettingValue.isSame(stored?.url, destination.url) || stored != destination && hook != old { hook.instance = UUID() }
                if stored != destination { try await store(destination, for: hook.instance) }
            } else if !HookSettingValue.isSame(settings.folder, old.settings.folder) {
                hook.instance = UUID()
            }
            guard let index = builtInHooks.hooks.firstIndex(where: { $0.id == id }) else {
                // Removed meanwhile, so what was just stored belongs to nobody.
                if !builtInHooks.uses(hook.instance) { storedDestination(hook.instance).save("") }
                throw .gone
            }
            // Switching it on or off does not wait for a change.
            hook.isEnabled = builtInHooks.hooks[index].isEnabled
            if hook != builtInHooks.hooks[index] { builtInHooks.hooks[index] = hook }
            if hook.instance != old.instance { retire(old.instance) }
        }

        func setBuiltInHook(_ id: BuiltInHook.ID, enabled: Bool) {
            guard let index = builtInHooks.hooks.firstIndex(where: { $0.id == id }) else { return }
            builtInHooks.hooks[index].isEnabled = enabled
        }

        func removeBuiltInHook(_ id: BuiltInHook.ID) {
            guard let hook = builtInHook(id) else { return }
            builtInHooks.hooks.removeAll { $0.id == id }
            retire(hook.instance)
        }

        /// Removes an entry this version cannot read, with what it has in the
        /// Keychain.
        func removeUnreadableBuiltInHook(_ entry: BuiltInHookList.Unreadable) {
            guard let index = builtInHooks.unreadable.firstIndex(of: entry) else { return }
            builtInHooks.unreadable.remove(at: index)
            if let instance = entry.instance { retire(instance) }
        }

        /// Address and secret of a webhook, to show them for a change. Nil when
        /// it has none, or the Keychain does not give them. While they are being
        /// saved these are the new ones, though that can still fail.
        func destination(of hook: BuiltInHook) async -> HookDestination? {
            guard hook.settings.kind == .webhook else { return nil }
            return await HookDestination(entry: storedDestination(hook.instance).read().value)
        }

        internal func storedDestination(_ instance: UUID) -> StoredAPIKey {
            storedKey("hook-\(instance.uuidString)")
        }

        private func builtInHook(_ id: BuiltInHook.ID) -> BuiltInHook? {
            builtInHooks.hooks.first { $0.id == id }
        }

        private func check(
            _ settings: BuiltInHookSettings, _ events: Set<String>, _ destination: HookDestination?, besides id: UUID? = nil,
        ) throws(BuiltInHookProblem) {
            if let problem = settings.problem ?? destination?.problem { throw problem }
            guard (destination != nil) == (settings.kind == .webhook) else { throw .address }
            guard !events.isEmpty, events.isSubset(of: settings.kind.events) else { throw .events }
            guard !isTaken(settings, besides: id) else { throw .sameFolder }
        }

        /// Two hooks of one kind on one folder would write every file twice. As
        /// `String` compares them, since the disk takes a letter with an accent
        /// in both spellings for the same. Upper and lower case count as
        /// different, and a link as a folder of its own: only the disk knows
        /// better, and asking one that does not answer would hold up the app.
        private func isTaken(_ settings: BuiltInHookSettings, besides id: UUID? = nil) -> Bool {
            guard let folder = settings.folder.map(parts) else { return false }
            return builtInHooks.hooks.contains { hook in
                hook.id != id && hook.settings.kind == settings.kind && hook.settings.folder.map(parts) == folder
            }
        }

        /// Its parts, without looking at the disk.
        private func parts(of folder: String) -> [Substring] {
            folder.split(separator: "/").reduce(into: []) { parts, part in
                if part == ".." { _ = parts.popLast() } else if part != "." { parts.append(part) }
            }
        }

        private func store(_ destination: HookDestination, for instance: UUID) async throws(BuiltInHookProblem) {
            guard let entry = destination.entry else { throw .keychain }
            let stored = storedDestination(instance)
            stored.save(entry)
            guard await stored.lastSaveWorked() else { throw .keychain }
        }

        /// Forgets what belongs to a destination that is no longer used. An entry
        /// that repeats the hook can still name it.
        private func retire(_ instance: UUID) {
            guard !builtInHooks.uses(instance) else { return }
            storedDestination(instance).save("")
            onHookInstanceRetired?(instance)
        }
    }

    extension HookDestination {
        /// As the Keychain has it. Nil when the entry is none, or holds what the
        /// script would refuse.
        init?(entry: String?) {
            guard let entry, let destination = try? JSONDecoder().decode(Self.self, from: Data(entry.utf8)), destination.problem == nil
            else { return nil }
            self = destination
        }

        var entry: String? {
            (try? JSONEncoder().encode(self)).flatMap { String(bytes: $0, encoding: .utf8) }
        }
    }
#endif
