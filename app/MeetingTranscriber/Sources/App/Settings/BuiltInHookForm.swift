#if !APPSTORE
    import AppKit
    import Automation
    import Core
    import Observation

    /// The form of one ready-made hook: a new one, or one from the list.
    ///
    /// It never saves by itself. `save` is the user's consent to the text that is
    /// shown (`BuiltInHookConsentText`), so nothing may call it but the button for that.
    @MainActor
    @Observable
    final class BuiltInHookForm: Identifiable {
        enum Phase {
            /// Waits for the Keychain to give the address of a webhook.
            case reading
            case editing
            /// For a webhook that waits for the Keychain too, without a limit,
            /// since macOS may be asking the user.
            case saving
        }

        enum Test: Equatable {
            case idle, running
            case ended(BuiltInHookTest.Result)
        }

        /// What the form does to the rest of the world, which a test replaces.
        struct Actions {
            var choose: @MainActor () async -> URL?
            var test: @MainActor (BuiltInHookSettings, HookDestination?) async -> BuiltInHookTest.Result
            var findings: (String) -> HookFolderLooks.Findings = { HookFolderLooks.shared.findings(at: $0) { HookFolderFinding.look(at: $0) } }
        }

        let id = UUID()
        let settings: AppSettings
        /// Nil for a new one.
        let hook: BuiltInHook?
        var draft: BuiltInHookDraft {
            didSet { if draft != oldValue || !draft.hasSameFolder(as: oldValue) { draftChanged(from: oldValue) } }
        }

        private(set) var phase = Phase.editing
        /// Why the last save did not work.
        private(set) var problem: BuiltInHookProblem?
        private(set) var test = Test.idle
        private(set) var folderFinding: HookFolderFinding?
        private(set) var isChoosing = false
        /// The secret went with the address it belonged to.
        private(set) var hasLostSecret = false
        /// The hook has an address, and the Keychain did not give it.
        private(set) var isAddressMissing = false
        /// What the user agreed to before. Nil when that is nothing.
        private var agreed: BuiltInHookDraft?
        @ObservationIgnored private let actions: Actions
        @ObservationIgnored private var saving: Task<Bool, Never>?
        @ObservationIgnored private var testing: Task<Void, Never>?
        @ObservationIgnored private var looking: Task<Void, Never>?

        init(_ kind: BuiltInHookKind, settings: AppSettings, actions: Actions) {
            self.settings = settings
            self.actions = actions
            hook = nil
            draft = BuiltInHookDraft(kind)
        }

        init(_ hook: BuiltInHook, settings: AppSettings, actions: Actions) {
            self.settings = settings
            self.actions = actions
            self.hook = hook
            draft = BuiltInHookDraft(hook)
            if hook.settings.kind == .webhook {
                phase = .reading
                Task { await readDestination(of: hook) }
            } else {
                if hook.hasConsent { agreed = draft }
                lookAtFolder()
            }
        }

        private func readDestination(of hook: BuiltInHook) async {
            let destination = await settings.destination(of: hook)
            if let destination {
                draft.destination = destination
                hasLostSecret = false
                if hook.hasConsent { agreed = draft }
            }
            isAddressMissing = destination == nil
            phase = .editing
        }

        private func draftChanged(from old: BuiltInHookDraft) {
            // Both were about what was in the fields then.
            problem = nil
            stopTest()
            if draft.destination.secret != nil {
                hasLostSecret = false
            } else if old.destination.secret != nil {
                hasLostSecret = HookDestination(url: draft.destination.url) != HookDestination(url: old.destination.url)
            }
            if !draft.hasSameFolder(as: old) { lookAtFolder() }
        }

        // MARK: - What it shows

        var consentText: BuiltInHookConsentText {
            BuiltInHookConsentText(draft)
        }

        /// Whether saving needs the user to agree again: more is sent than
        /// before, or to somewhere else, or the text is another one.
        var needsConsent: Bool {
            guard let agreed else { return true }
            return draft.goesBeyond(agreed)
        }

        var saveLabel: String {
            guard let hook else { return "Add and Turn On" }
            guard hook.hasConsent else { return "Agree and Turn On" }
            return needsConsent ? "Agree and Save" : "Save"
        }

        /// The hook is another one than when the form was opened, or gone. What the
        /// form compares with is then not what the user has agreed to since.
        /// Switched on or off makes no difference.
        var isOutdated: Bool {
            guard phase != .saving, let hook else { return false }
            guard let now = settings.builtInHooks.hooks.first(where: { $0.id == hook.id }) else { return true }
            return (now.settings, now.events, now.instance, now.consent) != (hook.settings, hook.events, hook.instance, hook.consent)
        }

        var canSave: Bool {
            phase == .editing && draft.problem == nil && !isOutdated
        }

        var canTest: Bool {
            phase == .editing && test != .running && draft.testProblem == nil
        }

        /// What is wrong with a field somebody has filled in, or with the last save.
        var visibleProblem: BuiltInHookProblem? {
            if let problem { return problem }
            switch draft.problem {
            case .folder: return draft.folder.isEmpty ? nil : .folder
            case .address: return draft.destination.url.isEmpty ? nil : .address
            case let other: return other
            }
        }

        /// The hook of the other kind that writes into the same folder. One that is
        /// off or paused writes nothing.
        var sharingKind: BuiltInHookKind? {
            guard !draft.folder.isEmpty else { return nil }
            return settings.builtInHooks.hooks.filter { $0.isEnabled && $0.hasConsent }.map(\.settings)
                .first { $0.kind != draft.kind && $0.isInSameFolder(as: draft.settings) }?.kind
        }

        /// Whether the user has added a file of the script's name by hand.
        var isAlsoOwn: Bool {
            settings.hooks.contains { $0.name == BuiltInHookText.scriptName(draft.kind) }
        }

        // MARK: - What it does

        @discardableResult
        func chooseFolder() -> Task<Void, Never>? {
            guard !isChoosing else { return nil }
            isChoosing = true
            return Task {
                let picked = await actions.choose()
                isChoosing = false
                guard let picked, phase == .editing else { return }
                let old = draft
                draft.folder = picked.path
                // The disk may have been connected since.
                if draft.hasSameFolder(as: old) { lookAtFolder() }
            }
        }

        private func lookAtFolder() {
            looking?.cancel()
            folderFinding = nil
            guard !draft.folder.isEmpty else { return }
            let findings = actions.findings(draft.folder)
            looking = Task { [weak self] in
                for await finding in findings where !Task.isCancelled {
                    self?.folderFinding = finding
                }
            }
        }

        func sendTest() {
            guard canTest else { return }
            test = .running
            testing = Task { [draft, actions] in
                let result = await actions.test(draft.settings, draft.target)
                guard !Task.isCancelled else { return }
                test = .ended(result)
                if case .worked = result { lookAtFolder() }
            }
        }

        private func stopTest() {
            testing?.cancel()
            test = .idle
        }

        /// Ends once it is saved, or known not to be; true for the first.
        func save() -> Task<Bool, Never>? {
            guard canSave else { return nil }
            stopTest()
            (phase, problem) = (.saving, nil)
            let task = Task { [draft] in
                let failure = await store(draft)
                // Once saved it stays as it is until it is closed.
                if let failure { (phase, problem) = (.editing, failure) } else { looking?.cancel() }
                return failure == nil
            }
            saving = task
            return task
        }

        private func store(_ draft: BuiltInHookDraft) async -> BuiltInHookProblem? {
            do throws(BuiltInHookProblem) {
                guard let hook else {
                    try await settings.addBuiltInHook(draft.settings, events: draft.events, to: draft.target)
                    return nil
                }
                try await settings.changeBuiltInHook(hook.id, to: draft.settings, events: draft.events, destination: draft.target)
                if !hook.hasConsent { settings.setBuiltInHook(hook.id, enabled: true) }
                return nil
            } catch {
                return error
            }
        }

        /// The form is closed. A hook that is still being added is not; a change
        /// goes on, since the Keychain may have the new secret already.
        func close() {
            stopTest()
            looking?.cancel()
            if hook == nil { saving?.cancel() }
        }
    }
#endif
